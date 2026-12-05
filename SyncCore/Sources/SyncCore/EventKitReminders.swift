import EventKit
import Foundation

/// Apple Reminders through EventKit. Create a new instance for each sync so it reads fresh data.
public final class EventKitReminders: RemindersBackend {
    public let store: EKEventStore
    private let calendar = Calendar.current

    public init(store: EKEventStore = EKEventStore()) {
        self.store = store
    }

    public static var isAuthorized: Bool {
        EKEventStore.authorizationStatus(for: .reminder) == .fullAccess
    }

    public static func requestAccess() async throws -> Bool {
        try await EKEventStore().requestFullAccessToReminders()
    }

    // MARK: Lists

    private func writableCalendars() -> [EKCalendar] {
        store.calendars(for: .reminder).filter(\.allowsContentModifications)
    }

    public func lists() async throws -> [ListInfo] {
        writableCalendars().map { ListInfo(id: $0.calendarIdentifier, title: $0.title, accountID: $0.source?.sourceIdentifier) }
    }

    public func deleteList(id: String) async throws {
        guard let cal = store.calendar(withIdentifier: id) else { return }
        try store.removeCalendar(cal, commit: true)
    }

    public func accountIDs() async throws -> Set<String> {
        Set(store.sources.map(\.sourceIdentifier))
    }

    public func defaultListID() async throws -> String? {
        store.defaultCalendarForNewReminders()?.calendarIdentifier
    }

    public func createList(title: String) async throws -> ListInfo {
        let cal = EKCalendar(for: .reminder, eventStore: store)
        cal.title = title
        guard let source = store.defaultCalendarForNewReminders()?.source
                ?? store.sources.first(where: { !$0.calendars(for: .reminder).isEmpty }) else {
            throw EventKitError.noSource
        }
        cal.source = source
        try store.saveCalendar(cal, commit: true)
        return ListInfo(id: cal.calendarIdentifier, title: cal.title, accountID: source.sourceIdentifier)
    }

    // MARK: Reading

    public func incompleteReminders(listIDs: Set<String>) async throws -> [ReminderItem] {
        let cals = writableCalendars().filter { listIDs.contains($0.calendarIdentifier) }
        guard !cals.isEmpty else { return [] }
        let predicate = store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: cals)
        return await withCheckedContinuation { cont in
            store.fetchReminders(matching: predicate) { [self] reminders in
                cont.resume(returning: (reminders ?? []).map(item))
            }
        }
    }

    public func reminder(id: String) async throws -> ReminderItem? {
        (store.calendarItem(withIdentifier: id) as? EKReminder).map(item)
    }

    // MARK: Writing

    public func create(_ fields: TaskFields, listID: String) async throws -> ReminderItem {
        guard let cal = store.calendar(withIdentifier: listID) else { throw EventKitError.missing }
        let r = EKReminder(eventStore: store)
        r.calendar = cal
        apply(fields, to: r)
        try store.save(r, commit: true)
        return item(r)
    }

    public func update(id: String, fields: TaskFields) async throws -> ReminderItem {
        let r = try existing(id)
        apply(fields, to: r)
        try store.save(r, commit: true)
        return item(r)
    }

    public func move(id: String, toListID: String) async throws -> ReminderItem {
        let r = try existing(id)
        guard let cal = store.calendar(withIdentifier: toListID) else { throw EventKitError.missing }
        r.calendar = cal
        try store.save(r, commit: true)
        return item(r)
    }

    public func delete(id: String) async throws {
        guard let r = store.calendarItem(withIdentifier: id) as? EKReminder else { return }
        try store.remove(r, commit: true)
    }

    public func completeOccurrence(id: String) async throws -> ReminderItem? {
        let r = try existing(id)
        guard let due = r.dueDateComponents.flatMap({ Day(components: $0, calendar: calendar) }),
              let rule = r.recurrenceRules?.first.flatMap(Self.rule(from:)),
              let next = rule.nextOccurrence(after: due) else {
            // No due date, a rule we can't evaluate, or the series has ended: just complete it.
            r.isCompleted = true
            try store.save(r, commit: true)
            return nil
        }

        // Keep a completed record of this occurrence, as the Reminders app does.
        let done = EKReminder(eventStore: store)
        done.calendar = r.calendar
        done.title = r.title
        done.notes = r.notes
        done.priority = r.priority
        done.dueDateComponents = r.dueDateComponents
        done.isCompleted = true
        try store.save(done, commit: false)

        setDue(next, on: r)
        try store.save(r, commit: false)
        try store.commit()
        return item(r)
    }

    // MARK: Helpers

    private func existing(_ id: String) throws -> EKReminder {
        guard let r = store.calendarItem(withIdentifier: id) as? EKReminder else { throw EventKitError.missing }
        return r
    }

    private func apply(_ f: TaskFields, to r: EKReminder) {
        r.title = f.title
        r.notes = f.notes.isEmpty ? nil : f.notes
        if r.isCompleted != f.completed { r.isCompleted = f.completed }
        let current = r.dueDateComponents.flatMap { Day(components: $0, calendar: calendar) }
        if current != f.due { setDue(f.due, on: r) }
    }

    /// Changes the due day, keeping the time of day, and moves absolute alarms by the same number
    /// of days so the notification still fires for the new date.
    private func setDue(_ day: Day?, on r: EKReminder) {
        let old = r.dueDateComponents
        guard let day else {
            r.dueDateComponents = nil
            return
        }
        var c = DateComponents(year: day.year, month: day.month, day: day.day)
        if let old, let hour = old.hour {
            c.hour = hour
            c.minute = old.minute
            c.timeZone = old.timeZone
        }
        c.calendar = calendar

        if let old, let oldDay = Day(components: old, calendar: calendar) {
            let delta = oldDay.days(until: day)
            if delta != 0, let alarms = r.alarms {
                r.alarms = alarms.map { alarm in
                    guard let date = alarm.absoluteDate,
                          let shifted = calendar.date(byAdding: .day, value: delta, to: date) else { return alarm }
                    return EKAlarm(absoluteDate: shifted)
                }
            }
        }
        r.dueDateComponents = c
    }

    private func item(_ r: EKReminder) -> ReminderItem {
        ReminderItem(
            id: r.calendarItemIdentifier,
            listID: r.calendar.calendarIdentifier,
            fields: TaskFields(
                title: r.title ?? "",
                notes: r.notes ?? "",
                completed: r.isCompleted,
                due: r.dueDateComponents.flatMap { Day(components: $0, calendar: calendar) }
            ),
            modified: r.lastModifiedDate,
            isRecurring: r.hasRecurrenceRules
        )
    }

    /// Converts an EventKit rule, or returns nil for rules we don't evaluate ourselves
    /// (e.g. "first Monday of the month", or set positions).
    static func rule(from ek: EKRecurrenceRule) -> RecurrenceRule? {
        let frequency: RecurrenceRule.Frequency
        switch ek.frequency {
        case .daily: frequency = .daily
        case .weekly: frequency = .weekly
        case .monthly: frequency = .monthly
        case .yearly: frequency = .yearly
        @unknown default: return nil
        }
        if let days = ek.daysOfTheWeek, days.contains(where: { $0.weekNumber != 0 }) { return nil }
        if !(ek.setPositions ?? []).isEmpty || !(ek.daysOfTheYear ?? []).isEmpty
            || !(ek.weeksOfTheYear ?? []).isEmpty { return nil }

        return RecurrenceRule(
            frequency: frequency,
            interval: ek.interval,
            daysOfWeek: (ek.daysOfTheWeek ?? []).map { $0.dayOfTheWeek.rawValue },
            daysOfMonth: (ek.daysOfTheMonth ?? []).map(\.intValue),
            monthsOfYear: (ek.monthsOfTheYear ?? []).map(\.intValue),
            // A count-limited series ("10 times") can't be tracked here, so it is treated as endless.
            endDate: ek.recurrenceEnd?.endDate.map { Day(date: $0) }
        )
    }
}

public enum EventKitError: LocalizedError {
    case missing
    case noSource

    public var errorDescription: String? {
        switch self {
        case .missing: return "The reminder or list no longer exists."
        case .noSource: return "No account to create a Reminders list in."
        }
    }
}
