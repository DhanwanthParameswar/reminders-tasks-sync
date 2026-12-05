import Foundation

/// One two-way sync pass between Apple Reminders and Google Tasks.
///
/// How it decides what to do:
/// - Lists are paired (by default list, then by title); unpaired lists get a counterpart created.
/// - Each synced item has a `Link` holding the fields both sides had after the last sync (`base`).
///   A side "changed" if its fields differ from `base`. Changes are merged field by field; when both
///   sides changed the same field, the side modified most recently wins.
/// - A Google task completed for a repeating reminder advances the reminder to its next occurrence
///   and gives that occurrence a fresh Google task, leaving the completed one as history.
/// - Before deleting anything, the planned deletions are counted; too many aborts the run untouched.
/// - State is saved through `checkpoint` after every write, so a run that fails halfway never
///   forgets an item it already created (which would duplicate it next time).
public final class SyncEngine {
    private let reminders: RemindersBackend
    private let google: TasksBackend
    private let options: SyncOptions
    private let checkpoint: (SyncState) throws -> Void

    public private(set) var state: SyncState
    public private(set) var report: SyncReport

    private var pairByReminderList: [String: ListPair] = [:]
    private var pairByGoogleList: [String: ListPair] = [:]
    /// Reminders list IDs of pairs skipped this run because a whole side's lists went missing.
    private var heldPairs: Set<String> = []

    public init(reminders: RemindersBackend, google: TasksBackend, state: SyncState,
                options: SyncOptions = SyncOptions(), trigger: String = "manual",
                checkpoint: @escaping (SyncState) throws -> Void = { _ in }) {
        self.reminders = reminders
        self.google = google
        self.state = state
        self.options = options
        self.checkpoint = checkpoint
        self.report = SyncReport(trigger: trigger, started: options.now())
    }

    private enum Plan {
        case drop
        case deleteGoogle
        case deleteReminder(ReminderItem)
        case recreateReminder(GoogleTask)
        case recreateGoogle(ReminderItem)
        case movedInGoogle(ReminderItem, GoogleTask)
        case sync(ReminderItem, GoogleTask?)
    }

    @discardableResult
    public func run() async throws -> SyncReport {
        let fetchStart = options.now()
        try await reconcileLists()

        // --- Read Google ---
        let full: Bool = {
            guard state.lastGoogleFetch != nil, let lastFull = state.lastFullFetch else { return true }
            return fetchStart.timeIntervalSince(lastFull) >= options.fullFetchInterval
        }()
        report.fullFetch = full
        // Small overlap so clock differences between us and Google can't skip a change.
        let updatedMin = full ? nil : state.lastGoogleFetch!.addingTimeInterval(-300)
        var googleByID: [String: GoogleTask] = [:]
        for pair in pairByGoogleList.values {
            for task in try await google.tasks(listID: pair.googleListID, updatedMin: updatedMin) {
                googleByID[task.id] = normalizedGoogle(task)
            }
        }

        // --- Read Reminders ---
        var reminderByID: [String: ReminderItem] = [:]
        for r in try await reminders.incompleteReminders(listIDs: Set(pairByReminderList.keys)) {
            reminderByID[r.id] = normalizedReminder(r)
        }
        for link in state.links where reminderByID[link.reminderID] == nil {
            if let r = try await reminders.reminder(id: link.reminderID) {
                reminderByID[r.id] = normalizedReminder(r)
            }
        }

        // --- Plan existing links ---
        var plans: [(Link, Plan)] = []
        for link in state.links where !heldPairs.contains(link.reminderListID) {
            // A reminder moved into a list that isn't synced counts as gone.
            let r = reminderByID[link.reminderID].flatMap { pairByReminderList[$0.listID] != nil ? $0 : nil }
            var g: GoogleTask?
            var googleGone: Bool
            if let task = googleByID[link.googleTaskID] {
                googleGone = task.deleted || pairByGoogleList[task.listID] == nil
                g = googleGone ? nil : task
            } else {
                // Not returned: deleted if this was a full read, unchanged if it was incremental.
                googleGone = full
            }

            let plan: Plan
            switch (r, googleGone) {
            case (nil, true):
                plan = .drop
            case (nil, false):
                if let g, g.fields != link.base { plan = .recreateReminder(g) } else { plan = .deleteGoogle }
            case let (r?, true):
                if r.fields != link.base || r.listID != link.reminderListID {
                    plan = .recreateGoogle(r)
                } else {
                    plan = .deleteReminder(r)
                }
            case let (r?, false):
                plan = .sync(r, g)
            }
            plans.append((link, plan))
        }

        // --- New items ---
        let linkedGoogle = Set(state.links.map(\.googleTaskID))
        let linkedReminders = Set(state.links.map(\.reminderID))
        var newGoogle = googleByID.values
            .filter { !linkedGoogle.contains($0.id) && !$0.deleted && !$0.fields.completed
                && !$0.fields.title.isEmpty && pairByGoogleList[$0.listID] != nil }
            .sorted { $0.id < $1.id }
        var newReminders = reminderByID.values
            .filter { !linkedReminders.contains($0.id) && !$0.fields.completed && pairByReminderList[$0.listID] != nil }
            .sorted { $0.id < $1.id }

        // A task moved between lists in Google shows up as deleted in one list and new in another.
        // Pair those up so the reminder is moved instead of deleted and recreated (which would lose
        // its time, alarms, priority and so on).
        for i in plans.indices {
            guard case let .deleteReminder(r) = plans[i].1,
                  let j = newGoogle.firstIndex(where: { titleKey($0.fields.title) == titleKey(r.fields.title) })
            else { continue }
            plans[i].1 = .movedInGoogle(r, newGoogle.remove(at: j))
        }

        // --- Safety check before any writes to items ---
        let deletions = plans.filter {
            switch $0.1 { case .deleteGoogle, .deleteReminder: return true; default: return false }
        }.count
        let limit = max(options.massDeleteMinimum, Int(Double(state.links.count) * options.massDeleteFraction))
        if deletions > limit && !options.allowMassDelete {
            throw SyncError.massDelete(count: deletions, limit: limit)
        }

        // --- Apply ---
        for (link, plan) in plans {
            do {
                try await apply(plan, to: link)
            } catch GoogleAPIError.notFound {
                report.warnings.append("“\(link.base.title)” disappeared from Google mid-sync; it will be re-checked next time.")
                try replaceLink(link, with: nil)
            }
        }

        for g in newGoogle {
            guard let pair = pairByGoogleList[g.listID] else { continue }
            if let i = newReminders.firstIndex(where: {
                $0.listID == pair.reminderListID && titleKey($0.fields.title) == titleKey(g.fields.title)
            }) {
                // Same title on both sides with no link yet (typically the first run): join them.
                try await join(newReminders.remove(at: i), g)
            } else {
                let r = try await reminders.create(g.fields, listID: pair.reminderListID)
                report.createdInReminders += 1
                try addLink(Link(reminderID: r.id, googleTaskID: g.id, reminderListID: pair.reminderListID,
                                 googleListID: g.listID, base: g.fields, googleHasMarker: false))
            }
        }

        for r in newReminders {
            guard let pair = pairByReminderList[r.listID] else { continue }
            let t = try await createGoogleTask(for: r, listID: pair.googleListID)
            report.createdInGoogle += 1
            try addLink(link(r, t))
        }

        state.lastGoogleFetch = fetchStart
        if full { state.lastFullFetch = fetchStart }
        try checkpoint(state)
        report.finished = options.now()
        return report
    }

    // MARK: - Lists

    private func reconcileLists() async throws {
        let rLists = try await reminders.lists()
        let gLists = try await google.lists()
        let excluded = options.excludedReminderListIDs
        let rIDs = Set(rLists.map(\.id))
        let gIDs = Set(gLists.map(\.id))
        let firstRun = state.pairs.isEmpty && state.lastFullFetch == nil

        let accounts = try await reminders.accountIDs()
        let rByID = Dictionary(rLists.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })

        // A list deleted on one side is deleted on the other, except when the disappearance looks
        // like an account or sync problem rather than the user deleting it:
        // - every synced list is missing from that side at once (e.g. iCloud mid-resync): leave the
        //   pairs alone and skip them this run, so they resume when the lists come back;
        // - the Reminders account the list was in is no longer on the device: unpair, keep the Google list.
        let active = state.pairs.filter { !excluded.contains($0.reminderListID) }
        let allRemindersGone = !active.isEmpty && active.allSatisfy { !rIDs.contains($0.reminderListID) }
        let allGoogleGone = !active.isEmpty && active.allSatisfy { !gIDs.contains($0.googleListID) }
        heldPairs = []

        var kept: [ListPair] = []
        var deletedLists = Set<String>()
        for var pair in state.pairs {
            let rAlive = rIDs.contains(pair.reminderListID)
            let gAlive = gIDs.contains(pair.googleListID)
            let excludedNow = excluded.contains(pair.reminderListID)

            if rAlive && gAlive && !excludedNow {
                if let account = rByID[pair.reminderListID]?.accountID { pair.reminderAccountID = account }
                kept.append(pair)
                continue
            }

            if !excludedNow && !rAlive && gAlive {
                let accountGone = pair.reminderAccountID.map { !accounts.contains($0) } ?? false
                if allRemindersGone && !accountGone {
                    report.warnings.append("All Reminders lists are missing, so nothing was deleted. Lists will resume syncing when they reappear.")
                    heldPairs.insert(pair.reminderListID)
                    kept.append(pair)
                    continue
                }
                if accountGone {
                    report.warnings.append("The account holding “\(pair.title)” was removed from this device; its Google list was kept.")
                    state.detachedGoogleListIDs.insert(pair.googleListID)
                } else {
                    do {
                        try await google.deleteList(id: pair.googleListID)
                        deletedLists.insert(pair.googleListID)
                        report.listsDeleted += 1
                    } catch {
                        report.warnings.append("Couldn't delete Google list “\(pair.title)”: \(error.localizedDescription)")
                        state.detachedGoogleListIDs.insert(pair.googleListID)
                    }
                }
            } else if !excludedNow && rAlive && !gAlive {
                if allGoogleGone {
                    report.warnings.append("All Google Tasks lists are missing, so nothing was deleted. Lists will resume syncing when they reappear.")
                    heldPairs.insert(pair.reminderListID)
                    kept.append(pair)
                    continue
                }
                do {
                    try await reminders.deleteList(id: pair.reminderListID)
                    deletedLists.insert(pair.reminderListID)
                    report.listsDeleted += 1
                } catch {
                    report.warnings.append("Couldn't delete Reminders list “\(pair.title)”: \(error.localizedDescription)")
                    state.detachedReminderListIDs.insert(pair.reminderListID)
                }
            }
            state.links.removeAll { $0.reminderListID == pair.reminderListID || $0.googleListID == pair.googleListID }
        }
        state.pairs = kept
        // Warn once, not once per list.
        var seen = Set<String>()
        report.warnings = report.warnings.filter { seen.insert($0).inserted }

        let pairedR = Set(state.pairs.map(\.reminderListID))
        let pairedG = Set(state.pairs.map(\.googleListID))
        var freeR = rLists.filter {
            !deletedLists.contains($0.id) && !pairedR.contains($0.id) && !excluded.contains($0.id) && !state.detachedReminderListIDs.contains($0.id)
        }
        var freeG = gLists.filter { !deletedLists.contains($0.id) && !pairedG.contains($0.id) && !state.detachedGoogleListIDs.contains($0.id) }

        func pair(_ r: ListInfo, _ g: ListInfo) {
            state.pairs.append(ListPair(reminderListID: r.id, googleListID: g.id, title: r.title, reminderAccountID: r.accountID))
            freeR.removeAll { $0.id == r.id }
            freeG.removeAll { $0.id == g.id }
        }

        // First run: the default lists ("Reminders" ↔ "My Tasks") belong together whatever their names.
        if firstRun, let rDefault = try await reminders.defaultListID(),
           let r = freeR.first(where: { $0.id == rDefault }) {
            let gDefault = try await google.defaultListID()
            if let g = freeG.first(where: { $0.id == gDefault }) { pair(r, g) }
        }

        for r in freeR {
            if let g = freeG.first(where: { titleKey($0.title) == titleKey(r.title) }) { pair(r, g) }
        }

        for r in freeR {
            let g = try await google.createList(title: r.title)
            report.listsCreated += 1
            pair(r, g)
        }

        // Don't recreate a Google list in Reminders if the user excluded the Reminders list of that name.
        let excludedTitles = Set(rLists.filter { excluded.contains($0.id) }.map { titleKey($0.title) })
        for g in freeG where !excludedTitles.contains(titleKey(g.title)) {
            let r = try await reminders.createList(title: g.title)
            report.listsCreated += 1
            pair(r, g)
        }

        let live = state.pairs.filter { !heldPairs.contains($0.reminderListID) }
        pairByReminderList = Dictionary(live.map { ($0.reminderListID, $0) }, uniquingKeysWith: { a, _ in a })
        pairByGoogleList = Dictionary(live.map { ($0.googleListID, $0) }, uniquingKeysWith: { a, _ in a })
        try checkpoint(state)
    }

    // MARK: - Applying plans

    private func apply(_ plan: Plan, to link: Link) async throws {
        switch plan {
        case .drop:
            try replaceLink(link, with: nil)

        case .deleteGoogle:
            try await google.delete(taskID: link.googleTaskID, listID: link.googleListID)
            report.deletedGoogle += 1
            try replaceLink(link, with: nil)

        case let .deleteReminder(r):
            try await reminders.delete(id: r.id)
            report.deletedReminders += 1
            try replaceLink(link, with: nil)

        case let .recreateReminder(g):
            // Deleted in Reminders but edited in Google since: the edit wins, unless it's just done.
            guard !g.fields.completed, let pair = pairByGoogleList[g.listID] else {
                try replaceLink(link, with: nil)
                return
            }
            let r = try await reminders.create(g.fields, listID: pair.reminderListID)
            report.createdInReminders += 1
            var new = link
            new.reminderID = r.id
            new.reminderListID = pair.reminderListID
            new.base = g.fields
            new.googleHasMarker = false
            try replaceLink(link, with: new)

        case let .recreateGoogle(r):
            guard !r.fields.completed, let pair = pairByReminderList[r.listID] else {
                try replaceLink(link, with: nil)
                return
            }
            let t = try await createGoogleTask(for: r, listID: pair.googleListID)
            report.createdInGoogle += 1
            try replaceLink(link, with: self.link(r, t))

        case let .movedInGoogle(r, g):
            var r = r
            guard let pair = pairByGoogleList[g.listID] else { return }
            if r.listID != pair.reminderListID {
                r = normalizedReminder(try await reminders.move(id: r.id, toListID: pair.reminderListID))
                report.updatedReminders += 1
            }
            var moved = link
            moved.googleTaskID = g.id
            moved.googleListID = g.listID
            moved.reminderListID = pair.reminderListID
            // The new Google task has no marker yet even if the old one did.
            moved.googleHasMarker = false
            try replaceLink(link, with: moved)
            try await sync(moved, r, g)

        case let .sync(r, g):
            try await sync(link, r, g)
        }
    }

    private func sync(_ original: Link, _ reminder: ReminderItem, _ g: GoogleTask?) async throws {
        var link = original
        var r = reminder
        let gFields = g?.fields ?? link.base
        let reminderWins = (r.modified ?? .distantPast) >= (g?.updated ?? .distantPast)

        if let g, g.listID != link.googleListID, let pair = pairByGoogleList[g.listID] {
            // Moved to another list in Google, keeping its ID.
            if r.listID != pair.reminderListID {
                r = normalizedReminder(try await reminders.move(id: r.id, toListID: pair.reminderListID))
                report.updatedReminders += 1
            }
            link.googleListID = g.listID
            link.reminderListID = pair.reminderListID
        } else if r.listID != link.reminderListID, let pair = pairByReminderList[r.listID] {
            // Moved to another list in Reminders. Google Tasks can't move a task between lists,
            // so recreate it there and delete the old one.
            if pair.googleListID != link.googleListID {
                let merged = merge(link.base, r.fields, gFields, reminderWins: reminderWins)
                if merged != r.fields {
                    r = normalizedReminder(try await reminders.update(id: r.id, fields: merged))
                }
                let t = try await createGoogleTask(for: r, listID: pair.googleListID)
                try replaceLink(original, with: self.link(r, t))
                try await google.delete(taskID: original.googleTaskID, listID: original.googleListID)
                report.updatedGoogle += 1
                return
            }
            link.reminderListID = r.listID
        }

        // Ticked off in Google, and the reminder repeats.
        if gFields.completed && !link.base.completed && !r.fields.completed && r.isRecurring {
            var current = r
            if r.fields.due == link.base.due {
                // Reminders hasn't moved on to the next occurrence yet, so do that now.
                if let advanced = try await reminders.completeOccurrence(id: r.id) {
                    current = normalizedReminder(advanced)
                    report.advancedRecurring += 1
                } else if let ended = try await reminders.reminder(id: r.id) {
                    current = normalizedReminder(ended)
                }
            }
            // Otherwise the reminder was already moved on (ticked in Reminders too); don't skip another.
            if !current.fields.completed {
                // The completed Google task stays as history; the next occurrence gets a new one.
                let t = try await createGoogleTask(for: current, listID: link.googleListID)
                report.createdInGoogle += 1
                try replaceLink(original, with: self.link(current, t))
                return
            }
            r = current
        }

        let merged = merge(link.base, r.fields, gFields, reminderWins: reminderWins)
        if merged != r.fields {
            r = normalizedReminder(try await reminders.update(id: r.id, fields: merged))
            report.updatedReminders += 1
        }
        if merged != gFields || r.isRecurring != link.googleHasMarker {
            _ = try await google.update(taskID: link.googleTaskID, listID: link.googleListID,
                                        fields: googleFields(merged, recurring: r.isRecurring))
            report.updatedGoogle += 1
            link.googleHasMarker = r.isRecurring
        }
        link.base = merged

        if merged.completed {
            let now = options.now()
            let since = link.completedSince ?? now
            if now.timeIntervalSince(since) >= options.pruneCompletedAfter {
                try replaceLink(original, with: nil)
                return
            }
            link.completedSince = since
        } else {
            link.completedSince = nil
        }
        if link != original { try replaceLink(original, with: link) }
    }

    /// Links an unlinked reminder and Google task that share a title. Reminders is the primary app,
    /// so its fields win, except that empty notes or a missing due date are filled in from Google.
    private func join(_ reminder: ReminderItem, _ g: GoogleTask) async throws {
        var r = reminder
        var merged = r.fields
        if merged.due == nil { merged.due = g.fields.due }
        if merged.notes.isEmpty { merged.notes = g.fields.notes }
        if merged != r.fields {
            r = normalizedReminder(try await reminders.update(id: r.id, fields: merged))
            report.updatedReminders += 1
        }
        if merged != g.fields || r.isRecurring {
            _ = try await google.update(taskID: g.id, listID: g.listID,
                                        fields: googleFields(merged, recurring: r.isRecurring))
            report.updatedGoogle += 1
        }
        try addLink(Link(reminderID: r.id, googleTaskID: g.id, reminderListID: r.listID, googleListID: g.listID,
                         base: merged, googleHasMarker: r.isRecurring))
    }

    // MARK: - Helpers

    private func merge(_ base: TaskFields, _ r: TaskFields, _ g: TaskFields, reminderWins: Bool) -> TaskFields {
        func pick<T: Equatable>(_ b: T, _ r: T, _ g: T) -> T {
            if r == g { return r }
            if r == b { return g }
            if g == b { return r }
            return reminderWins ? r : g
        }
        return TaskFields(title: pick(base.title, r.title, g.title),
                          notes: pick(base.notes, r.notes, g.notes),
                          completed: pick(base.completed, r.completed, g.completed),
                          due: pick(base.due, r.due, g.due))
    }

    private func createGoogleTask(for r: ReminderItem, listID: String) async throws -> GoogleTask {
        try await google.create(googleFields(r.fields, recurring: r.isRecurring), listID: listID)
    }

    private func googleFields(_ f: TaskFields, recurring: Bool) -> TaskFields {
        var f = f
        if recurring { f.notes = RecurringMarker.add(to: f.notes) }
        return f
    }

    private func link(_ r: ReminderItem, _ t: GoogleTask) -> Link {
        Link(reminderID: r.id, googleTaskID: t.id, reminderListID: r.listID, googleListID: t.listID,
             base: r.fields, googleHasMarker: r.isRecurring,
             completedSince: r.fields.completed ? options.now() : nil)
    }

    private func normalizedReminder(_ r: ReminderItem) -> ReminderItem {
        var r = r
        r.fields = r.fields.normalized
        return r
    }

    private func normalizedGoogle(_ t: GoogleTask) -> GoogleTask {
        var t = t
        t.fields.notes = RecurringMarker.strip(t.fields.notes.trimmingCharacters(in: .whitespacesAndNewlines)).notes
        t.fields = t.fields.normalized
        return t
    }

    private func titleKey(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private func replaceLink(_ old: Link, with new: Link?) throws {
        if let i = state.links.firstIndex(where: { $0.reminderID == old.reminderID && $0.googleTaskID == old.googleTaskID }) {
            if let new { state.links[i] = new } else { state.links.remove(at: i) }
        } else if let new {
            state.links.append(new)
        }
        try checkpoint(state)
    }

    private func addLink(_ link: Link) throws {
        state.links.append(link)
        try checkpoint(state)
    }
}
