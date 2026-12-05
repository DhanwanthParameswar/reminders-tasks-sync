import Foundation

// MARK: - Day

/// A calendar day with no time or time zone ("yyyy-MM-dd").
/// Google Tasks only stores the date part of a due date, so this is the unit both sides are compared in.
public struct Day: Hashable, Comparable, Codable, CustomStringConvertible, Sendable {
    public var year: Int
    public var month: Int
    public var day: Int

    public init(year: Int, month: Int, day: Int) {
        self.year = year
        self.month = month
        self.day = day
    }

    /// Parses "yyyy-MM-dd", ignoring anything after the first 10 characters (e.g. "T00:00:00.000Z").
    public init?(string: String) {
        let parts = string.prefix(10).split(separator: "-")
        guard parts.count == 3,
              let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]),
              (1...12).contains(m), (1...31).contains(d) else { return nil }
        self.init(year: y, month: m, day: d)
    }

    /// The local calendar day of `date`.
    public init(date: Date, calendar: Calendar = .current) {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        self.init(year: c.year!, month: c.month!, day: c.day!)
    }

    public init?(components c: DateComponents, calendar: Calendar = .current) {
        if let y = c.year, let m = c.month, let d = c.day {
            self.init(year: y, month: m, day: d)
        } else if let date = calendar.date(from: c) {
            self.init(date: date, calendar: calendar)
        } else {
            return nil
        }
    }

    public var description: String { String(format: "%04d-%02d-%02d", year, month, day) }

    public static func < (a: Day, b: Day) -> Bool {
        (a.year, a.month, a.day) < (b.year, b.month, b.day)
    }

    // Day arithmetic is done in UTC Gregorian so DST never shifts a day.
    static let utc: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()

    var utcDate: Date {
        Day.utc.date(from: DateComponents(year: year, month: month, day: day))!
    }

    public func adding(days: Int) -> Day {
        Day(date: Day.utc.date(byAdding: .day, value: days, to: utcDate)!, calendar: Day.utc)
    }

    public func days(until other: Day) -> Int {
        Day.utc.dateComponents([.day], from: utcDate, to: other.utcDate).day!
    }

    /// 1 = Sunday ... 7 = Saturday (same numbering as EKWeekday).
    public var weekday: Int { Day.utc.component(.weekday, from: utcDate) }

    var daysInMonth: Int { Day.utc.range(of: .day, in: .month, for: utcDate)!.count }

    public init(from decoder: Decoder) throws {
        let s = try decoder.singleValueContainer().decode(String.self)
        guard let d = Day(string: s) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Bad day \(s)"))
        }
        self = d
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(description)
    }
}

// MARK: - Items

/// The fields that exist on both sides, so these are what gets synced.
public struct TaskFields: Codable, Equatable, Sendable {
    public var title: String
    public var notes: String
    public var completed: Bool
    public var due: Day?

    public init(title: String, notes: String = "", completed: Bool = false, due: Day? = nil) {
        self.title = title
        self.notes = notes
        self.completed = completed
        self.due = due
    }

    /// Normalizes line endings and outer whitespace so cosmetic differences don't count as edits.
    public var normalized: TaskFields {
        func clean(_ s: String) -> String {
            s.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return TaskFields(title: clean(title), notes: clean(notes), completed: completed, due: due)
    }
}

public struct ListInfo: Equatable, Sendable {
    public var id: String
    public var title: String
    /// Reminders only: the account (iCloud, Exchange, ...) the list lives in.
    public var accountID: String?
    public init(id: String, title: String, accountID: String? = nil) {
        self.id = id
        self.title = title
        self.accountID = accountID
    }
}

public struct ReminderItem: Equatable, Sendable {
    public var id: String
    public var listID: String
    public var fields: TaskFields
    public var modified: Date?
    /// True when the reminder repeats, even if `recurrence` is nil because the rule is too complex to evaluate.
    public var isRecurring: Bool

    public init(id: String, listID: String, fields: TaskFields, modified: Date? = nil, isRecurring: Bool = false) {
        self.id = id
        self.listID = listID
        self.fields = fields
        self.modified = modified
        self.isRecurring = isRecurring
    }
}

public struct GoogleTask: Equatable, Sendable {
    public var id: String
    public var listID: String
    public var fields: TaskFields
    public var updated: Date?
    public var deleted: Bool

    public init(id: String, listID: String, fields: TaskFields, updated: Date? = nil, deleted: Bool = false) {
        self.id = id
        self.listID = listID
        self.fields = fields
        self.updated = updated
        self.deleted = deleted
    }
}

// MARK: - Persistent state

public struct ListPair: Codable, Equatable, Sendable {
    public var reminderListID: String
    public var googleListID: String
    public var title: String
    /// The Reminders account the list was in, so a removed account isn't mistaken for deleted lists.
    public var reminderAccountID: String? = nil
}

/// One synced item: which reminder belongs to which Google task, plus the fields both had after the last sync.
/// Comparing each side to `base` tells us which side changed (three-way merge), so writes never echo back.
public struct Link: Codable, Equatable, Sendable {
    public var reminderID: String
    public var googleTaskID: String
    public var reminderListID: String
    public var googleListID: String
    public var base: TaskFields
    /// Whether the Google notes carry the "repeats" marker.
    public var googleHasMarker: Bool
    /// When both sides were first seen completed; used to stop tracking old completed items.
    public var completedSince: Date?
}

public struct SyncState: Codable, Equatable, Sendable {
    public var version = 1
    public var pairs: [ListPair] = []
    public var links: [Link] = []
    public var lastGoogleFetch: Date?
    public var lastFullFetch: Date?
    /// Lists whose counterpart was deleted on the other side. They aren't paired again automatically,
    /// so deleting a list on one side doesn't make it reappear there. Turning the list back on in the
    /// app clears this.
    public var detachedReminderListIDs: Set<String> = []
    public var detachedGoogleListIDs: Set<String> = []

    public init() {}
}

// MARK: - Options and reporting

public struct SyncOptions: Sendable {
    /// Reminders lists the user turned off. They are never paired, and any pair they had is dropped.
    public var excludedReminderListIDs: Set<String> = []
    /// How often to re-read every Google task instead of only the ones changed since the last run.
    /// Full reads are what reveal tasks that disappeared without a "deleted" record.
    public var fullFetchInterval: TimeInterval = 6 * 3600
    /// Stop tracking items that have been completed on both sides for this long.
    public var pruneCompletedAfter: TimeInterval = 30 * 86400
    /// A run that would delete more than max(massDeleteMinimum, massDeleteFraction × synced items) aborts instead.
    public var massDeleteMinimum = 10
    public var massDeleteFraction = 0.3
    public var allowMassDelete = false
    public var now: @Sendable () -> Date = { Date() }

    public init() {}
}

public struct SyncReport: Codable, Equatable, Sendable {
    public var trigger: String
    public var started: Date
    public var finished: Date?
    public var fullFetch = false
    public var listsCreated = 0
    public var listsDeleted = 0
    public var createdInReminders = 0
    public var createdInGoogle = 0
    public var updatedReminders = 0
    public var updatedGoogle = 0
    public var deletedReminders = 0
    public var deletedGoogle = 0
    public var advancedRecurring = 0
    public var warnings: [String] = []
    public var error: String?

    public init(trigger: String, started: Date) {
        self.trigger = trigger
        self.started = started
    }

    public var changeCount: Int {
        listsCreated + listsDeleted + createdInReminders + createdInGoogle + updatedReminders + updatedGoogle
            + deletedReminders + deletedGoogle + advancedRecurring
    }

    public var summary: String {
        if let error { return "Failed: \(error)" }
        if changeCount == 0 { return "Up to date" }
        var parts: [String] = []
        func add(_ n: Int, _ label: String) { if n > 0 { parts.append("\(n) \(label)") } }
        add(createdInReminders + createdInGoogle, "created")
        add(updatedReminders + updatedGoogle, "updated")
        add(deletedReminders + deletedGoogle, "deleted")
        add(advancedRecurring, "repeats advanced")
        add(listsCreated, "lists created")
        add(listsDeleted, "lists deleted")
        return parts.joined(separator: ", ")
    }
}

public enum SyncError: LocalizedError, Equatable {
    case remindersAccessDenied
    case notSignedIn
    case massDelete(count: Int, limit: Int)

    public var errorDescription: String? {
        switch self {
        case .remindersAccessDenied: return "Reminders access hasn't been granted."
        case .notSignedIn: return "Not signed in to Google."
        case let .massDelete(count, limit):
            return "This sync would delete \(count) items (limit \(limit)). Nothing was changed. Run it with mass deletion allowed if this is intended."
        }
    }
}
