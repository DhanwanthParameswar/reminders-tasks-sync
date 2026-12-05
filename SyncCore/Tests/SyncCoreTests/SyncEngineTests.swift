import XCTest
@testable import SyncCore

final class SyncEngineTests: XCTestCase {
    var clock: Clock!
    var r: FakeReminders!
    var g: FakeGoogle!
    var state = SyncState()

    override func setUp() {
        clock = Clock()
        r = FakeReminders(clock: clock)
        g = FakeGoogle(clock: clock)
        state = SyncState()
    }

    @discardableResult
    func sync(allowMassDelete: Bool = false, excluded: Set<String> = []) async throws -> SyncReport {
        var options = SyncOptions()
        let clock = self.clock!
        options.now = { clock.now }
        options.allowMassDelete = allowMassDelete
        options.excludedReminderListIDs = excluded
        let engine = SyncEngine(reminders: r, google: g, state: state, options: options)
        defer {
            state = engine.state
            clock.advance(600)
        }
        return try await engine.run()
    }

    let monday = Day(year: 2026, month: 12, day: 7)

    // MARK: Basics

    func testFirstRunPairsDefaultListsAndCopiesBothWays() async throws {
        r.add("Buy milk")
        g.add("Email Bob")
        let report = try await sync()

        XCTAssertEqual(state.pairs.count, 1)
        XCTAssertEqual(state.pairs.first?.googleListID, "g-default")
        XCTAssertEqual(g.live("Buy milk").count, 1)
        XCTAssertEqual(r.byTitle("Email Bob").count, 1)
        XCTAssertEqual(report.createdInGoogle, 1)
        XCTAssertEqual(report.createdInReminders, 1)

        let second = try await sync()
        XCTAssertEqual(second.changeCount, 0, "a second sync with no edits must not write anything")
    }

    func testFirstRunJoinsSameTitleInsteadOfDuplicating() async throws {
        r.add("Pay rent")
        g.add("pay rent", due: monday, notes: "via bank app")
        try await sync()

        XCTAssertEqual(r.byTitle("Pay rent").count, 1)
        XCTAssertEqual(g.tasks.values.filter { !$0.deleted }.count, 1)
        let rem = r.byTitle("Pay rent")[0]
        XCTAssertEqual(rem.fields.due, monday, "missing due date is filled in from Google")
        XCTAssertEqual(rem.fields.notes, "via bank app")
    }

    func testEditsFlowBothWays() async throws {
        let rid = r.add("Call mom")
        try await sync()
        let gid = state.links[0].googleTaskID

        r.edit(rid) { $0.title = "Call mom tonight" }
        try await sync()
        XCTAssertEqual(g.tasks[gid]?.fields.title, "Call mom tonight")

        g.edit(gid) { $0.notes = "ask about trip"; $0.due = self.monday }
        try await sync()
        XCTAssertEqual(r.items[rid]?.item.fields.notes, "ask about trip")
        XCTAssertEqual(r.items[rid]?.item.fields.due, monday)

        let again = try await sync()
        XCTAssertEqual(again.changeCount, 0)
    }

    func testConflictMergesFieldsAndNewestWinsSameField() async throws {
        let rid = r.add("Draft")
        try await sync()
        let gid = state.links[0].googleTaskID

        // Different fields: both kept.
        r.edit(rid) { $0.notes = "from phone" }
        g.edit(gid) { $0.due = self.monday }
        try await sync()
        XCTAssertEqual(r.items[rid]?.item.fields.notes, "from phone")
        XCTAssertEqual(r.items[rid]?.item.fields.due, monday)
        XCTAssertEqual(g.tasks[gid]?.fields.notes, "from phone")
        XCTAssertEqual(g.tasks[gid]?.fields.due, monday)

        // Same field: the later edit (Google here) wins.
        r.edit(rid) { $0.title = "Draft A" }
        clock.advance(30)
        g.edit(gid) { $0.title = "Draft B" }
        try await sync()
        XCTAssertEqual(r.items[rid]?.item.fields.title, "Draft B")
        XCTAssertEqual(g.tasks[gid]?.fields.title, "Draft B")
    }

    func testCompletingInGoogleCompletesReminder() async throws {
        let rid = r.add("Return parcel")
        try await sync()
        g.edit(state.links[0].googleTaskID) { $0.completed = true }
        try await sync()
        XCTAssertEqual(r.items[rid]?.item.fields.completed, true)
    }

    // MARK: Deletes

    func testDeletesPropagate() async throws {
        let rid = r.add("A")
        g.add("B")
        try await sync()

        let gidA = state.links.first { $0.reminderID == rid }!.googleTaskID
        r.items[rid] = nil
        g.userDelete(g.live("B")[0].id)
        let report = try await sync()

        XCTAssertTrue(g.tasks[gidA]!.deleted)
        XCTAssertTrue(r.byTitle("B").isEmpty)
        XCTAssertEqual(report.deletedGoogle, 1)
        XCTAssertEqual(report.deletedReminders, 1)
        XCTAssertTrue(state.links.isEmpty)
    }

    func testDeletedInRemindersButEditedInGoogleIsRecreated() async throws {
        let rid = r.add("Keep me")
        try await sync()
        let gid = state.links[0].googleTaskID
        r.items[rid] = nil
        g.edit(gid) { $0.notes = "important" }
        try await sync()
        XCTAssertEqual(r.byTitle("Keep me").first?.fields.notes, "important")
        XCTAssertFalse(g.tasks[gid]!.deleted)
    }

    func testPurgedGoogleTaskIsNoticedOnFullFetch() async throws {
        let rid = r.add("Ghost")
        try await sync()
        g.tasks[state.links[0].googleTaskID] = nil // gone without a "deleted" record

        try await sync() // incremental: can't tell yet
        XCTAssertNotNil(r.items[rid])

        clock.advance(7 * 3600)
        try await sync() // full fetch
        XCTAssertNil(r.items[rid])
    }

    func testMassDeleteGuardAbortsWithoutChanges() async throws {
        for i in 0..<20 { r.add("Item \(i)") }
        try await sync()
        for t in g.tasks.values { g.userDelete(t.id) }

        do {
            try await sync()
            XCTFail("expected massDelete")
        } catch SyncError.massDelete(let count, _) {
            XCTAssertEqual(count, 20)
        }
        XCTAssertEqual(r.items.count, 20, "nothing may be deleted when the guard trips")

        try await sync(allowMassDelete: true)
        XCTAssertEqual(r.items.count, 0)
    }

    // MARK: Repeating reminders

    func testRecurringCompletedInGoogleAdvancesReminder() async throws {
        let rid = r.add("Water plants", due: monday, rule: RecurrenceRule(frequency: .weekly))
        try await sync()
        let oldGid = state.links[0].googleTaskID
        XCTAssertEqual(g.tasks[oldGid]?.fields.notes, RecurringMarker.text)

        g.edit(oldGid) { $0.completed = true }
        let report = try await sync()

        XCTAssertEqual(report.advancedRecurring, 1)
        XCTAssertEqual(r.items[rid]?.item.fields.due, monday.adding(days: 7))
        XCTAssertEqual(r.items[rid]?.item.fields.completed, false)
        XCTAssertEqual(r.items[rid]?.item.fields.notes, "", "marker must never reach Reminders")
        XCTAssertEqual(r.byTitle("Water plants").filter(\.fields.completed).count, 1, "completed copy kept")

        XCTAssertEqual(g.tasks[oldGid]?.fields.completed, true, "old Google task stays as history")
        let next = g.live("Water plants").filter { !$0.fields.completed }
        XCTAssertEqual(next.count, 1)
        XCTAssertEqual(next.first?.fields.due, monday.adding(days: 7))

        let again = try await sync()
        XCTAssertEqual(again.changeCount, 0)
    }

    func testRecurringTickedInBothPlacesAdvancesOnce() async throws {
        let rid = r.add("Gym", due: monday, rule: RecurrenceRule(frequency: .weekly))
        try await sync()
        let gid = state.links[0].googleTaskID

        _ = try await r.completeOccurrence(id: rid) // ticked in Reminders
        g.edit(gid) { $0.completed = true }          // and in Google
        try await sync()

        XCTAssertEqual(r.items[rid]?.item.fields.due, monday.adding(days: 7), "must not skip a week")
        XCTAssertEqual(g.live("Gym").filter { !$0.fields.completed }.first?.fields.due, monday.adding(days: 7))
    }

    func testRecurringAdvancedInRemindersUpdatesGoogleDue() async throws {
        let rid = r.add("Bins", due: monday, rule: RecurrenceRule(frequency: .weekly))
        try await sync()
        let gid = state.links[0].googleTaskID
        _ = try await r.completeOccurrence(id: rid)
        try await sync()
        XCTAssertEqual(g.tasks[gid]?.fields.due, monday.adding(days: 7))
        XCTAssertEqual(g.tasks[gid]?.fields.completed, false)
    }

    // MARK: Lists

    func testNewListsAreCreatedAndPaired() async throws {
        r.lists.append(ListInfo(id: "r-groceries", title: "Groceries"))
        g.lists.append(ListInfo(id: "g-work", title: "Work"))
        r.add("Eggs", list: "r-groceries")
        try await sync()

        XCTAssertTrue(g.lists.contains { $0.title == "Groceries" })
        XCTAssertTrue(r.lists.contains { $0.title == "Work" })
        XCTAssertEqual(state.pairs.count, 3)
        let groceriesG = g.lists.first { $0.title == "Groceries" }!.id
        XCTAssertEqual(g.live("Eggs").first?.listID, groceriesG)
    }

    func testExcludedListIsNotSyncedOrMirrored() async throws {
        r.lists.append(ListInfo(id: "r-private", title: "Private"))
        g.lists.append(ListInfo(id: "g-private", title: "Private"))
        r.add("Secret", list: "r-private")
        try await sync(excluded: ["r-private"])
        XCTAssertTrue(g.live("Secret").isEmpty)
        XCTAssertEqual(r.lists.filter { $0.title == "Private" }.count, 1, "no second Reminders list created")
    }

    // MARK: List deletion

    func testDeletingGoogleListDeletesRemindersList() async throws {
        r.lists.append(ListInfo(id: "r-old", title: "Old", accountID: "icloud"))
        r.add("In old", list: "r-old")
        r.add("Keep me")
        try await sync()
        g.lists.removeAll { $0.title == "Old" }
        let report = try await sync()

        XCTAssertEqual(report.listsDeleted, 1)
        XCTAssertFalse(r.lists.contains { $0.id == "r-old" })
        XCTAssertTrue(r.byTitle("In old").isEmpty)
        XCTAssertEqual(r.byTitle("Keep me").count, 1)
        XCTAssertEqual(state.pairs.count, 1)
        XCTAssertTrue(state.links.allSatisfy { $0.reminderListID != "r-old" })
        let again = try await sync()
        XCTAssertEqual(again.changeCount, 0)
    }

    func testDeletingRemindersListDeletesGoogleList() async throws {
        r.lists.append(ListInfo(id: "r-work", title: "Work", accountID: "icloud"))
        r.add("Report", list: "r-work")
        try await sync()
        XCTAssertEqual(g.live("Report").count, 1)

        r.lists.removeAll { $0.id == "r-work" }
        r.items = r.items.filter { $0.value.item.listID != "r-work" }
        let report = try await sync()

        XCTAssertEqual(report.listsDeleted, 1)
        XCTAssertFalse(g.lists.contains { $0.title == "Work" })
        XCTAssertTrue(g.live("Report").isEmpty)
        XCTAssertTrue(report.warnings.isEmpty)
    }

    func testAllRemindersListsMissingDeletesNothingAndResumes() async throws {
        r.lists.append(ListInfo(id: "r-work", title: "Work", accountID: "icloud"))
        r.add("Report", list: "r-work")
        r.add("Milk")
        try await sync()
        let savedLists = r.lists

        r.lists = []  // e.g. iCloud mid-resync
        let report = try await sync()
        XCTAssertNil(report.error)
        XCTAssertEqual(report.changeCount, 0)
        XCTAssertFalse(report.warnings.isEmpty)
        XCTAssertEqual(g.lists.count, 2)
        XCTAssertEqual(g.live("Report").count, 1)
        XCTAssertEqual(g.live("Milk").count, 1)

        r.lists = savedLists
        g.edit(g.live("Milk")[0].id) { $0.title = "Oat milk" }
        try await sync()
        XCTAssertEqual(r.byTitle("Oat milk").count, 1)
        XCTAssertEqual(r.lists.count, 2, "no duplicate lists")
        XCTAssertEqual(g.lists.count, 2, "no duplicate lists")
    }

    func testAllGoogleListsMissingDeletesNothing() async throws {
        r.lists.append(ListInfo(id: "r-work", title: "Work", accountID: "icloud"))
        r.add("Report", list: "r-work")
        try await sync()
        let savedLists = g.lists

        g.lists = []
        let report = try await sync()
        XCTAssertNil(report.error)
        XCTAssertEqual(report.listsDeleted, 0)
        XCTAssertEqual(r.lists.count, 2)
        XCTAssertEqual(r.byTitle("Report").count, 1)

        g.lists = savedLists
        let after = try await sync()
        XCTAssertEqual(after.changeCount, 0)
    }

    func testRemovedAccountKeepsGoogleList() async throws {
        r.lists.append(ListInfo(id: "r-ex", title: "Exchange", accountID: "exchange"))
        r.accounts.insert("exchange")
        r.add("Work thing", list: "r-ex")
        try await sync()

        r.lists.removeAll { $0.id == "r-ex" }
        r.accounts.remove("exchange")
        let report = try await sync()
        XCTAssertEqual(report.listsDeleted, 0)
        XCTAssertEqual(g.live("Work thing").count, 1)
        XCTAssertFalse(report.warnings.isEmpty)
        try await sync()
        XCTAssertFalse(r.lists.contains { $0.title == "Exchange" }, "not recreated in another account")
    }

    func testListThatCantBeDeletedIsUnpairedNotRecreated() async throws {
        r.lists.append(ListInfo(id: "r-other", title: "Other", accountID: "icloud"))
        try await sync()
        // The list paired with Google's default list goes away; Google refuses to delete its default.
        r.lists.removeAll { $0.id == "r-default" }
        let report = try await sync()
        XCTAssertEqual(report.listsDeleted, 0)
        XCTAssertEqual(report.warnings.count, 1)
        XCTAssertTrue(g.lists.contains { $0.id == "g-default" })
        try await sync()
        XCTAssertFalse(r.lists.contains { $0.title == "My Tasks" }, "not recreated in Reminders")
    }

    func testTurningListOffDoesNotDeleteIt() async throws {
        r.lists.append(ListInfo(id: "r-work", title: "Work", accountID: "icloud"))
        r.add("Report", list: "r-work")
        try await sync()
        let report = try await sync(excluded: ["r-work"])
        XCTAssertEqual(report.listsDeleted, 0)
        XCTAssertTrue(g.lists.contains { $0.title == "Work" })
        XCTAssertEqual(g.live("Report").count, 1)
    }

    func testMoveBetweenListsInGoogleMovesReminder() async throws {
        r.lists.append(ListInfo(id: "r-work", title: "Work"))
        let rid = r.add("Report")
        try await sync()
        let workG = state.pairs.first { $0.reminderListID == "r-work" }!.googleListID

        // Google represents a cross-list move as delete + new task.
        g.userDelete(state.links[0].googleTaskID)
        g.add("Report", list: workG)
        try await sync()

        XCTAssertEqual(r.items[rid]?.item.listID, "r-work", "same reminder, moved, not recreated")
        XCTAssertEqual(r.byTitle("Report").count, 1)
    }

    func testMoveBetweenListsInRemindersRecreatesInGoogle() async throws {
        r.lists.append(ListInfo(id: "r-work", title: "Work"))
        let rid = r.add("Slides")
        try await sync()
        let oldGid = state.links[0].googleTaskID
        let workG = state.pairs.first { $0.reminderListID == "r-work" }!.googleListID

        _ = try await r.move(id: rid, toListID: "r-work")
        try await sync()

        XCTAssertTrue(g.tasks[oldGid]!.deleted)
        XCTAssertEqual(g.live("Slides").map(\.listID), [workG])
    }

    // MARK: Housekeeping

    func testCompletedItemsArePrunedAfter30Days() async throws {
        let rid = r.add("Done thing")
        try await sync()
        r.edit(rid) { $0.completed = true }
        try await sync()
        XCTAssertEqual(state.links.count, 1)
        clock.advance(31 * 86400)
        try await sync()
        XCTAssertTrue(state.links.isEmpty)
        let again = try await sync()
        XCTAssertEqual(again.changeCount, 0, "pruned items are not re-imported")
    }
}
