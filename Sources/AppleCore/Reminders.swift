// Read-only store semantics adapted from RemCTL. See ThirdPartyNotices/Reminders.txt.
import Foundation
import CoreFoundation

typealias ReminderRow = [String: Any]

private let summaryFields = ["id", "title", "list", "completed", "dueDate"]
private let reminderFields = summaryFields + [
    "allDay", "priority", "flagged", "urgent", "tags", "subtaskCount",
    "isSubtask", "parentID", "displayDate", "createdDate", "completionDate"
]
private let source = """
    FROM ZREMCDREMINDER r JOIN ZREMCDBASELIST l ON r.ZLIST = l.Z_PK
    WHERE +r.ZMARKEDFORDELETION = 0 AND r.ZACCOUNT IS NOT NULL AND +l.ZMARKEDFORDELETION = 0
    """

private func numericID(_ argument: String?) throws -> Int {
    guard let argument, let id = Int(argument), id > 0 else {
        throw CLIError("invalid_id", "Use a positive numeric reminder or list ID.")
    }
    return id
}

private func selectFields(_ q: Query, _ allowed: [String], defaults: [String]) throws -> [String] {
    if let unknown = q.fields.first(where: { !allowed.contains($0) }) {
        throw CLIError("invalid_field", "Unsupported field \(unknown) for reminders \(q.verb). Available fields: \(allowed.joined(separator: ", ")).")
    }
    return q.fields.isEmpty ? defaults : q.fields
}

private func project(_ row: ReminderRow, _ fields: [String]) -> ReminderRow {
    var result = ReminderRow()
    result["id"] = row["id"]
    for field in fields { result[field] = row[field] ?? NSNull() }
    return result
}

private func unpack(_ value: Any?) throws -> Any? {
    guard let value, !(value is NSNull) else { return nil }
    let data: Data
    if let blob = value as? Data { data = blob }
    else if let string = value as? String { data = Data(string.utf8) }
    else { throw CLIError("reminders_schema", "Unrecognized reminder ordering or membership encoding.") }
    if data.isEmpty { return nil }
    do { return try JSONSerialization.jsonObject(with: data) }
    catch { throw CLIError("reminders_schema", "Could not decode reminder ordering or membership.") }
}

func reminders(_ q: Query) throws -> ReminderRow {
    if ["writable-lists","list-items","show","create","update","complete"].contains(q.verb) {
        return try eventKitReminders(q)
    }
    return try reminders(q, database: ReminderDatabase.live())
}

func reminders(_ q: Query, database: ReminderDatabase) throws -> ReminderRow {
    try ReminderReads(db: database).execute(q)
}

private struct ReminderReads {
    let db: ReminderDatabase

    private func columnNames(_ table: String) throws -> Set<String> {
        Set(try db.rows("PRAGMA table_info(\(table))").compactMap { $0["name"] as? String })
    }

    private func requireList(_ id: Int) throws {
        let groupColumn = try columnNames("ZREMCDBASELIST").contains("ZISGROUP") ? "ZISGROUP" : "0"
        let rows = try db.rows("SELECT \(groupColumn) AS isGroup FROM ZREMCDBASELIST WHERE Z_PK=? AND Z_ENT=3 AND ZMARKEDFORDELETION=0", [id])
        if rows.first?["isGroup"] as? Int == 1 { throw CLIError("invalid_list", "Choose a list ID. This ID identifies a group.") }
        guard !rows.isEmpty else { throw CLIError("not_found", "Reminder list \(id) was not found.") }
    }

    func execute(_ q: Query) throws -> ReminderRow {
        switch q.verb {
        case "lists":
            let fields = try selectFields(q, ["id","title","listType","parentListId"], defaults: ["id","title","listType"])
            return try q.page(lists().map { project($0, fields) })
        case "tags":
            let fields = try selectFields(q, ["name"], defaults: ["name"])
            let rows = try db.rows("SELECT ZNAME AS name FROM ZREMCDHASHTAGLABEL WHERE ZNAME IS NOT NULL ORDER BY ZNAME, Z_PK")
            return try q.page(rows.map { project($0, fields) })
        case "sections":
            return try sections(q)
        case "find", "count":
            return try search(q)
        case "get", "subtasks":
            let id = try numericID(q.args.first)
            guard let parent = try db.rows("SELECT r.Z_PK, r.ZLIST \(source) AND r.Z_PK=?", [id]).first else {
                throw CLIError("not_found", "Reminder \(id) was not found.")
            }
            if q.verb == "get" {
                let fields = try selectFields(q, reminderFields + ["section","notes","url","deepLink"],
                                              defaults: summaryFields + ["tags","section","subtaskCount"])
                let records = try fetch(fields, predicate: "AND r.Z_PK=?", params: [id])
                guard let row = try materialize(records, fields: fields).first else {
                    throw CLIError("not_found", "Reminder \(id) was not found.")
                }
                return try boundedDetail(row, q: q)
            }
            let fields = try selectFields(q, reminderFields, defaults: ["id","title","completed"])
            guard let list = parent["ZLIST"] as? Int else { throw CLIError("reminders_schema", "Missing parent list ID.") }
            let ordered = try childRows(parent: id, list: list, fields: fields)
            // Apply costly field lookups only to the requested portion of the sorted children.
            guard q.offset <= ordered.count else { throw CLIError("invalid_cursor", "The subtask list changed. Restart the query.") }
            let page = Array(ordered.dropFirst(q.offset).prefix(q.limit))
            return try q.page(materialize(page, fields: fields), start: q.offset, more: q.offset + page.count < ordered.count)
        default: throw CLIError("usage", "Unknown Reminders command.")
        }
    }

    private func lists() throws -> [ReminderRow] {
        let columns = try columnNames("ZREMCDBASELIST")
        let optional = ["ZISGROUP","ZSHOULDCATEGORIZEGROCERYITEMS","ZPARENTLIST","ZPARENTLIST1",
                        "Z_FOK_PARENTLIST","Z_FOK_PARENTLIST1","ZDADISPLAYORDER"].filter(columns.contains)
        let selected = (["Z_PK","ZNAME"] + optional).joined(separator: ",")
        let records = try db.rows("""
            SELECT \(selected) FROM ZREMCDBASELIST
            WHERE Z_ENT=3 AND ZMARKEDFORDELETION=0 AND ZNAME IS NOT NULL AND ZNAME!=''
            ORDER BY ZNAME COLLATE NOCASE, Z_PK
            """)
        func isGroup(_ row: ReminderRow) -> Bool { row["ZISGROUP"] as? Int == 1 }
        func parent(_ row: ReminderRow) -> Int? { row["ZPARENTLIST"] as? Int ?? row["ZPARENTLIST1"] as? Int }
        func position(_ row: ReminderRow) -> Int {
            row["Z_FOK_PARENTLIST"] as? Int ?? row["Z_FOK_PARENTLIST1"] as? Int ?? row["ZDADISPLAYORDER"] as? Int ?? 0
        }
        let children = Dictionary(grouping: records.filter { !isGroup($0) }, by: parent)
        var ordered: [ReminderRow] = []
        let groups = records.filter(isGroup)
        let groupIDs = Set(groups.compactMap { $0["Z_PK"] as? Int })
        for group in groups {
            ordered.append(group)
            let items = children[group["Z_PK"] as? Int] ?? []
            ordered += items.enumerated().sorted { left, right in
                let a = position(left.element), b = position(right.element)
                return a != b ? a > b : left.offset < right.offset
            }.map(\.element)
        }
        ordered += records.filter { !isGroup($0) && !groupIDs.contains(parent($0) ?? 0) }
        return ordered.map { row in
            let type = isGroup(row) ? "group" : (row["ZSHOULDCATEGORIZEGROCERYITEMS"] as? Int == 1 ? "groceries" : "standard")
            var result: ReminderRow = ["listType": type]
            result["id"] = row["Z_PK"]
            result["title"] = row["ZNAME"]
            result["parentListId"] = parent(row)
            return result
        }
    }

    private func sections(_ q: Query) throws -> ReminderRow {
        var predicate = "", params: [Any] = []
        let scoped = q.options["list-id"] != nil
        if scoped {
            let list = try numericID(q.options["list-id"])
            try requireList(list)
            predicate = "AND s.ZLIST=?"
            params = [list]
        }
        let fields = try selectFields(q, scoped ? ["id","name"] : ["list","name"], defaults: scoped ? ["id","name"] : ["list","name"])
        let identity = scoped ? "s.ZCKIDENTIFIER AS id," : ""
        let rows = try db.rows("""
            SELECT \(identity) s.ZDISPLAYNAME AS name, l.ZNAME AS list FROM ZREMCDBASESECTION s
            JOIN ZREMCDBASELIST l ON l.Z_PK=s.ZLIST
            WHERE s.ZMARKEDFORDELETION=0 AND l.ZMARKEDFORDELETION=0 \(predicate)
            ORDER BY l.ZNAME, s.Z_PK
            """, params)
        return try q.page(rows.map { project($0, fields) })
    }

    private func search(_ q: Query) throws -> ReminderRow {
        let fields = try selectFields(q, q.verb == "count" ? [] : reminderFields, defaults: summaryFields)
        var clauses: [String] = [], params: [Any] = []
        if !q.flags.contains("completed") { clauses.append("r.ZCOMPLETED=0") }
        if let text = q.options["list-id"] {
            let list = try numericID(text)
            try requireList(list)
            clauses.append("r.ZLIST=?")
            params.append(list)
        }
        if let phrase = q.args.first, !phrase.isEmpty {
            clauses.append("""
                (instr(apple_fold(r.ZTITLE),apple_fold(?))>0 OR instr(apple_fold(r.ZNOTES),apple_fold(?))>0
                 OR EXISTS (SELECT 1 FROM ZREMCDOBJECT o WHERE o.ZREMINDER2=r.Z_PK
                   AND +o.ZMARKEDFORDELETION=0 AND instr(apple_fold(o.ZURL),apple_fold(?))>0))
                """)
            params += [phrase, phrase, phrase]
        }
        let predicate = clauses.isEmpty ? "" : "AND " + clauses.joined(separator: " AND ")
        if q.verb == "count" {
            guard let total = try db.rows("SELECT COUNT(*) AS total \(source) \(predicate)", params).first?["total"] as? Int else {
                throw CLIError("reminders_schema", "Invalid Reminders count.")
            }
            return ["count": total]
        }
        let rows = try fetch(fields, predicate: predicate + " ORDER BY r.Z_PK DESC LIMIT ? OFFSET ?",
                             params: params + [q.limit + 1, q.offset])
        let page = try materialize(Array(rows.prefix(q.limit)), fields: fields)
        return try q.page(page, start: q.offset, more: rows.count > q.limit)
    }

    private func fetch(_ fields: [String], predicate: String, params: [Any]) throws -> [ReminderRow] {
        let available = try columnNames("ZREMCDREMINDER")
        let mapping = ["title":"ZTITLE","completed":"ZCOMPLETED","notes":"ZNOTES","flagged":"ZFLAGGED",
                       "priority":"ZPRIORITY","urgent":"ZISURGENTSTATEENABLEDFORCURRENTUSER","url":"ZICSURL",
                       "createdDate":"ZCREATIONDATE","completionDate":"ZCOMPLETIONDATE","parentID":"ZPARENTREMINDER",
                       "isSubtask":"ZPARENTREMINDER","allDay":"ZALLDAY"]
        var columns: Set<String> = ["Z_PK","ZCKIDENTIFIER","ZLIST"]
        columns.formUnion(fields.compactMap { mapping[$0] })
        if fields.contains("dueDate") || fields.contains("displayDate") {
            columns.formUnion(["ZDUEDATE","ZDISPLAYDATEDATE","ZALLDAY","ZTIMEZONE"])
        }
        let projection = columns.intersection(available).sorted().map { "r." + $0 }.joined(separator: ", ")
        return try db.rows("SELECT \(projection), l.ZNAME AS list \(source) \(predicate)", params)
    }

    private func childRows(parent: Int, list: Int, fields: [String]) throws -> [ReminderRow] {
        let rows = try fetch(fields, predicate: "AND r.ZPARENTREMINDER=? ORDER BY r.Z_PK", params: [parent])
        guard rows.count > 1, try columnNames("ZREMCDBASELIST").contains("ZREMINDERIDSMERGEABLEORDERING_V2_JSON") else { return rows }
        let listRow = try db.rows("SELECT ZREMINDERIDSMERGEABLEORDERING_V2_JSON AS ordering FROM ZREMCDBASELIST WHERE Z_PK=?", [list]).first
        guard let ids = try unpack(listRow?["ordering"]) as? [String] else { return rows }
        var ranks: [String:Int] = [:]
        for (index,id) in ids.enumerated() where ranks[id.lowercased()] == nil { ranks[id.lowercased()] = index }
        func rank(_ row: ReminderRow) -> Int { ranks[(row["ZCKIDENTIFIER"] as? String ?? "").lowercased()] ?? Int.max }
        return rows.enumerated().sorted { a,b in
            let left = rank(a.element), right = rank(b.element)
            return left != right ? left < right : a.offset < b.offset
        }.map(\.element)
    }

    private func materialize(_ records: [ReminderRow], fields: [String]) throws -> [ReminderRow] {
        let ids = records.compactMap { $0["Z_PK"] as? Int }
        guard ids.count == records.count else { throw CLIError("reminders_schema", "Invalid numeric reminder ID.") }
        if ids.isEmpty { return [] }
        let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
        var tags: [Int:[String]] = [:], counts: [Int:Int] = [:]
        if fields.contains("tags") {
            let matches = try db.rows("""
                SELECT o.ZREMINDER3 AS id,h.ZNAME AS tag FROM ZREMCDOBJECT o
                JOIN ZREMCDHASHTAGLABEL h ON h.Z_PK=o.ZHASHTAGLABEL
                WHERE o.ZREMINDER3 IN (\(placeholders)) AND +o.ZMARKEDFORDELETION=0 ORDER BY o.Z_PK
                """, ids)
            for row in matches {
                if let id = row["id"] as? Int, let name = row["tag"] as? String { tags[id, default: []].append(name) }
            }
        }
        if fields.contains("subtaskCount") {
            let matches = try db.rows("""
                SELECT ZPARENTREMINDER AS id,COUNT(*) AS n FROM ZREMCDREMINDER
                WHERE ZPARENTREMINDER IN (\(placeholders)) AND +ZMARKEDFORDELETION=0 AND ZCOMPLETED=0 GROUP BY ZPARENTREMINDER
                """, ids)
            for row in matches { if let id = row["id"] as? Int { counts[id] = row["n"] as? Int } }
        }
        return try zip(ids, records).map { id, row in
            var result: ReminderRow = ["id": id]
            for field in fields {
                var value: Any?
                switch field {
                case "id": value = id
                case "title": value = row["ZTITLE"]
                case "list": value = row["list"]
                case "notes": value = row["ZNOTES"]
                case "completed": value = (row["ZCOMPLETED"] as? Int ?? 0) != 0
                case "flagged": value = (row["ZFLAGGED"] as? Int ?? 0) != 0
                case "urgent": value = (row["ZISURGENTSTATEENABLEDFORCURRENTUSER"] as? Int ?? 0) != 0
                case "allDay": value = (row["ZALLDAY"] as? Int).map { $0 != 0 }
                case "priority": value = [1:"high",5:"medium",9:"low"][row["ZPRIORITY"] as? Int ?? 0] ?? "none"
                case "parentID": value = row["ZPARENTREMINDER"]
                case "isSubtask": value = (row["ZPARENTREMINDER"] as? Int ?? 0) != 0
                case "tags": value = tags[id] ?? []
                case "subtaskCount": value = counts[id] ?? 0
                case "deepLink": value = (row["ZCKIDENTIFIER"] as? String).map { "x-apple-reminderkit://REMCDReminder/" + $0 }
                case "url":
                    if let url = row["ZICSURL"] as? String, !url.isEmpty { value = url }
                    else {
                        value = try db.rows("SELECT ZURL FROM ZREMCDOBJECT WHERE ZREMINDER2=? AND ZURL IS NOT NULL AND ZURL!='' AND +ZMARKEDFORDELETION=0 ORDER BY Z_PK LIMIT 1", [id]).first?["ZURL"]
                    }
                case "section": value = try sectionName(row)
                case "dueDate","displayDate","createdDate","completionDate": value = try formatDate(field, row: row)
                default: break
                }
                result[field] = value ?? NSNull()
            }
            return result
        }
    }

    private func sectionName(_ row: ReminderRow) throws -> String? {
        guard let list = row["ZLIST"] as? Int, let member = row["ZCKIDENTIFIER"] as? String else { return nil }
        let payload = try db.rows("SELECT ZMEMBERSHIPSOFREMINDERSINSECTIONSASDATA AS data FROM ZREMCDBASELIST WHERE Z_PK=?", [list]).first
        guard let memberships = try (unpack(payload?["data"]) as? ReminderRow)?["memberships"] as? [ReminderRow] else { return nil }
        let entries = memberships.filter { ($0["memberID"] as? String)?.lowercased() == member.lowercased() }
        func group(_ entry: ReminderRow) -> String? {
            guard entry["isObsolete"] as? Bool != true, let id = entry["groupID"] as? String, !id.isEmpty else { return nil }
            return id
        }
        func groupsAgree(_ entries: [ReminderRow]) -> Bool { Set(entries.map { group($0)?.lowercased() ?? "" }).count <= 1 }
        var candidates = entries
        if !groupsAgree(entries) {
            let dates = entries.compactMap { entry -> Double? in
                guard let date = entry["modifiedOn"] as? NSNumber, CFGetTypeID(date) != CFBooleanGetTypeID() else { return nil }
                return date.doubleValue
            }
            if dates.count == entries.count, let newest = dates.max() {
                candidates = zip(entries,dates).filter { $0.1 == newest }.map(\.0)
            }
        }
        guard let groupID = candidates.reversed().compactMap(group).first else { return nil }
        return try db.rows("""
            SELECT ZDISPLAYNAME FROM ZREMCDBASESECTION
            WHERE ZLIST=? AND ZCKIDENTIFIER=? COLLATE NOCASE AND ZMARKEDFORDELETION=0 LIMIT 1
            """, [list,groupID]).first?["ZDISPLAYNAME"] as? String
    }

    private func formatDate(_ field: String, row: ReminderRow) throws -> String? {
        let key = ["createdDate":"ZCREATIONDATE","completionDate":"ZCOMPLETIONDATE",
                   "displayDate":"ZDISPLAYDATEDATE","dueDate":"ZDUEDATE"][field]!
        guard let seconds = (row[key] as? NSNumber)?.doubleValue, seconds.isFinite else { return nil }
        let raw = Date(timeIntervalSinceReferenceDate: seconds)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        formatter.timeZone = .current
        let allDay = row["ZALLDAY"] as? Int == 1
        if field == "dueDate", allDay {
            if seconds.truncatingRemainder(dividingBy: 86400) == 0 { formatter.timeZone = TimeZone(secondsFromGMT: 0) }
            formatter.dateFormat = "yyyy-MM-dd'T'00:00:00'"
            return formatter.string(from: raw)
        }
        // Datetime.isoformat() in RemCTL preserves the store's microsecond precision.
        func timestamp(_ seconds: Double) -> String {
            var whole = floor(seconds)
            var micros = Int(((seconds - whole) * 1_000_000).rounded())
            if micros == 1_000_000 { whole += 1; micros = 0 }
            let base = formatter.string(from: Date(timeIntervalSinceReferenceDate: whole))
            return micros == 0 ? base : base + String(format: ".%06d", micros)
        }
        if ["dueDate","displayDate"].contains(field), let due = (row["ZDUEDATE"] as? NSNumber)?.doubleValue {
            let converted = try effectiveDue(due, row: row)
            if field == "displayDate", converted == seconds { return nil }
            if field == "dueDate" { return timestamp(converted) }
        }
        return timestamp(seconds)
    }

    private func effectiveDue(_ due: Double, row: ReminderRow) throws -> Double {
        guard row["ZALLDAY"] as? Int != 1 else { return due }
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let raw = Date(timeIntervalSinceReferenceDate: due)
        let parts = utc.dateComponents([.year,.month,.day,.hour,.minute,.second,.nanosecond], from: raw)
        var local = Calendar(identifier: .gregorian)
        local.timeZone = .current
        guard let wall = local.date(from: parts)?.timeIntervalSinceReferenceDate else { return due }
        if row["ZTIMEZONE"] is NSNull || row["ZTIMEZONE"] as? String == "" { return wall }
        if let display = (row["ZDISPLAYDATEDATE"] as? NSNumber)?.doubleValue,
           display.rounded() == wall.rounded(), due.rounded() != wall.rounded() {
            if row["ZTIMEZONE"] != nil, let id = row["Z_PK"] as? Int,
               try hasAbsoluteAlarm(id) { return due }
            return wall
        }
        return due
    }

    private func hasAbsoluteAlarm(_ id: Int) throws -> Bool {
        let cols = try columnNames("ZREMCDOBJECT")
        guard Set(["ZTRIGGER","ZDATECOMPONENTSDATA","ZREMINDER","Z_ENT"]).isSubset(of: cols) else { return false }
        var entity = 15
        if try columnNames("Z_PRIMARYKEY").contains("Z_NAME") {
            entity = try db.rows("SELECT Z_ENT FROM Z_PRIMARYKEY WHERE Z_NAME='REMCDAlarm' LIMIT 1").first?["Z_ENT"] as? Int ?? entity
        }
        return try !db.rows("""
            SELECT 1 FROM ZREMCDOBJECT a JOIN ZREMCDOBJECT t ON a.ZTRIGGER=t.Z_PK
            WHERE a.ZREMINDER=? AND +a.Z_ENT=? AND +a.ZMARKEDFORDELETION=0
            AND t.ZMARKEDFORDELETION=0 AND t.ZDATECOMPONENTSDATA IS NOT NULL LIMIT 1
            """, [id,entity]).isEmpty
    }
}
