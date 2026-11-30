import Foundation
import SQLite3
import XCTest
@testable import AppleCore

final class RemindersAdapterTests: XCTestCase {
    private var directory: URL!
    private var store: URL!
    private var sql: OpaquePointer!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        store = directory.appendingPathComponent("sample.sqlite")
        XCTAssertEqual(sqlite3_open(store.path, &sql), SQLITE_OK)
        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let ddl = try String(contentsOf: tests.appendingPathComponent("CommandFixtures/reminders.sql"), encoding: .utf8)
        try execute(ddl)
    }

    override func tearDownWithError() throws {
        sqlite3_close(sql)
        try FileManager.default.removeItem(at: directory)
    }

    private func execute(_ statements: String) throws {
        let status = sqlite3_exec(sql, statements, nil, nil, nil)
        if status != SQLITE_OK { throw NSError(domain: "sqlite", code: Int(status), userInfo:
            [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(sql))]) }
    }

    private func call(_ args: [String]) throws -> [String: Any] {
        try reminders(Query(["reminders"] + args), database: ReminderDatabase(url: store))
    }

    private func rows(_ args: [String]) throws -> [[String: Any]] {
        try XCTUnwrap(call(args)["items"] as? [[String: Any]])
    }

    private func ids(_ args: [String]) throws -> [Int] {
        try rows(args).compactMap { $0["id"] as? Int }
    }

    func testSearchHandlesFoldingAndLiteralMetacharactersAndSavedLinks() throws {
        XCTAssertEqual(try ids(["find", "cafe LAUNCH"]), [42])
        XCTAssertEqual(try ids(["find", "upcoming-launch"]), [42])
        XCTAssertEqual(try ids(["find", "NEW DRAFT"]), [42])
        XCTAssertEqual(try ids(["find", "%"]), [47])
        XCTAssertEqual(try ids(["find", "_"]), [47])
        XCTAssertEqual(try ids(["find", "deleted-link"]), [])
        XCTAssertEqual(try ids(["find", "cafe", "--list-id", "2"]), [])
        XCTAssertEqual(try ids(["find", "' OR 1=1 --"]), [])
    }

    func testSearchAndCountAgreeAboutLiveAndCompletedRecords() throws {
        XCTAssertEqual(try ids(["find"]), [47,45,42])
        XCTAssertEqual(try call(["count"])["count"] as? Int, 3)
        XCTAssertEqual(try ids(["find", "--completed"]), [47,45,43,42])
        XCTAssertEqual(try call(["count", "--completed"])["count"] as? Int, 4)
        XCTAssertEqual(try call(["count", "--list-id", "1"])["count"] as? Int, 2)
        for excluded in 48...51 {
            XCTAssertThrowsError(try call(["get", String(excluded)]))
        }
    }

    func testListsPreserveParentAndExcludeDeletedLists() throws {
        let lists = try rows(["lists", "--fields", "id,title,parentListId,listType"])
        XCTAssertEqual(lists.first { $0["id"] as? Int == 1 }?["parentListId"] as? Int, 3)
        XCTAssertEqual(lists.first { $0["id"] as? Int == 3 }?["listType"] as? String, "group")
        XCTAssertFalse(lists.contains { $0["id"] as? Int == 4 })
        XCTAssertThrowsError(try call(["find","--list-id","3"]))
    }

    func testSectionsAndTagsUseLiveMembershipAndAttachments() throws {
        let task = try call(["get","42","--fields","section,tags,subtaskCount"])
        XCTAssertEqual(task["tags"] as? [String], ["launch"])
        XCTAssertEqual(task["section"] as? String, "Review")
        XCTAssertEqual(task["subtaskCount"] as? Int, 1)
        let removed = try call(["get","45","--fields","section,tags"])
        XCTAssertNil(removed["section"] as? String)
        XCTAssertEqual(removed["tags"] as? [String], [])
        let sections = try rows(["sections","--list-id","1"])
        XCTAssertEqual(sections.compactMap { $0["id"] as? String }, ["S1","S2"])
        XCTAssertEqual(try rows(["sections"]).compactMap { $0["name"] as? String }, ["Review","Archive"])
        XCTAssertEqual(try rows(["tags"]).compactMap { $0["name"] as? String }, ["launch","retired"])
    }

    func testAllDayDateAndSavedLinkProjection() throws {
        try execute("UPDATE ZREMCDREMINDER SET ZALLDAY=1,ZDUEDATE=86400 WHERE Z_PK=42")
        let task = try call(["get","42","--fields","dueDate,allDay,url,priority"])
        XCTAssertEqual(task["dueDate"] as? String, "2001-01-02T00:00:00")
        XCTAssertEqual(task["allDay"] as? Bool, true)
        XCTAssertEqual(task["url"] as? String, "https://example.test/upcoming-launch")
        XCTAssertEqual(task["priority"] as? String, "high")
    }

    func testSubtasksPreserveExplicitOrderingAndIncludeCompleted() throws {
        let ordered = try rows(["subtasks","42"])
        XCTAssertEqual(ordered.compactMap { $0["id"] as? Int }, [45,43])
        XCTAssertEqual(ordered.compactMap { $0["completed"] as? Bool }, [false,true])
        XCTAssertEqual(try ids(["subtasks","47"]), [])
        XCTAssertThrowsError(try call(["subtasks","9999"]))
    }

    func testPagingContinuesFromLastEmittedRowAfterByteBudgetCut() throws {
        try execute("""
            WITH RECURSIVE n(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM n WHERE x<8)
            INSERT INTO ZREMCDREMINDER(Z_PK,ZTITLE,ZLIST,ZCKIDENTIFIER)
            SELECT 100+x, 'Bulk ' || replace(hex(zeroblob(900)), '0', 'x'), 1, 'N' || x FROM n;
            """)
        let args = ["find","Bulk","--limit","5"]
        var cursor: String?
        var found = [Int]()
        repeat {
            let result = try call(args + (cursor.map { ["--cursor",$0] } ?? []))
            XCTAssertLessThanOrEqual(try jsonData(result).count, Query.budget)
            let page = try XCTUnwrap(result["items"] as? [[String:Any]])
            XCTAssertFalse(page.isEmpty)
            XCTAssertLessThan(page.count, 5)
            found += page.compactMap { $0["id"] as? Int }
            cursor = result["nextCursor"] as? String
            guard found.count <= 8 else { return XCTFail("Continuation repeated rows") }
        } while cursor != nil
        XCTAssertEqual(found, Array((101...108).reversed()))
        XCTAssertEqual(try call(["count","Bulk"])["count"] as? Int, 8)
    }

    func testMissingStoreAndUnsupportedSchemaFailWithoutCreatingOrChangingRecords() throws {
        let missing = directory.appendingPathComponent("absent.sqlite")
        XCTAssertThrowsError(try reminders(Query(["reminders","count"]), database: ReminderDatabase(url: missing)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
        try execute("DROP TABLE ZREMCDREMINDER")
        XCTAssertThrowsError(try call(["count"]))
        XCTAssertThrowsError(try call(["get","-3"]))
    }

    func testStoreSelectionPrefersLargerLiveStoreAndIgnoresUnrelatedFiles() throws {
        let active = directory.appendingPathComponent("Data-current.sqlite")
        let older = directory.appendingPathComponent("Data-old.sqlite")
        try FileManager.default.copyItem(at: store, to: active)
        try FileManager.default.copyItem(at: store, to: older)
        var oldConnection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(older.path, &oldConnection), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(oldConnection, "DELETE FROM ZREMCDREMINDER", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_close(oldConnection), SQLITE_OK)
        XCTAssertThrowsError(try ReminderDatabase.selectStore([store]))
        XCTAssertEqual(try ReminderDatabase.selectStore([older,store,active]).url, active)
    }

    func testReaderSeesCommittedWALAndLeavesStoreUnchanged() throws {
        try execute("PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;")
        try execute("INSERT INTO ZREMCDREMINDER(Z_PK,ZTITLE,ZLIST,ZCKIDENTIFIER) VALUES(77,'Just committed',1,'WAL77')")
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.path + "-wal"))
        let reader = try ReminderDatabase(url: store)
        XCTAssertThrowsError(try reader.rows("DELETE FROM ZREMCDREMINDER"))
        let before = try Data(contentsOf: store)
        XCTAssertEqual(try ids(["find","just committed"]), [77])
        XCTAssertEqual(try Data(contentsOf: store), before)
    }
}
