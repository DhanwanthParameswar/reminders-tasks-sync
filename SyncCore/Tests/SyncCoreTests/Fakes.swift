import Foundation
@testable import SyncCore

final class Clock: @unchecked Sendable {
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    func advance(_ seconds: TimeInterval = 60) { now += seconds }
}

final class FakeReminders: RemindersBackend {
    struct Stored {
        var item: ReminderItem
        var rule: RecurrenceRule?
    }

    let clock: Clock
    var lists: [ListInfo] = [ListInfo(id: "r-default", title: "Reminders", accountID: "icloud")]
    var accounts: Set<String> = ["icloud"]
    var defaultID = "r-default"
    var failDeletingLists = false
    var items: [String: Stored] = [:]
    private var nextID = 0
    private var nextListID = 0

    init(clock: Clock) { self.clock = clock }

    private func newID() -> String {
        nextID += 1
        return "r\(nextID)"
    }

    // Test helpers (simulating the user)
    @discardableResult
    func add(_ title: String, list: String = "r-default", due: Day? = nil, completed: Bool = false,
             rule: RecurrenceRule? = nil) -> String {
        let id = newID()
        items[id] = Stored(item: ReminderItem(id: id, listID: list,
                                              fields: TaskFields(title: title, completed: completed, due: due),
                                              modified: clock.now, isRecurring: rule != nil), rule: rule)
        return id
    }

    func edit(_ id: String, _ change: (inout TaskFields) -> Void) {
        change(&items[id]!.item.fields)
        items[id]!.item.modified = clock.now
    }

    func byTitle(_ title: String) -> [ReminderItem] {
        items.values.map(\.item).filter { $0.fields.title == title }
    }

    // RemindersBackend
    func lists() async throws -> [ListInfo] { lists }
    func defaultListID() async throws -> String? { defaultID }

    func createList(title: String) async throws -> ListInfo {
        nextListID += 1
        let l = ListInfo(id: "r-list-\(nextListID)", title: title, accountID: "icloud")
        lists.append(l)
        return l
    }

    func deleteList(id: String) async throws {
        if failDeletingLists { throw GoogleAPIError.badResponse }
        lists.removeAll { $0.id == id }
        items = items.filter { $0.value.item.listID != id }
    }

    func accountIDs() async throws -> Set<String> { accounts }

    func incompleteReminders(listIDs: Set<String>) async throws -> [ReminderItem] {
        items.values.map(\.item).filter { listIDs.contains($0.listID) && !$0.fields.completed }
    }

    func reminder(id: String) async throws -> ReminderItem? { items[id]?.item }

    func create(_ fields: TaskFields, listID: String) async throws -> ReminderItem {
        let id = newID()
        let item = ReminderItem(id: id, listID: listID, fields: fields, modified: clock.now)
        items[id] = Stored(item: item)
        return item
    }

    func update(id: String, fields: TaskFields) async throws -> ReminderItem {
        items[id]!.item.fields = fields
        items[id]!.item.modified = clock.now
        return items[id]!.item
    }

    func move(id: String, toListID: String) async throws -> ReminderItem {
        items[id]!.item.listID = toListID
        items[id]!.item.modified = clock.now
        return items[id]!.item
    }

    func delete(id: String) async throws { items[id] = nil }

    func completeOccurrence(id: String) async throws -> ReminderItem? {
        var s = items[id]!
        guard let due = s.item.fields.due, let rule = s.rule, let next = rule.nextOccurrence(after: due) else {
            s.item.fields.completed = true
            items[id] = s
            return nil
        }
        _ = add(s.item.fields.title, list: s.item.listID, due: due, completed: true)
        s.item.fields.due = next
        s.item.modified = clock.now
        items[id] = s
        return s.item
    }
}

final class FakeGoogle: TasksBackend {
    let clock: Clock
    var lists: [ListInfo] = [ListInfo(id: "g-default", title: "My Tasks")]
    var tasks: [String: GoogleTask] = [:]
    var writes = 0
    private var nextID = 0
    private var nextListID = 0

    init(clock: Clock) { self.clock = clock }

    private func newID() -> String {
        nextID += 1
        return "g\(nextID)"
    }

    @discardableResult
    func add(_ title: String, list: String = "g-default", due: Day? = nil, notes: String = "") -> String {
        let id = newID()
        tasks[id] = GoogleTask(id: id, listID: list, fields: TaskFields(title: title, notes: notes, due: due),
                               updated: clock.now)
        return id
    }

    func edit(_ id: String, _ change: (inout TaskFields) -> Void) {
        change(&tasks[id]!.fields)
        tasks[id]!.updated = clock.now
    }

    /// Simulates the user deleting a task in Google (kept as a deleted record).
    func userDelete(_ id: String) {
        tasks[id]!.deleted = true
        tasks[id]!.updated = clock.now
    }

    func live(_ title: String) -> [GoogleTask] {
        tasks.values.filter { $0.fields.title == title && !$0.deleted }
    }

    // TasksBackend
    func lists() async throws -> [ListInfo] { lists }
    func defaultListID() async throws -> String { "g-default" }

    func createList(title: String) async throws -> ListInfo {
        nextListID += 1
        let l = ListInfo(id: "g-list-\(nextListID)", title: title)
        lists.append(l)
        return l
    }

    func deleteList(id: String) async throws {
        writes += 1
        // Like the real API: the default list can't be deleted.
        if id == "g-default" { throw GoogleAPIError.http(status: 400, message: "Invalid Value") }
        lists.removeAll { $0.id == id }
        tasks = tasks.filter { $0.value.listID != id }
    }

    func tasks(listID: String, updatedMin: Date?) async throws -> [GoogleTask] {
        tasks.values.filter { $0.listID == listID && (updatedMin == nil || ($0.updated ?? .distantPast) >= updatedMin!) }
    }

    func create(_ fields: TaskFields, listID: String) async throws -> GoogleTask {
        writes += 1
        let t = GoogleTask(id: newID(), listID: listID, fields: fields, updated: clock.now)
        tasks[t.id] = t
        return t
    }

    func update(taskID: String, listID: String, fields: TaskFields) async throws -> GoogleTask {
        writes += 1
        guard var t = tasks[taskID], !t.deleted else { throw GoogleAPIError.notFound }
        t.fields = fields
        t.updated = clock.now
        tasks[taskID] = t
        return t
    }

    func delete(taskID: String, listID: String) async throws {
        writes += 1
        tasks[taskID]?.deleted = true
        tasks[taskID]?.updated = clock.now
    }
}
