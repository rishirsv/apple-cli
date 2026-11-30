import XCTest
@testable import AppleCore

final class NotesSearchTests: XCTestCase {
    final class Library: NotesSource {
        var notes = [
            ("accountA/folder", NoteRead(id: "1", title: "Overview", modified: "a",
                text: String(repeating: "abcdefgh", count: 4000) + " RENEWAL DATE.", protected: false)),
            ("accountB/parent/child", NoteRead(id: "2", title: "Renewal date", modified: "b", text: "renewal date", protected: false)),
            ("accountA/folder", NoteRead(id: "3", title: "Private", modified: "c", text: nil, protected: true)),
            ("accountB/parent", NoteRead(id: "4", title: "Renewal Date", modified: "d", text: "Today", protected: false))
        ]
        func directory(_ kind: String) throws -> [[String: Any]] { [] }
        func records(_ folder: String?) -> [NoteRead] {
            notes.filter { folder == nil || $0.0 == folder }.map(\.1)
        }
        func ids(folder: String?) throws -> [String] { records(folder).map(\.id) }
        func batch(folder: String?, range: Range<Int>, titles: Bool, dates: Bool) throws -> [NoteRead] { Array(records(folder)[range]) }
        func get(_ id: String, includeText: Bool) throws -> NoteRead { try XCTUnwrap(records(nil).first { $0.id == id }) }
    }

    func testLibraryWideMatchCoverageAndFolderFilter() throws {
        let source = Library()
        let result = try notes(Query(["notes", "find", "renewal date"]), source: source)
        let rows = try XCTUnwrap(result["items"] as? [[String: Any]])
        XCTAssertEqual(rows.compactMap { $0["id"] as? String }, ["1", "2", "4"])
        XCTAssertTrue(try XCTUnwrap(rows[0]["excerpt"] as? String).contains("RENEWAL DATE"))
        XCTAssertNil(rows[2]["excerpt"])
        XCTAssertEqual(result["skipped"] as? Int, 1)
        let scoped = try notes(Query(["notes", "count", "renewal date", "--folder-id", "accountB/parent/child"]), source: source)
        XCTAssertEqual(scoped["count"] as? Int, 1)
        XCTAssertEqual(scoped["scanned"] as? Int, 1)
        let miss = try notes(Query(["notes", "count", "missing phrase"]), source: source)
        XCTAssertEqual(miss["count"] as? Int, 0)
        XCTAssertEqual(miss["skipped"] as? Int, 1)
    }

    func testSearchResumesAfterLastEmittedRowAndRejectsChangedLibrary() throws {
        let library = Library()
        let base = ["notes", "find", "renewal date", "--limit", "1"]
        var ids = [String](), scanned = 0, skipped = 0
        var cursor: String?
        repeat {
            let args = base + (cursor.map { ["--cursor", $0] } ?? [])
            let result = try notes(Query(args), source: library)
            ids += try XCTUnwrap(result["items"] as? [[String: Any]]).compactMap { $0["id"] as? String }
            scanned += try XCTUnwrap(result["scanned"] as? Int)
            skipped += try XCTUnwrap(result["skipped"] as? Int)
            cursor = result["nextCursor"] as? String
        } while cursor != nil
        XCTAssertEqual(ids, ["1", "2", "4"])
        XCTAssertEqual(scanned, 4)
        XCTAssertEqual(skipped, 1)
        let first = try notes(Query(base), source: library)
        let saved = try XCTUnwrap(first["nextCursor"] as? String)
        library.notes.swapAt(0, 1)
        XCTAssertThrowsError(try notes(Query(base + ["--cursor", saved]), source: library))
    }

    func testTextChunksRoundTripAndRejectEdits() throws {
        let library = Library()
        let body = String(repeating: "🎶🎵字\nquote\" /", count: 2000)
        library.notes[0].1.text = body
        let base = ["notes", "get", "1", "--fields", "text"]
        var cursor: String?, joined = "", firstCursor: String?
        repeat {
            let result = try notes(Query(base + (cursor.map { ["--cursor", $0] } ?? [])), source: library)
            XCTAssertLessThanOrEqual(try jsonData(result).count, 4096)
            joined += try XCTUnwrap(result["text"] as? String)
            cursor = result["nextCursor"] as? String
            if firstCursor == nil { firstCursor = cursor }
        } while cursor != nil
        XCTAssertEqual(joined, body)
        library.notes[0].1.text = "Changed"
        let oldCursor = try XCTUnwrap(firstCursor)
        XCTAssertThrowsError(try notes(Query(base + ["--cursor", oldCursor]), source: library))
        XCTAssertThrowsError(try notes(Query(["notes","get","3","--fields","text"]), source: library))
    }
}
