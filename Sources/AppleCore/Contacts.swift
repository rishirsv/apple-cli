import Contacts
import Foundation

protocol ContactSource {
    /// True when macOS exposes only the contacts the user selected.
    func authorize() throws -> Bool
    func matchingIDs(name: String?) throws -> [String]
    func fetch(ids: [String], fields: Set<String>) throws -> [CNContact]
}

struct SystemContacts: ContactSource {
    let store = CNContactStore()

    func authorize() throws -> Bool {
        var status = CNContactStore.authorizationStatus(for: .contacts)
        if status == .notDetermined {
            // Contacts delivers its completion handler on an arbitrary queue.
            let completed = DispatchSemaphore(value: 0)
            store.requestAccess(for: .contacts) { _, _ in completed.signal() }
            completed.wait()
            status = CNContactStore.authorizationStatus(for: .contacts)
        }
        switch status {
        case .authorized: return false
        case .limited: return true
        case .restricted:
            throw CLIError("contacts_restricted", "This Mac restricts access to Contacts.")
        default:
            throw CLIError("contacts_permission", "Allow Contacts access for the requesting app in System Settings > Privacy & Security > Contacts.")
        }
    }

    func matchingIDs(name: String?) throws -> [String] {
        let request = CNContactFetchRequest(keysToFetch: [CNContactIdentifierKey as NSString])
        if let name { request.predicate = CNContact.predicateForContacts(matchingName: name) }
        var ids = [String]()
        try store.enumerateContacts(with: request) { contact, _ in ids.append(contact.identifier) }
        return ids
    }

    func fetch(ids: [String], fields: Set<String>) throws -> [CNContact] {
        guard !ids.isEmpty else { return [] }
        let predicate = CNContact.predicateForContacts(withIdentifiers: ids)
        return try store.unifiedContacts(matching: predicate, keysToFetch: Self.keys(fields))
    }

    static func keys(_ fields: Set<String>) -> [CNKeyDescriptor] {
        var keys: [CNKeyDescriptor] = [CNContactIdentifierKey as NSString]
        if fields.contains("name") { keys.append(CNContactFormatter.descriptorForRequiredKeys(for: .fullName)) }
        if fields.contains("organization") { keys.append(CNContactOrganizationNameKey as NSString) }
        if fields.contains("emails") { keys.append(CNContactEmailAddressesKey as NSString) }
        if fields.contains("phones") { keys.append(CNContactPhoneNumbersKey as NSString) }
        return keys
    }
}

private func contactRow(_ contact: CNContact, fields: Set<String>) -> [String: Any] {
    var row: [String: Any] = ["id": contact.identifier]
    if fields.contains("name") {
        row["name"] = CNContactFormatter.string(from: contact, style: .fullName) ?? ""
    }
    if fields.contains("organization"), !contact.organizationName.isEmpty {
        row["organization"] = contact.organizationName
    }
    if fields.contains("emails") {
        row["emails"] = contact.emailAddresses.map { pair in
            labeledValue(label: pair.label, value: pair.value as String)
        }
    }
    if fields.contains("phones") {
        row["phones"] = contact.phoneNumbers.map { pair in
            labeledValue(label: pair.label, value: pair.value.stringValue)
        }
    }
    return row
}

private func labeledValue(label: String?, value: String) -> [String: String] {
    var result = ["value": value]
    if let label { result["label"] = CNLabeledValue<NSString>.localizedString(forLabel: label) }
    return result
}

func contacts(_ query: Query) throws -> [String: Any] {
    let source = SystemContacts()
    if query.verb == "update", let id = query.args.first, let organization = query.options["organization"] {
        _ = try source.authorize()
        guard let contact = try source.fetch(ids: [id], fields: ["organization"]).first,
              contact.identifier == id, let edit = contact.mutableCopy() as? CNMutableContact else {
            throw CLIError("not_found", "No accessible contact has that ID.")
        }
        edit.organizationName = organization
        let request = CNSaveRequest()
        request.update(edit)
        try source.store.execute(request)
        return ["id": id]
    }
    return try contacts(query, source: source)
}

func contacts(_ query: Query, source: ContactSource) throws -> [String: Any] {
    let allowed = Set(["id", "name", "organization", "emails", "phones"])
    let fields = query.fields.isEmpty ? Set(["id", "name", "organization"]) : Set(query.fields)
    guard fields.isSubset(of: allowed) else {
        throw CLIError("invalid_field", "Contacts fields are id, name, organization, emails, and phones.")
    }
    switch query.verb {
    case "get":
        guard query.args.count == 1 else { throw CLIError("usage", "Use contacts get ID.") }
    case "find", "count":
        guard query.args.count <= 1 else { throw CLIError("usage", "Quote the contact name as one argument.") }
    default:
        throw CLIError("usage", "Contacts supports find [NAME], count [NAME], and get ID.")
    }

    let limited = try source.authorize()
    let coverage: [String: Any] = limited ? ["scope": "selectedContacts"] : [:]
    if query.verb == "get" {
        guard let contact = try source.fetch(ids: query.args, fields: fields).first else {
            throw CLIError("not_found", "The contact ID is missing or inaccessible.")
        }
        let row = contactRow(contact, fields: fields)
        return try boundedDetail(row.merging(coverage) { existing, _ in existing }, q: query)
    }

    let ids = try source.matchingIDs(name: query.args.first)
    if query.verb == "count" {
        var result = coverage
        result["count"] = ids.count
        return result
    }
    // A stable ID order gives same-name contacts distinct, repeatable positions.
    let pageIDs = Array(ids.sorted().dropFirst(query.offset).prefix(query.limit))
    let fetched = try source.fetch(ids: pageIDs, fields: fields)
    let byID = Dictionary(grouping: fetched, by: \.identifier)
    let rows = try pageIDs.map { id -> [String: Any] in
        guard let contact = byID[id]?.first else {
            throw CLIError("contacts_changed", "Contacts changed during the lookup. Repeat the search.")
        }
        return contactRow(contact, fields: fields)
    }
    return try query.page(rows, start: query.offset, more: query.offset + rows.count < ids.count, extra: coverage)
}
