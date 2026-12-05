import AuthenticationServices
import SwiftUI
import SyncCore

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.webAuthenticationSession) private var webAuth
    @State private var confirmReset = false

    var body: some View {
        NavigationStack {
            Form {
                setupSection
                if model.googleSignedIn && model.remindersAuthorized {
                    syncSection
                    listsSection
                    historySection
                    advancedSection
                }
            }
            .navigationTitle("Tasks Sync")
            .refreshable { await model.sync(trigger: "pull to refresh") }
            .alert("Error", isPresented: .constant(model.message != nil)) {
                Button("OK") { model.message = nil }
            } message: {
                Text(model.message ?? "")
            }
        }
    }

    private var setupSection: some View {
        Section("Accounts") {
            if model.remindersAuthorized {
                Label("Reminders access granted", systemImage: "checkmark.circle.fill")
            } else {
                Button("Allow Reminders Access") { Task { await model.requestReminders() } }
            }

            if model.config == nil {
                Label("Set GOOGLE_CLIENT_ID in Config.xcconfig", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            } else if model.googleSignedIn {
                HStack {
                    Label("Signed in to Google", systemImage: "checkmark.circle.fill")
                    Spacer()
                    Button("Sign Out", role: .destructive) { Task { await model.signOut() } }
                        .buttonStyle(.borderless)
                }
            } else {
                Button("Sign in with Google") { Task { await model.signIn(using: webAuth) } }
            }
        }
    }

    private var syncSection: some View {
        Section {
            Button {
                Task { await model.sync(trigger: "manual") }
            } label: {
                HStack {
                    Label("Sync Now", systemImage: "arrow.triangle.2.circlepath")
                    Spacer()
                    if model.isSyncing { ProgressView() }
                }
            }
            .disabled(model.isSyncing)

            if let last = model.history.first {
                VStack(alignment: .leading, spacing: 4) {
                    Text(last.summary)
                        .foregroundStyle(last.error == nil ? Color.primary : Color.red)
                    Text("\(last.started.formatted(.relative(presentation: .named))) · \(last.trigger)")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if case .some(let error) = last.error, error.contains("would delete") {
                    Button("Allow these deletions and sync", role: .destructive) {
                        Task { await model.sync(trigger: "manual (deletions allowed)", allowMassDelete: true) }
                    }
                }
            }
        } footer: {
            Text("Set up Shortcuts automations (see README) so this runs when you leave Reminders.")
        }
    }

    private var listsSection: some View {
        Section {
            ForEach(model.lists, id: \.id) { list in
                Toggle(list.title, isOn: Binding(
                    get: { !model.excluded.contains(list.id) },
                    set: { on in Task { await model.setList(list.id, enabled: on) } }
                ))
            }
        } header: {
            Text("Reminders lists")
        } footer: {
            Text("Each synced list gets a Google Tasks list with the same name. The default Reminders list pairs with \"My Tasks\".")
        }
    }

    private var historySection: some View {
        Section("Recent syncs") {
            ForEach(Array(model.history.prefix(10).enumerated()), id: \.offset) { _, report in
                VStack(alignment: .leading, spacing: 2) {
                    Text(report.summary)
                        .font(.subheadline)
                        .foregroundStyle(report.error == nil ? Color.primary : Color.red)
                    Text("\(report.started.formatted(date: .abbreviated, time: .shortened)) · \(report.trigger)")
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(report.warnings, id: \.self) { w in
                        Text(w).font(.caption).foregroundStyle(.orange)
                    }
                }
            }
        }
    }

    private var advancedSection: some View {
        Section {
            Button("Reset pairings", role: .destructive) { confirmReset = true }
                .confirmationDialog("Forget all pairings?", isPresented: $confirmReset, titleVisibility: .visible) {
                    Button("Reset and sync", role: .destructive) { Task { await model.resetPairings() } }
                } message: {
                    Text("Lists and tasks are matched again by name. Nothing is deleted, but items whose titles differ between the two apps may be duplicated.")
                }
        } footer: {
            Text("Only needed if the sync gets confused, e.g. after restoring a backup.")
        }
    }
}
