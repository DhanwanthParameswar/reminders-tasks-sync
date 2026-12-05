import AppIntents
import SyncCore

/// The action Shortcuts automations call ("When Reminders is closed → Sync Reminders with Google Tasks").
/// Runs in the background without opening the app.
struct SyncNowIntent: AppIntent {
    static let title: LocalizedStringResource = "Sync Reminders with Google Tasks"
    static let description = IntentDescription("Two-way sync between Apple Reminders and Google Tasks.")
    static let openAppWhenRun = false

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let report = await SyncService.shared.sync(trigger: "shortcut")
        return .result(value: report.summary)
    }
}

struct TasksSyncShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: SyncNowIntent(),
            phrases: ["Sync \(.applicationName)", "Sync tasks with \(.applicationName)"],
            shortTitle: "Sync Now",
            systemImageName: "arrow.triangle.2.circlepath"
        )
    }
}
