import EventKit
import XCTest
@testable import AppleCore

final class NativeCommandsTests: XCTestCase {
    func testInvalidWritesStopBeforeProvider() {
        for args in [
            ["reminders","create","--title","Task","--confirm"],
            ["reminders","create","--list-id","L","--title","Task"],
            ["reminders","update","R","--due","2027-02-29","--confirm"],
            ["reminders","update","R","--confirm"],
            ["reminders","complete","R","S","--confirm"],
            ["notes","create","--title","Text","--confirm"],
            ["contacts","update","--organization","Agency","--confirm"],
            ["photos","update","P","--state","yes","--confirm"]
        ] {
            XCTAssertThrowsError(try dispatch(args, providers: [args[0]: { _ in
                XCTFail("Invalid command reached provider"); return [:]
            }]))
        }
    }

    func testConfirmedCommandsReachOnlySelectedProvider() throws {
        for args in [
            ["notes","create","--folder-id","F","--title","A quoted \"note\"","--confirm"],
            ["contacts","update","C","--organization","Agency","--confirm"],
            ["photos","update","P","--state","unfavorite","--confirm"]
        ] {
            let result = try dispatch(args, providers: [args[0]: { q in
                XCTAssertEqual(q.verb, args[1])
                return ["id": "fixture"]
            }])
            XCTAssertEqual(String(decoding: result, as: UTF8.self), "{\"id\":\"fixture\"}")
        }
    }

    func testUnsavedReminderEditsPreserveUnspecifiedFields() throws {
        let store = EKEventStore()
        let reminder = EKReminder(eventStore: store)
        func apply(_ args: [String]) throws {
            let query = try Query(["reminders"] + args + ["--confirm"])
            try validateNativeCommand(query)
            try applyReminderEdit(query, to: reminder)
        }
        try apply(["create","--title","Fixture","--list-id","L","--due","2028-02-29T09:15"])
        XCTAssertEqual(reminder.dueDateComponents?.hour, 9)
        XCTAssertEqual(reminder.dueDateComponents?.minute, 15)
        try apply(["update","R","--due","2028-03-01"])
        XCTAssertEqual(reminder.dueDateComponents?.day, 1)
        XCTAssertNil(reminder.dueDateComponents?.hour)
        try apply(["complete","R"])
        XCTAssertTrue(reminder.isCompleted)
        XCTAssertEqual(reminder.title, "Fixture")
    }
}
