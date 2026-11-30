import Contacts
import XCTest
@testable import AppleCore

final class InMemoryContacts: ContactSource {
    let cards: [CNMutableContact]
    var denied = false
    var limited = false
    var requests = [Set<String>]()

    init(cards: [CNMutableContact] = [makeContact(organization: "One"), makeContact(organization: "Two")]) {
        self.cards = cards
    }

    static func makeContact(organization: String) -> CNMutableContact {
        let contact = CNMutableContact()
        contact.givenName = "Alex"
        contact.familyName = "Chen"
        contact.organizationName = organization
        contact.emailAddresses = [
            CNLabeledValue(label: "custom", value: "first@example.test"),
            CNLabeledValue(label: CNLabelWork, value: "second@example.test")
        ]
        contact.phoneNumbers = [CNLabeledValue(label: CNLabelHome, value: CNPhoneNumber(stringValue: "+1 202 555 0100"))]
        return contact
    }

    func authorize() throws -> Bool {
        if denied { throw CLIError("contacts_permission", "Denied by fixture") }
        return limited
    }

    func matchingIDs(name: String?) -> [String] {
        cards.filter { contact in
            guard let name else { return true }
            return "\(contact.givenName) \(contact.familyName)".localizedCaseInsensitiveContains(name)
        }.map(\.identifier)
    }

    func fetch(ids: [String], fields: Set<String>) -> [CNContact] {
        requests.append(fields)
        return cards.filter { ids.contains($0.identifier) }
    }
}

final class ContactsContractTests: XCTestCase {
    let source = InMemoryContacts()

    func invoke(_ args: [String]) throws -> [String: Any] {
        try contacts(Query(["contacts"] + args), source: source)
    }

    func testSummaryKeepsBothSameNameContactsAndOmitsDetails() throws {
        let rows = try XCTUnwrap(invoke(["find", "Alex Chen"])["items"] as? [[String: Any]])
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(Set(rows.compactMap { $0["id"] as? String }).count, 2)
        XCTAssertEqual(Set(rows.compactMap { $0["organization"] as? String }), ["One", "Two"])
        XCTAssertEqual(Set(rows[0].keys), ["id", "name", "organization"])
        XCTAssertEqual(try invoke(["count", "Alex Chen"])["count"] as? Int, 2)
        XCTAssertEqual(source.requests.count, 1)
    }

    func testProjectionFetchesOnlySelectedKeysAndPreservesLabelsAndValues() throws {
        let rows = try XCTUnwrap(invoke(["find", "Alex", "--fields", "emails"])["items"] as? [[String: Any]])
        XCTAssertEqual(Set(rows[0].keys), ["id", "emails"])
        XCTAssertEqual(source.requests, [["emails"]])
        let values = try XCTUnwrap(rows[0]["emails"] as? [[String: String]])
        XCTAssertEqual(values.map { $0["value"] }, ["first@example.test", "second@example.test"])
        XCTAssertEqual(values.first?["label"], "custom")
        let detail = try invoke(["get", source.cards[0].identifier, "--fields", "phones"])
        let phones = try XCTUnwrap(detail["phones"] as? [[String: String]])
        XCTAssertEqual(phones.first?["value"], "+1 202 555 0100")
        let nativeKeys = SystemContacts.keys(["emails"]).compactMap { $0 as? String }
        XCTAssertEqual(Set(nativeKeys), [CNContactIdentifierKey, CNContactEmailAddressesKey])
    }

    func testPageResumesAtNextCandidate() throws {
        let first = try invoke(["find", "Alex", "--limit", "1"])
        let cursor = try XCTUnwrap(first["nextCursor"] as? String)
        let next = try invoke(["find", "Alex", "--limit", "1", "--cursor", cursor])
        let a = try XCTUnwrap(first["items"] as? [[String: Any]])
        let b = try XCTUnwrap(next["items"] as? [[String: Any]])
        XCTAssertEqual(a.count, 1)
        XCTAssertEqual(b.count, 1)
        XCTAssertNotEqual(a[0]["id"] as? String, b[0]["id"] as? String)
        XCTAssertNil(next["nextCursor"])
    }

    func testOversizedMultibyteFieldReconstructsThroughDetailCursor() throws {
        let card = try XCTUnwrap(source.cards.first)
        card.organizationName = String(repeating: "É🏔️", count: 1200)
        let page = try invoke(["find", "--fields", "organization"])
        let items = try XCTUnwrap(page["items"] as? [[String: Any]])
        var stub = items.first { ($0["id"] as? String) == card.identifier }
        if stub == nil, let cursor = page["nextCursor"] as? String {
            let next = try invoke(["find", "--fields", "organization", "--cursor", cursor])
            stub = (next["items"] as? [[String: Any]])?.first
        }
        XCTAssertEqual(stub?["truncated"] as? Bool, true)
        let base = ["get", card.identifier, "--fields", "organization"]
        var detail = try invoke(base)
        var text = try XCTUnwrap(detail["fragment"] as? String)
        let firstCursor = try XCTUnwrap(detail["nextCursor"] as? String)
        while let cursor = detail["nextCursor"] as? String {
            detail = try invoke(base + ["--cursor", cursor])
            XCTAssertLessThanOrEqual(try jsonData(detail).count, Query.budget)
            text += try XCTUnwrap(detail["fragment"] as? String)
        }
        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: String])
        XCTAssertEqual(decoded["organization"], card.organizationName)
        card.organizationName = "Updated"
        XCTAssertThrowsError(try invoke(base + ["--cursor", firstCursor]))
    }

    func testPermissionDenialIsNotAnEmptySearchAndLimitedScopeIsExplicit() throws {
        XCTAssertEqual(try invoke(["count", "missing"])["count"] as? Int, 0)
        source.limited = true
        XCTAssertEqual(try invoke(["count"])["scope"] as? String, "selectedContacts")
        source.denied = true
        XCTAssertThrowsError(try invoke(["find", "missing"]))
    }

    func testMissingContactUnknownFieldAndAbsentData() throws {
        XCTAssertThrowsError(try invoke(["get", "missing"]))
        XCTAssertThrowsError(try invoke(["find", "--fields", "photo"]))
        let card = source.cards[0]
        card.organizationName = ""
        card.emailAddresses = []
        let result = try invoke(["get", card.identifier, "--fields", "emails,organization"])
        XCTAssertNil(result["organization"])
        XCTAssertEqual((result["emails"] as? [[String: String]])?.count, 0)
    }
}
