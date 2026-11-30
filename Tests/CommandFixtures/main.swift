import Contacts
import Foundation

// Separate optimized test executable; no fixture path or switch exists in apple-cli.
struct Cards: ContactSource {
    let card: CNMutableContact = {
        let c = CNMutableContact()
        c.givenName = "Sam"
        c.familyName = "Reed"
        c.organizationName = "Sample Press"
        c.emailAddresses = [CNLabeledValue(label: CNLabelWork, value: "sam@example.test")]
        c.phoneNumbers = [CNLabeledValue(label: CNLabelWork, value: CNPhoneNumber(stringValue: "+1 202 555 0123"))]
        return c
    }()
    func authorize() throws -> Bool { false }
    func matchingIDs(name: String?) throws -> [String] { name == "Sam Reed" ? [card.identifier] : [] }
    func fetch(ids: [String], fields: Set<String>) throws -> [CNContact] { ids.contains(card.identifier) ? [card] : [] }
}

struct Memo: NotesSource {
    let note = NoteRead(id: "n1", title: "Log", modified: "2026-01-01",
                        text: String(repeating: "Review notes from the earlier meeting. ", count: 75)
                          + "The renewal date is May 6.", protected: false)
    func directory(_ kind: String) throws -> [[String: Any]] { [] }
    func ids(folder: String?) throws -> [String] { [note.id] }
    func batch(folder: String?, range: Range<Int>, titles: Bool, dates: Bool) throws -> [NoteRead] { Array([note][range]) }
    func get(_ id: String, includeText: Bool) throws -> NoteRead {
        guard id == note.id else { throw CLIError("missing", "Unknown ID") }
        return note
    }
}

struct Images: PhotoSource {
    func authorize() throws {}
    func albums() -> PhotoRows { PhotoRows(count: 0) { _,_ in [:] } }
    func assets(_ filter: PhotoFilter) throws -> PhotoRows {
        var rows = [[String:Any]]()
        for i in 1...10 {
            let favorite = i.isMultiple(of: 2)
            let row: [String:Any] =
            ["id":"p\(i)", "type":"video", "mediaType":2, "favorite":favorite, "isFavorite":favorite,
             "width":1920, "height":1080, "duration":Double(i), "caption":"Recording \(i)", "filename":"IMG_\(i).mov"]
            if filter.predicate?.evaluate(with:row) ?? true { rows.append(row) }
        }
        return PhotoRows(count: rows.count) { i, fields in rows[i].filter { $0.key == "id" || fields.contains($0.key) } }
    }
    func detail(id: String, fields: Set<String>) throws -> [String: Any] { throw CLIError("fixture", "No detail") }
    func thumbnail(id: String, download: Bool) throws -> Data { throw CLIError("fixture", "No image") }
}

do {
    let bytes = try dispatch(Array(CommandLine.arguments.dropFirst()), providers: [
        "contacts": { try contacts($0, source: Cards()) },
        "notes": { try notes($0, source: Memo()) },
        "photos": { try photos($0, source: Images()) },
        "reminders": { try reminders($0, database: ReminderDatabase(url: URL(fileURLWithPath: CommandLine.arguments[0])
            .deletingLastPathComponent().appendingPathComponent("fixture.sqlite"))) }
    ])
    FileHandle.standardOutput.write(bytes + Data([10]))
} catch {
    FileHandle.standardError.write(Data("\(error)\n".utf8))
    exit(1)
}
