import AppKit
import Carbon
import Foundation

struct NoteRead {
    var id: String
    var title: String
    var modified: String
    var text: String?
    var protected: Bool
}

protocol NotesSource {
    func directory(_ kind: String) throws -> [[String: Any]]
    func ids(folder: String?) throws -> [String]
    func batch(folder: String?, range: Range<Int>, titles: Bool, dates: Bool) throws -> [NoteRead]
    func get(_ id: String, includeText: Bool) throws -> NoteRead
}

// All arguments, including IDs, are event descriptors. User text is never compiled as script.
private final class AppleNotesSource: NotesSource {
    private let script: NSAppleScript
    private let iso = ISO8601DateFormatter()

    init() throws {
        guard let compiled = NSAppleScript(source: Self.source) else {
            throw CLIError("notes_script", "Could not initialize the Notes adapter.")
        }
        script = compiled
    }

    private static let source = """
    on readnotes(op, identifier, firstN, lastN)
        tell application id "com.apple.Notes"
            if op is "create" then
                set newNote to make new note at folder id identifier with properties {name:firstN}
                return id of newNote
            end if
            if op is "accounts" then
                return {id of every account, name of every account}
            end if
            if op is "folders" then
                set answer to {}
                repeat with a in accounts
                    set answer to answer & my folderRows(a, id of a)
                end repeat
                return answer
            end if
            if op is "get" or op is "metadata" then
                set n to a reference to note id identifier
                set t to missing value
                if op is "get" then
                    try
                        set t to plaintext of n
                    on error number e
                        if e is -1743 or e is -1712 then error number e
                    end try
                end if
                return {id of n, name of n, modification date of n, password protected of n, t}
            end if
            if identifier is "" then
                set sourceScope to application id "com.apple.Notes"
            else
                set sourceScope to a reference to folder id identifier
            end if
            if op is "ids" then return id of every note of sourceScope
            set noteRange to a reference to notes firstN thru lastN of sourceScope
            set theIDs to id of noteRange
            if op is "inventory" then
                set titles to {}
            else
                set titles to name of noteRange
            end if
            if op is "batch" then
                set modifiedValues to modification date of noteRange
            else
                set modifiedValues to {}
            end if
            set protectedStates to password protected of noteRange
            set bodies to my readBodies(sourceScope, firstN, lastN)
            return {theIDs, titles, modifiedValues, protectedStates, bodies}
        end tell
    end readnotes

    on readBodies(sourceScope, firstN, lastN)
        tell application id "com.apple.Notes"
            try
                return plaintext of notes firstN thru lastN of sourceScope
            on error number e
                if e is -1743 or e is -1744 or e is -1712 then error number e
                if firstN is lastN then return {missing value}
                -- Retain bulk reads in the rest of a batch when one body fails.
                set midN to (firstN + lastN) div 2
                return my readBodies(sourceScope, firstN, midN) & my readBodies(sourceScope, midN + 1, lastN)
            end try
        end tell
    end readBodies

    on folderRows(ownerObject, ownerID)
        tell application id "com.apple.Notes"
            set answer to {}
            repeat with f in folders of ownerObject
                set actualOwner to id of container of f
                if actualOwner is ownerID then
                    set fid to id of f
                    set end of answer to {fid, name of f, ownerID}
                    set answer to answer & my folderRows(f, fid)
                end if
            end repeat
            return answer
        end tell
    end folderRows
    """

    func create(folder: String, title: String) throws -> [String: Any] {
        guard let id = try call("create", id: folder, title: title).stringValue, !id.isEmpty else {
            throw CLIError("notes_event", "Notes did not return a new note ID. Check the folder before retrying.")
        }
        return ["id": id]
    }

    private func call(_ op: String, id: String = "", title: String? = nil, range: Range<Int> = 0..<0) throws -> NSAppleEventDescriptor {
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kASAppleScriptSuite),
                                           eventID: AEEventID(kASSubroutineEvent),
                                           targetDescriptor: nil,
                                           returnID: AEReturnID(kAutoGenerateReturnID),
                                           transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(NSAppleEventDescriptor(string: "readnotes"), forKeyword: AEKeyword(keyASSubroutineName))
        let args = NSAppleEventDescriptor.list()
        args.insert(NSAppleEventDescriptor(string: op), at: 1)
        args.insert(NSAppleEventDescriptor(string: id), at: 2)
        args.insert(title.map { NSAppleEventDescriptor(string: $0) } ?? NSAppleEventDescriptor(int32: Int32(range.lowerBound + 1)), at: 3)
        args.insert(NSAppleEventDescriptor(int32: Int32(range.upperBound)), at: 4)
        event.setParam(args, forKeyword: AEKeyword(keyDirectObject))
        var problem: NSDictionary?
        let result = script.executeAppleEvent(event, error: &problem)
        if let problem {
            let code = (problem[NSAppleScript.errorNumber] as? NSNumber)?.intValue ?? 0
            switch code {
            case -1743, -1744:
                throw CLIError("notes_permission", "Allow the launcher to control Notes in System Settings > Privacy & Security > Automation.")
            case -1728:
                throw CLIError("notes_not_found", "Notes could not resolve the requested object. Refresh the search or folder list.")
            case -1712:
                throw CLIError("notes_timeout", "Notes timed out. Open Notes, then retry.")
            default:
                throw CLIError("notes_event", "Notes could not complete the command (Apple Event error \(code)).")
            }
        }
        return result
    }

    private func values(_ list: NSAppleEventDescriptor?) -> [NSAppleEventDescriptor] {
        guard let list else { return [] }
        if list.descriptorType != typeAEList { return [list] }
        return (0..<list.numberOfItems).compactMap { list.atIndex($0 + 1) }
    }

    private func record(_ cells: [NSAppleEventDescriptor], needsDate: Bool = true) throws -> NoteRead {
        guard cells.count == 5, let id = cells[0].stringValue,
              let title = cells[1].stringValue, !needsDate || cells[2].dateValue != nil else {
            throw CLIError("notes_response", "Notes returned incomplete metadata. Retry the search.")
        }
        let protected = cells[3].booleanValue
        let descriptor = cells[4]
        let raw = descriptor.descriptorType == typeType || descriptor.descriptorType == typeNull ? nil : descriptor.stringValue
        return NoteRead(id: id, title: title, modified: needsDate ? iso.string(from: cells[2].dateValue!) : "",
                        text: protected && raw?.isEmpty == true ? nil : raw, protected: protected)
    }

    func directory(_ kind: String) throws -> [[String: Any]] {
        let result = try call(kind)
        if kind == "accounts" {
            let ids = values(result.atIndex(1))
            let names = values(result.atIndex(2))
            guard ids.count == names.count else { throw CLIError("notes_response", "Incomplete account listing.") }
            return try zip(ids, names).map { id, name in
                guard let id = id.stringValue, let name = name.stringValue else {
                    throw CLIError("notes_response", "Invalid Notes account.")
                }
                return ["id": id, "name": name]
            }
        }
        return try values(result).map { row in
            guard let id = row.atIndex(1)?.stringValue, let name = row.atIndex(2)?.stringValue,
                  let parent = row.atIndex(3)?.stringValue else { throw CLIError("notes_response", "Invalid Notes folder.") }
            return ["id": id, "name": name, "parentId": parent]
        }
    }

    func ids(folder: String?) throws -> [String] {
        try values(call("ids", id: folder ?? "")).map {
            guard let id = $0.stringValue else { throw CLIError("notes_response", "Invalid note identifier.") }
            return id
        }
    }

    func batch(folder: String?, range: Range<Int>, titles: Bool, dates: Bool) throws -> [NoteRead] {
        let op = dates ? "batch" : (titles ? "search" : "inventory")
        let result = try call(op, id: folder ?? "", range: range)
        var columns = (1...5).map { values(result.atIndex($0)) }
        // A count needs no dates, and a whole-library inventory needs no titles.
        // Skipped properties stay off the Apple Events transport.
        if !dates { columns[2] = Array(repeating: .null(), count: range.count) }
        if !titles { columns[1] = Array(repeating: NSAppleEventDescriptor(string: ""), count: range.count) }
        guard columns.allSatisfy({ $0.count == range.count }) else {
            throw CLIError("notes_changed", "The Notes batch changed or was incomplete. Repeat the query.")
        }
        return try (0..<range.count).map { i in try record(columns.map { $0[i] }, needsDate: dates) }
    }

    func get(_ id: String, includeText: Bool) throws -> NoteRead { try record(values(call(includeText ? "get" : "metadata", id: id))) }
}

func notes(_ q: Query) throws -> [String: Any] {
    let source = try AppleNotesSource()
    if q.verb == "create", let folder = q.options["folder-id"], let title = q.options["title"] {
        return try source.create(folder: folder, title: title)
    }
    return try notes(q, source: source)
}

private func textPage(_ text: String, note: NoteRead, query: Query, row: [String: Any]) throws -> [String: Any] {
    let revision = fingerprint(Data(text.utf8) + Data(note.modified.utf8))
    if let previous = query.revision, previous != revision {
        throw CLIError("stale_cursor", "The note changed. Start reading from its first chunk.")
    }
    let bytes = Array(text.utf8)
    guard query.offset <= bytes.count else { throw CLIError("invalid_cursor", "Text offset is out of bounds.") }
    var length = min(bytes.count - query.offset, 3700)
    while true {
        var end = query.offset + length
        while end > query.offset && end < bytes.count && bytes[end] & 0xC0 == 0x80 { end -= 1 }
        var page = row
        page["text"] = String(decoding: bytes[query.offset..<end], as: UTF8.self)
        if end < bytes.count { page["nextCursor"] = query.cursor(end, revision: revision) }
        if (end > query.offset || end == bytes.count),
           try jsonData(page).count <= Query.budget { return page }
        guard length > 1 else { throw CLIError("result_too_large", "Read this note with --fields text.") }
        length /= 2
    }
}

func notes(_ q: Query, source: NotesSource) throws -> [String: Any] {
    let fields = Set(q.fields)
    let directory = q.verb == "accounts" || q.verb == "folders"
    let allowed: Set<String>
    if directory { allowed = q.verb == "accounts" ? ["id", "name"] : ["id", "name", "parentId"] }
    else if q.verb == "get" { allowed = ["id", "title", "modified", "protected", "text"] }
    else { allowed = ["id", "title", "modified", "excerpt"] }
    guard fields.isSubset(of: allowed) else {
        throw CLIError("invalid_field", "Available Notes fields: \(allowed.sorted().joined(separator: ", ")).")
    }
    func project(_ row: [String: Any]) -> [String: Any] {
        fields.isEmpty ? row : row.filter { $0.key == "id" || fields.contains($0.key) }
    }
    if directory {
        return try q.page(source.directory(q.verb).map(project))
    }
    if q.verb == "get" {
        guard let id = q.args.first, !id.isEmpty else { throw CLIError("usage", "Provide a note ID.") }
        let note = try source.get(id, includeText: fields.contains("text"))
        let row = project(["id": note.id, "title": note.title, "modified": note.modified, "protected": note.protected])
        if fields.contains("text") {
            guard let text = note.text else { throw CLIError("notes_unreadable", "Notes could not read this body. Check whether the note is locked.") }
            return try textPage(text, note: note, query: q, row: row)
        }
        return try boundedDetail(row, q: q)
    }
    guard q.verb == "find" || q.verb == "count" else { throw CLIError("usage", "Unknown Notes command.") }
    let phrase = q.args.first ?? ""
    let folder = q.options["folder-id"]
    let ids = try source.ids(folder: folder)
    let revision = fingerprint(Data(ids.joined(separator: "\u{0}").utf8))
    guard q.offset <= ids.count, q.revision == nil || q.revision == revision else {
        throw CLIError("stale_cursor", "The Notes listing changed. Start a new search.")
    }
    var index = q.offset
    var rows = [[String: Any]]()
    var skipped = 0
    var count = 0
    // Keep only a batch of bodies and the bounded output. The cursor points into the
    // Notes collection, so a later page doesn't re-read the bodies scanned previously.
    let needsDate = q.verb == "find" && (fields.isEmpty || fields.contains("modified"))
    let needsTitle = !phrase.isEmpty || (q.verb == "find" && (fields.isEmpty || fields.contains("title")))
    // Dense searches often fill the byte budget before the row limit. Start with a small
    // batch; increase it for sparse queries so late matches and misses remain efficient.
    var batchSize = q.verb == "find" ? min(12, q.limit) : 48
    while index < ids.count {
        let range = index..<min(index + batchSize, ids.count)
        let hitsBefore = count
        let records = try source.batch(folder: folder, range: range, titles: needsTitle, dates: needsDate)
        guard records.map(\.id) == Array(ids[range]) else {
            throw CLIError("notes_changed", "Notes changed during this query. Retry it.")
        }
        for note in records {
            let bodyMatch = phrase.isEmpty ? nil : note.text?.range(of: phrase, options: .caseInsensitive)
            let matches = phrase.isEmpty || bodyMatch != nil || note.title.range(of: phrase, options: .caseInsensitive) != nil
            if matches {
                count += 1
                if q.verb == "find" {
                    var row: [String: Any] = ["id": note.id, "title": String(note.title.prefix(160)), "modified": note.modified]
                    if let bodyMatch, let text = note.text {
                        let start = text.index(bodyMatch.lowerBound, offsetBy: -32, limitedBy: text.startIndex) ?? text.startIndex
                        row["excerpt"] = String(text[start...].prefix(152))
                    }
                    // Reserve space for exact continuation and coverage metadata.
                    let candidate = rows + [project(row)]
                    let probe: [String: Any] = ["items": candidate, "nextCursor": q.cursor(index + 1, revision: revision),
                                               "scanned": ids.count, "skipped": ids.count]
                    if try jsonData(probe).count > Query.budget {
                        if rows.isEmpty { rows.append(["id": note.id]); index += 1; skipped += note.text == nil ? 1 : 0 }
                        return resultPage()
                    }
                    rows = candidate
                }
            }
            skipped += note.text == nil ? 1 : 0
            index += 1
            if q.verb == "find", rows.count == q.limit { return resultPage() }
        }
        if count - hitsBefore < max(1, range.count / 2) {
            batchSize = min(64, batchSize * 3)
        }
    }
    if q.verb == "count" { return ["count": count, "scanned": ids.count, "skipped": skipped] }
    return resultPage()

    func resultPage() -> [String: Any] {
        var page: [String: Any] = ["items": rows, "scanned": index - q.offset, "skipped": skipped]
        if index < ids.count { page["nextCursor"] = q.cursor(index, revision: revision) }
        return page
    }
}
