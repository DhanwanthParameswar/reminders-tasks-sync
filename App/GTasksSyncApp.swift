import AuthenticationServices
import BackgroundTasks
import EventKit
import SwiftUI
import SyncCore

@main
struct GTasksSyncApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(model)
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active: Task { await model.sync(trigger: "app opened") }
            case .background: BackgroundRefresh.schedule()
            default: break
            }
        }
        // Opportunistic: iOS decides when (if ever) this runs. Shortcuts automations are the main trigger.
        .backgroundTask(.appRefresh(BackgroundRefresh.identifier)) {
            BackgroundRefresh.schedule()
            await SyncService.shared.sync(trigger: "background refresh")
        }
    }
}

enum BackgroundRefresh {
    /// Must match BGTaskSchedulerPermittedIdentifiers in Info.plist.
    static let identifier = "sync.refresh"

    static func schedule() {
        let request = BGAppRefreshTaskRequest(identifier: identifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }
}

@MainActor @Observable
final class AppModel {
    var isSyncing = false
    var history: [SyncReport] = []
    var googleSignedIn = GoogleAuth.shared.isSignedIn
    var remindersAuthorized = EventKitReminders.isAuthorized
    var lists: [ListInfo] = []
    var excluded: Set<String> = SyncService.shared.excludedListIDs
    var message: String?

    let config = GoogleAuth.Config.fromMainBundle()
    private var storeObserver: NSObjectProtocol?

    init() {
        Task { await refresh() }
        // While the app is open, sync shortly after Reminders changes (debounced).
        storeObserver = NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.scheduleSyncAfterChange() }
        }
    }

    private var pendingChangeSync: Task<Void, Never>?

    private func scheduleSyncAfterChange() {
        guard !isSyncing else { return }
        pendingChangeSync?.cancel()
        pendingChangeSync = Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            await sync(trigger: "reminders changed")
        }
    }

    func refresh() async {
        googleSignedIn = GoogleAuth.shared.isSignedIn
        remindersAuthorized = EventKitReminders.isAuthorized
        excluded = SyncService.shared.excludedListIDs
        if remindersAuthorized { lists = (try? await EventKitReminders().lists()) ?? [] }
        history = await SyncService.shared.history()
    }

    func sync(trigger: String, allowMassDelete: Bool = false) async {
        guard googleSignedIn, remindersAuthorized, !isSyncing else { return }
        isSyncing = true
        await SyncService.shared.sync(trigger: trigger, allowMassDelete: allowMassDelete)
        isSyncing = false
        await refresh()
    }

    func requestReminders() async {
        do {
            _ = try await EventKitReminders.requestAccess()
        } catch {
            message = error.localizedDescription
        }
        await refresh()
    }

    func signIn(using session: WebAuthenticationSession) async {
        guard let config else {
            message = GoogleAuth.AuthError.notConfigured.localizedDescription
            return
        }
        do {
            let request = await GoogleAuth.shared.makeAuthRequest(config: config)
            let callback = try await session.authenticate(using: request.url, callbackURLScheme: request.callbackScheme)
            try await GoogleAuth.shared.completeSignIn(callback: callback, request: request, config: config)
            await refresh()
            await sync(trigger: "signed in")
        } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
            // User closed the sheet.
        } catch {
            message = error.localizedDescription
        }
    }

    func signOut() async {
        await GoogleAuth.shared.signOut()
        await refresh()
    }

    func setList(_ id: String, enabled: Bool) async {
        await SyncService.shared.setList(id, enabled: enabled)
        await refresh()
    }

    func resetPairings() async {
        await SyncService.shared.resetState()
        await sync(trigger: "reset")
    }
}

