import Foundation

/// The subset of repeat rules we can step forward ourselves: every N days/weeks/months/years,
/// optionally on chosen weekdays, days of the month, or months. Rules like "first Monday of the month"
/// are not represented (the EventKit adapter returns nil for them), and those reminders are just completed.
public struct RecurrenceRule: Codable, Equatable, Sendable {
    public enum Frequency: String, Codable, Sendable { case daily, weekly, monthly, yearly }

    public var frequency: Frequency
    public var interval: Int
    /// 1 = Sunday ... 7 = Saturday. Empty means "the anchor's weekday".
    public var daysOfWeek: [Int]
    /// 1...31, or negative counting from the month's end (-1 = last day). Empty means "the anchor's day".
    public var daysOfMonth: [Int]
    /// 1...12. Empty means "the anchor's month" (yearly rules only).
    public var monthsOfYear: [Int]
    /// The last day an occurrence may fall on.
    public var endDate: Day?

    public init(frequency: Frequency, interval: Int = 1, daysOfWeek: [Int] = [], daysOfMonth: [Int] = [],
                monthsOfYear: [Int] = [], endDate: Day? = nil) {
        self.frequency = frequency
        self.interval = max(1, interval)
        self.daysOfWeek = daysOfWeek
        self.daysOfMonth = daysOfMonth
        self.monthsOfYear = monthsOfYear
        self.endDate = endDate
    }

    /// The first occurrence after `anchor`, where `anchor` is the current (itself valid) occurrence.
    /// Returns nil if the series has ended.
    public func nextOccurrence(after anchor: Day) -> Day? {
        var candidate = anchor
        for _ in 0..<(366 * 5 * interval) {
            candidate = candidate.adding(days: 1)
            if let endDate, candidate > endDate { return nil }
            if matches(candidate, anchor: anchor) { return candidate }
        }
        return nil
    }

    private func matches(_ d: Day, anchor a: Day) -> Bool {
        switch frequency {
        case .daily:
            return a.days(until: d) % interval == 0

        case .weekly:
            let days = daysOfWeek.isEmpty ? [a.weekday] : daysOfWeek
            guard days.contains(d.weekday) else { return false }
            // Weeks start on Sunday; count whole weeks between the two week starts.
            let aWeek = a.adding(days: -(a.weekday - 1))
            let dWeek = d.adding(days: -(d.weekday - 1))
            return (aWeek.days(until: dWeek) / 7) % interval == 0

        case .monthly:
            let months = (d.year - a.year) * 12 + (d.month - a.month)
            guard months % interval == 0 else { return false }
            return dayOfMonthMatches(d, anchor: a)

        case .yearly:
            guard (d.year - a.year) % interval == 0 else { return false }
            let months = monthsOfYear.isEmpty ? [a.month] : monthsOfYear
            guard months.contains(d.month) else { return false }
            return dayOfMonthMatches(d, anchor: a)
        }
    }

    private func dayOfMonthMatches(_ d: Day, anchor a: Day) -> Bool {
        let wanted = daysOfMonth.isEmpty ? [a.day] : daysOfMonth
        let length = d.daysInMonth
        return wanted.contains { $0 > 0 ? $0 == d.day : length + $0 + 1 == d.day }
    }
}

/// Google can't store repeat rules, so recurring reminders carry this line in their Google notes.
/// It's stripped again when reading from Google, so it never leaks into Reminders.
enum RecurringMarker {
    static let text = "🔁 Repeats — managed in Apple Reminders"

    static func add(to notes: String) -> String {
        notes.isEmpty ? text : notes + "\n\n" + text
    }

    static func strip(_ notes: String) -> (notes: String, hadMarker: Bool) {
        guard notes.hasSuffix(text) else { return (notes, false) }
        let rest = String(notes.dropLast(text.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        return (rest, true)
    }
}
