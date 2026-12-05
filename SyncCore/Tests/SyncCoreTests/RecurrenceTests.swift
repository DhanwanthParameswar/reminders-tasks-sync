import XCTest
@testable import SyncCore

final class RecurrenceTests: XCTestCase {
    func d(_ s: String) -> Day { Day(string: s)! }

    func testDaily() {
        XCTAssertEqual(RecurrenceRule(frequency: .daily).nextOccurrence(after: d("2026-12-31")), d("2027-01-01"))
        XCTAssertEqual(RecurrenceRule(frequency: .daily, interval: 3).nextOccurrence(after: d("2026-12-30")), d("2027-01-02"))
    }

    func testWeeklySameWeekday() {
        // 2026-12-07 is a Monday.
        XCTAssertEqual(d("2026-12-07").weekday, 2)
        XCTAssertEqual(RecurrenceRule(frequency: .weekly).nextOccurrence(after: d("2026-12-07")), d("2026-12-14"))
    }

    func testWeeklyMultipleDays() {
        let monWedFri = RecurrenceRule(frequency: .weekly, daysOfWeek: [2, 4, 6])
        XCTAssertEqual(monWedFri.nextOccurrence(after: d("2026-12-07")), d("2026-12-09"))
        XCTAssertEqual(monWedFri.nextOccurrence(after: d("2026-12-11")), d("2026-12-14"))
    }

    func testEveryOtherWeekMultipleDays() {
        let biweekly = RecurrenceRule(frequency: .weekly, interval: 2, daysOfWeek: [2, 4])
        XCTAssertEqual(biweekly.nextOccurrence(after: d("2026-12-07")), d("2026-12-09"))
        XCTAssertEqual(biweekly.nextOccurrence(after: d("2026-12-09")), d("2026-12-21"), "skips the off week")
    }

    func testMonthly() {
        XCTAssertEqual(RecurrenceRule(frequency: .monthly).nextOccurrence(after: d("2026-01-15")), d("2026-02-15"))
        XCTAssertEqual(RecurrenceRule(frequency: .monthly, interval: 3).nextOccurrence(after: d("2026-11-15")), d("2027-02-15"))
        // The 31st skips months that don't have one.
        XCTAssertEqual(RecurrenceRule(frequency: .monthly).nextOccurrence(after: d("2026-01-31")), d("2026-03-31"))
    }

    func testMonthlyLastDay() {
        let last = RecurrenceRule(frequency: .monthly, daysOfMonth: [-1])
        XCTAssertEqual(last.nextOccurrence(after: d("2026-01-31")), d("2026-02-28"))
        XCTAssertEqual(last.nextOccurrence(after: d("2028-01-31")), d("2028-02-29"))
    }

    func testYearly() {
        XCTAssertEqual(RecurrenceRule(frequency: .yearly).nextOccurrence(after: d("2026-03-10")), d("2027-03-10"))
        XCTAssertEqual(RecurrenceRule(frequency: .yearly).nextOccurrence(after: d("2028-02-29")), d("2032-02-29"))
    }

    func testEndDate() {
        let rule = RecurrenceRule(frequency: .weekly, endDate: d("2026-12-20"))
        XCTAssertEqual(rule.nextOccurrence(after: d("2026-12-07")), d("2026-12-14"))
        XCTAssertNil(rule.nextOccurrence(after: d("2026-12-14")))
    }

    func testMarkerRoundTrip() {
        XCTAssertEqual(RecurringMarker.strip(RecurringMarker.add(to: "note")).notes, "note")
        XCTAssertEqual(RecurringMarker.strip(RecurringMarker.add(to: "")).notes, "")
        XCTAssertFalse(RecurringMarker.strip("plain").hadMarker)
    }

    func testDayParsing() {
        XCTAssertEqual(Day(string: "2026-12-05T00:00:00.000Z"), d("2026-12-05"))
        XCTAssertNil(Day(string: "nope"))
    }
}
