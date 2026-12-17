import SwiftUI
import AgentSmithKit
import SwiftLLMKit
import UniformTypeIdentifiers
import os

/// Bridges one session's orchestration runtime to the SwiftUI UI.
///
/// Each session (tab/window) owns its own `AppViewModel`, which owns its own
/// `OrchestrationRuntime`, `TaskStore`, channel log, and attachments. Shared app-level
/// state (LLM catalog, speech, billing, memories) lives on `SharedAppState`.
@Observable
@MainActor
final class AppViewModel {
    let session: Session
    let shared: SharedAppState

    /// The per-session transcript owner, OFF the main actor: it holds the resident tail, coalesces the
    /// channel stream, and fans each batch out to every subscribed pane (doing the filtering off-main).
    /// Persistence — the JSONL append and its shutdown flush — stays here on the view model.
    let transcriptStore: TranscriptStore
    /// The main pane's unfiltered (`.all`) view onto the store. `messages` /
    /// `hasRestoredHistory` / `persistedHistoryCount` forward to it, so `ChannelLogView` and the
    /// inspector keep reading `viewModel.messages` unchanged while the filtering happens off-main.
    let primaryTranscriptProvider: FilteredTranscriptProvider
    /// The TOP pane's view onto the SAME store, filtered to the currently `selectedTaskID`'s transcript.
    /// One store, two providers — this one re-filters (off-main) whenever the selection changes.
    let topTranscriptProvider: FilteredTranscriptProvider
    /// The BOTTOM pane's view onto the SAME store, filtered by the user's `transcriptViewConfig`
    /// (kind groups + senders + visibility). Deliberately separate from `primaryTranscriptProvider` —
    /// which stays the unfiltered firehose the role-bucketed inspector reads — so narrowing the bottom
    /// pane never hides messages from the inspector.
    let bottomTranscriptProvider: FilteredTranscriptProvider

    /// The task whose transcript the top pane shows. `nil` = nothing selected (top pane shows a
    /// "Select a task" prompt). Child tasks are selected only by the user.
    /// Its `didSet` repoints `topTranscriptProvider`'s filter to `.task(id)` (or match-nothing).
    var selectedTaskID: UUID? {
        didSet {
            guard selectedTaskID != oldValue else { return }
            selectedTemplateRunID = nil   // a new selection clears any drilled-into template run
            refreshTopTranscriptFilter()
            persistSessionStateAsync()
        }
    }
    /// When a TEMPLATE is selected, the top pane shows its run history; drilling into one run sets this
    /// to that run's id and the pane shows THAT run's transcript. `nil` = the run-history list (for a
    /// template) or the task's own transcript (for a normal task). In-memory only (a transient drill-in).
    var selectedTemplateRunID: UUID? {
        didSet {
            guard selectedTemplateRunID != oldValue else { return }
            refreshTopTranscriptFilter()
        }
    }

    /// Repoints the top provider's filter. A normal task → its own transcript; a selected template with
    /// no drilled run → nothing (the pane shows the run-history LIST instead); a template with a run
    /// drilled in → that run's transcript.
    private func refreshTopTranscriptFilter() {
        let transcriptTaskID: UUID?
        if let selectedTaskID, anyTask(id: selectedTaskID)?.isTemplate == true {
            transcriptTaskID = selectedTemplateRunID
        } else {
            transcriptTaskID = selectedTaskID
        }
        // The scope is passed EXPLICITLY, which `makeFilter` treats as overriding the config's own
        // `hideTaskScoped` switch — this pane is always scoped to one task, and that is not the
        // user's to turn off from its popover.
        topTranscriptProvider.filter = taskTranscriptViewConfig.makeFilter(
            taskScope: transcriptTaskID.map { TranscriptFilter.TaskScope.task($0) } ?? .matchNone)
    }

    /// The TOP (task) pane's filter configuration — its own, deliberately not shared with
    /// `transcriptViewConfig` below. The panes answer different questions, so they open on different
    /// defaults: this one on `.everything` (a task pane showing all of its task's work), the bottom
    /// one on `.conversation`. Edited from the top pane's own filter popover; persisted per session.
    var taskTranscriptViewConfig: TranscriptViewConfig {
        didSet {
            guard taskTranscriptViewConfig != oldValue else { return }
            refreshTopTranscriptFilter()
            persistSessionStateAsync()
        }
    }

    /// The bottom (full-session) pane's filter configuration — which kind groups, senders, and
    /// public/private the pane shows. Edited from the pane's filter popover; persisted per session.
    /// Its didSet repoints the bottom provider's filter (off-main) and persists.
    var transcriptViewConfig: TranscriptViewConfig {
        didSet {
            guard transcriptViewConfig != oldValue else { return }
            bottomTranscriptProvider.filter = transcriptViewConfig.makeFilter()
            persistSessionStateAsync()
        }
    }

    /// The resident transcript tail shown in the main pane — a forward to the primary provider (the
    /// store owns the array off-main). Still `[ChannelMessage]`, so every existing reader is unchanged.
    var messages: [ChannelMessage] { primaryTranscriptProvider.messages }
    /// Changes whenever `messages` does; see `FilteredTranscriptProvider.revision`.
    var messagesRevision: Int { primaryTranscriptProvider.revision }

    var tasks: [AgentTask] = [] {
        didSet {
            rebucketTasks()
            autoSelectNewlyStartedTask(previous: oldValue)
        }
    }
    /// Active tasks for this session's sidebar. Maintained by `rebucketTasks()` so the sidebar's
    /// body never re-filters per render. Archived + deleted are global (below), not per-session.
    private(set) var activeTaskList: [AgentTask] = []
    /// Archived tasks — global across all sessions, sourced from `SharedAppState` so every window
    /// shows the same set and updates live when any window archives or restores a task.
    var archivedTaskList: [AgentTask] { shared.archivedTasks }
    /// Deleted ("Recently Deleted") tasks — global across all sessions, sourced from `SharedAppState`.
    var recentlyDeletedTaskList: [AgentTask] { shared.deletedTasks }
    /// Global template tasks (the Library), sourced from `SharedAppState`. Templates are global —
    /// unlike active instance tasks — so every window shows the same set, live.
    var libraryTemplates: [AgentTask] { shared.libraryTemplates }
    /// The Library's groups, sourced from `SharedAppState`.
    var libraryGroups: [TemplateGroup] { shared.libraryGroups }

    /// The Active sidebar section: every live (non-terminal) task plus the most-recently-updated
    /// terminal ones, capped so a template with hundreds of runs never floods the sidebar — the full
    /// run history lives in the Library (per template) and the all-session browser.
    var recentActiveTasks: [AgentTask] {
        let cap = 20
        let live = activeTaskList.filter { !$0.status.isTerminal && $0.status != .interrupted }
        let finished = activeTaskList
            .filter { $0.status.isTerminal || $0.status == .interrupted }
            .sorted { $0.updatedAt > $1.updatedAt }
        // Per-template ceiling on FINISHED runs, so one busy template cannot evict every standalone
        // task from a 20-row list — "Monitor iMessages" alone has 177 runs. Live runs are never
        // capped: a run you can no longer see is exactly the one you needed to notice. The full
        // history is one click away in the Run History pane, which is why a ceiling here is safe now
        // and would not have been before.
        let perTemplateCap = 5
        var seenPerParent: [UUID: Int] = [:]
        let throttled = finished.filter { run in
            guard let parent = run.parentTaskID else { return true }
            let count = seenPerParent[parent, default: 0]
            guard count < perTemplateCap else { return false }
            seenPerParent[parent] = count + 1
            return true
        }
        return live + throttled.prefix(max(0, cap - live.count))
    }
    /// Active scheduled wakes (timers) for this session. Refreshed via runtime callbacks
    /// and on demand from the View → Timers window.
    var activeTimers: [ScheduledWake] = [] {
        didSet { shared.publishScheduledWakes(activeTimers, forSession: session.id) }
    }
    /// Pending wakes by task, soonest first, across EVERY open session — a library template is
    /// listed in every window, and its recurring wake belongs to whichever session scheduled it.
    /// Each entry names its owning session; only that session can cancel it.
    var pendingWakesByTaskID: [UUID: [OwnedScheduledWake]] { shared.pendingWakesByTaskID }
    /// Append-only timer history rows displayed in the Timers history pane. Newest first.
    var timerHistory: [TimerEvent] = []
    // `hasRestoredHistory` / `persistedHistoryCount` are deliberately NOT forwarded here. They were,
    // from the PRIMARY provider — which is the inspector's firehose, not a rendered transcript — so
    // the bottom pane's "Restore full history" affordance was driven by a subscriber the user never
    // sees. Now that both values are per-subscriber, a pane must read them from its own provider,
    // and a convenience forward on the view model can only ever name the wrong one.
    /// The first task currently parked for attention — a validator-error escalation the USER resolves
    /// (`.awaitingReview`) or a Brown blocker Smith answers (`.awaitingHelp`). Drives the banner.
    var taskAwaitingReview: AgentTask? {
        tasks.first { $0.status == .awaitingReview || $0.status == .awaitingHelp }
    }
    /// Set when a task action (archive, delete) is blocked; drives the error alert.
    var taskActionError: String? = nil

    /// Bool projection of `taskActionError` so `.alert(isPresented:)` can bind to it
    /// without re-creating a closure-based `Binding` on every body re-render.
    var hasTaskActionError: Bool {
        get { taskActionError != nil }
        set { if !newValue { taskActionError = nil } }
    }
    /// Set to true after `loadPersistedState()` finishes for this session.
    var hasLoadedPersistedState = false
    /// Whether Smith automatically runs the next pending task after completing one. Derived from the
    /// resolved orchestration settings (app-wide default + this session's override); the engine reads
    /// it via the pushed `OrchestrationSettings`. Changes flow through `orchestrationOverride` and the
    /// app-wide observer — no per-session stored bool, no `setAutoAdvance` didSet.
    var autoRunNextTask: Bool { resolvedOrchestrationSettings.autoRunNextTask }
    /// This session's sparse orchestration override, layered over the app-wide effective default.
    /// `nil` (the common case) means this session inherits the app-wide orchestration settings.
    /// Written by the per-session overrides sheet; persisted per session.
    var orchestrationOverride: OrchestrationSettingsOverride? {
        didSet {
            persistSessionStateAsync()
            pushOrchestrationSettingsToRuntime()
        }
    }

    /// The orchestration settings this session actually runs under: the app-wide effective default
    /// with this session's override overlaid. The engine reads a snapshot of this at each chokepoint.
    var resolvedOrchestrationSettings: OrchestrationSettings {
        shared.effectiveOrchestrationDefault.applying(orchestrationOverride ?? OrchestrationSettingsOverride())
    }

    /// Pushes the freshly-resolved orchestration settings to this session's runtime so a change takes
    /// effect on the next chokepoint with no restart. Safe before `start()` (runtime is nil then; the
    /// initial snapshot is handed over at construction).
    func pushOrchestrationSettingsToRuntime() {
        let resolved = resolvedOrchestrationSettings
        Task { await runtime?.setOrchestrationSettings(resolved) }
    }
    /// Whether interrupted tasks are automatically resumed on launch. Derived from the resolved
    /// orchestration settings (see `autoRunNextTask`).
    var autoRunInterruptedTasks: Bool { resolvedOrchestrationSettings.autoRunInterruptedTasks }

    /// Recomputes the active sidebar bucket from `tasks`. Called from the `tasks` didSet so the
    /// sidebar's body never re-filters per render. `tasks` holds only this session's active tasks
    /// now — archived/deleted are global (read from `SharedAppState` via the computed lists above)
    /// — but we still filter defensively in case a stray non-active task slips in before the load
    /// split moves it out.
    private func rebucketTasks() {
        activeTaskList = tasks.filter { $0.disposition == .active }
    }

    /// Follow top-level starts without interrupting the transcript the user is reading
    /// each time a worker launches a child. Template runs still count as top-level starts.
    private func autoSelectNewlyStartedTask(previous: [AgentTask]) {
        let inFlight: Set<AgentTask.Status> = [.starting, .running]
        let alreadyInFlight = Set(previous.filter { inFlight.contains($0.status) }.map(\.id))
        if let justStarted = tasks.first(where: {
            $0.coordinatorTaskID == nil && inFlight.contains($0.status) && !alreadyInFlight.contains($0.id)
        }) {
            selectedTaskID = justStarted.id
        }
    }

    /// Resolves a task by ID across this session's active tasks, the global archived + deleted buckets,
    /// and the global template library. Detail/timer views target tasks by ID and a task may now be in
    /// a global bucket (archived/deleted) or the library (templates) rather than this session's active list.
    func anyTask(id: UUID) -> AgentTask? {
        tasks.first { $0.id == id }
            ?? shared.archivedTasks.first { $0.id == id }
            ?? shared.deletedTasks.first { $0.id == id }
            ?? shared.libraryTemplates.first { $0.id == id }
    }

    func scheduledWakes(for taskID: UUID) -> [ScheduledWake] {
        (pendingWakesByTaskID[taskID] ?? []).map(\.wake)
    }

    func workspaceReferences(for task: AgentTask) -> [(label: String, path: String)] {
        var rows = Self.workspaceReferences(taskID: task.id, labelPrefix: nil, root: persistenceManager.sessionWorkspaceDirectory)
        if let parentTaskID = task.parentTaskID {
            rows.append(contentsOf: Self.workspaceReferences(taskID: parentTaskID, labelPrefix: "Parent", root: persistenceManager.sessionWorkspaceDirectory))
        }
        return rows
    }

    private static func workspaceReferences(taskID: UUID, labelPrefix: String?, root: URL) -> [(label: String, path: String)] {
        let workspace = TaskWorkspace(taskID: taskID, workspaceRoot: root)
        let prefix = labelPrefix.map { $0 + " " } ?? ""
        var rows: [(label: String, path: String)] = []
        if let persistentDirectory = workspace.persistentDirectory {
            rows.append((prefix + "Folder", persistentDirectory.path))
        }
        rows.append((prefix + "Scratch", workspace.temporaryDirectory.path))
        if let evidenceDirectory = workspace.evidenceDirectory {
            rows.append((prefix + "Evidence", evidenceDirectory.path))
        }
        return rows
    }

    var isRunning = false
    var isAborted = false
    var abortReason = ""
    var inputText = ""
    var pendingAttachments: [Attachment] = []
    /// History of sent messages for up/down arrow recall (per-tab).
    private var messageHistory: [String] = []
    /// Current position in message history (-1 = not browsing, 0 = most recent).
    private var historyIndex = -1
    /// Stash of the in-progress text before the user started browsing history.
    private var historyStash = ""
    private static let maxMessageHistory = 100
    /// Roles of agents that are currently waiting for an LLM response.
    var processingRoles: Set<AgentRole> = []

    /// The Summarizer's errors up to this moment have been seen: its card flags only newer ones,
    /// until the user opens the Summarizer inspector (`acknowledgeSummarizerErrors`). Starts when
    /// this session's view model is created — errors from earlier runs are history, listed in the
    /// inspector, not news.
    private(set) var summarizerErrorsSeenThrough = Date()

    func acknowledgeSummarizerErrors() {
        summarizerErrorsSeenThrough = Date()
    }

    /// True while the Security Agent is doing ANY LLM work — evaluating a tool call, or scoping a
    /// task's tools. Two genuinely different operations, each with exactly one source: evaluations
    /// come from the registry `SecurityEvaluator` writes, scoping from its own processing signal.
    /// This is their union for a card that only asks "is it busy", not a second opinion about
    /// either. Per-call evaluations are deliberately NOT in `processingRoles`: bracketing them
    /// from the caller could not tell a real evaluation from an auto-approved fast path, which is
    /// how "waiting on security" once appeared above a tally reading "0 Security".
    var isSecurityAgentBusy: Bool {
        shared.liveActivitySnapshot.securityEvaluations > 0 || processingRoles.contains(.securityAgent)
    }
    /// Tool names currently executing, per agent role. A multiset (counts) — a single role
    /// can have multiple parallel calls of the same tool in flight (e.g. parallel
    /// `run_applescript`), so we track counts rather than a Set so the indicator clears
    /// only when the LAST call of a given name finishes. Surfaced in the inspector status
    /// badge as "Working — <toolName>" when no LLM call is also in flight.
    var toolExecutingByRole: [AgentRole: [String: Int]] = [:]
    /// Tools available to each agent role, populated when agents come online.
    var agentToolNames: [AgentRole: [String]] = [:]
    /// Per-INSTANCE mirrors of the three role-keyed views above (the M2 re-key), keyed by
    /// `AgentInstanceRef` so concurrent workers of a role stay distinct. Populated alongside
    /// the role-keyed dicts, which the current inspector cards still read.
    var processingInstances: Set<AgentInstanceRef> = []
    /// Every caller in this session sleeping on its provider before a retry, soonest resumption
    /// first — mirrored from the live runtime's `ProviderWaitBoard`.
    var providerWaits: [ProviderWait] = []
    var toolExecutingByInstance: [AgentInstanceRef: [String: Int]] = [:]
    var agentToolNamesByInstance: [AgentInstanceRef: [String]] = [:]
    /// Whether the Inspector panel is visible.
    var showInspector = false
    /// Dedicated observable store for inspector data, updated via push callbacks.
    let inspectorStore = AgentInspectorStore()
    /// The inspector's derived display state (agent cards, Live rows), computed from the
    /// properties above. Lazy because it holds this view model weakly and so needs `self`.
    @ObservationIgnored private(set) lazy var inspectorLive = InspectorLiveState(viewModel: self)

    /// Per-session idle poll intervals for each agent role (seconds).
    var agentPollIntervals: [AgentRole: TimeInterval] = [
        .smith: 20, .brown: 25, .securityAgent: 13
    ] {
        didSet { persistSessionStateAsync() }
    }
    /// Per-session maximum tool calls per LLM response for each agent role.
    var agentMaxToolCalls: [AgentRole: Int] = [
        .smith: 100, .brown: 100, .securityAgent: 100
    ] {
        didSet { persistSessionStateAsync() }
    }
    /// Per-session message debounce intervals for each agent role (seconds).
    var agentMessageDebounceIntervals: [AgentRole: TimeInterval] = [
        .smith: 1, .brown: 1, .securityAgent: 1
    ] {
        didSet { persistSessionStateAsync() }
    }
    /// Per-session: maps each agent role to its `(provider, model)` directly.
    ///
    /// The shared-config-pool + `ModelConfiguration.id` indirection was retired 2026-07-31.
    /// A role's runtime tuning (temperature, token ceilings, thinking) is no longer a property of
    /// a shared config object — it lives in the per-`(role, model)` override store on `SharedAppState`
    /// and is resolved fresh against the latest model facts when providers are (re)built.
    var agentAssignments: [AgentRole: ModelAssignment] = [:] {
        didSet { persistSessionStateAsync(); scheduleProviderRefresh() }
    }
    /// Per-session tool allowlist. Missing/true = enabled. Currently no UI; data model only.
    var toolsEnabled: [String: Bool] = [:] {
        didSet { persistSessionStateAsync() }
    }

    private let logger = Logger(subsystem: "com.agentsmith", category: "AppViewModel")
    private let stopLogger = Logger(subsystem: "com.agentsmith", category: "Stop")
    /// Models already surfaced as absent from the capability catalog, so the one-time notice in
    /// `resolveInjectionCapabilities` doesn't repeat on every provider refresh.
    private var capabilityCatalogMissNoticeShown: Set<String> = []
    private var runtime: OrchestrationRuntime?
    /// The run ids (`UsageRecord.sessionID`) whose spend the per-role session cost covers: every run
    /// begun since the inspector was last cleared. Pushed by the runtime whenever a run begins — it
    /// starts runs on its own (a cold `restartForNewTask`), and a restart preserves the inspector's
    /// call logs — and cleared with the inspector on stop/abort, so the cost and the call logs
    /// always describe the same span of work.
    private(set) var inspectedRunIDs: [UUID] = []
    /// Debounces provider rebuilds so a burst of Settings edits (every model field commits) results
    /// in a single `makeProvider`/keychain pass once editing settles, not one per keystroke.
    private var providerRefreshTask: Task<Void, Never>?
    /// Per-session MCP client host. Created once on first `start()` and reused across
    /// runtime restarts so its subprocesses survive task restarts; torn down when the
    /// session is closed (`shutdownMCP()`).
    private var mcpHost: MCPClientHost?
    /// Server IDs already announced as failed in this session's transcript, so a repeated
    /// status push doesn't re-post. Cleared per server when it leaves the failed state.
    private var mcpAnnouncedFailures: Set<UUID> = []
    /// Kept alive independently of `runtime` so task operations work even when agents aren't running.
    private var taskStore: TaskStore?
    private var channelStreamTask: Task<Void, Never>?
    /// Convergence backstop for the live-activity indicators (same philosophy as the cost
    /// rollup's 60s watcher): the processing/tool badges are fed by a push pipeline with
    /// several async hops and no delivery guarantee, and a single lost "stopped" event
    /// stranded a "Thinking" badge for 20 hours on a worker torn down the night before
    /// (2026-08-06). Each tick prunes indicator entries whose agent instance no longer
    /// exists and rebuilds the role-collapsed mirrors from the instance-keyed truth.
    private var agentActivityReconcileTask: Task<Void, Never>?
    private static let agentActivityReconcileInterval: Duration = .seconds(15)
    /// Coalesces channel-log persistence. Messages are appended to an on-disk JSONL log; the
    /// debounce batches a streaming burst into one append call rather than one per message.
    private var channelLogPersistTask: Task<Void, Never>?
    private static let channelLogPersistDebounce: Duration = .milliseconds(500)
    /// Messages appended to the transcript but not yet handed to the append writer. Held
    /// independently of `messages` so trimming the resident tail (below) never drops a message
    /// before it reaches disk.
    private var pendingChannelAppends: [ChannelMessage] = []
    /// Upper bound on messages kept resident during normal operation. The full transcript lives
    /// on disk (JSONL); only this bounded tail is held in memory and rendered, so a long session
    /// can't grow the heap without bound. Trimming is suspended once the user pulls in the full
    /// history via "Restore full history" — they've explicitly opted into holding it all.
    private static let residentMessageCap = 5_000
    /// Monotonic generation tokens that serialize the application of store snapshots to the
    /// main-actor mirrors (`tasks`, `timerHistory`). Each `onChange` Task bumps the counter
    /// at body start (synchronously on the serial main actor), captures its generation, then
    /// — after the `await store.allTasks()` hop — applies only if still the latest. This makes
    /// a burst of store mutations apply last-write-wins instead of letting two racing Tasks
    /// resolve their awaits out of order and clobber newer data with older.
    private var taskApplyGeneration: UInt64 = 0
    private var timerApplyGeneration: UInt64 = 0
    let persistenceManager: PersistenceManager

    /// Closure that resolves an attachment's bytes from the per-session attachments
    /// directory. Used by `ImageCache` so attachment views can render thumbnails for
    /// session-restored attachments where `Attachment.data` is nil. The closure is
    /// `@Sendable` and crosses task boundaries; capturing `persistenceManager` (an
    /// actor) is fine because the actor methods are themselves `@Sendable`-callable.
    var attachmentBytesLoader: @Sendable (UUID, String) async -> Data? {
        let pm = persistenceManager
        return { id, filename in await pm.loadAttachmentData(id: id, filename: filename) }
    }

    /// Set to true while `loadPersistedState` is applying values from disk so that
    /// each field's didSet doesn't fire a `persistSessionStateAsync` that races
    /// with later loads. Without this, `agentAssignments = state.agentAssignments`
    /// kicked off a Task.detached snapshotting `autoRunNextTask=true` (its default,
    /// not yet loaded). The autoRun set a moment later kicked off a second
    /// Task.detached with `autoRunNextTask=false`. The two writes raced; whichever
    /// won was what came back on the next launch — so the toggle silently flipped
    /// back to its default every few launches.
    private var isApplyingPersistedState = false

    /// Coalescing serial writers for each per-session file. Replaces the prior
    /// per-call `Task.detached` pattern, which let snapshots reach the
    /// persistence actor out-of-order — an older snapshot could overwrite a
    /// newer one on disk. Each writer drains pending work in FIFO order and
    /// `flush()` actually waits for in-flight writes to complete (the
    /// `flushPersistence()` path used to race them).
    private let channelLogAppendWriter: JSONLAppendWriter<ChannelMessage>
    private let timerEventsWriter: SerialPersistenceWriter<[TimerEvent]>
    private let scheduledWakesWriter: SerialPersistenceWriter<[ScheduledWake]>
    private let sessionStateWriter: SerialPersistenceWriter<SessionState>

    init(session: Session, shared: SharedAppState) {
        self.session = session
        self.shared = shared
        let pm = PersistenceManager(sessionID: session.id)
        self.persistenceManager = pm
        self.channelLogAppendWriter = JSONLAppendWriter(label: "channel_log.jsonl") { messages in
            try await pm.appendChannelMessages(messages)
        }
        self.timerEventsWriter = SerialPersistenceWriter(label: "timerEvents") { snapshot in
            try await pm.saveTimerEvents(snapshot)
        }
        self.scheduledWakesWriter = SerialPersistenceWriter(label: "scheduledWakes") { snapshot in
            try await pm.saveScheduledWakes(snapshot)
        }
        self.sessionStateWriter = SerialPersistenceWriter(label: "sessionState") { snapshot in
            try await pm.saveSessionState(snapshot)
        }
        self.transcriptViewConfig = .conversation
        // `.everything.makeFilter(taskScope:)` reproduces the bare `TranscriptFilter(taskScope:)`
        // this pane used before it had a config, so an upgrading session's top pane is unchanged.
        self.taskTranscriptViewConfig = .everything
        self.transcriptStore = TranscriptStore(residentCap: Self.residentMessageCap)
        self.primaryTranscriptProvider = FilteredTranscriptProvider(filter: .all, cap: Self.residentMessageCap)
        self.topTranscriptProvider = FilteredTranscriptProvider(
            filter: TranscriptFilter(taskScope: .matchNone), cap: Self.residentMessageCap)
        self.bottomTranscriptProvider = FilteredTranscriptProvider(
            filter: TranscriptViewConfig.conversation.makeFilter(), cap: Self.residentMessageCap)
        // The main pane subscribes now so it paints the moment the initial tail loads (readers are
        // wired and the tail loaded in `loadPersistedState`). The store owns display; appends stay on
        // this view model via the JSONL writer above.
        primaryTranscriptProvider.attach(to: transcriptStore)
        topTranscriptProvider.attach(to: transcriptStore)
        bottomTranscriptProvider.attach(to: transcriptStore)
    }

    // MARK: - Lifecycle

    /// Loads session-scoped persisted state. Call when the view model is first created.
    /// The shared app state (llmKit, memories, usage) is loaded separately by `SharedAppState.loadPersistedState()`.
    func loadPersistedState() async {
        // Suppress per-field didSet writes for the duration of the load. Multiple
        // detached writes racing each other was clobbering the autoRun toggles
        // back to their in-memory defaults on next launch. We do one explicit
        // write at the end via `persistSessionStateAsync` once every field has
        // settled at its loaded value.
        isApplyingPersistedState = true
        defer { isApplyingPersistedState = false }

        // Apply default tunings from shared (bundled defaults) so UI sliders start at something sensible.
        agentPollIntervals = shared.defaultAgentPollIntervals
        agentMaxToolCalls = shared.defaultAgentMaxToolCalls
        agentMessageDebounceIntervals = shared.defaultAgentMessageDebounceIntervals

        // Migrate per-session attachment files into the global store before loading anything that
        // references attachments (channel log, tasks). Deduped + idempotent across windows.
        await shared.ensureAttachmentsMigrated()

        // Load per-session settings (assignments, tunings, flags) if they exist.
        do {
            if let state = try await persistenceManager.loadSessionState() {
                logger.notice("loadPersistedState: session=\(self.session.name, privacy: .public) loaded autoRunNextTask=\(state.autoRunNextTask, privacy: .public) autoRunInterruptedTasks=\(state.autoRunInterruptedTasks, privacy: .public)")
                if !state.agentAssignments.isEmpty {
                    agentAssignments = state.agentAssignments
                } else if !state.legacyConfigAssignments.isEmpty {
                    // Pre-retirement session: map each pool-UUID → its config's (provider, model).
                    agentAssignments = modelAssignments(fromConfigIDs: state.legacyConfigAssignments)
                }
                if !state.agentPollIntervals.isEmpty {
                    agentPollIntervals = state.agentPollIntervals
                }
                if !state.agentMaxToolCalls.isEmpty {
                    agentMaxToolCalls = state.agentMaxToolCalls
                }
                if !state.agentMessageDebounceIntervals.isEmpty {
                    agentMessageDebounceIntervals = state.agentMessageDebounceIntervals
                }
                toolsEnabled = state.toolsEnabled
                // Auto-run moved into the orchestration-settings system (app-wide default + per-session
                // override, default ON). Migrate a legacy per-session OFF into this session's override so
                // a session deliberately set to no-auto-run keeps that intent; a legacy ON is the default
                // and needs no override.
                var migratedOverride = state.orchestrationOverride ?? OrchestrationSettingsOverride()
                if !state.autoRunNextTask, migratedOverride.autoRunNextTask == nil {
                    migratedOverride.autoRunNextTask = false
                }
                if !state.autoRunInterruptedTasks, migratedOverride.autoRunInterruptedTasks == nil {
                    migratedOverride.autoRunInterruptedTasks = false
                }
                orchestrationOverride = migratedOverride.isEmpty ? nil : migratedOverride
                // Restore the top-pane selection. The didSet repoints the top provider's filter;
                // its persist is suppressed here by isApplyingPersistedState.
                selectedTaskID = state.selectedTaskID
                // Restore the bottom-pane filter config (nil on old files → the shipped conversation
                // default). The didSet repoints the bottom provider's filter; persist is suppressed.
                transcriptViewConfig = state.transcriptViewConfig ?? .conversation
                // nil on old files → `.everything`, this pane's default (NOT `.conversation`).
                taskTranscriptViewConfig = state.taskTranscriptViewConfig ?? .everything
            } else {
                logger.notice("loadPersistedState: session=\(self.session.name, privacy: .public) no state on disk — using defaults autoRunNextTask=true autoRunInterruptedTasks=true")
                // No per-session state — fall back to the shared default assignments (from bundled
                // defaults, already migrated to (provider, model) by AppDefaults). New sessions get
                // this the first time they're opened.
                agentAssignments = shared.defaultAgentAssignments
            }
        } catch {
            logger.error("Failed to load session state: \(error.localizedDescription)")
            agentAssignments = shared.defaultAgentAssignments
        }

        // Resolve the assignments through `AgentAssignmentResolution` — the rule lives there so
        // it is testable (this target has no test bundle) and stated once. Its contract in one
        // line: LOADING NEVER DELETES. A saved assignment whose provider is not configured is
        // kept and reported, never cleared.
        //
        // The version this replaced pruned such assignments, guarded only by "the provider list
        // is not EMPTY" — all-or-nothing, so a PARTIALLY loaded list passed it and deleted
        // exactly the roles whose providers had not arrived yet. `agentAssignments.didSet`
        // persists, so that was immediate and permanent. It cost this session its Codex and
        // DeepSeek models on 2026-09-20; `builtin.codex-chatgpt` is credentialed from
        // ~/.codex/auth.json rather than the Keychain, which makes it a natural straggler.
        //
        // A genuinely stale assignment now fails VISIBLY instead: `ConfigValidationView` renders
        // "Provider not configured" and `start()` refuses via its `unqualifiedRoles` guard, with
        // the user's choice intact to re-pick or restore.
        let resolution = AgentAssignmentResolution.resolve(
            saved: agentAssignments,
            configuredProviderIDs: Set(shared.llmKit.providers.map(\.id)),
            defaults: shared.defaultAgentAssignments
        )
        if resolution.assignments != agentAssignments {
            agentAssignments = resolution.assignments
        }
        // Logged because the destructive path logged only what it SUBSTITUTED, never what it
        // removed — which is why recovering the lost values took archaeology instead of a grep.
        for (role, assignment) in resolution.unavailable {
            let reason = assignment.modelID.isEmpty
                ? "the saved model id is empty"
                : "provider \(assignment.providerID) is not configured (yet)"
            logger.notice("Assignment KEPT but unavailable in session \(self.session.name, privacy: .public): \(role.rawValue, privacy: .public) → \(assignment.providerID, privacy: .public)/\(assignment.modelID, privacy: .public) — \(reason, privacy: .public). The role reads as invalid until it is; nothing was changed.")
        }
        for (role, assignment) in resolution.healed {
            logger.notice("Auto-assigned \(role.rawValue, privacy: .public) → \(assignment.providerID, privacy: .public)/\(assignment.modelID, privacy: .public) [bundled default] in session \(self.session.name, privacy: .public)")
        }

        // Load message history for up-arrow recall (per-session).
        if let data = UserDefaults.standard.data(forKey: sessionHistoryKey),
           let history = try? JSONDecoder().decode([String].self, from: data) {
            messageHistory = history
        }

        // Load channel log. The transcript store owns the resident tail off-main: give it read access
        // to the log, then load the initial tail (which resets the primary provider). Legacy
        // channel_log.json migration happens inside the persistence layer on first access.
        do {
            let pm = persistenceManager
            await transcriptStore.setLogReaders(
                loadFull: { try await pm.loadFullChannelLog() },
                loadTail: { limit in try await pm.loadChannelLogTail(limit: limit) }
            )
            try await transcriptStore.loadInitialTail()
        } catch {
            let msg = "Failed to load channel log: \(error)"
            logger.error("\(msg, privacy: .public)")
            shared.startupError = msg
        }

        // Load tasks with status corrections.
        do {
            // The global archived/deleted store. First call runs the one-time per-session →
            // global migration; later calls return the shared instance.
            let inactiveStore = try await shared.ensureInactiveTaskStore()
            // The global template library. Loads (or starts empty); the per-session → global template
            // migration is deferred to a later build. Non-fatal — a failure just means template lookups
            // fall back to per-session copies this launch, never a failed session load.
            let templateLibrary = try? await shared.ensureTemplateLibraryStore()

            var savedTasks: [AgentTask]
            do {
                savedTasks = try await persistenceManager.loadTasks()
            } catch let decodeError as DecodingError {
                // Corrupt tasks.json: move it aside (preserving it for manual recovery) and start
                // this session with an empty active list rather than failing the entire session
                // load over one bad element. Mirrors the inactive-store / channel-log resilience.
                // Non-decode errors (IO/permissions) still propagate to the outer catch below.
                if let moved = try? await persistenceManager.quarantineCorruptTasksFile() {
                    logger.error("tasks.json was corrupt (\(decodeError.localizedDescription, privacy: .public)); quarantined to \(moved.lastPathComponent, privacy: .public) and starting with an empty task list")
                } else {
                    logger.error("tasks.json was corrupt and could not be quarantined: \(decodeError.localizedDescription, privacy: .public)")
                }
                savedTasks = []
            }

            // Templates are global now (in the library). Once the migration has durably run, drop any
            // that remain in this session's file — normally none (the migration strips them). This is
            // the backstop for a strip that failed for this session, so a template never lives in both
            // the library and a session (which would double it in every union read). Before dropping a
            // straggler, ensure it's actually IN the library (re-migrate one the batch collect skipped,
            // e.g. a transient read error), so a straggler is never dropped into nonexistence.
            // Gated on the library being PERSISTABLE: if it can't save (rare corrupt-file case), keep
            // templates per-session rather than stripping them into an unsavable library (lost on quit).
            // Re-migrate any isTemplate straggler the batch collect missed, then drop from this session's
            // load ANY task the library owns — an isTemplate straggler OR a stale pre-flip copy (a crash
            // mid-promote can leave the id in the session file as a NON-template while the library holds
            // the template; the library, the promote's destination, is the intended winner).
            if shared.hasMigratedTemplatesToLibrary, shared.templateLibraryIsPersistable, let templateLibrary {
                let libraryByID = Dictionary(
                    await templateLibrary.allTemplates().map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })

                // Record THIS session's own ops so a failed durable write can be rolled back SURGICALLY —
                // inverting only what this session did. A whole-library `restore(snapshot)` was wrong here:
                // sessions load concurrently (one VM per window), each mutating the shared global library,
                // so restoring the snapshot this session captured would discard a template ANOTHER session
                // committed in the meantime — silent permanent loss.
                var upsertedStragglers: [UUID] = []
                var evictedDemoteLosers: [AgentTask] = []
                var kept: [AgentTask] = []
                for task in savedTasks {
                    if task.isTemplate {
                        // A template still in this session's file. Re-migrate one the batch collect
                        // missed (transient read error); the session copy is dropped below once the
                        // library is durable.
                        if libraryByID[task.id] == nil {
                            await templateLibrary.upsert(task)
                            upsertedStragglers.append(task.id)
                        }
                        continue
                    }
                    guard let libraryCopy = libraryByID[task.id] else {
                        kept.append(task)
                        continue
                    }
                    // The id lives in BOTH the session file and the library — a crash mid-flip. Newest
                    // `updatedAt` wins, matching the active↔inactive reconciler: a committed DEMOTE wrote
                    // the session file (its destination) first, so the session copy is newer and is the
                    // winner; a committed PROMOTE's destination is the library, so the library copy is
                    // newer. When the session copy wins, evict the stale library template so the load-time
                    // backstop can't resurrect it (which silently reversed a committed demote before).
                    if task.updatedAt > libraryCopy.updatedAt {
                        await templateLibrary.removeTemplate(id: task.id)
                        evictedDemoteLosers.append(libraryCopy)
                        kept.append(task)
                    }
                    // else: library (the promote destination) wins — drop the stale session copy.
                }

                // Destination-durable-BEFORE-source-drop (mirrors the migration proper): only strip the
                // session copies once the library change is on disk. If it can't be persisted, SURGICALLY
                // invert only this session's ops (re-adding evicted losers, removing straggler upserts) and
                // keep this session's file untouched — nothing is lost, other sessions' concurrent changes
                // are preserved, and the backstop retries next launch.
                let libraryMutated = !upsertedStragglers.isEmpty || !evictedDemoteLosers.isEmpty
                if libraryMutated, await shared.persistTemplateLibraryNow() == false {
                    for id in upsertedStragglers { await templateLibrary.removeTemplate(id: id) }
                    for loser in evictedDemoteLosers { await templateLibrary.upsert(loser) }
                    logger.error("template library reconciliation could not be persisted; keeping session tasks intact")
                } else {
                    savedTasks = kept
                }
            }

            // Migration backstop: any archived/deleted tasks still in this session's file (a
            // session the one-time sweep didn't rewrite, or a crash mid-migration) move to the
            // global store. `merge` dedupes by id, so this is idempotent and never duplicates.
            let strayInactive = savedTasks.filter { $0.disposition != .active }
            if !strayInactive.isEmpty {
                await inactiveStore.merge(strayInactive)
                savedTasks.removeAll { $0.disposition != .active }
            }

            // Auto-archive stale completed tasks out to the global store — ONLY when the user has
            // opted in via Settings. This load-time sweep previously ran UNCONDITIONALLY (it ignored
            // `autoArchiveCompletedEnabled`), silently archiving recently-completed tasks on every
            // launch; it now honors the setting and its configured cutoff, matching the task-create /
            // session-start sweep (`TaskStore.autoArchiveStaleCompletedIfEnabled`).
            var archivedAnyStale = false
            if shared.autoArchiveCompletedEnabled {
                let cutoff = Date().addingTimeInterval(-Double(shared.autoArchiveCutoffHours) * 3600)
                var staleArchived: [AgentTask] = []
                savedTasks.removeAll { task in
                    guard task.status == .completed, task.disposition == .active, task.updatedAt < cutoff else { return false }
                    var archived = task
                    archived.disposition = .archived
                    staleArchived.append(archived)
                    return true
                }
                if !staleArchived.isEmpty {
                    await inactiveStore.merge(staleArchived)
                    archivedAnyStale = true
                }
            }

            // Cross-store reconciliation for a crash mid-move: a task can transiently exist in BOTH
            // this session's active file and the global inactive store (the disposition move writes
            // the destination durably, then the source removal lands on a separate coalesced write —
            // a crash in that gap leaves a duplicate). Resolve by newest `updatedAt`, which every
            // move stamps: a newer-or-equal global copy means the task belongs inactive → drop it
            // from the active set here; a newer active copy means an unfinished restore → drop the
            // stale global copy.
            let globalInactive = await inactiveStore.all()
            var removedStaleGlobal = false
            if !globalInactive.isEmpty {
                var inactiveByID: [UUID: AgentTask] = [:]
                for t in globalInactive { inactiveByID[t.id] = t }
                var staleGlobalIDs: [UUID] = []
                savedTasks.removeAll { active in
                    guard let g = inactiveByID[active.id] else { return false }
                    if g.updatedAt >= active.updatedAt { return true }   // inactive wins → drop active copy
                    staleGlobalIDs.append(active.id)                     // active wins → global copy is stale
                    return false
                }
                for id in staleGlobalIDs { await inactiveStore.remove(id: id) }
                removedStaleGlobal = !staleGlobalIDs.isEmpty
            }

            // Before stripping these inactive tasks from this session's file, make sure the global
            // file durably has them. If the global store can't be persisted (corrupt/failed file),
            // KEEP the per-session copies — don't strip — so nothing is lost. The status-change-only
            // case (no inactive moved) always persists.
            let movedToGlobal = !strayInactive.isEmpty || archivedAnyStale || removedStaleGlobal
            let canStripSessionFile = movedToGlobal ? await shared.persistInactiveTasksNow() : true

            // `tasks` now holds only this session's active tasks.
            tasks = savedTasks

            // Back-fill the immutable origin sessionID on legacy per-session tasks that predate the
            // field (nil). New tasks get stamped by the store on creation; this stamps the already-
            // persisted ones (idempotent — re-runs each launch until the next save writes it through).
            for i in savedTasks.indices where savedTasks[i].sessionID == nil {
                savedTasks[i].sessionID = session.id
            }
            let standaloneStore = TaskStore(inactiveStore: inactiveStore, sessionID: session.id, templateLibrary: templateLibrary, templateLibraryPersistable: shared.templateLibraryIsPersistable)
            taskStore = standaloneStore
            await wireDurablePersistHooks(on: standaloneStore)
            await standaloneStore.restore(savedTasks)
            // No worker survives a quit: repair launch state now, through the store (typed
            // transitions), so a session that is never started doesn't show dead work as running.
            let reconciled = await standaloneStore.reconcileAfterLaunch()
            tasks = await standaloneStore.allTasks()
            // The store is the file's writer from here on. Write at once only when the load repaired
            // something AND stripping this session's inactive copies is safe (the global file durably
            // has them); otherwise the file is left as-is until the next real mutation.
            let persistPM = persistenceManager
            await standaloneStore.attachPersistence(
                save: { snapshot in try await persistPM.saveTasks(snapshot) },
                writeNow: canStripSessionFile && (movedToGlobal || reconciled)
            )
            await standaloneStore.setOnChange { [weak self, weak standaloneStore] in
                Task { @MainActor [weak self, weak standaloneStore] in
                    guard let self, let store = standaloneStore else { return }
                    self.taskApplyGeneration &+= 1
                    let myGen = self.taskApplyGeneration
                    let allTasks = await store.allTasks()
                    guard myGen == self.taskApplyGeneration else { return }
                    self.tasks = allTasks
                    self.updateTaskOverlay()
                }
            }
        } catch {
            let msg = "Failed to load tasks: \(error)"
            logger.error("\(msg, privacy: .public)")
            shared.startupError = msg
        }

        // Load timer history (timer_events.json) for the Timers history pane. Failure here
        // is non-fatal — an empty timer history just means "first run" or a corrupted file we
        // can rebuild as new events come in.
        do {
            let savedEvents = try await persistenceManager.loadTimerEvents()
            timerHistory = savedEvents.sorted { $0.timestamp > $1.timestamp }
        } catch {
            logger.error("Failed to load timer events: \(error.localizedDescription)")
        }

        // Persisted scheduled wakes are loaded fresh from disk by the runtime on every
        // `start()` call via the `loadPersistedWakes` closure wired below — both cold
        // launch AND `restartForNewTask` use the same path, so wakes survive both app
        // quit and run_task restarts. No pre-load needed here.

        hasLoadedPersistedState = true

        // Now that every field has been settled at its loaded value, do exactly one
        // write to disk. The didSet writes were suppressed via isApplyingPersistedState
        // for the duration of this function — see the flag's docstring for the race
        // it's avoiding. We re-set the flag false here (in addition to the deferred
        // reset above) explicitly to make the ordering with the explicit save obvious
        // to a future reader. The deferred reset above still fires for safety.
        isApplyingPersistedState = false
        persistSessionStateAsync()
    }

    /// Starts this session's runtime with its per-session agent assignments.
    func start() async {
        guard !isRunning else { return }
        guard !isAborted else { return }

        let missingRoles = AgentRole.requiredRoles.filter { agentAssignments[$0] == nil }
        if !missingRoles.isEmpty {
            let names = missingRoles.map(\.displayName).joined(separator: ", ")
            shared.startupError = "Cannot start — missing configuration for: \(names)"
            return
        }

        // Hard fail: a required role's assigned model must still QUALIFY for that role — i.e. appear
        // in `availableModels(role)` (the same gate the picker and `allAgentConfigsValid` use). Enforced
        // HERE, not just at the UI buttons, so EVERY start path is covered — auto-start, onboarding
        // completion, and any direct `start()` call. `satisfies` is tri-state, so only a model KNOWN to
        // fail is rejected; the escape hatch is the per-model Caps override or reassigning.
        let unqualifiedRoles = AgentRole.requiredRoles.filter { role in
            guard let assignment = agentAssignments[role] else { return false }
            return !shared.llmKit.availableModels(role).contains {
                $0.providerID == assignment.providerID && $0.modelID == assignment.modelID
            }
        }
        if !unqualifiedRoles.isEmpty {
            let names = unqualifiedRoles.map(\.displayName).joined(separator: ", ")
            shared.startupError = "Cannot start — the assigned model doesn't meet requirements for: \(names)"
            return
        }

        var providers: [AgentRole: any LLMProvider] = [:]
        var configurations: [AgentRole: ModelConfiguration] = [:]
        var apiTypes: [AgentRole: ProviderAPIType] = [:]
        var visionByRole: [AgentRole: Bool] = [:]
        var documentsByRole: [AgentRole: Bool] = [:]
        var thinkingReplayByRole: [AgentRole: PreservedThinkingReplay] = [:]
        for role in AgentRole.allCases {
            guard let assignment = agentAssignments[role], !assignment.modelID.isEmpty else { continue }
            let providerID = assignment.providerID
            let modelID = assignment.modelID
            // Resolve the effective config FRESH (model facts + the per-(role, model) override) and
            // build the provider from IT — permissive, no clamp of the output cap.
            let override = shared.roleModelConfigOverride(role: role, providerID: providerID, modelID: modelID)
            let facts = shared.llmKit.modelInfo(providerID: providerID, modelID: modelID)
                ?? ModelInfo(providerID: providerID, modelID: modelID, displayName: modelID)
            let resolved = override.resolved(against: facts, name: facts.displayName)
            configurations[role] = resolved
            // One lookup feeds both the provider and its API type, so the runtime can never receive
            // one without the other (it refuses a provider that arrives without its type).
            guard let modelProvider = shared.llmKit.providers.first(where: { $0.id == providerID }) else {
                shared.startupError = "Failed to create provider for \(role.displayName): Provider not found: \(providerID)"
                return
            }
            providers[role] = shared.llmKit.makeProvider(configuration: resolved, provider: modelProvider)
            apiTypes[role] = modelProvider.apiType
            thinkingReplayByRole[role] = PreservedThinkingReplay(endpoint: modelProvider.endpoint)
            let injection = resolveInjectionCapabilities(providerID: providerID, modelID: modelID, roleLabel: role.displayName)
            visionByRole[role] = injection.vision
            documentsByRole[role] = injection.documents
        }

        var tuning: [AgentRole: AgentTuningConfig] = [:]
        for role in AgentRole.allCases {
            tuning[role] = AgentTuningConfig(
                pollInterval: agentPollIntervals[role] ?? 5,
                maxToolCalls: agentMaxToolCalls[role] ?? 100,
                messageDebounceInterval: agentMessageDebounceIntervals[role] ?? 1
            )
        }

        // Prepare the shared semantic engine (idempotent — only pays cost on first start across all sessions).
        let engine: SemanticSearchEngine
        do {
            engine = try await shared.ensureSemanticEngine()
        } catch {
            let msg = "Failed to prepare embedding model: \(error.localizedDescription)"
            logger.error("\(msg, privacy: .public)")
            shared.startupError = msg
            return
        }

        // Ensure shared memory store is loaded (runs re-embedding migrations exactly once).
        let sharedMemoryStore: MemoryStore
        do {
            sharedMemoryStore = try await shared.ensureMemoryStore()
        } catch {
            let msg = "Failed to prepare memory store: \(error.localizedDescription)"
            logger.error("\(msg, privacy: .public)")
            shared.startupError = msg
            return
        }

        // Shared global store of archived + deleted tasks. Normally already created during
        // loadPersistedState; re-ensure here so a failed earlier load still yields a valid store.
        let sharedInactiveStore: InactiveTaskStore
        do {
            sharedInactiveStore = try await shared.ensureInactiveTaskStore()
        } catch {
            let msg = "Failed to prepare archived/deleted task store: \(error.localizedDescription)"
            logger.error("\(msg, privacy: .public)")
            shared.startupError = msg
            return
        }
        // Global template library — non-fatal (template lookups fall back to per-session copies).
        let sharedTemplateLibrary = try? await shared.ensureTemplateLibraryStore()

        let newRuntime = OrchestrationRuntime(
            providers: providers,
            configurations: configurations,
            providerAPITypes: apiTypes,
            supportsVisionByRole: visionByRole,
            supportsDocumentsByRole: documentsByRole,
            preservedThinkingReplayByRole: thinkingReplayByRole,
            agentTuning: tuning,
            semanticSearchEngine: engine,
            usageStore: shared.usageStore,
            autoAdvanceEnabled: autoRunNextTask,
            autoRunInterruptedTasks: autoRunInterruptedTasks,
            memoryStore: sharedMemoryStore,
            inactiveTaskStore: sharedInactiveStore,
            templateLibrary: sharedTemplateLibrary,
            templateLibraryPersistable: shared.templateLibraryIsPersistable,
            liveActivityTracker: shared.liveActivityTracker,
            validationMetricsLedger: .shared
        )
        // Bridge per-session attachment persistence into the runtime so the new
        // attachment-aware tools (create_task / task_update / task_complete) can
        // resolve IDs and ingest local files.
        let pm = persistenceManager
        await newRuntime.setAttachmentPersistence(
            loader: { id, filename in await pm.loadAttachmentData(id: id, filename: filename) },
            saver: { attachment in try await pm.saveAttachment(attachment) },
            urlProvider: { id, filename in pm.attachmentURL(id: id, filename: filename) },
            syncURLProvider: { id, filename in pm.attachmentURL(id: id, filename: filename) }
        )
        // Push the current attachment-size caps from SharedAppState into the runtime so
        // the registry's per-file cap and the per-message aggregate cap match the user's
        // configured limits — at start here, and on every later Settings change (the observer
        // below, plus one more push once this runtime is the session's).
        await newRuntime.setMaxAttachmentBytesPerFile(shared.maxAttachmentBytesPerFile)
        await newRuntime.setMaxAttachmentBytesPerMessage(shared.maxAttachmentBytesPerMessage)
        shared.registerAttachmentCapsObserver(session.id) { [weak self] in
            self?.pushAttachmentCapsToRuntime()
        }
        // Tool-security configuration (Settings). Applied to each Brown at spawn; changes take
        // effect on the next session start (consistent with the other start-time settings).
        await newRuntime.setToolSecurity(
            globalPolicy: shared.globalToolPolicies
        )
        // Orchestration settings (summarizer / retrieval / validation / security behavior): the
        // resolved app-wide-default-with-this-session's-override snapshot, applied at start and
        // pushed live on change (below + orchestrationOverride.didSet).
        await newRuntime.setOrchestrationSettings(resolvedOrchestrationSettings)
        // Worker-pool capacity ("Max simultaneous tasks" in Settings): applied at start
        // and pushed live on change.
        await newRuntime.setWorkerCapacity(shared.maxSimultaneousTasks)
        await newRuntime.setMaxChildTasksPerTask(shared.maxChildTasksPerTask)
        // Compaction-diff debug capture (Debug menu toggle): applied at start, pushed live on change.
        await newRuntime.setCompactionDiffCapture(enabled: shared.captureCompactionDiffs)
        // Apply later Settings changes to this session immediately (no restart). Re-registering on
        // each start() replaces any prior closure for this session.
        shared.registerToolSecurityObserver(session.id) { [weak self] in
            self?.pushToolSecurity()
        }
        shared.registerTaskLimitsObserver(session.id) { [weak self] in
            guard let self else { return }
            let capacity = self.shared.maxSimultaneousTasks
            let childLimit = self.shared.maxChildTasksPerTask
            Task {
                await self.runtime?.setWorkerCapacity(capacity)
                await self.runtime?.setMaxChildTasksPerTask(childLimit)
            }
        }
        shared.registerCompactionDiffCaptureObserver(session.id) { [weak self] in
            guard let self else { return }
            let enabled = self.shared.captureCompactionDiffs
            Task { await self.runtime?.setCompactionDiffCapture(enabled: enabled) }
        }
        // Auto-archive policy: push Settings changes to this session's store immediately (no
        // restart). The next task creation (or the next launch) then sweeps at the new cutoff.
        shared.registerAutoArchivePolicyObserver(session.id) { [weak self] in
            guard let self else { return }
            let enabled = self.shared.autoArchiveCompletedEnabled
            let interval = TimeInterval(self.shared.autoArchiveCutoffHours) * 3600
            Task { await self.taskStore?.setAutoArchivePolicy(enabled: enabled, interval: interval) }
        }
        // Rebuild + push this session's LLM providers when an assigned model config changes, so a
        // model swap takes effect on the next task without a session restart.
        shared.registerModelAssignmentObserver(session.id) { [weak self] in
            self?.scheduleProviderRefresh()
        }
        // Push app-wide orchestration-setting changes to this session's runtime immediately (a
        // per-session override change is pushed directly by orchestrationOverride.didSet).
        shared.registerOrchestrationSettingsObserver(session.id) { [weak self] in
            self?.pushOrchestrationSettingsToRuntime()
        }

        // Per-session MCP host: create once and reuse across runtime restarts so a task
        // restart never re-launches the configured servers. Observers push status to
        // SharedAppState for the settings UI.
        let mcpConfigs = shared.mcpServers
        if mcpHost == nil {
            let host = MCPClientHost(secretStore: shared.mcpSecretStore)
            let sharedState = shared
            await host.setObservers(
                onToolsChanged: {},
                onStatusChanged: { [weak self] statuses in
                    Task { @MainActor in
                        sharedState.reportMCPStatuses(statuses)
                        self?.announceMCPFailuresIfNeeded(statuses)
                    }
                }
            )
            await host.start(configs: mcpConfigs)
            shared.registerMCPHost(host)
            mcpHost = host
        }
        await newRuntime.setMCPHost(mcpHost)

        runtime = newRuntime
        // A cap changed between the start-time push above and now found no runtime to push to.
        pushAttachmentCapsToRuntime()
        isRunning = true

        // Hand the session's tasks to the runtime's store, which takes over `tasks.json`. The previous
        // store (standalone, or the prior run's live store) is retired FIRST — after its in-flight
        // write lands — so it can never write a stale snapshot over its successor's, and its own
        // state (not the main-actor mirror, which can lag) is what the new store starts from.
        let tasksToRestore: [AgentTask]
        if let previousStore = taskStore {
            await previousStore.retirePersistence()
            tasksToRestore = await previousStore.allTasks()
        } else {
            tasksToRestore = tasks
        }
        let liveStore = await newRuntime.taskStore
        if !tasksToRestore.isEmpty {
            await liveStore.restore(tasksToRestore)
        }
        let livePersistPM = persistenceManager
        await liveStore.attachPersistence(save: { snapshot in try await livePersistPM.saveTasks(snapshot) }, writeNow: true)
        // Adopt the live store at once: edits made while the rest of start() runs must land on the
        // store that persists them, not on the retired one (whose writes are gone for good).
        if let previousStore = taskStore, previousStore !== liveStore {
            await previousStore.setOnChange { }
        }
        taskStore = liveStore

        await newRuntime.setOnAbort { [weak self] reason in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isAborted = true
                self.abortReason = reason
                self.isRunning = false
                self.processingRoles.removeAll()
                self.processingInstances.removeAll()
                self.providerWaits.removeAll()
                self.toolExecutingByRole.removeAll()
                self.toolExecutingByInstance.removeAll()
                self.agentToolNames.removeAll()
                self.agentToolNamesByInstance.removeAll()
                self.inspectorStore.clearAll()
                self.inspectedRunIDs = []
                self.runtime = nil
                // No runtime, no wake will fire: a chip for one would promise a run that won't happen.
                self.activeTimers = []
            }
        }

        // Like the inspector feeds below, these drop events from a runtime that is no longer the
        // live one — a late "processing" from a stopped agent must not relight a cleared card.
        // Re-reads the board after the hop instead of trusting the delivered snapshot: the hops are
        // unordered, so an older snapshot could otherwise land last and stick.
        newRuntime.setOnProviderWaitsChanged { [weak self, weak newRuntime] _ in
            Task { @MainActor [weak self] in
                guard let self, let newRuntime, self.runtime === newRuntime else { return }
                let waits = newRuntime.providerWaitBoard.waits
                if self.providerWaits != waits { self.providerWaits = waits }
            }
        }

        await newRuntime.setOnProcessingStateChange { [weak self, weak newRuntime] ref, isProcessing in
            Task { @MainActor [weak self] in
                guard let self, let newRuntime, self.runtime === newRuntime else { return }
                if isProcessing {
                    self.processingInstances.insert(ref)
                } else {
                    self.processingInstances.remove(ref)
                }
                // The role view is DERIVED from the instance set, never maintained in
                // parallel: remove-by-role extinguished the whole role's badge while
                // another same-role instance (a second worker, a concurrent evaluator)
                // was still mid-call.
                let rebuiltRoles = Set(self.processingInstances.map(\.role))
                if self.processingRoles != rebuiltRoles {
                    self.processingRoles = rebuiltRoles
                }
            }
        }

        await newRuntime.setOnToolExecutionStateChange { [weak self, weak newRuntime] ref, toolName, started in
            Task { @MainActor [weak self] in
                guard let self, let newRuntime, self.runtime === newRuntime else { return }
                // Role-collapsed view (legacy cards).
                var counts = self.toolExecutingByRole[ref.role] ?? [:]
                if started {
                    counts[toolName, default: 0] += 1
                } else if let n = counts[toolName] {
                    if n <= 1 { counts.removeValue(forKey: toolName) } else { counts[toolName] = n - 1 }
                }
                if counts.isEmpty {
                    self.toolExecutingByRole.removeValue(forKey: ref.role)
                } else {
                    self.toolExecutingByRole[ref.role] = counts
                }
                // Per-instance view (the re-key).
                var instanceCounts = self.toolExecutingByInstance[ref] ?? [:]
                if started {
                    instanceCounts[toolName, default: 0] += 1
                } else if let n = instanceCounts[toolName] {
                    if n <= 1 { instanceCounts.removeValue(forKey: toolName) } else { instanceCounts[toolName] = n - 1 }
                }
                if instanceCounts.isEmpty {
                    self.toolExecutingByInstance.removeValue(forKey: ref)
                } else {
                    self.toolExecutingByInstance[ref] = instanceCounts
                }
            }
        }

        await newRuntime.setOnAgentStarted { [weak self, weak newRuntime] ref, toolNames in
            Task { @MainActor [weak self] in
                guard let self, let newRuntime, self.runtime === newRuntime else { return }
                self.agentToolNames[ref.role] = toolNames
                self.agentToolNamesByInstance[ref] = toolNames
            }
        }

        let channel = await newRuntime.channel
        // Defensive: never leak a prior subscription. `start()` is guarded by `!isRunning` and
        // the stop path nils this out via quiesceChannelStream, so it's normally already nil —
        // but cancelling before reassigning keeps a single live stream an invariant regardless
        // of how a future restart path is wired.
        channelStreamTask?.cancel()
        channelStreamTask = Task { @MainActor [weak self] in
            for await message in channel.stream() {
                guard let self else { break }
                // Disk FIRST, synchronously: a task cancellation at the `ingest` suspension below must
                // never skip persisting a message the stream already delivered.
                self.enqueueChannelAppendForPersist(message)  // disk (debounced JSONL)
                await self.transcriptStore.ingest(message)    // display (off-main fan-out + cap)
                self.shared.speechController.handle(message)
            }
        }

        agentActivityReconcileTask?.cancel()
        agentActivityReconcileTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.agentActivityReconcileInterval)
                guard !Task.isCancelled, let self else { return }
                await self.reconcileAgentActivityIndicators()
            }
        }

        let liveTaskStore = await newRuntime.taskStore
        // Detach the standalone store's callback before adopting the live one. Otherwise a
        // late mutation on the now-orphaned standalone store would fire its onChange, win the
        // generation race with fresh data from the WRONG (stale) store, and clobber `tasks`.
        if let oldStore = self.taskStore, oldStore !== liveTaskStore {
            await oldStore.setOnChange { }
        }
        self.taskStore = liveTaskStore
        // The live store was built inside the runtime before the session id was known; stamp it now so
        // tasks Smith creates carry this session's immutable origin id.
        await liveTaskStore.setSessionID(session.id)
        await wireDurablePersistHooks(on: liveTaskStore)
        // `[weak liveTaskStore]` matters: this closure is stored ON the store, so a strong
        // capture is a store→closure→store cycle that leaks the store (and its task state)
        // when the view model is discarded without another start() — session deletion.
        // Mirrors the standalone-store registration above.
        await liveTaskStore.setOnChange { [weak self, weak liveTaskStore] in
            Task { @MainActor [weak self, weak liveTaskStore] in
                guard let self, let store = liveTaskStore else { return }
                self.taskApplyGeneration &+= 1
                let myGen = self.taskApplyGeneration
                let allTasks = await store.allTasks()
                guard myGen == self.taskApplyGeneration else { return }
                self.tasks = allTasks
                self.updateTaskOverlay()
            }
        }
        // Edits that landed on the live store before this observer existed would otherwise not show
        // until the next change.
        taskApplyGeneration &+= 1
        tasks = await liveTaskStore.allTasks()
        updateTaskOverlay()

        // Auto-archive policy ("Auto-archive completed tasks" in Settings): push it into the store
        // BEFORE the launch sweep so the first sweep honors the user's choice, then run the gated
        // sweep. Cutoff is stored in hours (the user-facing unit); the store works in seconds.
        await liveTaskStore.setAutoArchivePolicy(
            enabled: shared.autoArchiveCompletedEnabled,
            interval: TimeInterval(shared.autoArchiveCutoffHours) * 3600
        )
        await liveTaskStore.autoArchiveStaleCompletedIfEnabled()

        // Every inspector feed below checks it still belongs to the live runtime. Agents and
        // evaluators hold these closures past a stop (an in-flight review can finish afterwards);
        // without the check a late event would repopulate an inspector that stop just cleared.
        await newRuntime.setOnRunSessionChanged { [weak self, weak newRuntime] sessionID in
            Task { @MainActor [weak self] in
                guard let self, let newRuntime, self.runtime === newRuntime,
                      let sessionID, !self.inspectedRunIDs.contains(sessionID) else { return }
                self.inspectedRunIDs.append(sessionID)
            }
        }

        await newRuntime.setOnLLMCallRecorded { [weak self, weak newRuntime] ref, event in
            Task { @MainActor [weak self] in
                guard let self, let newRuntime, self.runtime === newRuntime else { return }
                self.inspectorStore.appendCall(event, for: ref)
            }
        }

        await newRuntime.setOnContextChanged { [weak self, weak newRuntime] ref, messages in
            Task { @MainActor [weak self] in
                guard let self, let newRuntime, self.runtime === newRuntime else { return }
                self.inspectorStore.updateLiveContext(messages, for: ref)
            }
        }

        await newRuntime.setOnEvaluationRecorded { [weak self, weak newRuntime] record in
            Task { @MainActor [weak self] in
                guard let self, let newRuntime, self.runtime === newRuntime else { return }
                self.inspectorStore.appendEvaluation(record)
            }
        }

        await newRuntime.setOnCompactionCaptured { [weak self, weak newRuntime] capture in
            Task { @MainActor [weak self] in
                guard let self, let newRuntime, self.runtime === newRuntime else { return }
                self.appendCompactionCapture(capture)
            }
        }

        await newRuntime.setOnLearnedModelOutputLimit { [weak self] providerID, modelID, limit in
            Task { @MainActor [weak self] in
                self?.shared.learnModelOutputLimit(providerID: providerID, modelID: modelID, limit: limit)
            }
        }

        // Restore prior timer history into the runtime's event log so subsequent appends
        // join an existing series rather than start fresh on each launch.
        let priorEvents = timerHistory
        let eventLog = await newRuntime.timerEventLog
        if !priorEvents.isEmpty {
            await eventLog.restore(priorEvents)
        }
        await eventLog.setOnChange { [weak self, weak eventLog] in
            Task { @MainActor [weak self, weak eventLog] in
                guard let self, let log = eventLog else { return }
                self.timerApplyGeneration &+= 1
                let myGen = self.timerApplyGeneration
                let snapshot = await log.allEvents()
                guard myGen == self.timerApplyGeneration else { return }
                self.timerHistory = snapshot
                self.persistTimerEvents(snapshot)
            }
        }

        // Surface timer events into the channel as system messages when the user has the
        // Debug → Show Timer Activity toggle enabled, and snapshot the wake list to disk
        // on every lifecycle event so reminders survive an app quit. We snapshot here
        // (rather than only on `.scheduled`) because cancellations and fires also mutate
        // the in-memory list (cancellation removes a wake; recurrence-fire replaces one
        // wake with the next-occurrence wake).
        //
        // The closure delegates to `handleTimerEvent` on MainActor so both side effects
        // run sequentially in one async context. The prior implementation wrapped each
        // side effect in its own inner `Task { @MainActor in ... }`, so the channel
        // post and the wake snapshot raced — the on-disk wake snapshot could land
        // before the transcript message hit the channel, scrambling visible order.
        await newRuntime.setOnTimerEventForChannel { [weak self] event in
            await self?.handleTimerEvent(event)
        }

        // Wire the disk-replay loader. The runtime calls this from inside `start()` —
        // every restart path (cold launch AND `restartForNewTask`) — so wakes survive both
        // app quit and run_task restarts. The snapshot is loaded fresh from disk each time
        // rather than cached, so it always reflects the latest persisted state.
        let persistence = persistenceManager
        let logger = self.logger
        // Errors propagate: the runtime reports a failed save, and on a failed load keeps the queue in
        // memory rather than overwriting the file it couldn't read.
        await newRuntime.setPendingScheduledRunQueuePersistence(
            load: {
                try await persistence.loadPendingScheduledRunQueue()
            },
            persist: { entries in
                try await persistence.savePendingScheduledRunQueue(entries)
            }
        )

        // Per-session persistence for the notification delivery ledger — the effectively-once floor
        // that dedups a fired wake across an app restart (a fired-and-delivered wake whose id is on
        // disk is recognized as a duplicate, not re-fired). Wired before the runtime starts so the
        // broker seeds from disk and its per-settle flushes land next to the other per-session state.
        // Errors propagate: the runtime surfaces a failed load (and then leaves the file untouched)
        // and the broker surfaces a failed save.
        await newRuntime.setDeliveryLedgerPersistence(
            load: {
                try await persistence.loadDeliveryLedger()
            },
            persist: { ledger in
                try await persistence.saveDeliveryLedger(ledger)
            }
        )

        // Root for per-task persistent evidence directories (worker/validator evidence artifacts
        // live under <session>/tasks/<taskID>/evidence, out of the user's project tree).
        await newRuntime.setTaskWorkspaceRoot(persistence.sessionWorkspaceDirectory)

        // Per-session persistence for the pending-user-message buffer (messages typed while
        // Smith was stopped / starting). Wired before the runtime starts so enqueues persist
        // and a fresh runtime reseeds undelivered messages after a crash.
        await newRuntime.setPendingUserMessagePersistence(
            load: {
                do {
                    return try await persistence.loadPendingUserMessages()
                } catch {
                    logger.error("Failed to load pending user messages: \(error.localizedDescription)")
                    return []
                }
            },
            persist: { messages in
                do {
                    try await persistence.savePendingUserMessages(messages)
                } catch {
                    logger.error("Failed to persist pending user messages: \(error.localizedDescription)")
                }
            }
        )

        // Lets the runtime recover a user message that reached the transcript but not the pending
        // buffer (send-during-restart race). A small tail is enough — recovery only inspects the
        // last conversational message.
        await newRuntime.setRecentChannelMessagesLoader {
            do {
                // The count is discarded here, so don't pay for it: `loadChannelLogTail` scans the
                // WHOLE log to produce one, which cost about a second and a 345 MB allocation to
                // look at 32 messages. This reads a bounded window off the end instead.
                return try await persistence.loadRecentChannelMessages(limit: 32)
            } catch {
                logger.error("Failed to load channel-log tail for message recovery: \(error.localizedDescription)")
                return []
            }
        }

        await newRuntime.setLoadPersistedWakes { () async -> [ScheduledWake]? in
            do {
                return try await persistence.loadScheduledWakes()
            } catch {
                // nil (NOT []) signals a load failure so the runtime won't restore empty and let a
                // later persist overwrite the still-unread file.
                logger.error("Failed to load scheduled wakes for replay: \(error.localizedDescription)")
                return nil
            }
        }

        // The WakeScheduler owns WHEN to persist its wake list; the app supplies HOW (the atomic
        // serial writer). Replaces the old timer-event-driven snapshot write.
        let wakesWriter = scheduledWakesWriter
        await newRuntime.setPersistScheduledWakes { wakes in
            await wakesWriter.enqueue(wakes)
        }

        // Task watches that post macOS notifications reach the app's notification service, which
        // checks permission at delivery and tags each banner with this session so a click opens the
        // right Task Detail window.
        let taskNotifications = shared.taskNotifications
        let notificationSessionID = session.id
        await newRuntime.setExternalRecipientTarget(
            TaskWatchDelivery.macOSNotificationTarget,
            ClosureRecipientTarget { text, notification in
                await taskNotifications.deliver(text, for: notification, sessionID: notificationSessionID)
            }
        )

        // Per-session durable outbox for notifications queued for Smith until he drains them.
        await newRuntime.setPendingDeliveryPersistence(
            load: {
                try await persistence.loadPendingDelivery()
            },
            persist: { items in
                try await persistence.savePendingDelivery(items)
            }
        )

        await newRuntime.start()

        // After Smith starts the active-timers list may already contain restored wakes for
        // .scheduled tasks — refresh once so the View → Timers panel shows them.
        await refreshActiveTimers()
    }

    /// The latest attachment-cap push. Each push waits for the one before it, and reads the caps
    /// when it RUNS, so a burst of changes (a slider drag) lands in order and ends on the latest values.
    private var attachmentCapsPush: Task<Void, Never>?

    /// Pushes the current attachment-size caps to this session's runtime (`registerAttachmentCapsObserver`).
    private func pushAttachmentCapsToRuntime() {
        let previous = attachmentCapsPush
        attachmentCapsPush = Task { [weak self] in
            await previous?.value
            guard let self, let runtime = self.runtime else { return }
            await runtime.setMaxAttachmentBytesPerFile(self.shared.maxAttachmentBytesPerFile)
            await runtime.setMaxAttachmentBytesPerMessage(self.shared.maxAttachmentBytesPerMessage)
        }
    }

    /// Re-reads the currently-active wakes from Smith. Cheap; the agent stores the list
    /// in-memory and there are typically only a handful at any time.
    func refreshActiveTimers() async {
        guard let runtime else {
            activeTimers = []
            return
        }
        // Nil = no live Smith (mid-restart) — keep the last known list rather than
        // flashing the timers panel empty for the teardown window.
        let wakes = await runtime.currentScheduledWakes()
        // A Stop (or restart) during that await replaced or cleared the runtime; its answer is
        // about wakes that will never fire, and must not overwrite what the Stop set.
        guard self.runtime === runtime else { return }
        if let wakes {
            activeTimers = wakes
        }
    }

    /// Cancels a scheduled timer by id. Returns true if anything was cancelled.
    @discardableResult
    func cancelTimer(id: UUID) async -> Bool {
        guard let runtime else { return false }
        let cancelled = await runtime.cancelScheduledWake(id: id)
        if cancelled { await refreshActiveTimers() }
        return cancelled
    }

    /// Renders a single transcript line for a timer event when the Debug toggle is on.
    /// Surfaces a clock icon, a smart time (date elided when today, "Tomorrow" when relevant),
    /// and a friendly action summary parsed from the imperative — `run_task: "Title"` rather
    /// than the verbose `Call \`run_task\` on <UUID> to start the task "Title".` form.
    private static func transcriptLine(for event: TimerEvent) -> String {
        let action = friendlyAction(for: event) ?? event.instructions
        switch event.kind {
        case .scheduled:
            let timeStr = event.scheduledFireAt.map(formatScheduledTime) ?? "(no time)"
            let recur = event.recurrenceDescription.map { " (\($0))" } ?? ""
            return "⏰ scheduled \(timeStr)\(recur) — \(action)"
        case .fired:
            let timeStr = event.scheduledFireAt.map(formatScheduledTime) ?? "(no time)"
            let coalesced = event.coalescedCount.map { " (+\($0 - 1) more)" } ?? ""
            return "⏰ fired \(timeStr)\(coalesced) — \(action)"
        case .cancelled:
            let label: String
            switch event.cancellationCause {
            case .replaced:        label = "rescheduled"
            case .taskTerminated:  label = "cancelled (task ended)"
            case .taskRemoved:     label = "cancelled (task archived or deleted)"
            case .agentTerminated: label = "cancelled (agent ended)"
            // Not a cancellation the user asked for: the repeat pattern simply has no further
            // occurrence, so the series retired itself. Saying "cancelled" would imply someone
            // stopped it — and until this row existed, nothing said anything at all.
            case .recurrenceExhausted: label = "series ended (no further occurrences)"
            case .userRequest, .none: label = "cancelled"
            }
            return "⏰ \(label) — \(action)"
        }
    }

    /// A friendly one-line action summary for a timer event — `Run: "Title"` rather than the
    /// verbose imperative. Prefers the event's STRUCTURED `action` (`bannerLabel`); the quoted
    /// title is scraped from the instructions (it's plain data, not a tool name). Falls back to
    /// the old verb-scrape only for events with no structured action (reminders, legacy rows),
    /// and returns nil when even that doesn't match so the caller shows the raw instructions.
    private static func friendlyAction(for event: TimerEvent) -> String? {
        let title = event.instructions.firstMatch(of: /"([^"]+)"/).map { String($0.output.1) }
        if let action = event.action {
            if let title { return "\(action.bannerLabel): \"\(title)\"" }
            return action.bannerLabel
        }
        let verb = event.instructions.firstMatch(of: /`([a-z_]+)`/).map { String($0.output.1) }
        guard let verb, let title else { return nil }
        return "\(verb): \"\(title)\""
    }

    /// Formats `date` as a short user-facing wake time. Drops the date when it's today,
    /// uses "Tomorrow" for the next day, and falls back to a short month/day label otherwise.
    private static func formatScheduledTime(_ date: Date) -> String {
        let timeFormatter = DateFormatter()
        timeFormatter.locale = Locale.current
        timeFormatter.timeZone = TimeZone.current
        timeFormatter.dateFormat = "h:mm a"
        let timeStr = timeFormatter.string(from: date)

        let calendar = Calendar.current
        if calendar.isDateInToday(date) {
            return timeStr
        }
        if calendar.isDateInTomorrow(date) {
            return "Tomorrow \(timeStr)"
        }
        let dateFormatter = DateFormatter()
        dateFormatter.locale = Locale.current
        dateFormatter.timeZone = TimeZone.current
        dateFormatter.dateFormat = "MMM d, h:mm a"
        return dateFormatter.string(from: date)
    }

    private func persistTimerEvents(_ events: [TimerEvent]) {
        let writer = timerEventsWriter
        Task { await writer.enqueue(events) }
    }

    /// Handles one timer-lifecycle event: post a transcript line if the user has
    /// the Debug toggle on, then snapshot the wakes list to disk. Both side
    /// effects run sequentially on MainActor so the visible order matches the
    /// on-disk order (transcript line first, snapshot second).
    private func handleTimerEvent(_ event: TimerEvent) async {
        if shared.showTimerActivityInTranscript, let runtime {
            let line = Self.transcriptLine(for: event)
            var meta: [String: AnyCodable] = [
                "messageKind": .kind(.timerActivity),
                "timerEventID": .string(event.id.uuidString),
                "timerEventKind": .string(event.kind.rawValue)
            ]
            if let taskID = event.taskID {
                meta["timerTaskID"] = .string(taskID.uuidString)
            }
            let channel = await runtime.channel
            await channel.post(ChannelMessage(
                sender: .system,
                content: line,
                metadata: meta
            ))
        }
        await snapshotAndPersistWakes()
    }

    /// Refreshes the `activeTimers` published property so the View → Timers panel updates on every
    /// schedule/fire/cancel. Disk persistence is NOT done here anymore — the `WakeScheduler` owns
    /// its own persistence (wired via `setPersistScheduledWakes`); this is purely the UI mirror.
    private func snapshotAndPersistWakes() async {
        guard let runtime else { return }
        guard let wakes = await runtime.currentScheduledWakes() else { return }
        activeTimers = wakes
    }

    /// Sends user input (with any pending attachments) to Smith.
    func sendMessage() async {
        let text = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !pendingAttachments.isEmpty else { return }

        if pendingAttachments.isEmpty, text.lowercased() == "/clear" {
            inputText = ""
            await clearConversation()
            return
        }
        if pendingAttachments.isEmpty, text.lowercased() == "/compact" {
            inputText = ""
            await compactConversation()
            return
        }

        guard let runtime else { return }

        let attachments = pendingAttachments
        inputText = ""
        pendingAttachments = []

        if !text.isEmpty {
            if messageHistory.last != text {
                messageHistory.append(text)
            }
            if messageHistory.count > Self.maxMessageHistory {
                messageHistory.removeFirst(messageHistory.count - Self.maxMessageHistory)
            }
            historyIndex = -1
            historyStash = ""
            persistMessageHistory()
        }

        // Persist attachment bytes to disk BEFORE handing the message to the runtime. The
        // runtime enqueues a persisted pending-user-message that references these bytes by id
        // and lazy-loads them from disk at delivery; if the save were still in flight (or the
        // app were killed) the drain could resolve nothing. Saved concurrently, then awaited.
        if !attachments.isEmpty {
            await withTaskGroup(of: Void.self) { group in
                for attachment in attachments {
                    group.addTask { [persistenceManager, logger] in
                        do {
                            try await persistenceManager.saveAttachment(attachment)
                        } catch {
                            logger.error("Failed to save attachment \(attachment.filename): \(error)")
                        }
                    }
                }
            }
        }

        await runtime.sendUserMessage(text, attachments: attachments)
    }

    enum HistoryDirection { case up, down }

    @discardableResult
    func navigateHistory(_ direction: HistoryDirection) -> Bool {
        guard !messageHistory.isEmpty else { return false }
        switch direction {
        case .up:
            if historyIndex == -1 {
                historyStash = inputText
                historyIndex = messageHistory.count - 1
            } else if historyIndex > 0 {
                historyIndex -= 1
            } else {
                return false
            }
            inputText = messageHistory[historyIndex]
            return true
        case .down:
            guard historyIndex >= 0 else { return false }
            if historyIndex < messageHistory.count - 1 {
                historyIndex += 1
                inputText = messageHistory[historyIndex]
            } else {
                historyIndex = -1
                inputText = historyStash
                historyStash = ""
            }
            return true
        }
    }

    func sendDirectMessage(to role: AgentRole, text: String) async {
        guard let runtime else { return }
        await runtime.sendDirectMessage(to: role, text: text)
    }

    func updateSystemPrompt(for role: AgentRole, prompt: String) async {
        guard let runtime else { return }
        await runtime.updateSystemPrompt(for: role, prompt: prompt)
    }

    // MARK: - Task actions

    func archiveTask(id: UUID) async {
        guard let taskStore else { return }
        if let task = tasks.first(where: { $0.id == id }), !task.status.isInProgress {
            await runtime?.terminateTaskAgents(taskID: id)
        }
        let succeeded = await taskStore.archive(id: id)
        if !succeeded {
            taskActionError = "This task is in progress and cannot be archived."
        }
    }

    /// Tells Smith — via a system notice, never a message in the user's name — that
    /// the user changed a task's state from the app UI. Without this, Smith's conversational
    /// context keeps treating a paused/stopped/deleted task as still in progress (it can't see
    /// deleted tasks via its tools, so its only knowledge is what it was last told), and it
    /// refuses to start new work. Capture the title BEFORE the mutation so a soft-deleted task
    /// (already gone from `tasks`) still names itself.
    private func notifySmithTaskStateChanged(
        _ action: UserTaskAction,
        taskID: UUID,
        title: String,
        message: String
    ) async {
        await runtime?.notifySmithOfUserTaskAction(
            action,
            taskID: taskID,
            text: "User action in the app: \(message) Task: \"\(title)\" (ID: \(taskID.uuidString)). No reply to the user is needed unless they ask about it."
        )
    }

    func deleteTask(id: UUID) async {
        guard let taskStore else { return }
        // `anyTask`, not `tasks`: a library template deleted via "Remove from Library" isn't in the
        // active list, and looking only there logged its deletion as "(unknown)".
        let task = anyTask(id: id)
        let title = task?.title ?? "(unknown)"
        if let task, !task.status.isInProgress {
            await runtime?.terminateTaskAgents(taskID: id)
        }
        let succeeded = await taskStore.softDelete(id: id)
        if succeeded {
            await notifySmithTaskStateChanged(.deleted, taskID: id, title: title, message: "The user deleted this task. It is no longer active — do not work on it, wait for it, or treat it as in progress.")
        } else if task?.status.isInProgress == true {
            taskActionError = "This task is in progress and cannot be deleted."
        } else {
            // A non-in-progress failure is a durable-write failure (e.g. a library template whose delete
            // couldn't be persisted) — not "in progress", which would be a flatly wrong explanation.
            taskActionError = "Couldn't delete \"\(title)\" — the change couldn't be saved. Please try again."
        }
    }

    func unarchiveTask(id: UUID) async {
        await taskStore?.unarchive(id: id)
    }

    func undeleteTask(id: UUID) async {
        guard let taskStore else { return }
        let task = anyTask(id: id)
        let title = task?.title ?? "(unknown)"
        guard await taskStore.undelete(id: id) else {
            taskActionError = "Couldn't recover \"\(title)\" — it's no longer in Recently Deleted, or the change couldn't be saved."
            return
        }
        // Smith was last told this task was deleted and must not be worked on; without this it
        // keeps treating the recovered task as gone.
        // A template restores to the Library, not the active list.
        let destination = task?.isTemplate == true ? "the template Library" : "the active list"
        await notifySmithTaskStateChanged(.undeleted, taskID: id, title: title, message: "The user recovered this task from Recently Deleted. It is back in \(destination); it has not been started.")
    }

    func permanentlyDeleteTask(id: UUID) async {
        guard let taskStore else { return }
        // No Smith notification here: a permanently-deleted task was already soft-deleted (Smith
        // was notified then), so it's already out of Smith's working set.
        let succeeded = await taskStore.permanentlyDelete(id: id)
        if succeeded {
            // The task is gone for good — purge its summary from the semantic corpus so it can
            // never resurface in search (recently-deleted only *hides* the summary; this erases it).
            await shared.purgeTaskSummary(id: id)
        } else {
            taskActionError = "This task is in progress and cannot be permanently deleted."
        }
    }

    func updateTaskDescription(id: UUID, description: String) async {
        guard let taskStore else { return }
        if let problem = await taskStore.updateDescription(id: id, description: description) {
            taskActionError = problem
        }
    }

    func createManualTask(
        title: String,
        description: String,
        isTemplate: Bool,
        templateInputDefinitions: [TemplateInputDefinition],
        templateInstanceTitleTemplate: String?,
        acceptanceCriteria: [AcceptanceCriterion],
        steps: [TaskStep],
        requiresUserAcceptance: Bool,
        requiredCapabilityTexts: [String]
    ) async -> Bool {
        guard let taskStore else { return false }
        let requiredCapabilities = RequiredCapability.makeAsWritten(requiredCapabilityTexts, addedBy: .user)
        if isTemplate, let problem = TemplateInputValidation.validateDefinitions(templateInputDefinitions) {
            taskActionError = problem
            return false
        }
        if isTemplate,
           let titleTemplate = templateInstanceTitleTemplate?.trimmingCharacters(in: .whitespacesAndNewlines),
           !titleTemplate.isEmpty,
           let problem = TemplateStringRenderer.validate(titleTemplate, allowedNames: Set(templateInputDefinitions.map(\.name))) {
            taskActionError = problem
            return false
        }
        // Checked before anything is stored so a mistyped `{{placeholder}}` leaves no half-built
        // task behind; `addTask` has no way to refuse one. The store re-checks each field it writes.
        if isTemplate {
            if let problem = TemplateInputValidation.firstProblem(
                authoringTemplateWithTitle: title.trimmingCharacters(in: .whitespacesAndNewlines),
                description: description.trimmingCharacters(in: .whitespacesAndNewlines),
                activeStepTexts: steps.filter(\.isActive).map(\.text),
                criteria: acceptanceCriteria,
                requiredCapabilityTexts: requiredCapabilities.map(\.text),
                definedNames: Set(templateInputDefinitions.map(\.name))
            ) {
                taskActionError = problem
                return false
            }
        }
        let task = await taskStore.addTask(
            title: title.trimmingCharacters(in: .whitespacesAndNewlines),
            description: description.trimmingCharacters(in: .whitespacesAndNewlines),
            isTemplate: isTemplate,
            templateInputDefinitions: isTemplate ? templateInputDefinitions : [],
            requiresUserAcceptance: requiresUserAcceptance,
            requiredCapabilities: requiredCapabilities
        )
        if isTemplate, let problem = await taskStore.setTemplateInstanceTitleTemplate(id: task.id, titleTemplate: templateInstanceTitleTemplate) {
            // The title template was validated above, so this is unreachable in practice — but a
            // half-built task left behind here would be a criteria-less, step-less orphan the user
            // never asked for, and the editor stays open so they'd likely create a second one.
            // Roll the creation back rather than leave that behind.
            _ = await taskStore.softDelete(id: task.id)
            taskActionError = problem
            return false
        }
        // Why a seed below was refused; the task itself survives such a refusal.
        var seedingProblem: String?
        if !acceptanceCriteria.isEmpty {
            // Unreachable today (a new task is `.pending`/`.scheduled` with no ledger). Reported
            // rather than discarded — but deliberately NOT rolled back, unlike the half-built
            // template above. The state left behind here is an ordinary task: title, description
            // and steps intact, just without criteria, which is a supported shape that validation
            // judges with its default stance. Deleting what the user just typed to avoid a valid
            // state is the worse outcome, and the acceptance editor fixes it in place.
            //
            // Returns FALSE, which is what actually reaches the user: `TaskEditorSheet` renders
            // `taskActionError` in-sheet only on the failure path, and on success it closes and
            // leaves the message to a sidebar alert that was never presented while the sheet
            // covered it. Returning true here would have made this the one thing worse than a
            // rollback — a task created without the criteria just written for it, silently.
            //
            // The duplicate-Create risk that argues for closing is handled by SAYING the task
            // exists, rather than by hiding the problem.
            if let problem = await taskStore.setAcceptanceCriteria(id: task.id, criteria: acceptanceCriteria) {
                seedingProblem = """
                    The task "\(task.title)" WAS created, but its acceptance criteria were rejected: \(problem)
                    Don't create it again — close this and add the criteria from the task's detail view.
                    """
            }
        }
        if seedingProblem == nil, !steps.isEmpty {
            // Reported, not rolled back — same reasoning as the criteria seed above. The task and
            // everything else the user typed survives; the step editor fixes the plan in place.
            if let problem = await taskStore.setSteps(id: task.id, steps: steps) {
                seedingProblem = """
                    The task "\(task.title)" WAS created, but its steps were rejected: \(problem)
                    Don't create it again — close this and add the steps from the task's detail view.
                    """
            }
        }
        // Smith is told about every task the user created that survived, including one whose
        // criteria or steps were refused above — it exists either way, and Smith would otherwise
        // create a duplicate when the user mentions the same work. After the seeding, so the notice
        // describes the task as stored. The runtime decides what is said and skips templates.
        await runtime?.notifySmithOfUserCreatedTask(taskID: task.id)
        if let seedingProblem {
            taskActionError = seedingProblem
            return false
        }
        return true
    }

    func updateTaskDefinition(
        id: UUID,
        title: String,
        description: String,
        isTemplate: Bool,
        templateInputDefinitions: [TemplateInputDefinition],
        templateInstanceTitleTemplate: String?
    ) async -> Bool {
        guard let taskStore else { return false }
        if let problem = await taskStore.updateDefinition(
            id: id,
            title: title,
            description: description,
            isTemplate: isTemplate,
            templateInputDefinitions: templateInputDefinitions,
            templateInstanceTitleTemplate: templateInstanceTitleTemplate
        ) {
            taskActionError = problem
            return false
        }
        return true
    }

    /// Saves an editor's acceptance contract — its criteria and, when it changed, its user sign-off
    /// gate — as ONE store write, so the two can never half-land. Gated to states where no worker or
    /// validator is consuming the contract; the store re-checks atomically and drops sticky verdicts
    /// for criteria that actually changed. `requiresUserAcceptance` nil leaves the gate as it is.
    @discardableResult
    func editTaskAcceptanceContract(id: UUID, criteria: [AcceptanceCriterion], requiresUserAcceptance: Bool?) async -> Bool {
        guard let taskStore else {
            taskActionError = "The session's tasks haven't loaded yet."
            return false
        }
        guard let task = await taskStore.taskOrLibraryTemplate(id: id), task.status.isValidationContractEditable else {
            taskActionError = "A task's acceptance criteria and sign-off gate can't be edited while it is running, validating, or completed."
            return false
        }
        // The editor carries each existing row's id through, so its save is a DIFF, not a
        // replacement: a row the user removed becomes an explicit `delete`, an edited row keeps its
        // identity (and its verdict, if the contract text is unchanged), and a new row is an `add`.
        // Saying it this way is what distinguishes the user DELIBERATELY removing a criterion from
        // a replacement list that merely happens to be missing one — the store refuses the latter
        // once the task carries validation evidence, and cannot tell them apart otherwise.
        //
        // Order is preserved exactly: updates hold their positions and adds append, which is also
        // the only thing the editor can do (it has no reorder, and new rows are appended).
        let existingIDs = Set(task.acceptanceCriteria.map(\.id))
        let incomingIDs = Set(criteria.map(\.id))
        var actions: [CriterionAction] = criteria.map { criterion in
            existingIDs.contains(criterion.id)
                ? .update(
                    criterionID: criterion.id,
                    name: criterion.name,
                    validationPrompt: criterion.validationPrompt,
                    inputEnumeratorPrompt: criterion.inputEnumeratorPrompt,
                    waivable: criterion.waivable
                )
                : .add(
                    name: criterion.name,
                    validationPrompt: criterion.validationPrompt,
                    inputEnumeratorPrompt: criterion.inputEnumeratorPrompt,
                    waivable: criterion.waivable,
                    origin: criterion.origin
                )
        }
        actions += task.acceptanceCriteria
            .filter { !incomingIDs.contains($0.id) }
            .map { .delete(criterionID: $0.id) }
        // Nothing to do is a SUCCESSFUL save, not an error. Opening the editor on a criteria-less
        // task seeds one blank row, `built()` drops it for having no name, and the diff comes out
        // empty — so a user who opens the editor and closes it via Save would otherwise be told
        // "No criterion actions were given." The store is right to refuse an empty batch (a caller
        // asking for nothing is a caller with a bug); the editor is right to send one.
        let gateChange = requiresUserAcceptance.map { UserAcceptanceGateChange(requiresUserAcceptance: $0, author: .user) }
        guard !actions.isEmpty || gateChange != nil else { return true }
        let edit = AcceptanceContractEdit(criteria: actions.isEmpty ? nil : .apply(actions), userAcceptanceGate: gateChange)
        if let problem = await taskStore.editAcceptanceContract(id: id, edit) {
            taskActionError = problem
            return false
        }
        return true
    }

    /// Turns a task's (or template's) user sign-off gate on or off from Task Detail — a live write,
    /// not a draft. A refusal (the task started, or it is parked waiting on that very sign-off) is
    /// shown as the task alert; the control re-reads the task, so it shows what was actually stored.
    func setTaskRequiresUserAcceptance(id: UUID, requiresUserAcceptance: Bool) async {
        guard let taskStore else {
            taskActionError = "The session's tasks haven't loaded yet."
            return
        }
        if let problem = await taskStore.setRequiresUserAcceptance(id: id, value: requiresUserAcceptance, by: .user) {
            taskActionError = problem
        }
    }

    /// The line a re-create request (Retry, Run Again) adds when the original carried the sign-off
    /// gate: those paths rebuild the task through Smith's `create_task`, which can only set the gate
    /// if it is told to.
    private static func userAcceptanceGateCarryOverNote(for task: AgentTask) -> String {
        task.requiresUserAcceptance
            ? "\nThe original required the user's explicit sign-off before completing — pass `requires_user_acceptance: true` to `create_task` so the new task does too."
            : ""
    }

    /// Adds a watch the user authored in Task Detail. Returns why it was refused, if it was. A
    /// macOS-notification watch asks for notification permission now, while the user is here to
    /// answer, rather than first when it fires.
    func addTaskWatch(_ watch: TaskWatch, to taskID: UUID) async -> String? {
        guard let taskStore else { return "The session's tasks haven't loaded yet." }
        if let refusal = await taskStore.addWatch(watch, to: taskID) {
            return refusal
        }
        if case .macOSNotification = watch.action {
            await shared.taskNotifications.requestAuthorizationIfNeeded()
        }
        return nil
    }

    /// Cancels a watch from Task Detail or the Timers window; a refusal is shown as the task alert.
    func cancelTaskWatch(_ watchID: UUID, on taskID: UUID) async {
        guard let taskStore else { return }
        if let refusal = await taskStore.cancelWatch(watchID, on: taskID) {
            taskActionError = refusal
        }
    }

    /// Adds one required capability as the user, marked as a later addition. On a task a worker is
    /// running, the store's change event re-scopes that worker's tools before its next turn. The
    /// outcome goes back to the field it came from, which shows it inline.
    func addTaskRequiredCapability(id: UUID, text: String) async -> RequiredCapabilityAddition {
        guard let taskStore else { return .refused("The session's tasks haven't loaded yet.") }
        return await taskStore.addRequiredCapability(id: id, text: text, addedBy: .user, reason: nil)
    }

    /// Writes the user's edit of a task's required capabilities — the editor's diff
    /// (`RequiredCapabilityEdit.edits(from:to:)`), so an item Smith added while the editor was open
    /// survives. On a task a worker is running, the store's change event re-scopes its tools.
    func editTaskRequiredCapabilities(id: UUID, _ edits: [RequiredCapabilityEdit]) async -> Bool {
        guard let taskStore else { return false }
        if let problem = await taskStore.editRequiredCapabilities(id: id, edits, by: .user) {
            taskActionError = problem
            return false
        }
        return true
    }

    /// Replaces a task's step list from the task-detail editor (same gating). The user
    /// holds full authority over the plan — unlike the worker, edits here may delete
    /// steps outright rather than tombstoning them.
    @discardableResult
    func setTaskSteps(id: UUID, steps: [TaskStep]) async -> Bool {
        guard let taskStore else { return false }
        guard let task = await taskStore.taskOrLibraryTemplate(id: id), task.status.isValidationContractEditable else {
            taskActionError = "Steps can't be edited while the task is running, validating, or completed."
            return false
        }
        if let problem = await taskStore.setSteps(id: id, steps: steps) {
            taskActionError = problem
            return false
        }
        return true
    }

    func pauseTask(id: UUID) async {
        let slug = id.uuidString.prefix(8)
        let entry = Date()
        let title = tasks.first { $0.id == id }?.title ?? "(unknown)"
        stopLogger.notice("VM.pauseTask entry task=\(slug, privacy: .public)")
        await runtime?.terminateTaskAgents(taskID: id)
        let afterTerm = Date()
        stopLogger.notice("VM.pauseTask after terminateTaskAgents task=\(slug, privacy: .public) elapsedMs=\(Int(afterTerm.timeIntervalSince(entry) * 1000), privacy: .public)")
        // CAS: only pause a task that's actually working — if it finished (completed, escalated,
        // failed) in the click/iteration window, don't clobber that terminal status with .paused.
        guard await taskStore?.updateStatus(id: id, to: .paused, ifCurrentlyIn: [.running, .validating], cause: .userPaused) == true else {
            stopLogger.notice("VM.pauseTask task=\(slug, privacy: .public) not in a pausable state — skipped")
            return
        }
        await notifySmithTaskStateChanged(.paused, taskID: id, title: title, message: "The user paused this task. Brown has been stopped and is no longer working on it. Do not wait for it or treat it as in progress; the user may resume it later.")
        stopLogger.notice("VM.pauseTask exit task=\(slug, privacy: .public) totalMs=\(Int(Date().timeIntervalSince(entry) * 1000), privacy: .public)")
    }

    func stopTask(id: UUID) async {
        let slug = id.uuidString.prefix(8)
        let entry = Date()
        let title = tasks.first { $0.id == id }?.title ?? "(unknown)"
        stopLogger.notice("VM.stopTask entry task=\(slug, privacy: .public)")
        await runtime?.terminateTaskAgents(taskID: id)
        let afterTerm = Date()
        stopLogger.notice("VM.stopTask after terminateTaskAgents task=\(slug, privacy: .public) elapsedMs=\(Int(afterTerm.timeIntervalSince(entry) * 1000), privacy: .public)")
        guard await taskStore?.updateStatus(id: id, to: .interrupted, ifCurrentlyIn: [.running, .validating], cause: .userStopped) == true else {
            stopLogger.notice("VM.stopTask task=\(slug, privacy: .public) not in a stoppable state — skipped")
            return
        }
        await notifySmithTaskStateChanged(.stopped, taskID: id, title: title, message: "The user stopped this task. Brown has been stopped and is no longer working on it. Do not wait for it or treat it as in progress.")
        stopLogger.notice("VM.stopTask exit task=\(slug, privacy: .public) totalMs=\(Int(Date().timeIntervalSince(entry) * 1000), privacy: .public)")
    }

    /// A confirmation belongs to the question the user saw, including after a relaunch.
    func stopHelpRequest(_ request: AgentTask) async {
        let stopped: Bool
        if let runtime {
            stopped = await runtime.stopHelpRequest(request)
        } else {
            stopped = await taskStore?.stopHelpRequest(request) == true
        }
        guard stopped else {
            taskActionError = "The task has moved on from this help request."
            return
        }
        await notifySmithTaskStateChanged(.stopped, taskID: request.id, title: request.title,
            message: "The user withdrew this help request and stopped the task. Do not answer the withdrawn request.")
    }

    /// Returns a message for the answer sheet when the draft could not be handed to Smith.
    func answerHelpRequest(_ request: AgentTask, answer: String) async -> String? {
        let trimmed = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Enter an answer first." }
        guard let current = await taskStore?.task(id: request.id),
              current.status == .awaitingHelp, let question = current.helpRequest,
              current.statusRevision == request.statusRevision, current.helpRequest == request.helpRequest else {
            return "This question has changed or was withdrawn. Reopen the task to see its current status."
        }
        let delivered = await runtime?.notifySmithOfUserTaskAction(
            .helpAnswered, taskID: request.id, text: """
            The user answered the following help request on “\(request.title)”.
            Relay their answer with `provide_help` using task_id \(request.id.uuidString) and request_revision \(request.statusRevision).
            If the question has changed, ask the user about the new question.
            Question: \(question)
            User's answer: \(trimmed)
            """
        ) ?? false
        return delivered ? nil : "Agent Smith is offline. Start the session and try again."
    }

    func retryTask(_ task: AgentTask) async {
        // Ask Smith FIRST: the retry is Smith re-creating the task, so with no Smith to receive the
        // request, soft-deleting the failed task would make it vanish with nothing replacing it.
        let delivered = await runtime?.notifySmithOfUserTaskAction(
            .retryRequested,
            taskID: task.id,
            text: "User action in the app: the user chose Retry on a failed task. Please retry it:\nTitle: \(task.title)\nDescription: \(task.description)\nID: \(task.id.uuidString)\(Self.userAcceptanceGateCarryOverNote(for: task))"
        ) ?? false
        guard delivered else {
            taskActionError = "Agent Smith isn't running, so the retry can't be requested. Start the session and try again."
            return
        }
        if await taskStore?.softDelete(id: task.id) != true {
            taskActionError = "Retry was requested, but the failed task \"\(task.title)\" couldn't be moved to Recently Deleted — you may see it alongside the retried copy."
        }
    }

    /// The inline control a user-task-action notice offers, resolved against LIVE task state so the
    /// button is gone once the task has left the state the notice describes. Retry and Run Again
    /// notices offer none: the notice IS the retry, and a second click would duplicate the work.
    func inlineTranscriptAction(for notice: UserTaskAction, taskID: UUID) -> TranscriptInlineTaskAction? {
        switch notice {
        case .paused, .stopped:
            guard let task = tasks.first(where: { $0.id == taskID }),
                  task.status == .paused || task.status == .interrupted else { return nil }
            return .resume
        case .deleted:
            return shared.deletedTasks.contains { $0.id == taskID } ? .undelete : nil
        case .retryRequested, .runAgainRequested, .undeleted, .deferredForCapacity, .helpAnswered, .created:
            return nil
        }
    }

    /// The transcript's inline-control handler for this session's live panes.
    var transcriptTaskActionHandler: TranscriptTaskActionHandler {
        TranscriptTaskActionHandler(
            availableAction: { [weak self] notice, taskID in
                self?.inlineTranscriptAction(for: notice, taskID: taskID)
            },
            perform: { [weak self] action, taskID in
                await self?.performInlineTranscriptAction(action, taskID: taskID)
            }
        )
    }

    func performInlineTranscriptAction(_ action: TranscriptInlineTaskAction, taskID: UUID) async {
        switch action {
        case .resume:
            // Re-resolved at click time: the row's snapshot may predate a status change.
            guard let task = tasks.first(where: { $0.id == taskID }) else {
                taskActionError = "This task is no longer in the active list."
                return
            }
            await startTask(task)
        case .undelete:
            await undeleteTask(id: taskID)
        }
    }

    // MARK: - User resolution of a validator-error escalation (`.awaitingReview`)

    /// Re-run acceptance validation on an escalated task.
    func revalidateEscalatedTask(id: UUID) async { await runtime?.revalidateEscalatedTask(taskID: id) }
    /// Accept an escalated task's result as-is, overriding any unsettled criteria.
    func acceptEscalatedTask(id: UUID) async { await runtime?.acceptEscalatedTask(taskID: id) }
    /// Fail an escalated task outright.
    func failEscalatedTask(id: UUID) async { await runtime?.failEscalatedTask(taskID: id) }
    /// Send an escalated task back to Brown with feedback (respawns the worker from saved context).
    func sendEscalatedTaskBackToBrown(id: UUID, feedback: String) async {
        await runtime?.sendEscalatedTaskBackToBrown(taskID: id, feedback: feedback)
    }

    /// Pushes the current global tool-security settings to this session's runtime. Called on a
    /// Settings change (via the registered observer) so changes take effect without a session restart.
    private func pushToolSecurity() {
        let pol = shared.globalToolPolicies
        Task { await runtime?.setToolSecurity(globalPolicy: pol) }
    }

    /// Debounced trigger for a provider rebuild. A model swap (`agentAssignments.didSet`) or a
    /// runtime-override edit (relayed via `notifyModelAssignmentsChanged`) can arrive in a burst, so
    /// coalesce into one rebuild ~400ms after editing settles — avoiding a `makeProvider`/keychain
    /// pass per keystroke. No-op when not running.
    private func scheduleProviderRefresh() {
        guard isRunning else { return }
        providerRefreshTask?.cancel()
        providerRefreshTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            await self?.pushUpdatedProviders()
        }
    }

    /// Resolves a model's image/document injection capability from the catalog. When the model is
    /// ABSENT from the catalog we can't know: vision fails OPEN (images have no text fallback) and
    /// documents fail CLOSED (a wrong PDF block is a hard API 400; the agent reads the extracted
    /// text instead). That guess is never silent — the first time a given model is missing we log a
    /// warning AND surface a system line in the transcript pointing at the Capabilities editor, so a
    /// wrong assumption about our own data is visible rather than hidden.
    private func resolveInjectionCapabilities(providerID: String, modelID: String, roleLabel: String) -> (vision: Bool, documents: Bool) {
        let capabilities = shared.llmKit.modelInfo(providerID: providerID, modelID: modelID)?.capabilities
        if capabilities == nil {
            let key = "\(providerID)/\(modelID)"
            if capabilityCatalogMissNoticeShown.insert(key).inserted {
                let notice = "Model “\(modelID)” (\(roleLabel)) isn’t in the capability catalog — assuming vision=on, PDF=off. If that’s wrong, set it explicitly in the Capabilities editor."
                logger.warning("\(notice, privacy: .public)")
                appendLocalSystemMessage(notice)
            }
        }
        return (capabilities?.vision ?? true, capabilities?.pdfInput ?? false)
    }

    /// Rebuilds this session's per-role LLM providers from the current model assignments and pushes
    /// them to the live runtime without a session restart: a retune or a model switch reaches every
    /// live agent of the role at its next turn boundary (a switch first makes its conversation
    /// portable); the Security Agent's evaluators and the summarizer take either change on their
    /// next call. A per-role build failure is logged and skipped — the runtime keeps that role's
    /// existing provider — so one misconfigured model can't break the others.
    private func pushUpdatedProviders() async {
        guard isRunning, let runtime else { return }
        var providers: [AgentRole: any LLMProvider] = [:]
        var configurations: [AgentRole: ModelConfiguration] = [:]
        var apiTypes: [AgentRole: ProviderAPIType] = [:]
        var visionByRole: [AgentRole: Bool] = [:]
        var documentsByRole: [AgentRole: Bool] = [:]
        var thinkingReplayByRole: [AgentRole: PreservedThinkingReplay] = [:]
        for role in AgentRole.allCases {
            guard let assignment = agentAssignments[role], !assignment.modelID.isEmpty else { continue }
            let providerID = assignment.providerID
            let modelID = assignment.modelID
            // Resolve the effective config FRESH (model facts + the per-(role, model) override) and
            // build the provider from IT — permissive, no clamp of the output cap.
            let override = shared.roleModelConfigOverride(role: role, providerID: providerID, modelID: modelID)
            let facts = shared.llmKit.modelInfo(providerID: providerID, modelID: modelID)
                ?? ModelInfo(providerID: providerID, modelID: modelID, displayName: modelID)
            let resolved = override.resolved(against: facts, name: facts.displayName)
            configurations[role] = resolved
            // One lookup feeds both the provider and its API type, so the runtime can never receive
            // one without the other (it refuses a provider that arrives without its type).
            guard let modelProvider = shared.llmKit.providers.first(where: { $0.id == providerID }) else {
                logger.error("Provider refresh: failed to rebuild \(role.displayName, privacy: .public) provider: Provider not found: \(providerID, privacy: .public)")
                // In the transcript too: the assignment in Settings now names a model the role is
                // NOT running, and a log line alone leaves that invisible.
                appendLocalSystemMessage(
                    "\(role.displayName) was not switched to \(modelID): its provider \"\(providerID)\" is not configured. \(role.displayName) keeps the model it is running.",
                    severity: .error
                )
                continue
            }
            providers[role] = shared.llmKit.makeProvider(configuration: resolved, provider: modelProvider)
            apiTypes[role] = modelProvider.apiType
            thinkingReplayByRole[role] = PreservedThinkingReplay(endpoint: modelProvider.endpoint)
            let injection = resolveInjectionCapabilities(providerID: providerID, modelID: modelID, roleLabel: role.displayName)
            visionByRole[role] = injection.vision
            documentsByRole[role] = injection.documents
        }
        guard !providers.isEmpty else { return }
        await runtime.setProviders(providers: providers, configurations: configurations, apiTypes: apiTypes, supportsVisionByRole: visionByRole, supportsDocumentsByRole: documentsByRole, preservedThinkingReplayByRole: thinkingReplayByRole)
        logger.info("Refreshed LLM providers for roles: \(providers.keys.map(\.displayName).sorted().joined(separator: ", "), privacy: .public)")
    }

    /// Sets (or clears, with `enabled == nil`) a per-task user tool override from the task-detail UI.
    /// Routes through the live runtime so a running worker picks it up next turn; persists on the task
    /// either way. The override survives re-evaluation (the registry re-applies it after each scope).
    func setTaskToolOverride(taskID: UUID, tool: String, enabled: Bool?) {
        Task {
            if let runtime {
                await runtime.setTaskToolOverride(taskID: taskID, tool: tool, enabled: enabled)
            } else {
                await taskStore?.setUserToolOverride(id: taskID, tool: tool, enabled: enabled)
            }
        }
    }

    /// Bulk variant of `setTaskToolOverride` — applies one `enabled` value across many tools in a
    /// single write. Backs the per-MCP-server Auto/On/Off shortcut in the task-detail Tools editor.
    func setTaskToolOverrides(taskID: UUID, tools: [String], enabled: Bool?) {
        guard !tools.isEmpty else { return }
        Task {
            if let runtime {
                await runtime.setTaskToolOverrides(taskID: taskID, tools: tools, enabled: enabled)
            } else {
                await taskStore?.setUserToolOverrides(id: taskID, tools: tools, enabled: enabled)
            }
        }
    }

    /// "Run Again" from a completed task's context menu. Creates a brand-new, independent
    /// task rather than reopening the original — the completed task is preserved as-is. The
    /// message is phrased to override Smith's usual reuse bias (it would otherwise treat
    /// "run again" as a `run_task` on the existing id).
    func runTaskAgain(_ task: AgentTask) async {
        let delivered = await runtime?.notifySmithOfUserTaskAction(
            .runAgainRequested,
            taskID: task.id,
            text: """
            User action in the app: the user chose "Run Again" on a completed task and wants a fresh, separate copy run from scratch. Call `create_task` with the title and description below. Do NOT reopen, reuse, or call `run_task` on any existing task — this must be a brand-new task.
            Title: \(task.title)
            Description: \(task.description)\(Self.userAcceptanceGateCarryOverNote(for: task))
            """
        ) ?? false
        if !delivered {
            taskActionError = "Agent Smith isn't running, so Run Again can't be requested. Start the session and try again."
        }
    }

    // MARK: - Task overlay bar

    /// One column in the top-of-window task overlay bar. Order is append-only — a
    /// column's position never changes while it's visible (Drew's spec); removal only
    /// happens via dismiss, tear-off, or the first-completed eviction when a NEW task
    /// needs a slot.
    struct TaskOverlayEntry: Identifiable, Equatable {
        let id: UUID
        /// When every active step reached completed/skipped — starts the 5-second dwell
        /// before the column switches from the todo list to live acceptance criteria.
        var allStepsDoneAt: Date?
        /// Whether the column currently shows acceptance criteria instead of steps.
        var showsCriteria: Bool
    }

    var taskOverlayEntries: [TaskOverlayEntry] = []
    private var taskOverlayDismissedIDs: Set<UUID> = []
    /// Monotonic token so a scheduled dwell re-check that outlived a newer overlay
    /// update can't apply stale state.
    private var taskOverlayDwellGeneration = 0

    /// Recomputes the overlay from the current `tasks`. Called on every task-store
    /// change; cheap (pure array/set work over the active task list).
    func updateTaskOverlay() {
        // Only ACTIVE-disposition tasks belong in the bar — a task the user trashes or
        // archives mid-flight must drop its column, not haunt it (its record stays in
        // `tasks` with a non-active disposition, so presence alone isn't enough).
        let activeTasks = tasks.filter { $0.disposition == .active }
        let byID = Dictionary(activeTasks.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let inFlightStatuses: Set<AgentTask.Status> = [.starting, .running, .validating, .awaitingReview, .awaitingHelp]

        // Drop entries whose task vanished (deleted/archived elsewhere).
        taskOverlayEntries.removeAll { byID[$0.id] == nil }

        // Append newly in-flight tasks (creation order), never re-adding dismissed ones.
        let present = Set(taskOverlayEntries.map(\.id))
        let barCapacity = max(1, shared.taskOverlayColumns)
        let newcomers = activeTasks
            .filter { inFlightStatuses.contains($0.status) && !present.contains($0.id) && !taskOverlayDismissedIDs.contains($0.id) }
            .sorted { $0.createdAt < $1.createdAt }
        for task in newcomers {
            // Bar full → evict the FIRST terminal column to free a slot. If nothing in
            // the bar is terminal, the newcomer simply lands in the junk drawer.
            if taskOverlayEntries.count >= barCapacity {
                let barSlice = taskOverlayEntries.prefix(barCapacity)
                if let evict = barSlice.first(where: { byID[$0.id]?.status.isTerminal ?? true }) {
                    taskOverlayEntries.removeAll { $0.id == evict.id }
                }
            }
            taskOverlayEntries.append(TaskOverlayEntry(id: task.id, allStepsDoneAt: nil, showsCriteria: false))
        }

        // Dwell + criteria handoff per entry.
        taskOverlayDwellGeneration &+= 1
        var needsDwellRecheck = false
        let now = Date()
        for index in taskOverlayEntries.indices {
            guard let task = byID[taskOverlayEntries[index].id] else { continue }
            let activeSteps = task.steps.filter(\.isActive)
            let allDone = !activeSteps.isEmpty && activeSteps.allSatisfy { $0.status == .completed || $0.status == .skipped }

            if task.status.isTerminal || activeSteps.isEmpty {
                // Failed/completed columns and step-less tasks show criteria directly.
                taskOverlayEntries[index].showsCriteria = true
            } else if allDone {
                if taskOverlayEntries[index].allStepsDoneAt == nil {
                    taskOverlayEntries[index].allStepsDoneAt = now
                }
                if let doneAt = taskOverlayEntries[index].allStepsDoneAt, now.timeIntervalSince(doneAt) >= 5 {
                    taskOverlayEntries[index].showsCriteria = true
                } else {
                    needsDwellRecheck = true
                }
            } else {
                // Steps churned back to unfinished — return to the todo view.
                taskOverlayEntries[index].allStepsDoneAt = nil
                taskOverlayEntries[index].showsCriteria = false
            }
        }
        if needsDwellRecheck {
            let generation = taskOverlayDwellGeneration
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(5.1))
                guard let self, self.taskOverlayDwellGeneration == generation else { return }
                self.updateTaskOverlay()
            }
        }
    }

    /// Removes a column from the bar (the task itself is untouched). Sticky for the
    /// session — the task won't re-add itself.
    func dismissTaskOverlayEntry(taskID: UUID) {
        taskOverlayDismissedIDs.insert(taskID)
        taskOverlayEntries.removeAll { $0.id == taskID }
    }

    /// Tear-off: the caller opens the floating panel window; the bar column is removed
    /// (and won't re-add, same as dismiss).
    func tearOffTaskOverlayEntry(taskID: UUID) {
        dismissTaskOverlayEntry(taskID: taskID)
    }

    /// Manually starts (or resumes) a pending / paused / interrupted task without waiting for
    /// Smith to pick it up — drives the same `run_task` path the orchestrator uses. Refuses
    /// when every worker slot is taken, mirroring the `run_task` tool's capacity gate.
    func startTask(_ task: AgentTask, templateInputValues: [String: String] = [:]) async {
        guard task.status.isRunnable else {
            taskActionError = "This task can't be run right now (status: \(task.status.rawValue))."
            return
        }
        let slotHolders = tasks.filter { $0.id != task.id && $0.occupiesWorkerSlot }
        let capacity = await runtime?.workerSlots().capacity ?? 1
        if slotHolders.count >= capacity {
            let names = slotHolders.prefix(3).map { "“\($0.title)”" }.joined(separator: ", ")
            taskActionError = "All \(capacity) task slot(s) are busy (\(names)). Wait for one to finish — or raise “Max simultaneous tasks” in Settings."
            return
        }
        // No separate "resumed" notice: the runtime tells Smith "has been started" once the worker
        // is actually claimed and spawned, which is the only point it is true.
        await runtime?.restartForNewTask(taskID: task.id, templateInputValues: templateInputValues, origin: .explicitUser)
    }

    func updatePollInterval(for role: AgentRole, interval: TimeInterval) async {
        agentPollIntervals[role] = interval
        guard let runtime else { return }
        await runtime.updatePollInterval(for: role, interval: interval)
    }

    func updateMaxToolCalls(for role: AgentRole, count: Int) async {
        agentMaxToolCalls[role] = count
        guard let runtime else { return }
        await runtime.updateMaxToolCalls(for: role, count: count)
    }

    /// Escape-key action: PAUSE every actively-working task in this session — both `.running`
    /// (Brown executing) and `.validating` (a validator judging its result). The worker/parked
    /// Brown is cycled out and the task goes `.paused`; the user can resume later. Escape is a
    /// "hold on" gesture, not an emergency session shutdown — that's Stop, which marks tasks
    /// interrupted so a restart resumes them. Pause leaves them `.paused`, off the auto-resume
    /// path. `.awaitingReview` is deliberately excluded — nothing is running there to pause.
    func pauseAllRunningTasks() async {
        let activeIDs = tasks.filter { $0.status == .running || $0.status == .validating }.map(\.id)
        stopLogger.notice("VM.pauseAllRunningTasks entry — \(activeIDs.count, privacy: .public) active task(s)")
        guard !activeIDs.isEmpty else { return }
        for id in activeIDs {
            await pauseTask(id: id)
        }
        stopLogger.notice("VM.pauseAllRunningTasks exit")
    }

    /// One reconciliation tick for the live-activity indicators (see
    /// `agentActivityReconcileTask`). Prunes processing/tool-executing entries whose agent
    /// instance is no longer registered with the runtime, then rebuilds the role-collapsed
    /// mirrors from the instance-keyed truth so the two views cannot drift. Sentinel-keyed
    /// refs (roles that aren't actor-backed, e.g. the Summarizer) have no handle to check
    /// against and are left to their own paired events.
    private func reconcileAgentActivityIndicators() async {
        guard isRunning, let runtime else { return }
        let liveIDs = await runtime.liveAgentInstanceIDs()
        func isStale(_ ref: AgentInstanceRef) -> Bool {
            ref.instanceID != AgentInstanceRef.roleSentinelID(for: ref.role)
                && !liveIDs.contains(ref.instanceID)
        }

        let staleProcessing = processingInstances.filter(isStale)
        if !staleProcessing.isEmpty {
            processingInstances.subtract(staleProcessing)
        }
        let rebuiltRoles = Set(processingInstances.map(\.role))
        if processingRoles != rebuiltRoles {
            processingRoles = rebuiltRoles
        }

        let staleTools = toolExecutingByInstance.keys.filter(isStale)
        for ref in staleTools {
            toolExecutingByInstance.removeValue(forKey: ref)
        }
        var rebuiltByRole: [AgentRole: [String: Int]] = [:]
        for (ref, counts) in toolExecutingByInstance {
            var roleCounts = rebuiltByRole[ref.role] ?? [:]
            for (name, n) in counts { roleCounts[name, default: 0] += n }
            rebuiltByRole[ref.role] = roleCounts
        }
        if toolExecutingByRole != rebuiltByRole {
            toolExecutingByRole = rebuiltByRole
        }
    }

    /// Stops this session only. For app-wide Emergency Stop, SessionManager iterates all sessions.
    ///
    /// Does NOT call `shared.speechController.stopAll()` because the SpeechController is
    /// shared across sessions — stopping it would silence speech in other running tabs.
    /// Any in-progress utterance from this session's agents will finish naturally; no new
    /// utterances get queued after this point because the runtime has stopped.
    func stopAll() async {
        let entry = Date()
        stopLogger.notice("VM.stopAll entry session=\(self.session.name, privacy: .public)")
        guard let runtime else {
            stopLogger.notice("VM.stopAll no runtime — early return session=\(self.session.name, privacy: .public)")
            return
        }
        await runtime.stopAll()
        stopLogger.notice("VM.stopAll runtime.stopAll returned session=\(self.session.name, privacy: .public) elapsedMs=\(Int(Date().timeIntervalSince(entry) * 1000), privacy: .public)")
        isRunning = false
        agentActivityReconcileTask?.cancel()
        agentActivityReconcileTask = nil
        processingRoles.removeAll()
        processingInstances.removeAll()
        providerWaits.removeAll()
        toolExecutingByRole.removeAll()
        toolExecutingByInstance.removeAll()
        agentToolNames.removeAll()
        agentToolNamesByInstance.removeAll()
        inspectorStore.clearAll()
        inspectedRunIDs = []
        // The channel stream is cancelled + awaited inside flushPersistence() below
        // (quiesceChannelStream), so any messages still buffered in the channel are drained
        // and persisted before we tear down rather than dropped here.
        self.runtime = nil
        // No runtime, no wake will fire: a chip for one would promise a run that won't happen.
        activeTimers = []

        // A running task whose result was already submitted is left `.running`: the next launch's
        // reconciliation (`ColdBootRunningRecovery`) resumes its validation instead of re-running it.
        if let store = taskStore {
            let liveTasks = await store.allTasks()
            for task in liveTasks where task.status == .running && ColdBootRunningRecovery.recovery(for: task) == .interrupt {
                await store.updateStatus(id: task.id, status: .interrupted, cause: .sessionShutdown)
            }
        }

        // Flush persistence synchronously here so callers can rely on no pending writes
        // racing whatever they do next (e.g. quitting the app, reading the session's files
        // for diagnostics). The hot-path persists during message streaming still use
        // detached tasks for performance; this is the quiescent, stop-of-world flush.
        await flushPersistence()
        await shared.usageStore.flush()
    }

    /// Moves every active task — including templates and scheduled tasks — out to the global inactive
    /// store (archived or soft-deleted per `archiving`) so they survive deletion of the session
    /// directory. Call `stopAll()` first: it demotes running tasks to `.interrupted`, but paused /
    /// validating / awaiting-review / awaiting-help / starting tasks stay in-progress, and
    /// `archive`/`softDelete` refuse an in-progress task. The runtime is already stopped, so those are
    /// stale labels — demote them to `.interrupted` here, otherwise the task would be stranded in the
    /// session file and lost when it is deleted.
    /// Returns whether EVERY active task was moved. A `false` means at least one archive/soft-delete
    /// was refused (e.g. a durable global write failed and rolled back, leaving the task active) — the
    /// caller MUST NOT then delete the session directory, or that task would be lost.
    @discardableResult
    func moveAllActiveTasksToInactive(archiving: Bool) async -> Bool {
        // A nil taskStore is a VM whose `loadPersistedState` hasn't finished — its tasks are still on
        // disk, unloaded. Reporting `true` ("all moved") here would let the caller delete the session
        // directory and silently lose them, the exact fail-open `SessionDeletionOutcome` exists to close.
        // Fail closed: the delete aborts (`.aborted`) and the user retries once the session has loaded.
        guard let taskStore else { return false }
        var allMoved = true
        for task in await taskStore.allTasks() where task.disposition == .active {
            if task.status.isInProgress {
                await taskStore.updateStatus(id: task.id, status: .interrupted, cause: .sessionDeletion)
            }
            let moved = archiving
                ? await taskStore.archive(id: task.id)
                : await taskStore.softDelete(id: task.id)
            if !moved { allMoved = false }
        }
        return allMoved
    }

    /// Drains every per-file writer so the on-disk state reflects in-memory
    /// state before `stopAll` returns. Each writer enforces FIFO write order
    /// internally; `flush()` waits until every previously-enqueued snapshot
    /// has hit disk. Also enqueues one final snapshot per file so the
    /// post-stop state (e.g., running tasks flipped to interrupted above) is
    /// captured in the final write.
    /// Drains all per-session writers to disk on app termination, regardless of whether the
    /// runtime is running. `stopAll()` early-returns when `runtime == nil`, so on a normal
    /// Cmd-Q the per-session flush would otherwise never run; this entry point lets the
    /// app-termination hook force the same drain unconditionally.
    public func flushForTermination() async {
        await flushPersistence()
        await shutdownMCP()
    }

    /// Posts a one-time system message to this session's transcript when a configured MCP
    /// server transitions into the failed state, so a load failure is visible without
    /// opening Settings. Re-arms if the server later recovers and fails again.
    private func announceMCPFailuresIfNeeded(_ statuses: [UUID: MCPServerStatus]) {
        guard let runtime else { return }
        for (id, status) in statuses {
            if status.state == .failed {
                guard !mcpAnnouncedFailures.contains(id) else { continue }
                mcpAnnouncedFailures.insert(id)
                let name = shared.mcpServers.first(where: { $0.id == id })?.name ?? "An MCP server"
                let reason = (status.error?.split(separator: "\n").first).map { " — \($0)" } ?? ""
                let content = "⚠️ MCP server “\(name)” failed to load\(reason). Open Settings → MCP Servers for the full error."
                Task {
                    let channel = await runtime.channel
                    await channel.post(ChannelMessage(
                        sender: .system,
                        content: content,
                        metadata: ["messageKind": .kind(.mcpStatus), "severity": .severity(.warning)]
                    ))
                }
            } else {
                mcpAnnouncedFailures.remove(id)
            }
        }
    }

    /// Terminates this session's MCP server subprocesses. Called on app termination;
    /// individual server disables are handled live via `SharedAppState.updateMCPServers`.
    func shutdownMCP() async {
        guard let host = mcpHost else { return }
        await host.shutdown()
        mcpHost = nil
    }

    /// Stops channel-log production and waits for the stream loop to fully exit, so that no
    /// message can be appended to `pendingChannelAppends` after this returns. Required before a
    /// final drain: `AppViewModel` is reentrant at every `await`, so a still-live stream could
    /// otherwise land a message in the pending buffer during `flushPersistence`'s later awaits
    /// and never get it drained before the app terminates. `MessageChannel.stream()` is an
    /// `AsyncStream`, so cancellation ends the `for await` and the task completes.
    private func quiesceChannelStream() async {
        guard let task = channelStreamTask else { return }
        task.cancel()
        await task.value
        channelStreamTask = nil
    }

    private func flushPersistence() async {
        // Quiesce message production first, then cancel the debounce so it can't fire a
        // redundant append after this authoritative flush; draining below hands any
        // un-persisted messages to the writer directly.
        await quiesceChannelStream()
        channelLogPersistTask?.cancel()
        channelLogPersistTask = nil
        drainPendingChannelAppends()
        let finalState = SessionState(
            agentAssignments: agentAssignments,
            agentPollIntervals: agentPollIntervals,
            agentMaxToolCalls: agentMaxToolCalls,
            agentMessageDebounceIntervals: agentMessageDebounceIntervals,
            toolsEnabled: toolsEnabled,
            autoRunNextTask: autoRunNextTask,
            autoRunInterruptedTasks: autoRunInterruptedTasks,
            orchestrationOverride: orchestrationOverride,
            selectedTaskID: selectedTaskID,
            transcriptViewConfig: transcriptViewConfig,
            taskTranscriptViewConfig: taskTranscriptViewConfig
        )
        logger.notice("flushPersistence: session=\(self.session.name, privacy: .public) writing autoRunNextTask=\(finalState.autoRunNextTask, privacy: .public) autoRunInterruptedTasks=\(finalState.autoRunInterruptedTasks, privacy: .public)")
        await sessionStateWriter.enqueue(finalState)
        if await channelLogAppendWriter.flush() == false {
            logger.error("flushPersistence: channel-log flush did NOT reach disk (disk full / permissions) — the trailing transcript batch was retained in memory only and is lost on exit.")
        }
        if let taskStore, await taskStore.persistDurablyNow() == false {
            logger.error("flushPersistence: tasks.json did NOT reach disk — the latest task changes are in memory only and are lost on exit.")
        }
        await sessionStateWriter.flush()
        await timerEventsWriter.flush()
        await scheduledWakesWriter.flush()
    }

    func resetAbort() {
        isAborted = false
        abortReason = ""
    }

    /// Clears the visible channel transcript only — Ctrl-L. The on-disk JSONL log is untouched,
    /// so `restoreHistory()` (or a relaunch) can bring the lines back.
    ///
    /// Deliberately does NOT touch `inspectorStore` or the cost caches: those hold the
    /// running agents' turn records, live context, and security evaluations. Clearing them
    /// here tore down live state the user never asked to discard and left every agent card
    /// reading "Not active" while its agent was still running.
    func clearLog() {
        // The BOTTOM provider, because that is the conversation the user is looking at — the two
        // rendered transcripts read `bottomTranscriptProvider` and `topTranscriptProvider`, and
        // `primaryTranscriptProvider` is the unfiltered firehose the INSPECTOR reads and is not
        // rendered as a transcript anywhere. Clearing the primary cleared nothing on screen.
        //
        // Deliberately not the top pane: a screen clear must not wipe the task transcript the user
        // is following, which is the whole reason this stopped being a whole-store wipe.
        bottomTranscriptProvider.clearView()
    }

    /// `/clear` and the toolbar trashcan: resets SMITH'S LLM CONTEXT (with a fresh
    /// task-state re-briefing) and starts a fresh screen. Distinct from Ctrl-L, which is
    /// display-only. Brown is untouched — clearing a worker mid-task would break the task.
    func clearConversation() async {
        // Awaits the clear rather than going through `clearLog`, whose fire-and-forget Task could
        // land AFTER the system-message append below and wipe it off a just-cleared screen.
        await bottomTranscriptProvider.clearViewAwaitingCompletion()
        guard let runtime else {
            appendLocalSystemMessage("Screen cleared. System is not running, so there was no agent context to clear.")
            return
        }
        let result = await runtime.clearSmithContext()
        // Local append, NOT a channel post: agents must not receive this notice. Smith
        // learns about the clear from its orientation turn, and Brown mid-task has no
        // business hearing that Smith's context changed.
        appendLocalSystemMessage(result)
    }

    /// `/compact`: summarizes Smith's conversation and splices its context down to
    /// system prompt + summary + recent turns. The screen is left untouched.
    func compactConversation() async {
        guard let runtime else {
            appendLocalSystemMessage("System is not running — there is no agent context to compact.")
            return
        }
        let result = await runtime.compactSmithContext()
        // Local append for the same reason as clearConversation.
        appendLocalSystemMessage(result)
    }

    // MARK: - Compaction diff capture (debug)

    /// Captured compaction before/after snapshots for the Compaction Diff window — session-scoped,
    /// newest last, capped. Populated only while the Debug capture toggle is on or after a forced
    /// compaction. Kept in memory only (a debug aid, not persisted).
    private(set) var compactionCaptures: [CompactionDiffCapture] = []
    private static let compactionCaptureCap = 20

    private func appendCompactionCapture(_ capture: CompactionDiffCapture) {
        compactionCaptures.append(capture)
        if compactionCaptures.count > Self.compactionCaptureCap {
            compactionCaptures.removeFirst(compactionCaptures.count - Self.compactionCaptureCap)
        }
    }

    /// Debug one-shot (Debug menu → "Compact Smith Now & Show Diff"): force a compaction now and
    /// capture its diff regardless of the passive toggle. Returns once the capture has landed so
    /// the caller can open the window on the freshest entry.
    func forceCompactForDebug() async {
        guard let runtime else {
            appendLocalSystemMessage("System is not running — there is no agent context to compact.")
            return
        }
        let result = await runtime.forceCompactSmithContextForDebug()
        appendLocalSystemMessage(result)
    }

    /// Surfaces a system line in the transcript when there's no runtime (and therefore no
    /// channel) to post through. Mirrors the channel-stream append path so the message
    /// also survives in the persisted history.
    private func appendLocalSystemMessage(_ content: String, severity: MessageSeverity = .info) {
        let message = ChannelMessage(
            sender: .system,
            content: content,
            metadata: ["messageKind": .kind(.advisory), "severity": .severity(severity)]
        )
        enqueueChannelAppendForPersist(message)           // disk first (debounced JSONL)
        Task { await transcriptStore.ingest(message) }    // display (off-main fan-out + cap)
    }

    /// Queues a message for the on-disk JSONL log (debounced by `persistMessages`). Display — the
    /// resident tail, its cap, and the tool-request id set — is the transcript store's concern now;
    /// the channel-stream consumer forwards each message to `transcriptStore.ingest`.
    private func enqueueChannelAppendForPersist(_ message: ChannelMessage) {
        pendingChannelAppends.append(message)
        persistMessages()
    }

    /// Loads the full transcript from disk into memory. Trimming stays suspended afterward
    /// (`hasRestoredHistory`), so the whole history remains visible for the rest of the session.
    func restoreHistory() {
        let store = transcriptStore
        Task { [weak self] in
            do {
                try await store.restoreFullHistory()
            } catch {
                self?.logger.error("Failed to restore full channel history: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    // MARK: - Attachments

    func addAttachments(from urls: [URL]) {
        for url in urls {
            let didAccessScope = url.startAccessingSecurityScopedResource()
            defer {
                if didAccessScope { url.stopAccessingSecurityScopedResource() }
            }
            let data: Data
            do {
                data = try Data(contentsOf: url)
            } catch {
                logger.error("Failed to read attachment \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
                continue
            }
            let mimeType = Self.mimeType(for: url)
            let attachment = Attachment(
                filename: url.lastPathComponent,
                mimeType: mimeType,
                byteCount: data.count,
                data: data
            )
            pendingAttachments.append(attachment)
        }
    }

    func removePendingAttachment(id: UUID) {
        pendingAttachments.removeAll { $0.id == id }
    }

    func addAttachment(data: Data, filename: String, mimeType: String) {
        let attachment = Attachment(
            filename: filename,
            mimeType: mimeType,
            byteCount: data.count,
            data: data
        )
        pendingAttachments.append(attachment)
    }

    func pasteFromClipboard() -> Bool {
        let pasteboard = NSPasteboard.general
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true
        ]) as? [URL], !urls.isEmpty {
            addAttachments(from: urls)
            return true
        }
        if let tiffData = pasteboard.data(forType: .tiff),
           let bitmap = NSBitmapImageRep(data: tiffData),
           let pngData = bitmap.representation(using: .png, properties: [:]) {
            addAttachment(
                data: pngData,
                filename: "Pasted Image \(Self.attachmentTimestamp()).png",
                mimeType: "image/png"
            )
            return true
        }
        return false
    }

    static func attachmentTimestamp() -> String {
        attachmentTimestampFormatter.string(from: Date())
    }

    private static let attachmentTimestampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HHmmss"
        return f
    }()

    // MARK: - Configuration helpers (per-session)

    /// Resolves each agent role to the effective `ModelConfiguration` it would run — its
    /// `(provider, model)` assignment overlaid with the per-`(role, model)` override, resolved
    /// against the model's live facts. For inspector display; mirrors the provider-build path.
    var resolvedAgentConfigs: [AgentRole: ModelConfiguration] {
        var result: [AgentRole: ModelConfiguration] = [:]
        for (role, assignment) in agentAssignments where !assignment.modelID.isEmpty {
            let override = shared.roleModelConfigOverride(role: role, providerID: assignment.providerID, modelID: assignment.modelID)
            let facts = shared.llmKit.modelInfo(providerID: assignment.providerID, modelID: assignment.modelID)
                ?? ModelInfo(providerID: assignment.providerID, modelID: assignment.modelID, displayName: assignment.modelID)
            // `resolved()` is a pure projection with a DETERMINISTIC id (SwiftLLMKit ≥ 0.0.137), so
            // this computed property is stably Equatable across recomputes. A fresh random id per call
            // (the pre-0.0.137 behavior) made the inspector's `.onChange(of:)` / `.task(id:)` fire on
            // every body evaluation and spin a self-sustaining re-render loop.
            result[role] = override.resolved(against: facts, name: facts.displayName)
        }
        return result
    }

    /// Whether all required agent roles in this session are assigned a model whose provider is
    /// currently configured.
    var allAgentConfigsValid: Bool {
        let configuredProviderIDs = Set(shared.llmKit.providers.map(\.id))
        return AgentRole.requiredRoles.allSatisfy { role in
            guard let assignment = agentAssignments[role],
                  !assignment.modelID.isEmpty,
                  configuredProviderIDs.contains(assignment.providerID) else { return false }
            // The assigned model must still QUALIFY for the role — i.e. appear in the same
            // `availableModels(role)` list the picker offers. Catches a model that lost a required
            // capability, moved to an availability state the role won't tolerate, or was assigned via
            // bundled defaults / migration without ever passing through the (filtering) picker. Uses
            // `availableModels(role)` itself, NOT the picker's displayed list, so a hidden-but-
            // qualifying model still passes and a force-kept non-qualifying selection still fails.
            return shared.llmKit.availableModels(role).contains {
                $0.providerID == assignment.providerID && $0.modelID == assignment.modelID
            }
        }
    }

    /// Maps pool-`ModelConfiguration.id` assignments to direct `(provider, model)` assignments. The
    /// config pool was retired 2026-07-31; this is the one-way bridge used at load to migrate a
    /// pre-retirement session's persisted UUIDs and to read the still-UUID-keyed bundled defaults.
    /// A UUID with no matching config is dropped (the config is gone; nothing to point at).
    private func modelAssignments(fromConfigIDs configIDs: [AgentRole: UUID]) -> [AgentRole: ModelAssignment] {
        var result: [AgentRole: ModelAssignment] = [:]
        for (role, configID) in configIDs {
            guard let config = shared.llmKit.configurations.first(where: { $0.id == configID }) else { continue }
            result[role] = ModelAssignment(providerID: config.providerID, modelID: config.modelID)
        }
        return result
    }

    // MARK: - Private

    private var sessionHistoryKey: String {
        "messageHistory.\(session.id.uuidString)"
    }

    private func persistMessageHistory() {
        do {
            let data = try JSONEncoder().encode(messageHistory)
            UserDefaults.standard.set(data, forKey: sessionHistoryKey)
        } catch {
            logger.error("Failed to encode message history: \(error)")
        }
    }

    private func persistMessages() {
        // Debounce: cancel any pending drain and schedule a fresh one. During a streaming burst
        // this batches many appends into one append-writer call once the stream goes quiet. The
        // authoritative final drain happens in flushPersistence(), which also cancels this task.
        channelLogPersistTask?.cancel()
        channelLogPersistTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: Self.channelLogPersistDebounce)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            self.drainPendingChannelAppends()
        }
    }

    /// Hands accumulated appends to the JSONL append writer in FIFO order. The read-and-clear and
    /// the writer's synchronous `enqueue` run together on the main actor, so no other drain can
    /// slip a batch in between, and `flushPersistence` can guarantee everything is written before quit.
    private func drainPendingChannelAppends() {
        guard !pendingChannelAppends.isEmpty else { return }
        let batch = pendingChannelAppends
        pendingChannelAppends = []
        channelLogAppendWriter.enqueue(batch)
    }

    /// Wires the crash-safe durable-move hooks onto a session `TaskStore`. Kept in one place so the
    /// initial standalone store and the live runtime store are wired identically.
    private func wireDurablePersistHooks(on store: TaskStore) async {
        await store.setDurablePersistHooks(
            inactive: { [weak self] in await self?.shared.persistInactiveTasksNow() ?? false },
            library: { [weak self] in await self?.shared.persistTemplateLibraryNow() ?? false }
        )
    }

    private func persistSessionStateAsync(callerFile: String = #fileID, callerLine: Int = #line, callerFunction: String = #function) {
        // Suppress all writes while loadPersistedState is applying values from
        // disk. The serializer would also coalesce these into one final write,
        // but skipping the enqueues entirely avoids dirtying the writer's
        // pending slot with intermediate snapshots that we know aren't real
        // user intent.
        guard !isApplyingPersistedState else {
            logger.debug("persistSessionStateAsync SUPPRESSED (applyingPersistedState) caller=\(callerFunction, privacy: .public)@\(callerFile, privacy: .public):\(callerLine, privacy: .public)")
            return
        }

        let state = SessionState(
            agentAssignments: agentAssignments,
            agentPollIntervals: agentPollIntervals,
            agentMaxToolCalls: agentMaxToolCalls,
            agentMessageDebounceIntervals: agentMessageDebounceIntervals,
            toolsEnabled: toolsEnabled,
            autoRunNextTask: autoRunNextTask,
            autoRunInterruptedTasks: autoRunInterruptedTasks,
            orchestrationOverride: orchestrationOverride,
            selectedTaskID: selectedTaskID,
            transcriptViewConfig: transcriptViewConfig,
            taskTranscriptViewConfig: taskTranscriptViewConfig
        )
        logger.notice("persistSessionStateAsync: session=\(self.session.name, privacy: .public) writing autoRunNextTask=\(state.autoRunNextTask, privacy: .public) autoRunInterruptedTasks=\(state.autoRunInterruptedTasks, privacy: .public) caller=\(callerFunction, privacy: .public)@\(callerFile, privacy: .public):\(callerLine, privacy: .public)")
        let writer = sessionStateWriter
        Task { await writer.enqueue(state) }
    }

    private static func mimeType(for url: URL) -> String {
        if let utType = UTType(filenameExtension: url.pathExtension) {
            return utType.preferredMIMEType ?? "application/octet-stream"
        }
        return "application/octet-stream"
    }

    // MARK: - Agent liveness

    /// Whether the runtime has an agent for `role` in this run — the signal behind the
    /// inspector's "Not active" badge and the grey/coloured role dot.
    ///
    /// Derived from runtime-owned state (registered tool names, recorded LLM turns, live
    /// conversation context) rather than the channel transcript. A card must keep reading
    /// Idle/Thinking after the user clears the transcript, and an agent that has been
    /// spawned but hasn't posted to the channel yet is still active.
    func hasAgentActivity(_ role: AgentRole) -> Bool {
        if !(agentToolNames[role] ?? []).isEmpty { return true }
        if (inspectorStore.callLogsByRole[role]?.lifetimeCount ?? 0) > 0 { return true }
        return !inspectorStore.contextMessages(for: role).isEmpty
    }

    // MARK: - Cost helpers

    /// Estimated cost in USD for `role` over the runs the inspector currently covers
    /// (`inspectedRunIDs`), read from `SharedAppState.runRoleUsage` — the `UsageRecord`-backed
    /// rollup. It used to sum the inspector's retained turns, which undercounted once the 100-turn
    /// bound evicted any and read zero for the Validator and Summarizer, neither of which produces
    /// resident-agent turns.
    func sessionCost(for role: AgentRole) -> Double {
        inspectedRunIDs.reduce(0) { total, runID in
            total + (shared.runRoleUsage[CostBoard.RunRoleKey(sessionID: runID, role: role)]?.cost ?? 0)
        }
    }

    /// Total estimated cost for a task, or `nil` if it has no usage records at all.
    /// SwiftUI rows call this synchronously to render their chip.
    ///
    /// Reads `SharedAppState.taskUsage` — the live mirror of `CostBoard`'s rollup — so a
    /// running task's figure climbs as its records land. This used to be a per-view-model
    /// cache populated by a one-shot `UsageStore` scan on row appear, which meant an
    /// in-flight task displayed whatever had accrued at that instant (nothing, for any task
    /// started after its row was already on screen) until it reached a terminal status.
    func cachedTaskCost(_ taskID: UUID) -> Double? {
        shared.taskUsage[taskID]?.cost
    }

    /// Every run spawned by `taskID`, across the active and archived buckets. The sidebar's
    /// family grouping only nests children that share their parent's bucket, so it can't see
    /// a template's history once `archiveStaleCompleted` moves finished runs out from under
    /// a still-active template. Recently-deleted runs are excluded — the user took those out
    /// of the history on purpose.
    func childTasks(of taskID: UUID) -> [AgentTask] {
        activeTaskList.filter { $0.parentTaskID == taskID }
            + shared.archivedTasks.filter { $0.parentTaskID == taskID }
    }

    /// The child tasks a coordinator task's worker created (`create_child_task`), across the
    /// active and archived buckets, in `AgentTask.coordinationOrder`.
    func coordinatedChildTasks(of coordinatorTaskID: UUID) -> [AgentTask] {
        // The buckets are mirrored by separate hops (this session's store, the global inactive store),
        // so a task being archived or deleted can briefly sit in two; `collect` keeps the newer copy.
        let isChild: (AgentTask) -> Bool = { $0.coordinatorTaskID == coordinatorTaskID }
        return CoordinatorChildren.collect(
            activeTaskList.filter(isChild),
            shared.archivedTasks.filter(isChild),
            shared.deletedTasks.filter(isChild)
        )
    }

    // MARK: - Library group operations (forward to the shared global library)

    @discardableResult
    func createLibraryGroup(name: String) async -> TemplateGroup? { await shared.createLibraryGroup(name: name) }
    func renameLibraryGroup(id: TemplateGroup.ID, to name: String) async { await shared.renameLibraryGroup(id: id, to: name) }
    func deleteLibraryGroup(id: TemplateGroup.ID) async { await shared.deleteLibraryGroup(id: id) }
    func moveLibraryTemplate(_ templateID: UUID, toGroup groupID: TemplateGroup.ID) async { await shared.moveLibraryTemplate(templateID, toGroup: groupID) }

    /// Loads a task's transcript from ANOTHER session's channel log — for the top pane when the selected
    /// task (or drilled template run) originated in a session that isn't this window's (so the live
    /// `topTranscriptProvider`, bound to THIS session's store, has nothing for it). Read-only and
    /// one-shot (no streaming updates); the file-backed counterpart to the live provider. The (large)
    /// scan runs in the package, off this actor.
    /// Loads a task's transcript from its origin session's log. Returns `nil` on a READ failure so the
    /// caller can distinguish "couldn't load" from "loaded, no messages" — the old `try?`→`[]` rendered
    /// an unreadable/corrupt log as a clean empty transcript.
    func loadCrossSessionTaskTranscript(originSessionID: UUID, taskID: UUID) async -> [ChannelMessage]? {
        let pm = PersistenceManager(sessionID: originSessionID)
        do {
            return try await pm.loadTaskTranscript(taskID: taskID)
        } catch {
            logger.error("cross-session transcript load failed for task \(taskID, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Estimates the total cost of a set of usage records using current pricing.
    /// Used by the PDF exporter, which computes from its own fresh fetch, through the same
    /// per-record formula as the cost board — else an exported document and the on-screen chip
    /// would disagree about the same task. Unpriced records contribute nothing.
    func estimatedCost(from records: [UsageRecord]) -> Double {
        let lookup = shared.pricingLookup
        return records.reduce(0) { total, record in
            total + (UsageRecord.cost(of: record, pricingLookup: lookup) ?? 0)
        }
    }

    /// Total token counts (input / output / cacheRead / cacheWrite) for a task — used by
    /// the task detail view alongside cost, and by the PDF exporter.
    struct TaskTokenTotals: Equatable {
        var input: Int = 0
        var output: Int = 0
        var cacheRead: Int = 0
        var cacheWrite: Int = 0

        init() {}

        init(_ usage: CostBoard.TaskUsage) {
            input = usage.inputTokens
            output = usage.outputTokens
            cacheRead = usage.cacheReadTokens
            cacheWrite = usage.cacheWriteTokens
        }

        /// Grand total across all four buckets — used to decide whether the task has any
        /// recorded token activity worth displaying.
        var total: Int { input + output + cacheRead + cacheWrite }

        /// Compact "12,345 in   6,789 out   1,234 cached" line. Cache-write is folded into
        /// "cached" since only Anthropic reports it separately and the distinction is rarely
        /// meaningful at the task summary level. Shared by the detail view and the PDF.
        func formattedLine() -> String {
            let cached = cacheRead + cacheWrite
            let formatter = NumberFormatter()
            formatter.numberStyle = .decimal
            let nIn = formatter.string(from: NSNumber(value: input)) ?? "\(input)"
            let nOut = formatter.string(from: NSNumber(value: output)) ?? "\(output)"
            let nCached = formatter.string(from: NSNumber(value: cached)) ?? "\(cached)"
            if cached > 0 {
                return "\(nIn) in   \(nOut) out   \(nCached) cached"
            }
            return "\(nIn) in   \(nOut) out"
        }
    }
    /// Sums token counts across a set of usage records. The PDF exporter's path — it
    /// computes from its own fetch (see `buildTaskPDF`) rather than reading the live map.
    func tokenTotals(from records: [UsageRecord]) -> TaskTokenTotals {
        var totals = TaskTokenTotals()
        for r in records {
            totals.input += r.inputTokens
            totals.output += r.outputTokens
            totals.cacheRead += r.cacheReadTokens
            totals.cacheWrite += r.cacheWriteTokens
        }
        return totals
    }

    /// Total tokens for a task, or `nil` if it has no usage records at all. Reads the same
    /// live `CostBoard` rollup as `cachedTaskCost(_:)`, so the token line and the cost chip
    /// always describe the same set of records — and a running task's counts climb rather
    /// than freezing at whatever had landed when its view first appeared.
    func cachedTaskTokens(_ taskID: UUID) -> TaskTokenTotals? {
        shared.taskUsage[taskID].map(TaskTokenTotals.init)
    }
}
