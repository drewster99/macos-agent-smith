import SwiftUI
import AppKit
import AgentSmithKit
import os

nonisolated private let stopLogger = Logger(subsystem: "com.agentsmith", category: "Stop")

/// App delegate whose sole job is to drain persistence on quit. SwiftUI's `App` has no
/// termination hook, so without this a normal Cmd-Q skips `SessionManager.flushAll()` and
/// loses debounced channel-log writes, buffered usage records, and dirty memory retrieval
/// stats. `applicationShouldTerminate` defers termination until the async flush completes.
final class AppLifecycleDelegate: NSObject, NSApplicationDelegate {
    /// Set once by `AgentSmithApp.init`. Runs the cross-session persistence drain on quit.
    @MainActor static var flushHandler: (@MainActor () async -> Void)?

    func applicationWillFinishLaunching(_ notification: Notification) {
        // A capability-eval launch is headless: keep it out of the Dock and off screen. This hook
        // fires BEFORE the SwiftUI WindowGroup creates its window, so `.prohibited` stops the
        // window from ever appearing — setting it later (in didFinishLaunching, where the probe
        // starts) is too late, which is why the GUI was flashing up.
        guard CapabilityEvalRunner.isRequested else { return }
        NSApp.setActivationPolicy(.prohibited)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // A capability-eval launch takes over the process: it runs headless and exits without
        // ever handing control back. Started here rather than from App.init because the probe is
        // async and init is not — blocking the main actor there to await MainActor-isolated work
        // would deadlock. Auto-start is separately suppressed in MainView so no real agent runs
        // alongside the probe.
        guard CapabilityEvalRunner.isRequested else { return }
        // Belt-and-suspenders: close any window SwiftUI may have instantiated before the policy
        // took effect, so nothing lingers on screen while the probe runs its network calls.
        for window in NSApp.windows { window.close() }
        Task { @MainActor in
            await CapabilityEvalRunner.runAndExit()
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let handler = AppLifecycleDelegate.flushHandler else { return .terminateNow }
        // Defer the actual quit until the async flush finishes, then signal AppKit to proceed.
        Task { @MainActor in
            await handler()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

@main
struct AgentSmithApp: App {
    @State private var shared: SharedAppState
    @State private var sessionManager: SessionManager
    @NSApplicationDelegateAdaptor(AppLifecycleDelegate.self) private var appDelegate
    @Environment(\.openWindow) private var openWindow

    init() {
        let sharedState = SharedAppState()
        _shared = State(initialValue: sharedState)
        let manager = SessionManager(shared: sharedState)
        _sessionManager = State(initialValue: manager)
        // Capture the SessionManager reference (a class, so this stays valid after @State
        // wrapping) for the quit-time flush. Set here in init so the handler exists before
        // any window appears and the user could quit.
        AppLifecycleDelegate.flushHandler = { [manager] in
            await manager.flushAll()
        }
        // Before launch completes, so a click on a task notification that launched the app is seen.
        sharedState.taskNotifications.install()
        // Enable native NSWindow tabbing so multiple session windows auto-tab (and can be
        // dragged out to detach).
        NSWindow.allowsAutomaticWindowTabbing = true
    }

    var body: some Scene {
        WindowGroup(id: "app-main") {
            SessionScene(shared: shared, sessionManager: sessionManager)
                .frame(minWidth: 900, minHeight: 600)
                .migrationOverlay(shared)
        }
        // A capability-eval launch is headless. `.prohibited` alone doesn't stop it — SwiftUI's
        // WindowGroup opens its window at launch regardless — so suppress the launch window here,
        // which is the actual lever (macOS 15+). `.automatic` is the normal behavior.
        .defaultLaunchBehavior(CapabilityEvalRunner.isRequested ? .suppressed : .automatic)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Create Task\u{2026}") {
                    if let id = shared.focusedSessionID {
                        shared.createTaskRequestID = id
                    }
                }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(shared.focusedSessionID == nil)

                Button("New Session") {
                    let focused = shared.focusedSessionID
                    Task {
                        let session = await sessionManager.createSession(templateSessionID: focused)
                        // Give the next SessionScene to appear a hint about which session to show.
                        pendingNewSessionIDs.append(session.id)
                        openWindow(id: "app-main")
                    }
                }
                .keyboardShortcut("n", modifiers: [.command, .shift])

                Button("Rename Session\u{2026}") {
                    if let id = shared.focusedSessionID {
                        shared.renameSessionRequestID = id
                    }
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(shared.focusedSessionID == nil)

                Button("Delete Session\u{2026}", role: .destructive) {
                    if let id = shared.focusedSessionID {
                        shared.deleteSessionRequestID = id
                    }
                }
                .disabled(shared.focusedSessionID == nil)
            }
            CommandMenu("Session") {
                // Every session shows up here. Clicking switches focus to its open window
                // (if any), or stashes the id and opens a fresh window so the next
                // `SessionScene.bootstrapIfNeeded` adopts it. Window-close is now a UI-only
                // operation — sessions are never deleted from this menu (or anywhere in the
                // app's current build). Per ROADMAP: deletion will return as an explicit
                // "Manage Sessions" sheet later, separate from window lifecycle.
                ForEach(sessionManager.sessions, id: \.id) { session in
                    Button(action: {
                        showOrOpenSession(id: session.id)
                    }, label: {
                        if session.id == shared.focusedSessionID {
                            Label(session.name, systemImage: "checkmark")
                        } else {
                            Text(session.name)
                        }
                    })
                }
                if sessionManager.sessions.isEmpty {
                    Text("No sessions").disabled(true)
                }
                Divider()
                Button("Orchestration Overrides…") {
                    shared.sessionOverridesRequestID = shared.focusedSessionID
                }
                .disabled(shared.focusedSessionID == nil)
            }
            CommandGroup(after: .appInfo) {
                Button("Emergency Stop") {
                    stopLogger.notice("UI.menu EmergencyStop clicked → dispatching sessionManager.stopAll")
                    Task {
                        stopLogger.notice("UI.menu EmergencyStop Task body running")
                        await sessionManager.stopAll()
                        stopLogger.notice("UI.menu EmergencyStop Task body returned")
                    }
                }
                .keyboardShortcut("k", modifiers: [.command, .shift])
                .disabled(!sessionManager.isAnyRunning)
            }
            CommandGroup(after: .sidebar) {
                Button("Memory Browser") {
                    openWindow(id: "memory-browser")
                }
                .keyboardShortcut("m", modifiers: [.command, .option])

                Button("Spending Dashboard") {
                    openWindow(id: "spending-dashboard")
                }
                .keyboardShortcut("4", modifiers: .command)

                Button("Model Metadata") {
                    openWindow(id: "model-metadata")
                }
                .keyboardShortcut("5", modifiers: .command)

                Button("Timers") {
                    if let id = shared.focusedSessionID {
                        openWindow(id: "timers", value: id)
                    } else if let first = sessionManager.sessions.first {
                        openWindow(id: "timers", value: first.id)
                    }
                }
                .keyboardShortcut("t", modifiers: [.command, .option])
                .disabled(sessionManager.sessions.isEmpty)

                Button("Library") {
                    if let id = shared.focusedSessionID ?? sessionManager.sessions.first?.id {
                        openWindow(id: "library", value: id)
                    }
                }
                .keyboardShortcut("l", modifiers: [.command, .option])
                .disabled(sessionManager.sessions.isEmpty)

                Divider()

                Toggle(
                    "Show Timer Activity in Transcript",
                    isOn: Bindable(shared).showTimerActivityInTranscript
                )

                #if DEBUG
                Button("Run Transcript Scroll Benchmark") {
                    if let id = shared.focusedSessionID {
                        shared.transcriptScrollBenchmarkRequest = TranscriptScrollBenchmarkRequest(sessionID: id)
                    }
                }
                .disabled(shared.focusedSessionID == nil)
                #endif

                Toggle(
                    "Capture Compaction Diffs (Debug)",
                    isOn: Bindable(shared).captureCompactionDiffs
                )

                Button("Compaction Diffs\u{2026}") {
                    if let id = shared.focusedSessionID ?? sessionManager.sessions.first?.id {
                        openWindow(id: "compaction-diff", value: id)
                    }
                }
                .disabled(sessionManager.sessions.isEmpty)

                Button("Compact Smith Now & Show Diff") {
                    guard let id = shared.focusedSessionID ?? sessionManager.sessions.first?.id,
                          let vm = sessionManager.viewModel(for: id) else { return }
                    Task { @MainActor in
                        await vm.forceCompactForDebug()
                        openWindow(id: "compaction-diff", value: id)
                    }
                }
                .disabled(!sessionManager.isAnyRunning)
            }
        }

        WindowGroup("Agent Inspector", for: AgentInspectorTarget.self) { $target in
            if let target, let vm = sessionManager.viewModel(for: target.sessionID) {
                AgentInspectorWindow(viewModel: vm, role: target.role)
            } else {
                ContentUnavailableView(
                    "Agent Inspector Unavailable",
                    systemImage: "questionmark.circle",
                    description: Text("The session for this inspector is no longer open.")
                )
            }
        }
        .defaultSize(width: 800, height: 700)

        WindowGroup("Task Panel", for: TaskOverlayPanelTarget.self) { $target in
            if let target, let vm = sessionManager.viewModel(for: target.sessionID) {
                TaskOverlayPanelWindow(taskID: target.taskID, viewModel: vm)
            } else {
                ContentUnavailableView(
                    "Task Not Found",
                    systemImage: "questionmark.circle",
                    description: Text("This task's session may have been closed.")
                )
            }
        }
        .defaultSize(width: 360, height: 260)

        WindowGroup("Task Detail", for: TaskDetailTarget.self) { $target in
            if let target, let vm = sessionManager.viewModel(for: target.sessionID) {
                TaskDetailWindow(taskID: target.taskID, viewModel: vm, sessionManager: sessionManager)
                    .background(TaskDetailWindowTagger(target: target))
            } else {
                ContentUnavailableView(
                    "Task Not Found",
                    systemImage: "questionmark.circle",
                    description: Text("This task's session may have been closed.")
                )
            }
        }
        .defaultSize(width: 800, height: 700)

        WindowGroup("Task Cost", for: TaskCostDetailTarget.self) { $target in
            if let target {
                TaskCostDetailWindow(taskID: target.taskID, shared: shared)
                    .background(TaskCostDetailWindowTagger(target: target))
            } else {
                ContentUnavailableView(
                    "Task Not Found",
                    systemImage: "questionmark.circle",
                    description: Text("This task's cost data is unavailable.")
                )
            }
        }
        .defaultSize(width: 1040, height: 860)

        Window("Memory Browser", id: "memory-browser") {
            MemoryEditorView(shared: shared)
        }
        .defaultSize(width: 900, height: 600)

        Window("Spending Dashboard", id: "spending-dashboard") {
            SpendingDashboardView(shared: shared)
        }
        .defaultSize(width: 900, height: 800)

        Window("Model Metadata", id: "model-metadata") {
            ModelMetadataInspectorWindow(shared: shared)
        }
        .defaultSize(width: 1000, height: 700)

        WindowGroup("Timers", id: "timers", for: UUID.self) { $sessionID in
            if let id = sessionID, let vm = sessionManager.viewModel(for: id) {
                TimersWindow(viewModel: vm)
            } else {
                ContentUnavailableView(
                    "Session Closed",
                    systemImage: "clock.badge.exclamationmark",
                    description: Text("Open a session and try again.")
                )
            }
        }
        .defaultSize(width: 720, height: 520)

        WindowGroup("Compaction Diff", id: "compaction-diff", for: UUID.self) { $sessionID in
            if let id = sessionID, let vm = sessionManager.viewModel(for: id) {
                CompactionDiffWindow(viewModel: vm)
            } else {
                ContentUnavailableView(
                    "Session Closed",
                    systemImage: "questionmark.circle",
                    description: Text("Open a session and try again.")
                )
            }
        }
        .defaultSize(width: 1120, height: 760)

        WindowGroup("Library", id: "library", for: UUID.self) { $sessionID in
            if let id = sessionID, let vm = sessionManager.viewModel(for: id) {
                LibraryWindow(viewModel: vm)
            } else {
                ContentUnavailableView(
                    "Session Closed",
                    systemImage: "books.vertical",
                    description: Text("Open a session and try again.")
                )
            }
        }
        .defaultSize(width: 640, height: 720)

        Settings {
            SettingsView(shared: shared, sessionManager: sessionManager)
        }
    }

    /// Brings an open window for `id` to the front if one exists, otherwise stashes the id
    /// for the next bootstrapping `SessionScene` and opens a new app-main window. Windows
    /// are tagged by `WindowKeyObserver` with a custom `NSUserInterfaceItemIdentifier`
    /// (`"agent-smith-session-<uuid>"`), namespaced to avoid colliding with SwiftUI's own
    /// auto-assigned identifiers.
    @MainActor
    private func showOrOpenSession(id: UUID) {
        let target = AgentSmithApp.windowIdentifier(for: id)
        for window in NSApp.windows where window.isVisible {
            if window.identifier?.rawValue == target {
                window.makeKeyAndOrderFront(nil)
                return
            }
        }
        pendingNewSessionIDs.append(id)
        openWindow(id: "app-main")
    }

    static func windowIdentifier(for sessionID: UUID) -> String {
        "agent-smith-session-\(sessionID.uuidString)"
    }

    /// Stable identifier for a task detail window. Stamped onto the NSWindow by
    /// `TaskDetailWindowTagger` so `showOrOpenTaskDetail` can find and front it
    /// even when SwiftUI's `openWindow(value:)` would otherwise spawn a new one
    /// or fail to raise a buried existing one.
    static func taskDetailWindowIdentifier(for target: TaskDetailTarget) -> String {
        "agent-smith-task-detail-\(target.sessionID.uuidString)-\(target.taskID.uuidString)"
    }

    /// Brings an existing task detail window for `target` to the front, or opens a
    /// new one if none exists. Mirrors `showOrOpenSession` for task detail windows.
    /// Handles minimized (Dock) and hidden windows so a buried detail window always
    /// surfaces when the user clicks its sidebar row.
    @MainActor
    static func showOrOpenTaskDetail(
        target: TaskDetailTarget,
        openWindow: OpenWindowAction
    ) {
        let id = taskDetailWindowIdentifier(for: target)
        for window in NSApp.windows where window.identifier?.rawValue == id {
            NSApp.activate(ignoringOtherApps: true)
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            return
        }
        openWindow(value: target)
    }

    /// Stable identifier for a task cost window, stamped by `TaskCostDetailWindowTagger`.
    static func taskCostWindowIdentifier(for taskID: UUID) -> String {
        "agent-smith-task-cost-\(taskID.uuidString)"
    }

    /// Brings an existing task cost window for `taskID` to the front, or opens a new one. Mirrors
    /// `showOrOpenTaskDetail` so clicking the same task's money twice fronts the window instead of
    /// stacking duplicates.
    @MainActor
    static func showOrOpenTaskCostDetail(
        taskID: UUID,
        openWindow: OpenWindowAction
    ) {
        let id = taskCostWindowIdentifier(for: taskID)
        for window in NSApp.windows where window.identifier?.rawValue == id {
            NSApp.activate(ignoringOtherApps: true)
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            return
        }
        openWindow(value: TaskCostDetailTarget(taskID: taskID))
    }
}

/// Stamps the hosting NSWindow with a stable identifier derived from the task detail
/// target. Lets `AgentSmithApp.showOrOpenTaskDetail` find an existing window for the
/// same target via `NSApp.windows` and front it instead of opening a duplicate.
/// Mirrors the `WindowKeyObserver` pattern: the identifier is set in
/// `viewDidMoveToWindow` once the host window is actually attached, rather than
/// guessing in `updateNSView` when `view.window` may not yet be wired up.
private struct TaskDetailWindowTagger: NSViewRepresentable {
    let target: TaskDetailTarget

    func makeNSView(context: Context) -> NSView {
        let view = TaggerView()
        view.target = target
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let view = nsView as? TaggerView else { return }
        view.target = target
        view.applyIdentifierIfNeeded()
    }

    @MainActor
    private final class TaggerView: NSView {
        var target: TaskDetailTarget?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyIdentifierIfNeeded()
        }

        func applyIdentifierIfNeeded() {
            guard let window, let target else { return }
            let id = AgentSmithApp.taskDetailWindowIdentifier(for: target)
            if window.identifier?.rawValue != id {
                window.identifier = NSUserInterfaceItemIdentifier(id)
            }
        }
    }
}

/// Stamps the hosting NSWindow with a stable identifier derived from the task cost target, so
/// `AgentSmithApp.showOrOpenTaskCostDetail` can find and front an existing window instead of opening
/// a duplicate. Mirrors `TaskDetailWindowTagger`.
private struct TaskCostDetailWindowTagger: NSViewRepresentable {
    let target: TaskCostDetailTarget

    func makeNSView(context: Context) -> NSView {
        let view = TaggerView()
        view.target = target
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let view = nsView as? TaggerView else { return }
        view.target = target
        view.applyIdentifierIfNeeded()
    }

    @MainActor
    private final class TaggerView: NSView {
        var target: TaskCostDetailTarget?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyIdentifierIfNeeded()
        }

        func applyIdentifierIfNeeded() {
            guard let window, let target else { return }
            let id = AgentSmithApp.taskCostWindowIdentifier(for: target.taskID)
            if window.identifier?.rawValue != id {
                window.identifier = NSUserInterfaceItemIdentifier(id)
            }
        }
    }
}

/// Cross-scene handoff queue for "which session should the next fresh window adopt?".
/// Commands don't have direct access to @SceneStorage, so we stash intended sessions
/// in this FIFO queue; each SessionScene that appears with empty storage consumes the
/// head. A queue (not a single value) prevents two rapid Cmd+Ns from clobbering each
/// other's handoff. @MainActor because it's only read/written from main-actor SwiftUI code.
@MainActor private var pendingNewSessionIDs: [UUID] = []


/// Container view that resolves the per-session view model and renders MainView.
///
/// Uses `@SceneStorage` so each window "remembers" which session it's showing across
/// app restarts (macOS handles scene restoration for WindowGroups automatically).
///
/// Scene storage is only the persisted copy. The view tree reads `sessionID`, which is `@State`,
/// because a `MainView` first installed by an update that a scene-storage write triggered has dead
/// `@State`: its values change but nothing bound to them redraws, so its sheets never present.
/// That is what made New Task and Orchestration Overrides do nothing in every session window
/// opened after launch. `SceneStorageBoundaryGuardTests` holds the boundary.
struct SessionScene: View {
    @Bindable var shared: SharedAppState
    @Bindable var sessionManager: SessionManager
    @Environment(\.openWindow) private var openWindow

    @SceneStorage("sessionID") private var sessionIDString: String = ""
    /// The session this window shows. Written only by `adopt(_:)`.
    @State private var sessionID: UUID?
    @State private var bootstrapped = false
    @State private var showRenameSheet = false
    @State private var renameDraft = ""
    @State private var showDeleteConfirm = false

    var body: some View {
        Group {
            if !shared.hasLoadedPersistedState || !bootstrapped {
                ProgressView("Loading…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let id = resolvedID, let vm = sessionManager.viewModel(for: id) {
                MainView(viewModel: vm, sessionManager: sessionManager)
                    .navigationTitle(vm.session.name)
                    // Inject the session's attachment-bytes loader so AttachmentView /
                    // ImageLightbox / TaskAttachmentList can lazy-load bytes for
                    // session-restored attachments via @Environment(\.attachmentBytesLoader).
                    .environment(\.attachmentBytesLoader, vm.attachmentBytesLoader)
            } else {
                ContentUnavailableView(label: {
                    Label("No Session", systemImage: "rectangle.stack.badge.plus")
                }, description: {
                    Text("This window has no session bound to it yet. Open one from the Session menu, or create a new one.")
                }, actions: {
                    Button("New Session") {
                        Task { await createAndAdoptSession() }
                    }
                })
            }
        }
        .overlay {
            if shared.launchSplashVisible {
                LaunchSplashView(onFinished: {
                    withAnimation(.easeIn(duration: 0.2)) {
                        shared.launchSplashVisible = false
                    }
                })
            }
        }
        .task {
            await bootstrapIfNeeded()
            // A notification click that launched the app arrived before this scene existed, so
            // `.onChange` never saw it.
            if let target = shared.taskNotifications.consumeTaskDetailRequest() {
                AgentSmithApp.showOrOpenTaskDetail(target: target, openWindow: openWindow)
            }
        }
        .background(WindowKeyObserver(sessionID: resolvedID, shared: shared))
        .onChange(of: shared.renameSessionRequestID) { _, newValue in
            guard let id = newValue, id == resolvedID,
                  let session = sessionManager.sessions.first(where: { $0.id == id }) else {
                return
            }
            // Project rule: defer @State / @Observable mutations out of .onChange.
            DispatchQueue.main.async {
                shared.renameSessionRequestID = nil
                renameDraft = session.name
                showRenameSheet = true
            }
        }
        .onChange(of: shared.taskNotifications.pendingTaskDetailRequest) { _, newValue in
            guard newValue != nil else { return }
            // Project rule: defer @State / @Observable mutations out of .onChange. Every open
            // window sees the click; the first to consume it opens the task, the rest get nil.
            DispatchQueue.main.async {
                guard let target = shared.taskNotifications.consumeTaskDetailRequest() else { return }
                AgentSmithApp.showOrOpenTaskDetail(target: target, openWindow: openWindow)
            }
        }
        .onChange(of: shared.deleteSessionRequestID) { _, newValue in
            guard let id = newValue, id == resolvedID else { return }
            // Project rule: defer @State / @Observable mutations out of .onChange.
            DispatchQueue.main.async {
                shared.deleteSessionRequestID = nil
                showDeleteConfirm = true
            }
        }
        .sheet(isPresented: $showRenameSheet) {
            RenameSessionSheet(
                name: $renameDraft,
                onCommit: {
                    let trimmed = renameDraft.trimmingCharacters(in: .whitespaces)
                    guard !trimmed.isEmpty, let id = resolvedID else {
                        showRenameSheet = false
                        return
                    }
                    Task { await sessionManager.renameSession(id: id, name: trimmed) }
                    showRenameSheet = false
                },
                onCancel: { showRenameSheet = false }
            )
        }
        .confirmationDialog(
            deleteConfirmTitle,
            isPresented: $showDeleteConfirm,
            titleVisibility: .visible, actions: {
            Button("Archive its tasks & delete") { performSessionDelete(archiving: true) }
            Button("Delete its tasks & delete", role: .destructive) { performSessionDelete(archiving: false) }
            Button("Cancel", role: .cancel) { }
        }, message: {
            Text("The session's transcript, evidence, and schedules are removed. Its tasks move to Archived or Recently Deleted (recoverable). This can't be undone.")
        })
    }

    /// Title for the delete-session confirmation, naming the session.
    private var deleteConfirmTitle: String {
        guard let id = resolvedID, let session = sessionManager.sessions.first(where: { $0.id == id }) else {
            return "Delete this session?"
        }
        return "Delete session \u{201C}\(session.name)\u{201D}?"
    }

    /// Deletes this window's session, moving its tasks to the global store. If it was the last session,
    /// a fresh one is minted and adopted in THIS window; otherwise this window closes.
    private func performSessionDelete(archiving: Bool) {
        guard let id = resolvedID else { return }
        Task {
            switch await sessionManager.deleteSession(id: id, archivingTasks: archiving) {
            case .deleted(let replacement):
                if let replacement {
                    // This was the LAST session — adopt the freshly-minted one in THIS window.
                    adopt(replacement.id)
                } else {
                    closeSessionWindow(id)
                }
            case .aborted(let reason):
                // Nothing was deleted — a task couldn't be preserved. Keep the window; surface why.
                shared.startupError = reason
            }
        }
    }

    private func closeSessionWindow(_ id: UUID) {
        let target = AgentSmithApp.windowIdentifier(for: id)
        for window in NSApp.windows where window.identifier?.rawValue == target {
            window.close()
        }
    }

    private var resolvedID: UUID? {
        guard let sessionID else { return nil }
        return sessionManager.sessions.contains(where: { $0.id == sessionID }) ? sessionID : nil
    }

    /// Binds this window to a session and records it for the next launch.
    private func adopt(_ id: UUID) {
        sessionID = id
        sessionIDString = id.uuidString
    }

    private func bootstrapIfNeeded() async {
        // Both calls are idempotent — the first window's invocation does the work;
        // concurrent windows await the same Task and then return.
        await shared.loadPersistedState()
        await sessionManager.loadSessions()

        // A restored window resumes its session if that session still exists. A fresh window
        // takes the session the command-triggered path stashed for it.
        let stored = sessionIDString
        var chosen = UUID(uuidString: stored).flatMap { id in
            sessionManager.sessions.contains(where: { $0.id == id }) ? id : nil
        }
        if stored.isEmpty, !pendingNewSessionIDs.isEmpty {
            let pending = pendingNewSessionIDs.removeFirst()
            if sessionManager.sessions.contains(where: { $0.id == pending }) {
                chosen = pending
            }
        }

        // If no valid session ID is set for this window, pick one.
        if let chosen {
            adopt(chosen)
        } else if let first = sessionManager.sessions.first {
            adopt(first.id)
        } else {
            adopt(await sessionManager.createSession(name: "Default").id)
        }

        bootstrapped = true
    }

    private func createAndAdoptSession() async {
        let session = await sessionManager.createSession(templateSessionID: shared.focusedSessionID)
        adopt(session.id)
    }
}

/// Observes the containing NSWindow's key state and publishes the session ID as
/// `shared.focusedSessionID` so menu commands can target the frontmost tab.
private struct WindowKeyObserver: NSViewRepresentable {
    let sessionID: UUID?
    let shared: SharedAppState

    func makeNSView(context: Context) -> NSView {
        let view = KeyTrackingView()
        view.sessionID = sessionID
        view.shared = shared
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let view = nsView as? KeyTrackingView else { return }
        view.sessionID = sessionID
        view.shared = shared
        // Stamp the session id onto the window's identifier so the Session menu's
        // `showOrOpenSession` can find this window later and bring it to front. We use a
        // namespaced identifier (`agent-smith-session-<uuid>`) so we don't collide with
        // SwiftUI's auto-assigned identifiers (which look like "app-main-1").
        if let window = view.window, let id = sessionID {
            let target = AgentSmithApp.windowIdentifier(for: id)
            if window.identifier?.rawValue != target {
                window.identifier = NSUserInterfaceItemIdentifier(target)
            }
        }
        // If this view is currently inside the key window and the effective focused ID
        // differs, republish it. Guarded equality avoids spamming @Observable notifications
        // (which would invalidate any view reading `focusedSessionID`) on every update pass.
        if let window = view.window, window.isKeyWindow, let id = sessionID,
           shared.focusedSessionID != id {
            shared.focusedSessionID = id
        }
    }

    @MainActor
    private final class KeyTrackingView: NSView {
        var sessionID: UUID?
        weak var shared: SharedAppState?
        private var keyObserver: NSObjectProtocol?
        private var resignObserver: NSObjectProtocol?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let keyObserver { NotificationCenter.default.removeObserver(keyObserver) }
            if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
            keyObserver = nil
            resignObserver = nil
            guard let window else { return }
            keyObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didBecomeKeyNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let id = self.sessionID else { return }
                    self.shared?.focusedSessionID = id
                }
            }
            resignObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // Clear only if the focused ID still points at us; another window
                    // may already have claimed focus via didBecomeKeyNotification.
                    if self.shared?.focusedSessionID == self.sessionID {
                        self.shared?.focusedSessionID = nil
                    }
                }
            }
            if window.isKeyWindow, let id = sessionID {
                shared?.focusedSessionID = id
            }
        }

        isolated deinit {
            if let keyObserver {
                NotificationCenter.default.removeObserver(keyObserver)
            }
            if let resignObserver {
                NotificationCenter.default.removeObserver(resignObserver)
            }
        }
    }
}

/// Small sheet used by Rename Session.
private struct RenameSessionSheet: View {
    @Binding var name: String
    let onCommit: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Rename Session")
                .font(.title2.bold())
            TextField("Session name", text: $name)
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 280)
                .onSubmit(onCommit)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Rename", action: onCommit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(minWidth: 320)
    }
}

/// Identifies an Agent Inspector window instance by session + role.
struct AgentInspectorTarget: Codable, Hashable, Sendable {
    let sessionID: UUID
    let role: AgentRole
}

/// Identifies a Task Detail window instance by session + task ID.
struct TaskDetailTarget: Codable, Hashable, Sendable {
    let sessionID: UUID
    let taskID: UUID
}

/// Identifies a Task Cost window instance by task ID. Global (no session) — the window reconstructs
/// its data from shared state, so any surface can open it with just the task id.
struct TaskCostDetailTarget: Codable, Hashable, Sendable {
    let taskID: UUID
}
