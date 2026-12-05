import Foundation

/// Runs syncs for the app: one at a time (overlapping triggers share the run in progress),
/// with state and a short history saved under Application Support.
public actor SyncService {
    public static let shared = SyncService()

    private var running: Task<SyncReport, Never>?
    private let directory: URL
    private let defaults = UserDefaults.standard

    public init(directory: URL? = nil) {
        let base = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("GTasksSync", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        self.directory = base
    }

    private var stateURL: URL { directory.appendingPathComponent("state.json") }
    private var historyURL: URL { directory.appendingPathComponent("history.json") }

    // MARK: Settings

    public nonisolated var excludedListIDs: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: "excludedReminderListIDs") ?? []) }
    }

    /// Turns syncing of a Reminders list on or off. Turning it on also clears a "detached" mark
    /// left when its Google counterpart was deleted, so it gets paired again.
    public func setList(_ id: String, enabled: Bool) {
        var ids = excludedListIDs
        if enabled { ids.remove(id) } else { ids.insert(id) }
        defaults.set(Array(ids), forKey: "excludedReminderListIDs")
        if enabled, var state = loadState(), state.detachedReminderListIDs.remove(id) != nil {
            try? save(state)
        }
    }

    // MARK: Running

    /// Syncs now, or joins the sync already running. Never throws; failures are in the report.
    @discardableResult
    public func sync(trigger: String, allowMassDelete: Bool = false) async -> SyncReport {
        if let running { return await running.value }
        let task = Task { await self.perform(trigger: trigger, allowMassDelete: allowMassDelete) }
        running = task
        let report = await task.value
        running = nil
        return report
    }

    private func perform(trigger: String, allowMassDelete: Bool) async -> SyncReport {
        var options = SyncOptions()
        options.excludedReminderListIDs = excludedListIDs
        options.allowMassDelete = allowMassDelete
        var report = SyncReport(trigger: trigger, started: Date())

        do {
            guard EventKitReminders.isAuthorized else { throw SyncError.remindersAccessDenied }
            guard let config = GoogleAuth.Config.fromMainBundle() else { throw GoogleAuth.AuthError.notConfigured }
            guard GoogleAuth.shared.isSignedIn else { throw SyncError.notSignedIn }

            let google = GoogleTasksClient { force in
                try await GoogleAuth.shared.accessToken(config: config, forceRefresh: force)
            }
            let engine = SyncEngine(reminders: EventKitReminders(), google: google,
                                    state: loadState() ?? SyncState(), options: options, trigger: trigger,
                                    checkpoint: { [directory] state in try Self.write(state, to: directory.appendingPathComponent("state.json")) })
            do {
                report = try await engine.run()
            } catch {
                report = engine.report
                throw error
            }
        } catch {
            report.error = error.localizedDescription
        }
        report.finished = Date()
        appendHistory(report)
        return report
    }

    // MARK: History

    public func history() -> [SyncReport] {
        guard let data = try? Data(contentsOf: historyURL) else { return [] }
        return (try? Self.decoder.decode([SyncReport].self, from: data)) ?? []
    }

    private func appendHistory(_ report: SyncReport) {
        var all = history()
        all.insert(report, at: 0)
        if all.count > 30 { all.removeLast(all.count - 30) }
        try? Self.write(all, to: historyURL)
    }

    /// Forgets all pairings and links. The next sync pairs lists and items again by title,
    /// so nothing is duplicated as long as titles match.
    public func resetState() {
        try? FileManager.default.removeItem(at: stateURL)
    }

    // MARK: Files

    public func loadState() -> SyncState? {
        guard let data = try? Data(contentsOf: stateURL) else { return nil }
        return try? Self.decoder.decode(SyncState.self, from: data)
    }

    private func save(_ state: SyncState) throws {
        try Self.write(state, to: stateURL)
    }

    private static func write<T: Encodable>(_ value: T, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS)
        // Readable in the background after the first unlock, like the Keychain item.
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        try encoder.encode(value).write(to: url, options: options)
    }

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}
