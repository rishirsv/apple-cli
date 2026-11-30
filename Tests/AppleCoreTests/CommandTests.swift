import Foundation
import XCTest
@testable import AppleCore

final class CommandTests: XCTestCase {
    func testRejectsWrongProviderOptionsBeforeTouchingAStore() {
        let shouldNotRead: Provider = { _ in XCTFail("unexpected provider read"); return [:] }
        for args in [["contacts","count","--favorite"], ["photos","find","unexpected"],
                     ["photos","thumbnail","p","--folder-id","F"], ["notes","find","a","b"], ["notes","find","phrase","--folder-id",""]] {
            XCTAssertThrowsError(try dispatch(args, providers:[args[0]:shouldNotRead]))
        }
    }

    func testCursorIsBoundToQueryAndFieldSelection() throws {
        let q = try Query(["notes","find","renewal","--fields","title"])
        let token = q.cursor(8, revision:"edit/1")
        let resumed = try Query(["notes","find","renewal","--fields","title","--limit","2","--cursor",token])
        XCTAssertEqual(resumed.offset,8)
        XCTAssertEqual(resumed.revision,"edit/1")
        XCTAssertThrowsError(try Query(["notes","find","another phrase","--fields","title","--cursor",token]))
        XCTAssertThrowsError(try Query(["notes","find","renewal","--fields","id","--cursor",token]))
    }

    func testPackageDeclaresEveryHardenedRuntimeResource() throws {
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let url = repository.appendingPathComponent("packaging/entitlements.plist")
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String:Bool]
        for key in ["com.apple.security.personal-information.photos-library",
                    "com.apple.security.personal-information.addressbook",
                    "com.apple.security.automation.apple-events"] {
            XCTAssertEqual(plist?[key], true, key)
        }
    }
}
