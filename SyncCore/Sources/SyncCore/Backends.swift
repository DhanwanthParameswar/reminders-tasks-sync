import Foundation

/// Apple Reminders, as the sync engine sees it. `EventKitReminders` is the real implementation.
public protocol RemindersBackend {
    /// Lists that can be written to.
    func lists() async throws -> [ListInfo]
    func defaultListID() async throws -> String?
    func createList(title: String) async throws -> ListInfo
    /// Deletes a list and everything in it. Succeeds if it's already gone.
    func deleteList(id: String) async throws
    /// Accounts currently on the device that hold reminders.
    func accountIDs() async throws -> Set<String>
    func incompleteReminders(listIDs: Set<String>) async throws -> [ReminderItem]
    /// nil if the reminder no longer exists.
    func reminder(id: String) async throws -> ReminderItem?
    func create(_ fields: TaskFields, listID: String) async throws -> ReminderItem
    /// Due-date changes keep any time of day and shift absolute alarms with the date.
    func update(id: String, fields: TaskFields) async throws -> ReminderItem
    func move(id: String, toListID: String) async throws -> ReminderItem
    func delete(id: String) async throws
    /// For a repeating reminder: saves a completed copy of the current occurrence and moves the
    /// reminder to its next due date (what the Reminders app does when you tick it).
    /// Returns nil if there is no next occurrence; the reminder is then simply marked completed.
    func completeOccurrence(id: String) async throws -> ReminderItem?
}

/// Google Tasks, as the sync engine sees it. `GoogleTasksClient` is the real implementation.
public protocol TasksBackend {
    func lists() async throws -> [ListInfo]
    func defaultListID() async throws -> String
    func createList(title: String) async throws -> ListInfo
    /// Deletes a list and its tasks. Succeeds if it's already gone.
    func deleteList(id: String) async throws
    /// Includes completed, hidden and deleted tasks. With `updatedMin`, only tasks changed since then.
    func tasks(listID: String, updatedMin: Date?) async throws -> [GoogleTask]
    func create(_ fields: TaskFields, listID: String) async throws -> GoogleTask
    func update(taskID: String, listID: String, fields: TaskFields) async throws -> GoogleTask
    /// Succeeds if the task is already gone.
    func delete(taskID: String, listID: String) async throws
}

public enum GoogleAPIError: LocalizedError, Equatable {
    case notFound
    case http(status: Int, message: String)
    case badResponse

    public var errorDescription: String? {
        switch self {
        case .notFound: return "Google Tasks item not found."
        case let .http(status, message): return "Google Tasks error \(status): \(message)"
        case .badResponse: return "Unexpected response from Google Tasks."
        }
    }
}
