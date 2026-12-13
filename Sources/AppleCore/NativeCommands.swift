import EventKit
import Foundation

func validateNativeCommand(_ q: Query) throws {
    let options = Set(q.options.keys)
    let write = ["create", "update", "complete"].contains(q.verb)
    guard q.flags == (write ? ["confirm"] : []) else {
        throw CLIError("usage", "Writes require --confirm. Check provider help for allowed options.")
    }
    let needsID = ["show", "complete", "update"].contains(q.verb)
    guard q.args.count == (needsID ? 1 : 0), !q.args.contains(""),
          q.options.values.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
        throw CLIError("usage", "Supply the required arguments and nonempty values.")
    }
    let valid: Bool
    switch (q.provider, q.verb) {
    case ("reminders", "writable-lists"): valid = options.isSubset(of: ["limit", "cursor"])
    case ("reminders", "list-items"):
        valid = options.contains("list-id") && options.isSubset(of: ["list-id", "limit", "cursor"])
    case ("reminders", "show"): valid = options.isSubset(of: ["cursor"])
    case ("reminders", "complete"): valid = options.isEmpty
    case ("reminders", "create"):
        valid = options.isSuperset(of: ["title","list-id"]) && options.isSubset(of: ["title","list-id","due"])
    case ("reminders", "update"): valid = !options.isEmpty && options.isSubset(of: ["title","due"])
    case ("notes", "create"): valid = options == ["folder-id", "title"]
    case ("contacts", "update"): valid = options == ["organization"]
    case ("photos", "update"): valid = options == ["state"] && ["favorite","unfavorite"].contains(q.options["state"])
    default: valid = false
    }
    guard valid else { throw CLIError("usage", "Invalid command or options. See provider --help.") }
    if let due = q.options["due"] { _ = try reminderDue(due) }
}

func reminderDue(_ text: String) throws -> DateComponents {
    let timed = text.contains("T")
    let format = DateFormatter()
    format.locale = Locale(identifier: "en_US_POSIX")
    format.calendar = Calendar(identifier: .gregorian)
    format.timeZone = .current
    format.dateFormat = timed ? "yyyy-MM-dd'T'HH:mm" : "yyyy-MM-dd"
    guard let date = format.date(from: text), format.string(from: date) == text else {
        throw CLIError("usage", "Use YYYY-MM-DD or YYYY-MM-DDTHH:mm in the local time zone.")
    }
    var components = format.calendar.dateComponents(in: format.timeZone, from: date)
    components = DateComponents(calendar: format.calendar, timeZone: timed ? format.timeZone : nil,
                                year: components.year, month: components.month, day: components.day,
                                hour: timed ? components.hour : nil, minute: timed ? components.minute : nil)
    return components
}

func eventKitReminders(_ q: Query) throws -> [String: Any] {
    guard EKEventStore.authorizationStatus(for: .reminder) == .fullAccess else {
        throw CLIError("reminders_permission", "EventKit requires existing full Reminders access for Apple CLI.")
    }
    let store = EKEventStore()
    if q.verb == "writable-lists" {
        let lists = store.calendars(for: .reminder).filter(\.allowsContentModifications)
            .sorted { $0.calendarIdentifier < $1.calendarIdentifier }
        return try q.page(lists.map { ["id": $0.calendarIdentifier, "title": $0.title] })
    }
    let reminder: EKReminder
    if q.verb == "create" || q.verb == "list-items" {
        guard let id = q.options["list-id"], let list = store.calendar(withIdentifier: id),
              list.calendarIdentifier == id, list.allowedEntityTypes.contains(.reminder), list.allowsContentModifications else {
            throw CLIError("invalid_list", "Choose an existing list ID from writable-lists.")
        }
        if q.verb == "list-items" {
            let ready = DispatchSemaphore(value: 0)
            var items: [EKReminder]?
            let predicate = store.predicateForReminders(in: [list])
            let token = store.fetchReminders(matching: predicate) { reminders in
                items = reminders
                ready.signal()
            }
            guard ready.wait(timeout: .now() + 30) == .success, let items else {
                store.cancelFetchRequest(token)
                throw CLIError("reminders_fetch", "Could not read the selected reminder list.")
            }
            let ordered = items.sorted { $0.calendarItemIdentifier < $1.calendarItemIdentifier }
            return try q.page(ordered.map { ["id": $0.calendarItemIdentifier, "title": $0.title ?? "",
                                             "completed": $0.isCompleted] })
        }
        reminder = EKReminder(eventStore: store)
        reminder.calendar = list
    } else {
        guard let id = q.args.first, let item = store.calendarItem(withIdentifier: id) as? EKReminder,
              item.calendarItemIdentifier == id else {
            throw CLIError("not_found", "No accessible reminder has that EventKit ID.")
        }
        reminder = item
    }
    if q.verb == "show" {
        var row: [String: Any] = ["id": reminder.calendarItemIdentifier, "title": reminder.title ?? "",
                                  "listID": reminder.calendar.calendarIdentifier, "completed": reminder.isCompleted]
        if let due = reminder.dueDateComponents {
            row["due"] = ["year": due.year, "month": due.month, "day": due.day,
                          "hour": due.hour, "minute": due.minute].compactMapValues { $0 }
        }
        return try boundedDetail(row, q: q)
    }
    guard reminder.calendar.allowsContentModifications, !reminder.hasRecurrenceRules else {
        throw CLIError("unavailable", "Choose a writable, nonrecurring reminder.")
    }
    try applyReminderEdit(q, to: reminder)
    try store.save(reminder, commit: true)
    return ["id": reminder.calendarItemIdentifier]
}

func applyReminderEdit(_ q: Query, to reminder: EKReminder) throws {
    if let title = q.options["title"] { reminder.title = title }
    if let due = q.options["due"] { reminder.dueDateComponents = try reminderDue(due) }
    if q.verb == "complete" { reminder.isCompleted = true }
}
