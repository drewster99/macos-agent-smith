import Foundation
import os

/// Thread-safe storage for one session's *active* tasks.
///
/// Archived and recently-deleted tasks are global — they live in the shared
/// `InactiveTaskStore`, not here. The disposition-changing methods move tasks between this
/// per-session store and that global store: archiving/deleting pushes a task out to the
/// global store; unarchiving/undeleting pulls it back into this (the current) session's
/// active list. When `inactiveStore` is nil (standalone/test construction) the disposition
/// methods fall back to changing the disposition in place, preserving legacy behavior.
public actor TaskStore {
    private var tasks: [UUID: AgentTask] = [:]
    private var onChange: (@Sendable () -> Void)?
    /// The single subscriber to this store's typed events — every status transition and every
    /// lifecycle (disposition) change, in the order they happened. Called synchronously inside the
    /// writing actor step; it must only ENQUEUE (the runtime drains a FIFO), never await, so the
    /// store never suspends mid-transition. Replacing it (a runtime restart) drops the old one, so
    /// callbacks can't accumulate.
    private var eventObserver: (@Sendable (TaskStoreEvent) -> Void)?
    /// The shared global store for archived + recently-deleted tasks. See the type doc.
    private let inactiveStore: InactiveTaskStore?
    /// The shared global template library. Templates may live here (after the global migration) rather
    /// than in this per-session store, so template lookups (`instantiateTemplate`) consult both.
    private let templateLibrary: TemplateLibraryStore?
    /// The session this store belongs to. Stamped onto every task created here (`addTask`,
    /// `instantiateTemplate`) as its immutable origin `sessionID`. `nil` in standalone / test stores.
    /// A set-once `var` (`setSessionID`) because the LIVE store is built inside the runtime before the
    /// session id is threaded in and adopted by the view model afterward. Note this is the stable
    /// `Session.id`, NOT the runtime's per-run `currentSessionID`.
    private var sessionID: UUID?
    /// Durably writes the global inactive store to disk *now*, returning whether it succeeded.
    /// Injected by the app so a cross-store move can guarantee the destination file is on disk
    /// before the source is removed — a crash in the gap must never leave a task absent from both
    /// files. Nil in standalone/test construction (the move is then best-effort, as before).
    private var durablyPersistInactiveNow: (@Sendable () async -> Bool)?
    /// How this store's active tasks reach disk. The store is the SINGLE writer of its session's
    /// `tasks.json`: every mutation schedules a coalesced, in-order write of the store's own state,
    /// so what is on disk can never be a stale mirror, and a caller can ask whether a given
    /// mutation is durable (`awaitDurable(through:)`).
    private var persistence: Persistence = .memoryOnly
    /// Bumped by every mutation (`didMutate`) and every explicit durable write request.
    private var mutationSeq: UInt64 = 0
    /// The highest `mutationSeq` the persistence drain has finished with — success or failure.
    private var drainedSeq: UInt64 = 0
    /// The highest `mutationSeq` a SUCCESSFUL write covers. Each write is complete state, so a later
    /// success makes every earlier seq durable.
    private var durableSeq: UInt64 = 0
    private var persistenceDrainRunning = false
    private var durabilityWaiters: [(target: UInt64, continuation: CheckedContinuation<Void, Never>)] = []
    private static let persistenceLogger = Logger(subsystem: "com.agentsmith", category: "TaskStore.persistence")
    /// Durably writes the global template library to disk *now*, returning success. For the cross-store
    /// moves that touch the library — promote/demote (`commitTemplateFlip`) and a template's
    /// archive/soft-delete/restore — so the destination file is durable before the source is removed.
    private var durablyPersistLibraryNow: (@Sendable () async -> Bool)?
    /// Whether the template library can be persisted this launch. False only for a corrupt library file
    /// that couldn't even be quarantined (very rare): a NEW template is then kept per-session rather than
    /// upserted into an unsavable library, so it isn't lost on quit — the load-time straggler backstop
    /// re-migrates it once the library is healthy.
    private var templateLibraryPersistable = true

    /// Whether the automatic stale-completed sweep is enabled. Off until the app layer pushes the
    /// user's Settings value via `setAutoArchivePolicy`. This gate is consulted ONLY by the
    /// automatic triggers (via `autoArchiveStaleCompletedIfEnabled`); the underlying
    /// `archiveStaleCompleted(olderThan:)` mechanism stays callable directly regardless.
    private var autoArchiveEnabled = false
    /// Age a completed task must exceed before the automatic sweep archives it. Only consulted when
    /// `autoArchiveEnabled`. Defaults to the historical four-hour cutoff.
    private var autoArchiveInterval: TimeInterval = 4 * 3600

    // MARK: - Per-task mutation lock (F6)
    //
    // Mutations that SPAN suspension points — the promote/demote flip and the library-resident
    // dual-dispatch edits — must not interleave on the same task, or one's `await` window lets another
    // writer's committed change be discarded (a lost update; this codebase's cardinal data-safety sin).
    // A per-task exclusive async lock serializes them: a second writer of the SAME id QUEUES (fair FIFO)
    // until the first completes; distinct ids never contend. Synchronous point-writers (e.g. updateStatus)
    // don't take the lock — they can't lose their own update mid-op — but the flip holds its task in the
    // in-flight slot below so a sync write landing during the flip's `await` can't corrupt a half-moved
    // task (it no-ops on the absent id rather than mutating a torn one).

    /// Ids with a mutation in flight. Mutated only inside the synchronous acquire/release critical steps.
    private var lockedTaskIDs: Set<UUID> = []
    /// FIFO waiters per locked id. Resuming the head hands it the lock (the id stays locked).
    private var taskLockWaiters: [UUID: [CheckedContinuation<Void, Never>]] = [:]

    /// Acquires the exclusive lock for `id`, awaiting any in-flight holder of the SAME id (fair FIFO).
    /// The `contains` check and the `insert`/`append` run in ONE synchronous actor step with no `await`
    /// between, so two acquirers cannot both observe the id unlocked. Pair with `releaseTaskLock` via
    /// `defer`, or use the `withTaskLock` wrapper. NOT re-entrant: a locked method must not acquire the
    /// same id again — none do (the flip entry points and `mutateTaskOrTemplate` never nest).
    private func acquireTaskLock(_ id: UUID) async {
        if lockedTaskIDs.contains(id) {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                taskLockWaiters[id, default: []].append(continuation)
            }
        } else {
            lockedTaskIDs.insert(id)
        }
    }

    /// Releases the lock for `id`, handing it to the next FIFO waiter if any (the id stays locked), else
    /// clearing it. Synchronous — no suspension between reading the waiters and resuming one.
    private func releaseTaskLock(_ id: UUID) {
        if var waiters = taskLockWaiters[id], !waiters.isEmpty {
            let next = waiters.removeFirst()
            taskLockWaiters[id] = waiters.isEmpty ? nil : waiters
            next.resume()                           // hand the lock on; id stays locked
        } else {
            lockedTaskIDs.remove(id)
        }
    }

    /// Runs `body` holding the exclusive lock for `id`. Concurrent calls for the SAME id serialize; a
    /// large method whose body would re-indent awkwardly can use `acquireTaskLock`/`releaseTaskLock` with
    /// `defer` directly instead.
    private func withTaskLock<T>(_ id: UUID, _ body: () async -> T) async -> T {
        await acquireTaskLock(id)
        defer { releaseTaskLock(id) }
        return await body()
    }

    /// Runs `body` holding the LIBRARY's per-id edit lock IFF the task is library-resident. The flip
    /// entry points (`setTemplate`/`updateDefinition`) read a library template in their own guard and
    /// write it via `commitTemplateFlip` — a read→mutate→write that, unlike the editors routed through
    /// `mutateTaskOrTemplate`, was NOT serialized against cross-session editors of the same template
    /// (which hold this lock). Wrapping the whole read-decide-commit here closes that (the demote's
    /// removeTemplate racing a re-insert, and two windows editing one template's definition). Lock order
    /// matches `mutateTaskOrTemplate`: per-task lock (already held by the caller) THEN library edit lock,
    /// so no cycle. Single acquire/release around `body`, so no leak on an early return inside it.
    private func withLibraryEditLockIfNeeded(_ id: UUID, _ inLibrary: Bool, _ body: () async -> String?) async -> String? {
        guard inLibrary, let templateLibrary else { return await body() }
        await templateLibrary.acquireEditLock(id)
        let result = await body()
        await templateLibrary.releaseEditLock(id)
        return result
    }

    public init(
        inactiveStore: InactiveTaskStore? = nil,
        sessionID: UUID? = nil,
        templateLibrary: TemplateLibraryStore? = nil,
        templateLibraryPersistable: Bool = true
    ) {
        self.inactiveStore = inactiveStore
        self.sessionID = sessionID
        self.templateLibrary = templateLibrary
        self.templateLibraryPersistable = templateLibraryPersistable
    }

    /// The session this store belongs to (`Session.id`), or nil for a standalone store.
    public var homeSessionID: UUID? { sessionID }

    /// Whether `task` belongs to another session and must be cloned rather than run here — see
    /// `AgentTask.belongsToAnotherSession(than:)`.
    public func originatesElsewhere(_ task: AgentTask) -> Bool {
        task.belongsToAnotherSession(than: sessionID)
    }

    /// Sets the origin session ONCE (no-op if already set). Used for the live store, which is
    /// constructed inside the runtime before the session id is known and adopted afterward.
    public func setSessionID(_ id: UUID) {
        if sessionID == nil { sessionID = id }
    }

    /// Pushes the user's auto-archive Settings into the store — the single source of the effective
    /// policy the automatic triggers consult. Called at session start and live on a Settings change.
    /// `interval` is taken as given; its range is validated at the UI boundary (the Settings
    /// Stepper enforces 1–168 hours).
    public func setAutoArchivePolicy(enabled: Bool, interval: TimeInterval) {
        autoArchiveEnabled = enabled
        autoArchiveInterval = interval
    }

    /// Gated entry point for the automatic triggers (task creation, app launch). No-op unless the
    /// user has enabled auto-archive; otherwise sweeps at the configured cutoff.
    public func autoArchiveStaleCompletedIfEnabled() async {
        guard autoArchiveEnabled else { return }
        await archiveStaleCompleted(olderThan: autoArchiveInterval)
    }

    /// Registers a callback fired whenever tasks change.
    public func setOnChange(_ handler: @escaping @Sendable () -> Void) {
        onChange = handler
    }

    /// Injects the durable-write hooks for the GLOBAL stores that make cross-store moves crash-safe.
    /// `inactive` durably persists the global inactive store; `library` durably persists the global
    /// template library. Each returns whether the write succeeded. This session's own active tasks
    /// are persisted by the store itself (`attachPersistence`).
    public func setDurablePersistHooks(
        inactive: @escaping @Sendable () async -> Bool,
        library: (@Sendable () async -> Bool)? = nil
    ) {
        durablyPersistInactiveNow = inactive
        durablyPersistLibraryNow = library
    }

    /// Sets the one subscriber to this store's typed events (see `eventObserver`), replacing any
    /// previous one.
    public func setEventObserver(_ handler: @escaping @Sendable (TaskStoreEvent) -> Void) {
        eventObserver = handler
    }

    private func emit(_ event: TaskStoreEvent) {
        eventObserver?(event)
    }

    /// Emits a transition, then — when the write left released effects on the task — tells the
    /// consumer there is something to deliver.
    private func publish(_ transition: TaskStatusTransition) {
        emit(.transition(transition))
        noteEffectsWritten(taskID: transition.taskID)
    }

    // MARK: - Task watches

    /// Adds a watch to a task (or a library template). Refuses — returning why — a rule that could
    /// not work: no triggers, empty instructions, a `startTask` on a template or targeting itself, a
    /// target that is not an ordinary task in this session, or a chain that would loop.
    public func addWatch(_ watch: TaskWatch, to taskID: UUID) async -> String? {
        if let problem = watchProblem(watch, on: taskID) { return problem }
        if case .startTask(let targetID) = watch.action {
            // Both tasks are in this store (`watchProblem` checked the target; a template, which
            // lives in the library, may not carry a startTask), so the watch and the target's hold
            // land in one synchronous step — never one without the other.
            guard var watched = tasks[taskID], var target = tasks[targetID] else {
                return "Task \(taskID.uuidString) is not an active task in this session."
            }
            watched.watches.append(watch)
            watched.updatedAt = Date()
            target.startHolds.append(TaskStartHold(watchedTaskID: taskID, watchID: watch.id))
            target.updatedAt = Date()
            tasks[taskID] = watched
            tasks[targetID] = target
            didMutate()
            return nil
        }
        return await mutateTaskOrTemplate(id: taskID) { task in
            if task.isTemplate, !watch.action.isAllowedOnTemplate {
                return "A template can't start another task: a template is shared across sessions, and the task to start lives in one. Put the watch on a task instead."
            }
            task.watches.append(watch)
            task.updatedAt = Date()
            return nil
        }
    }

    /// Cancels a watch. Its unsettled firings are cancelled too, their undelivered effects are
    /// removed, and firings already handed to the broker are withdrawn before this returns — so
    /// nothing it produced acts afterwards, except a delivery that had already reached its recipient
    /// (Smith holding the note, a start already under way), which cannot be recalled. The watch
    /// itself is kept (state `.cancelled`) as the audit record.
    public func cancelWatch(_ watchID: UUID, on taskID: UUID) async -> String? {
        var handedOff: [Int] = []
        let refusal = await mutateTaskOrTemplate(id: taskID) { task in
            guard let index = task.watches.firstIndex(where: { $0.id == watchID }) else {
                return "Task \(taskID.uuidString) has no watch \(watchID.uuidString)."
            }
            // A fired `.once` watch is no longer active, but a firing it produced may still be
            // undelivered — cancelling must stop THAT too. Only the state flip needs an active watch.
            if task.watches[index].isActive {
                task.watches[index].state = .cancelled(at: Date())
            }
            for firing in task.watches[index].recentFirings where !firing.state.isSettled {
                if firing.state == .inFlight { handedOff.append(firing.occurrence) }
                task.watches[index].setFiringState(occurrence: firing.occurrence, .cancelled)
            }
            for record in task.pendingEffects {
                if case .watchFiring(let id, _) = record.effect, id == watchID {
                    effectDurabilitySeq[record.id] = nil
                }
            }
            task.pendingEffects.removeAll {
                if case .watchFiring(let id, _) = $0.effect { return id == watchID }
                return false
            }
            task.updatedAt = Date()
            // A cancelled chain link no longer holds its target — released in this same actor step,
            // so no start in between can see the watch cancelled but its hold still in place.
            for (heldID, held) in tasks where heldID != taskID && held.startHolds.contains(where: { $0.watchID == watchID }) {
                var updated = held
                updated.startHolds.removeAll { $0.watchID == watchID }
                updated.updatedAt = Date()
                tasks[heldID] = updated
            }
            return nil
        }
        // Awaited, so the cancel has finished taking back what it can before it returns — a caller
        // told "cancelled" can rely on nothing withdrawable still being delivered afterwards.
        if refusal == nil, !handedOff.isEmpty, let withdrawHandedOffFirings {
            await withdrawHandedOffFirings(watchID, handedOff)
        }
        return refusal
    }

    /// Takes back firings a cancelled watch had already handed to the broker. Set by the runtime,
    /// which owns the broker. Nil in a store with no runtime yet (before Start): a firing restored
    /// in flight after a crash may then still sit in the persisted Smith queue, and the runtime
    /// withdraws it at start (`reconcileInFlightWatchFirings`).
    private var withdrawHandedOffFirings: (@Sendable (UUID, [Int]) async -> Void)?

    public func setWatchWithdrawal(_ handler: @escaping @Sendable (_ watchID: UUID, _ occurrences: [Int]) async -> Void) {
        withdrawHandedOffFirings = handler
    }

    /// Removes the hold `watchID` placed, wherever it is. Returns the holds the target still has.
    @discardableResult
    public func releaseStartHolds(placedBy watchID: UUID) -> [TaskStartHold] {
        var remaining: [TaskStartHold] = []
        for (id, task) in tasks where task.startHolds.contains(where: { $0.watchID == watchID }) {
            var updated = task
            updated.startHolds.removeAll { $0.watchID == watchID }
            updated.updatedAt = Date()
            tasks[id] = updated
            remaining = updated.startHolds
            didMutate()
        }
        return remaining
    }

    /// The state of the watch `watchID` on any active task here, or nil when no such watch exists.
    public func watchState(_ watchID: UUID) -> TaskWatchState? {
        for task in tasks.values {
            if let watch = task.watch(id: watchID) { return watch.state }
        }
        return nil
    }

    /// The tasks waiting on `watchedTaskID` (holding a start hold its watches placed).
    public func tasksHeld(by watchedTaskID: UUID) -> [AgentTask] {
        allTasks().filter { $0.startHolds.contains { $0.watchedTaskID == watchedTaskID } }
    }

    /// An explicit user start overrides a task's holds: the chain links that would have started it
    /// are spent, so their watches are cancelled (kept as audit) and the holds removed. Returns the
    /// holds that were overridden.
    public func overrideStartHolds(of taskID: UUID) async -> [TaskStartHold] {
        guard let holds = tasks[taskID]?.startHolds, !holds.isEmpty else { return [] }
        for hold in holds {
            _ = await cancelWatch(hold.watchID, on: hold.watchedTaskID)
        }
        // A hold whose watch could not be cancelled (its task is gone) is removed directly. Only the
        // holds overridden here: one added while this was suspended belongs to a watch still live.
        let overridden = Set(holds)
        if var task = tasks[taskID], task.startHolds.contains(where: overridden.contains) {
            task.startHolds.removeAll(where: overridden.contains)
            tasks[taskID] = task
            didMutate()
        }
        return holds
    }

    /// Records how a firing ended (or that it was handed off). A no-op when the watch or firing is
    /// gone, or when the firing already settled — a cancelled firing stays cancelled.
    @discardableResult
    public func setWatchFiringState(taskID: UUID, watchID: UUID, occurrence: Int, to state: TaskWatchFiring.State) -> Bool {
        guard var task = tasks[taskID],
              let index = task.watches.firstIndex(where: { $0.id == watchID }),
              let firing = task.watches[index].firing(occurrence: occurrence),
              !firing.state.isSettled,
              firing.state != state else { return false }
        task.watches[index].setFiringState(occurrence: occurrence, state)
        tasks[taskID] = task
        didMutate()
        return true
    }

    /// Every watch in this session's active tasks, with the task it belongs to.
    public func allWatches() -> [(task: AgentTask, watch: TaskWatch)] {
        allTasks().flatMap { task in task.watches.map { (task, $0) } }
    }

    private func watchProblem(_ watch: TaskWatch, on taskID: UUID) -> String? {
        if watch.triggers.isEmpty { return "A watch needs at least one state to react to." }
        switch watch.action {
        case .instructSmith(let text) where text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
            return "Instructions for Smith can't be empty."
        case .startTask(let targetID):
            if targetID == taskID { return "A task can't start itself." }
            if tasks[taskID]?.isTemplate == true {
                return "A template can't start another task: a template is shared across sessions, and the task to start lives in one. Put the watch on a task instead."
            }
            guard let target = tasks[targetID], target.disposition == .active else {
                return "Task \(targetID.uuidString) is not an active task in this session, so a watch can't start it."
            }
            if target.isTemplate {
                return "A watch can't start a template directly. Start a task instead."
            }
            guard target.status.isRunnable else {
                return "\"\(target.title)\" is \(target.status.displayName.lowercased()). A watch only starts a pending, paused or interrupted task, and never reopens or resets one."
            }
            if let watched = tasks[taskID], watched.status.isTerminal {
                return "\"\(watched.title)\" has already \(watched.status == .completed ? "completed" : "failed"), so this watch would only fire if it ran again — and \"\(target.title)\" would wait until then. Start it now instead, or re-run the first task before adding the watch."
            }
            if startChainReaches(taskID, from: targetID) {
                return "Starting \"\(target.title)\" from this task would create a loop: it already leads back here."
            }
            return nil
        default:
            return nil
        }
    }

    /// Whether following active `startTask` watches from `start` reaches `goal`.
    private func startChainReaches(_ goal: UUID, from start: UUID) -> Bool {
        var visited: Set<UUID> = []
        var frontier = [start]
        while let current = frontier.popLast() {
            if current == goal { return true }
            guard visited.insert(current).inserted, let task = tasks[current] else { continue }
            for watch in task.watches where watch.isActive {
                if case .startTask(let next) = watch.action { frontier.append(next) }
            }
        }
        return false
    }

    // MARK: - Transition effects

    /// The store mutation after which each pending effect record was written or released. The
    /// consumer delivers a record only once that mutation is durable. In memory only: a record read
    /// back from disk is durable by definition.
    private var effectDurabilitySeq: [String: UInt64] = [:]
    /// The same, for each pending update delivery (`AgentTask.pendingUpdateDeliveries`), by update id.
    private var updateDeliveryDurabilitySeq: [UUID: UInt64] = [:]
    /// Tickets for effects written `held`, with the watchdog that releases a forgotten one.
    private var heldEffectTickets: [TransitionEffectTicket: Task<Void, Never>] = [:]
    /// How long a held effect may wait for its writer's `releaseEffects` before the store releases
    /// it and logs the missing release as the bug it is (decision R2).
    private var heldEffectReleaseDeadline: Duration = .seconds(30)

    /// Shortens the held-effect deadline so a test can observe the watchdog.
    func setHeldEffectReleaseDeadline(_ deadline: Duration) {
        heldEffectReleaseDeadline = deadline
    }

    /// Records, for every effect on `taskID` written by the mutation just made, the mutation that
    /// must be durable before it is delivered — and signals the consumer when any are released.
    private func noteEffectsWritten(taskID: UUID) {
        guard let effects = tasks[taskID]?.pendingEffects, !effects.isEmpty else { return }
        for record in effects where effectDurabilitySeq[record.id] == nil {
            effectDurabilitySeq[record.id] = mutationSeq
        }
        if effects.contains(where: { $0.release == .released }) {
            emit(.effectsReady)
        }
    }

    /// As the CAS `updateStatus(id:to:ifCurrentlyIn:ifValidationRoundIs:cause:)`, but the
    /// transition's effects are written HELD: the caller releases them (`releaseEffects`) once the
    /// facts they describe exist — the completion banner, the worker's briefing. Returns nil when
    /// the transition did not happen.
    public func updateStatusHoldingEffects(
        id: UUID,
        to newStatus: AgentTask.Status,
        ifCurrentlyIn allowed: Set<AgentTask.Status>,
        ifValidationRoundIs token: ValidationRoundToken? = nil,
        ifResolvableBy resolver: AgentTask.EscalationResolver? = nil,
        cause: TaskTransitionCause
    ) -> TransitionEffectTicket? {
        guard let task = tasks[id], allowed.contains(task.status) else { return nil }
        guard validationRoundIsCurrent(token, on: task) else { return nil }
        if let resolver, !task.admitsEscalationResolution(by: resolver) { return nil }
        return commitStatusHoldingEffects(id: id, to: newStatus, cause: cause)
    }

    /// What `acceptAwaitingReviewHoldingEffects` claimed.
    public struct AwaitingReviewAcceptance: Sendable {
        public let ticket: TransitionEffectTicket
        public let cause: TaskTransitionCause
        /// The task the instant before completion — the snapshot override verdicts are computed from.
        public let parkedTask: AgentTask
    }

    /// Completes an `.awaitingReview` park on the user's acceptance (directly, or relayed by Smith).
    /// Admission, the choice of cause, and the write happen in ONE actor turn, so none is decided
    /// against a park that has since changed (a re-park for another reason, a criteria edit).
    /// Effects are HELD, as `updateStatusHoldingEffects`.
    public func acceptAwaitingReviewHoldingEffects(id: UUID, resolvedBy resolver: AgentTask.EscalationResolver) -> AwaitingReviewAcceptance? {
        guard let parked = tasks[id], parked.admitsEscalationResolution(by: resolver) else { return nil }
        let cause = parked.acceptanceResolutionCause
        guard let ticket = commitStatusHoldingEffects(id: id, to: .completed, cause: cause) else { return nil }
        return AwaitingReviewAcceptance(ticket: ticket, cause: cause, parkedTask: parked)
    }

    /// The write behind every held-effects transition: change, store, publish, arm the watchdog.
    private func commitStatusHoldingEffects(id: UUID, to newStatus: AgentTask.Status, cause: TaskTransitionCause) -> TransitionEffectTicket? {
        guard var task = tasks[id] else { return nil }
        guard case .applied(let transition) = changeStatus(of: &task, to: newStatus, cause: cause, effectRelease: .held) else { return nil }
        tasks[id] = task
        didMutate()
        publish(transition)
        let ticket = TransitionEffectTicket(taskID: id, statusRevision: transition.statusRevision)
        if task.pendingEffects.contains(where: { $0.transition.statusRevision == transition.statusRevision }) {
            let deadline = heldEffectReleaseDeadline
            heldEffectTickets[ticket] = Task { [weak self] in
                try? await Task.sleep(for: deadline)
                guard !Task.isCancelled else { return }
                await self?.releaseOverdueEffects(ticket)
            }
        }
        return ticket
    }

    /// Releases the effects a `updateStatusHoldingEffects` write held. Idempotent.
    public func releaseEffects(_ ticket: TransitionEffectTicket) {
        heldEffectTickets.removeValue(forKey: ticket)?.cancel()
        guard var task = tasks[ticket.taskID] else { return }
        var released = false
        for index in task.pendingEffects.indices
        where task.pendingEffects[index].transition.statusRevision == ticket.statusRevision
            && task.pendingEffects[index].release == .held {
            task.pendingEffects[index].release = .released
            released = true
        }
        guard released else { return }
        tasks[ticket.taskID] = task
        didMutate()
        for record in task.pendingEffects where record.transition.statusRevision == ticket.statusRevision {
            effectDurabilitySeq[record.id] = mutationSeq
        }
        emit(.effectsReady)
    }

    private func releaseOverdueEffects(_ ticket: TransitionEffectTicket) {
        guard heldEffectTickets[ticket] != nil else { return }
        Self.statusLogger.error("Effects of task \(ticket.taskID.uuidString, privacy: .public) revision \(ticket.statusRevision, privacy: .public) were never released by their writer — releasing them now")
        releaseEffects(ticket)
    }

    /// Every released, undelivered effect in this store, oldest transition first.
    public func readyEffects() -> [ReadyTaskEffect] {
        tasks.values
            .flatMap { task in
                task.pendingEffects
                    .filter { $0.release == .released }
                    .map { ReadyTaskEffect(taskID: task.id, record: $0, durableThrough: effectDurabilitySeq[$0.id] ?? 0) }
            }
            .sorted {
                if $0.record.transition.at != $1.record.transition.at { return $0.record.transition.at < $1.record.transition.at }
                if $0.taskID != $1.taskID { return $0.taskID.uuidString < $1.taskID.uuidString }
                return $0.record.transition.statusRevision < $1.record.transition.statusRevision
            }
    }

    /// Removes a delivered effect. A no-op when the task or record is gone.
    public func completeEffect(taskID: UUID, recordID: String) {
        guard var task = tasks[taskID], let index = task.pendingEffects.firstIndex(where: { $0.id == recordID }) else { return }
        task.pendingEffects.remove(at: index)
        tasks[taskID] = task
        effectDurabilitySeq[recordID] = nil
        didMutate()
    }

    /// Records a worker's `task_update` on its task and decides, in the SAME write, who is told
    /// (`CoordinatorTaskBriefing.route`): for a child of a coordinating task, the obligation to
    /// deliver it to the coordinator's worker is written with the update
    /// (`AgentTask.pendingUpdateDeliveries`), so a crash can lose neither without the other; the
    /// runtime's effect consumer hands it to the broker once durable. Smith-bound updates are the
    /// caller's to post, as before. Nil when the task is not in this session's active store.
    public func addWorkerUpdate(taskID: UUID, message: String, attachments: [Attachment]) async -> RecordedWorkerUpdate? {
        await withTaskLock(taskID) { () async -> RecordedWorkerUpdate? in
            guard var task = tasks[taskID] else { return nil }
            let updateID = UUID()
            let update = AgentTask.TaskUpdate(id: updateID, message: message, attachments: attachments)
            let coordinator = task.coordinatorTaskID.flatMap { tasks[$0] }
            let recipient = CoordinatorTaskBriefing.route(for: task, coordinator: coordinator)
            task.updates.append(update)
            task.updatedAt = Date()
            var coordinatorTitle: String?
            if case .coordinatorWorker(let coordinatorTaskID) = recipient {
                task.pendingUpdateDeliveries.append(PendingTaskUpdateDelivery(updateID: updateID, coordinatorTaskID: coordinatorTaskID))
                coordinatorTitle = coordinator?.title
            }
            tasks[taskID] = task
            didMutate()
            if case .coordinatorWorker = recipient {
                updateDeliveryDurabilitySeq[updateID] = mutationSeq
                emit(.effectsReady)
            }
            return RecordedWorkerUpdate(update: update, updateID: updateID, recipient: recipient, coordinatorTitle: coordinatorTitle)
        }
    }

    /// Every pending update delivery in this store, oldest update first.
    public func readyUpdateDeliveries() -> [ReadyTaskUpdateDelivery] {
        // Each update's date is looked up once, not per comparison: a child's update list is unbounded.
        tasks.values
            .flatMap { task -> [(ready: ReadyTaskUpdateDelivery, date: Date)] in
                guard !task.pendingUpdateDeliveries.isEmpty else { return [] }
                var dateByUpdateID: [UUID: Date] = [:]
                for update in task.updates {
                    if let id = update.id { dateByUpdateID[id] = update.date }
                }
                return task.pendingUpdateDeliveries.map {
                    (ReadyTaskUpdateDelivery(child: task, delivery: $0, durableThrough: updateDeliveryDurabilitySeq[$0.updateID] ?? 0),
                     dateByUpdateID[$0.updateID] ?? .distantPast)
                }
            }
            .sorted { lhs, rhs in
                if lhs.date != rhs.date { return lhs.date < rhs.date }
                return lhs.ready.delivery.updateID.uuidString < rhs.ready.delivery.updateID.uuidString
            }
            .map(\.ready)
    }

    /// Removes a delivered update delivery. A no-op when the task or entry is gone.
    public func completeUpdateDelivery(taskID: UUID, updateID: UUID) {
        guard var task = tasks[taskID],
              let index = task.pendingUpdateDeliveries.firstIndex(where: { $0.updateID == updateID }) else { return }
        task.pendingUpdateDeliveries.remove(at: index)
        tasks[taskID] = task
        updateDeliveryDurabilitySeq[updateID] = nil
        didMutate()
    }

    /// At launch no writer survives to release a held effect: release them all. Returns whether
    /// anything changed.
    private func releaseEffectsHeldAcrossLaunch() -> Bool {
        // Their writers are gone, so their watchdogs would only log a false "never released".
        for (_, watchdog) in heldEffectTickets { watchdog.cancel() }
        heldEffectTickets.removeAll()
        var changed = false
        for (id, task) in tasks where task.pendingEffects.contains(where: { $0.release == .held }) {
            var updated = task
            for index in updated.pendingEffects.indices { updated.pendingEffects[index].release = .released }
            tasks[id] = updated
            changed = true
        }
        if changed {
            didMutate()
            for task in tasks.values {
                for record in task.pendingEffects { effectDurabilitySeq[record.id] = mutationSeq }
            }
            emit(.effectsReady)
        }
        return changed
    }

    /// A task leaving the active store takes no undelivered effects with it: they describe a run
    /// the user has now archived or deleted, and a later restore must not replay them.
    /// Pure: the caller forgets the dropped records' durability tracking (`forgetEffects(of:)`) only
    /// once the move has succeeded — a failed move leaves the task active with its effects, which
    /// must still wait for disk.
    /// Undelivered child updates go the same way. A coordinator still coordinating gets a departure
    /// note for an UNFINISHED child; a finished child's late updates are lost (its outcome is still
    /// delivered), so the drop is logged.
    private func droppingPendingEffects(_ task: AgentTask) -> AgentTask {
        guard !task.pendingEffects.isEmpty || !task.pendingUpdateDeliveries.isEmpty else { return task }
        if !task.pendingUpdateDeliveries.isEmpty {
            let droppedCount = task.pendingUpdateDeliveries.count
            Self.persistenceLogger.notice("Task \(task.id.uuidString, privacy: .public) left the active list with \(droppedCount, privacy: .public) undelivered task_update(s) for its coordinator; they are dropped")
        }
        var stripped = task
        stripped.pendingEffects.removeAll()
        stripped.pendingUpdateDeliveries.removeAll()
        return stripped
    }

    private func forgetEffects(of task: AgentTask) {
        for record in task.pendingEffects { effectDurabilitySeq[record.id] = nil }
        for delivery in task.pendingUpdateDeliveries { updateDeliveryDurabilitySeq[delivery.updateID] = nil }
    }

    /// Reports a child leaving the active list to its coordinator's runtime, when the coordinator is
    /// still coordinating and the child either never finished or carries an outcome the coordinator
    /// was not handed yet. Called next to every `.leftActive` / `.permanentlyDeleted` emit for a task
    /// that was in `tasks`, with the task as it was before the move stripped its effects.
    private func emitDepartureIfCoordinated(_ child: AgentTask, _ departure: CoordinatorChildDeparture.Departure) {
        guard let coordinatorID = child.coordinatorTaskID,
              tasks[coordinatorID]?.isCoordinatingChildren == true else { return }
        let undelivered = child.pendingEffects.filter {
            if case .coordinatorBriefing = $0.effect { return true }
            return false
        }
        guard !child.status.isTerminal || !undelivered.isEmpty else { return }
        emit(.childLeftCoordination(CoordinatorChildDeparture(
            id: UUID(),
            coordinatorTaskID: coordinatorID,
            child: child,
            departure: departure,
            undeliveredOutcomes: undelivered
        )))
    }

    // MARK: - Persistence

    /// How a store's active tasks reach disk.
    public enum Persistence: Sendable {
        /// No disk: memory IS the store's storage, so a mutation is durable the moment it is applied.
        /// Tests and standalone construction.
        case memoryOnly
        /// Every mutation schedules a coalesced, in-order write of the store's full active snapshot.
        case disk(save: @Sendable ([AgentTask]) async throws -> Void)
        /// A retired store (replaced by another that now owns the file). Nothing is written and
        /// nothing is ever durable, so a straggling mutation can't overwrite its successor's file.
        case retired
    }

    /// Makes this store the writer of its session's `tasks.json`. With `writeNow`, the current state
    /// is written at once; without it, the file is left as it is until the next mutation (the loader
    /// uses this when stripping the session file isn't yet safe).
    public func attachPersistence(save: @escaping @Sendable ([AgentTask]) async throws -> Void, writeNow: Bool) {
        persistence = .disk(save: save)
        // Whatever the store held before attaching is NOT on disk; only a write can make it so.
        durableSeq = 0
        drainedSeq = 0
        if writeNow {
            mutationSeq += 1
            schedulePersistenceDrain()
        } else {
            drainedSeq = mutationSeq
        }
    }

    /// Stops this store from writing, after its in-flight write (if any) lands. Used when another
    /// store takes over the same file, so a late write from this one can never clobber it.
    public func retirePersistence() async {
        let target = mutationSeq
        if case .disk = persistence, drainedSeq < target {
            await withCheckedContinuation { continuation in
                durabilityWaiters.append((target, continuation))
            }
        }
        persistence = .retired
        resumeAllDurabilityWaiters()
    }

    /// The seq of the latest mutation — pass it to `awaitDurable(through:)`.
    public var currentMutationSeq: UInt64 { mutationSeq }

    /// Waits until the write covering mutation `target` has been attempted and reports whether a
    /// successful write covers it. A `false` stays recoverable: a later mutation's successful write
    /// covers every earlier seq.
    public func awaitDurable(through target: UInt64) async -> Bool {
        if durableSeq >= target { return true }
        switch persistence {
        case .memoryOnly:
            return true
        case .retired:
            return false
        case .disk:
            if drainedSeq < target {
                await withCheckedContinuation { continuation in
                    durabilityWaiters.append((target, continuation))
                }
            } else if durableSeq < target {
                // The write covering `target` was attempted and failed. Nothing else may ever
                // mutate this store again, so ask for another attempt rather than wait on one;
                // the caller retries and a successful write covers every earlier seq.
                mutationSeq += 1
                schedulePersistenceDrain()
            }
            return durableSeq >= target
        }
    }

    /// Writes the CURRENT state now (in order with every other write) and reports whether it is on
    /// disk. The cross-store moves use this to land the destination before removing the source.
    public func persistDurablyNow() async -> Bool {
        mutationSeq += 1
        let target = mutationSeq
        switch persistence {
        case .memoryOnly:
            durableSeq = target
            drainedSeq = target
            return true
        case .retired:
            return false
        case .disk:
            schedulePersistenceDrain()
            return await awaitDurable(through: target)
        }
    }

    /// Records a mutation: schedules its write and tells the observer. Every change to `tasks` that
    /// should survive a restart goes through here.
    private func didMutate() {
        mutationSeq += 1
        switch persistence {
        case .memoryOnly:
            durableSeq = mutationSeq
            drainedSeq = mutationSeq
        case .disk:
            schedulePersistenceDrain()
        case .retired:
            break
        }
        onChange?()
    }

    private func schedulePersistenceDrain() {
        guard !persistenceDrainRunning else { return }
        persistenceDrainRunning = true
        Task { await self.drainPersistence() }
    }

    /// Single-flight drain: writes the store's CURRENT state (captured synchronously, so a snapshot
    /// is always one consistent actor state) until every mutation has been attempted. Runs on the
    /// actor; while a write is awaited the store stays free for other work, and anything mutated in
    /// the meantime is picked up by the next iteration.
    private func drainPersistence() async {
        defer { persistenceDrainRunning = false }
        while drainedSeq < mutationSeq, case .disk(let save) = persistence {
            let target = mutationSeq
            let snapshot = allTasks()
            do {
                try await save(snapshot)
                durableSeq = max(durableSeq, target)
            } catch {
                Self.persistenceLogger.error("tasks.json write failed: \(error.localizedDescription, privacy: .public)")
            }
            drainedSeq = max(drainedSeq, target)
            resumeReadyDurabilityWaiters()
        }
    }

    private func resumeReadyDurabilityWaiters() {
        guard !durabilityWaiters.isEmpty else { return }
        let ready = durabilityWaiters.filter { drainedSeq >= $0.target }
        durabilityWaiters.removeAll { drainedSeq >= $0.target }
        for waiter in ready { waiter.continuation.resume() }
    }

    private func resumeAllDurabilityWaiters() {
        let waiters = durabilityWaiters
        durabilityWaiters.removeAll()
        for waiter in waiters { waiter.continuation.resume() }
    }

    /// All tasks, newest first.
    public func allTasks() -> [AgentTask] {
        tasks.values.sorted { $0.createdAt > $1.createdAt }
    }

    /// Retrieves a single active task by ID (this session only). Archived/deleted tasks live in
    /// the global store — use `taskAnyDisposition(id:)` to look across both.
    public func task(id: UUID) -> AgentTask? {
        tasks[id]
    }

    /// Who wrote `task`'s text, for the Security Agent (`TaskIntentProvenance`). Walks the
    /// `coordinatorTaskID` chain across every disposition — a coordinator may already be archived.
    /// A clone (#15) has no coordinator of its own; it answers as the task it was cloned from.
    public func intentProvenance(of task: AgentTask) async -> TaskIntentProvenance {
        guard var next = task.coordinatorTaskID else {
            guard let sourceID = task.clonedFromWorkerAuthoredTaskID else { return .requester }
            // Fail closed: the link exists only for worker-written sources, so a source that is gone
            // (deleted, or moved out of reach) still means worker-written, origin unknown.
            guard sourceID != task.id, let source = await taskAnyDisposition(id: sourceID) else {
                return .workerAuthored(originatingTask: nil)
            }
            return await intentProvenance(of: source)
        }
        var visited: Set<UUID> = [task.id]
        while visited.insert(next).inserted {
            guard let coordinator = await taskAnyDisposition(id: next) else { break }
            guard let parent = coordinator.coordinatorTaskID else {
                return .workerAuthored(originatingTask: TaskIntentProvenance.OriginatingTask(
                    id: coordinator.id,
                    title: coordinator.title,
                    description: coordinator.renderedDescriptionWithTemplateInputs()
                ))
            }
            next = parent
        }
        return .workerAuthored(originatingTask: nil)
    }

    /// Looks up a task by ID across this session's active list and the global inactive store
    /// (archived + deleted). Used by tools that operate on a task regardless of disposition.
    public func taskAnyDisposition(id: UUID) async -> AgentTask? {
        if let active = tasks[id] { return active }
        if let inactive = await inactiveStore?.task(id: id) { return inactive }
        // Templates live in the global library, not the per-session/inactive stores. A "find it
        // anywhere" lookup must include them, or every tool that surfaces a template id via list_tasks
        // (get_task_details, run_task, …) reports it missing.
        return await templateLibrary?.template(id: id)
    }

    /// All globally-inactive tasks (archived + recently-deleted), across every session. Empty
    /// when no inactive store is wired (legacy/test construction).
    public func allInactiveTasks() async -> [AgentTask] {
        guard let inactiveStore else { return [] }
        return await inactiveStore.all()
    }

    /// Toggles a task's template flag. A template, when started, clones a fresh instance
    /// rather than running in place. Any task can become a template or stop being one.
    /// Becoming a template normalizes a terminal task to a clean `.pending` launcher
    /// (prior result preserved into history) so it's startable and carries no stale
    /// run-state — a template never runs itself.
    @discardableResult
    public func setTemplate(id: UUID, isTemplate: Bool) async -> String? {
        // Whole read-decide-commit under the per-task lock, so a concurrent edit of the same task can't
        // land between the base read and the flip's durable writes and be discarded by the flip.
        await withTaskLock(id) { () async -> String? in
            // A task being promoted is a local session task; a template being demoted lives in the global
            // library. When it's a library template, hold the library edit lock across the whole read-
            // decide-commit so a cross-session editor can't clobber the definition edit or re-insert a
            // template this demote removes (the flip reads/writes the library directly, NOT via the
            // mutateTaskOrTemplate seam, so it needs the lock explicitly).
            let inLibrary = tasks[id] == nil
            return await withLibraryEditLockIfNeeded(id, inLibrary) {
            let localTask = tasks[id]
            guard var task = inLibrary ? (await templateLibrary?.template(id: id)) : localTask else {
                return "Task not found: \(id.uuidString)"
            }
            // Restating the current flag converts nothing, so there is nothing to refuse. Without
            // this, `update_task(status: failed, is_template: false)` on a parked task was refused by
            // the in-progress guard below, and the status change it carried never applied.
            guard isTemplate != task.isTemplate else { return nil }
            guard !task.status.isInProgress else {
                return "Task '\(task.title)' cannot be converted while it is \(task.status.rawValue). Stop or finish it first."
            }
            if isTemplate, !task.isTemplate, let refusal = childPromotionRefusal(task) { return refusal }
            let wasTemplate = task.isTemplate
            task.isTemplate = isTemplate
            var normalization: TaskStatusTransition?
            if isTemplate {
                preservePriorRunAsTemplateChildIfNeeded(&task, wasTemplate: wasTemplate)
                task.templateInputValues = [:]
                normalization = normalizeTemplateLauncher(&task)
            } else {
                clearTemplateAuthoringFieldsIfDemoting(&task, wasTemplate: wasTemplate)
            }
            let spentChainLinks = isTemplate && !wasTemplate ? stripRunStateForTemplatePromotion(&task) : []
            task.updatedAt = Date()
            let refusal = await commitTemplateFlip(id: id, task: &task, isTemplate: isTemplate, wasInLibrary: inLibrary)
            if refusal == nil {
                if let normalization { publish(normalization) }
                for watchID in spentChainLinks { releaseStartHolds(placedBy: watchID) }
                if isTemplate && !wasTemplate { emit(.promotedToTemplate(taskID: id)) }
            }
            return refusal
            }
        }
    }

    /// Writes a task/template back to the correct store after a possible template FLIP, crossing the
    /// store boundary when the flip changed which store owns it (a template is global, a task is
    /// per-session). Shared by `setTemplate` and `updateDefinition`, the two writers that can flip
    /// `isTemplate`.
    /// Returns a human-readable refusal, or nil on success. A refusal happens only on a DEMOTE whose
    /// durable session write failed: the task truly did NOT demote (it stays a library template), so the
    /// caller must surface that rather than report success.
    private func commitTemplateFlip(id: UUID, task: inout AgentTask, isTemplate: Bool, wasInLibrary: Bool) async -> String? {
        // With NO library wired (tests, or a launch where the library failed to load), templates stay
        // in the per-session store exactly as they did before this feature — crucially, never remove a
        // task with nowhere to put it (that would lose it). `wasInLibrary` is always false here.
        guard let templateLibrary else {
            tasks[id] = task
            didMutate()
            return nil
        }
        if isTemplate, !wasInLibrary {
            // Promote (session → library): land it DURABLY in the library (destination) BEFORE removing
            // the session copy (source), so a crash in the gap can't lose it from both files (the ordering
            // the inactive-store `move` uses). On a failed library write, keep it per-session — nothing is
            // lost, it is still a template, and the load-time straggler backstop re-migrates it (so this is
            // not a refusal). Its preserved prior-run child stays per-session.
            //
            // Do NOT remove the source before the destination is durable to hide a transient reader dup:
            // `removeValue` fires `onChange`, whose coalesced session write drains EAGERLY and can durably
            // strip the source before the library write lands — reopening the both-files-lose-it window.
            // The transient duplicate (the task in BOTH `tasks` and the library while the library write
            // runs) is COSMETIC and is handled by deduping the combined readers (list_tasks, taskFamilies).
            await templateLibrary.upsert(task)
            if let durablyPersistLibraryNow, await durablyPersistLibraryNow() == false {
                await templateLibrary.removeTemplate(id: id)
                tasks[id] = task
                didMutate()
                return nil
            }
            // Destination durable. Now remove the source and make that durable too.
            tasks.removeValue(forKey: id)
            didMutate()
            _ = await persistDurablyNow()
            return nil
        } else if !isTemplate, wasInLibrary {
            // Demote (library → session): land it DURABLY in this session (destination) BEFORE removing the
            // library copy (source) — same reasoning as promote (removing the source early lets its
            // coalesced `onChange` write durably strip it before the destination lands). On a failed active
            // write, roll back (leave it in the library) and REFUSE. The transient both-stores duplicate is
            // cosmetic (deduped by the combined readers).
            task.sessionID = sessionID
            tasks[id] = task
            if await persistDurablyNow() == false {
                tasks.removeValue(forKey: id)
                didMutate()
                return "Couldn't save the change durably, so the task was NOT converted from a template. Please try again."
            }
            _ = await templateLibrary.removeTemplate(id: id)
            didMutate()
            _ = await durablyPersistLibraryNow?()
            return nil
        } else if wasInLibrary {
            await templateLibrary.upsert(task)   // still a library template — edit in place
            return nil
        } else {
            tasks[id] = task                     // still a per-session task — write in place
            didMutate()
            return nil
        }
    }

    /// Clears the template authoring fields — but ONLY when an actual template is being demoted.
    /// A task that was never a template keeps them, and that distinction matters: a template
    /// INSTANCE is a non-template task carrying a snapshot of its template's input definitions
    /// plus the concrete `templateInputValues` its run was created with. Those values are the
    /// record of what that run was told to do — they render into the worker's briefing, the
    /// security agent's scoping prompt, and the validator payload. Clearing them on an unrelated
    /// title or description edit silently destroys that record.
    private func clearTemplateAuthoringFieldsIfDemoting(_ task: inout AgentTask, wasTemplate: Bool) {
        guard wasTemplate else { return }
        task.templateInputDefinitions = []
        task.templateInstanceTitleTemplate = nil
        task.templateInputValues = [:]
    }

    public func setTemplateInputDefinitions(id: UUID, definitions: [TemplateInputDefinition]) async -> String? {
        await mutateTaskOrTemplate(id: id) { task in     // see setSteps for the locking rationale
        guard task.isTemplate else {
            return "Task '\(task.title)' is not a template. Only template tasks can define template inputs."
        }
        if let error = TemplateInputValidation.validateDefinitions(definitions) {
            return error
        }
        if let titleTemplate = task.templateInstanceTitleTemplate,
           !titleTemplate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let problem = TemplateStringRenderer.validate(titleTemplate, allowedNames: Set(definitions.map(\.name))) {
            return "Template inputs would invalidate the instance title template: \(problem) Clear or update the title template first."
        }
        // Deliberately does NOT sweep the task's existing text for placeholders this change would
        // orphan. That guard was written and removed the same day: it makes RENAMING an input
        // impossible. The new name can't appear in a step until it is defined, and the definition
        // can't change while a step still names the old one — neither ordering is legal, and there
        // is no third call that does both. Its error message even advised the impossible ("update
        // that text first").
        //
        // So the rule everywhere is: a write validates the text IT writes, against the definitions
        // that will then be in effect. Removing an input can therefore leave a `{{name}}` behind in
        // text this call doesn't touch — it renders as literal text (the lenient path), the task
        // editor flags it live across the whole prospective task, and the next edit of that text
        // refuses it outright. A visible stale placeholder is worth far less than a rename nobody
        // can perform.
        task.templateInputDefinitions = definitions
        task.templateInputValues = [:]
        task.updatedAt = Date()
        return nil
        }
    }

    public func setTemplateInstanceTitleTemplate(id: UUID, titleTemplate: String?) async -> String? {
        await mutateTaskOrTemplate(id: id) { task in     // see setSteps for the locking rationale
        guard task.isTemplate else {
            return "Task '\(task.title)' is not a template. Only template tasks can define an instance title template."
        }
        let normalized = titleTemplate?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let normalized, !normalized.isEmpty {
            let names = Set(task.templateInputDefinitions.map(\.name))
            if let problem = TemplateStringRenderer.validate(normalized, allowedNames: names) {
                return problem
            }
            task.templateInstanceTitleTemplate = normalized
        } else {
            task.templateInstanceTitleTemplate = nil
        }
        task.updatedAt = Date()
        task.lastEditedAt = Date()
        return nil
        }
    }

    @discardableResult
    public func updateDefinition(
        id: UUID,
        title: String,
        description: String,
        isTemplate: Bool,
        templateInputDefinitions: [TemplateInputDefinition],
        templateInstanceTitleTemplate: String?
    ) async -> String? {
        // Whole read-decide-commit under the per-task lock (see `setTemplate`); `defer` form to avoid
        // re-indenting this method's long body. When it's a library template, also hold the library edit
        // lock so a concurrent cross-session definition edit can't clobber it (same as setTemplate).
        await acquireTaskLock(id)
        defer { releaseTaskLock(id) }
        let inLibrary = tasks[id] == nil
        return await withLibraryEditLockIfNeeded(id, inLibrary) {
        let localTask = tasks[id]
        guard var task = inLibrary ? (await templateLibrary?.template(id: id)) : localTask else { return "Task not found: \(id.uuidString)" }
        guard task.status.isDescriptionEditable else {
            return "Task '\(task.title)' cannot be edited while it is \(task.status.rawValue)."
        }
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let description = description.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return "Title must not be empty." }
        guard !description.isEmpty else { return "Description must not be empty." }
        if isTemplate, let problem = TemplateInputValidation.validateDefinitions(templateInputDefinitions) {
            return problem
        }
        let normalizedTitleTemplate = templateInstanceTitleTemplate?.trimmingCharacters(in: .whitespacesAndNewlines)
        if isTemplate, let normalizedTitleTemplate, !normalizedTitleTemplate.isEmpty {
            let names = Set(templateInputDefinitions.map(\.name))
            if let problem = TemplateStringRenderer.validate(normalizedTitleTemplate, allowedNames: names) {
                return problem
            }
        }
        // Only the two fields this call WRITES, checked against the definitions it is about to
        // install — so renaming an input and its references in the title and description is one
        // legal call. Extending it to the steps and criteria (which this call does not write) is
        // what deadlocked the task editor: it saves the definition first and the steps second, so
        // a user who correctly renamed the input AND fixed every step in one sheet had the save
        // refused over the step text it was about to replace. Those fields are checked by the
        // calls that write them.
        if isTemplate {
            let definedNames = Set(templateInputDefinitions.map(\.name))
            if let problem = TemplateInputValidation.firstProblem(
                in: [("title", title), ("description", description)],
                definedNames: definedNames
            ) {
                return problem
            }
        }

        if isTemplate, !task.isTemplate, let refusal = childPromotionRefusal(task) { return refusal }
        let wasTemplate = task.isTemplate
        task.isTemplate = isTemplate
        var normalization: TaskStatusTransition?
        if isTemplate {
            // Archive the prior run BEFORE the new title/description land, so the preserved
            // child records the text the run actually executed under — not the edit that
            // retired it.
            preservePriorRunAsTemplateChildIfNeeded(&task, wasTemplate: wasTemplate)
            task.templateInputDefinitions = templateInputDefinitions
            task.templateInstanceTitleTemplate = normalizedTitleTemplate?.isEmpty == false ? normalizedTitleTemplate : nil
            task.templateInputValues = [:]
            normalization = normalizeTemplateLauncher(&task)
        } else {
            clearTemplateAuthoringFieldsIfDemoting(&task, wasTemplate: wasTemplate)
        }
        let spentChainLinks = isTemplate && !wasTemplate ? stripRunStateForTemplatePromotion(&task) : []
        task.title = title
        task.description = description
        let now = Date()
        task.updatedAt = now
        task.lastEditedAt = now
        let refusal = await commitTemplateFlip(id: id, task: &task, isTemplate: isTemplate, wasInLibrary: inLibrary)
        if refusal == nil {
            if let normalization { publish(normalization) }
            for watchID in spentChainLinks { releaseStartHolds(placedBy: watchID) }
            if isTemplate && !wasTemplate { emit(.promotedToTemplate(taskID: id)) }
        }
        return refusal
        }
    }

    /// Why a child task can't become a template now: its coordinator's worker owns it while the
    /// coordinating task is open, and a template is a launcher, never a piece of that work. Once the
    /// coordinator closes it is an ordinary task and may be promoted.
    private func childPromotionRefusal(_ task: AgentTask) -> String? {
        guard let coordinatorID = task.coordinatorTaskID, let coordinator = tasks[coordinatorID],
              coordinator.isCoordinatingChildren else { return nil }
        return "Task '\(task.title)' is a child task of '\(coordinator.title)', which is still open; it can't become a template until that task finishes."
    }

    private func hasPriorRunState(_ task: AgentTask) -> Bool {
        task.startedAt != nil
            || task.completedAt != nil
            || task.result != nil
            || task.commentary != nil
            || !task.resultAttachments.isEmpty
            || !task.resultItems.isEmpty
            || task.validation != nil
            || task.status.isTerminal
    }

    private func preservePriorRunAsTemplateChildIfNeeded(_ task: inout AgentTask, wasTemplate: Bool) {
        guard !wasTemplate, hasPriorRunState(task) else { return }
        var historicalRun = task
        historicalRun.id = UUID()
        historicalRun.isTemplate = false
        historicalRun.parentTaskID = task.id
        historicalRun.assigneeIDs = []
        historicalRun.templateInputDefinitions = []
        historicalRun.templateInstanceTitleTemplate = nil
        historicalRun.templateInputValues = [:]
        historicalRun.scheduledRunAt = nil
        // A preserved record of a past run carries no live rules or undelivered effects: those
        // belong to the task that continues.
        historicalRun.watches = []
        historicalRun.pendingEffects = []
        historicalRun.pendingUpdateDeliveries = []
        historicalRun.startHolds = []
        historicalRun.updatedAt = Date()
        tasks[historicalRun.id] = historicalRun
        appendUpdate(to: &task, "Converted this task into a template. Preserved the prior run as child task \(historicalRun.id.uuidString).")
    }

    /// A task becoming a template leaves its run state behind (decision 10: a template is global, a
    /// chain link targets one session's task). Its `startTask` watches are cancelled — their firings
    /// too — and returned so the caller can release their targets' holds once the flip lands; holds
    /// ON the task are dropped (a template is never a chain target); undelivered effects are dropped
    /// (they describe a run, and the template leaves this store); a child's coordinator link is
    /// dropped. Notifying watches stay as blueprints.
    private func stripRunStateForTemplatePromotion(_ task: inout AgentTask) -> [UUID] {
        var cancelled: [UUID] = []
        let now = Date()
        for index in task.watches.indices {
            guard case .startTask = task.watches[index].action else { continue }
            if task.watches[index].isActive { task.watches[index].state = .cancelled(at: now) }
            for firing in task.watches[index].recentFirings where !firing.state.isSettled {
                task.watches[index].setFiringState(occurrence: firing.occurrence, .cancelled)
            }
            cancelled.append(task.watches[index].id)
        }
        task.startHolds.removeAll()
        forgetEffects(of: task)
        task.pendingEffects.removeAll()
        task.pendingUpdateDeliveries.removeAll()
        // A template is nobody's child; a preserved copy of its prior run keeps the link as history.
        task.coordinatorTaskID = nil
        return cancelled
    }

    /// Returns the transition when the status actually changed; the caller emits it once the task is
    /// written back.
    @discardableResult
    private func normalizeTemplateLauncher(_ task: inout AgentTask) -> TaskStatusTransition? {
        let transition: TaskStatusTransition?
        if case .applied(let applied) = changeStatus(of: &task, to: .pending, cause: .templateLauncherNormalized) {
            transition = applied
        } else {
            transition = nil
        }
        task.result = nil
        task.commentary = nil
        task.resultAttachments = []
        task.resultItems = []
        task.completedAt = nil
        task.startedAt = nil
        task.validation = nil
        task.assigneeIDs = []
        task.helpRequest = nil
        return transition
    }

    /// Clones a template into a fresh, runnable INSTANCE and adds it to the store.
    /// Carries over the "what to do" fields — title, description, description
    /// attachments, the step plan (each reset to `.pending`, notes cleared), the
    /// acceptance criteria (fresh criterion IDs, no verdicts), and the user sign-off gate
    /// (`requiresUserAcceptance`). Blanks every run-state
    /// field (result, commentary, updates, summary, validation, timestamps, scoped
    /// tools, relevant-context, help request) and the template/recurrence-carrying
    /// fields (`isTemplate = false`, `scheduledRunAt = nil`). Sets `parentTaskID` to the
    /// template. Returns the instance, or nil if the template is missing.
    public func cloneTemplateInstance(templateID: UUID) async -> AgentTask? {
        switch await instantiateTemplate(templateID: templateID, inputValues: [:]) {
        case .success(let instance): return instance
        case .failure: return nil
        }
    }

    public enum TemplateInstantiationResult: Sendable, Equatable {
        case success(AgentTask)
        case failure(String)
    }

    /// Looks up a task in this session's active list, falling back to the global template library — a
    /// template may live there (after the migration) rather than in this per-session store. Used by the
    /// start path and run tools, which must resolve a template wherever it lives before instantiating it
    /// into this session. For a normal (non-template) task this is just `task(id:)`.
    public func taskOrLibraryTemplate(id: UUID) async -> AgentTask? {
        if let local = tasks[id] { return local }
        return await templateLibrary?.template(id: id)
    }

    /// Every template in the global library (empty when no library is wired). Lets `list_tasks` and the
    /// sidebar surface templates that have moved out of the per-session store into the global library.
    public func allLibraryTemplates() async -> [AgentTask] {
        await templateLibrary?.allTemplates() ?? []
    }

    /// Applies a pure in-place edit to a task that may be a LOCAL per-session task OR a GLOBAL library
    /// template, writing the result back to whichever store owns it. `body` returns a non-nil error
    /// string to REFUSE the edit (nothing is written), or nil on success — matching the existing
    /// guard-then-mutate editing methods. This is the single seam that lets the per-session editing
    /// surface (Smith's tools + the task editor) reach library-resident templates without every method
    /// growing its own two-store branch. For a local task this is byte-for-byte the old behavior.
    ///
    /// `afterLocalCommit` runs right after a LOCAL task's write, in the same actor turn — the place to
    /// `publish` a status transition `body` made, so no other write can land between the commit and
    /// its event. A library template never changes status, so it has no counterpart there.
    private func mutateTaskOrTemplate(
        id: UUID,
        _ body: (inout AgentTask) -> String?,
        afterLocalCommit: () -> Void = {}
    ) async -> String? {
        // Held under the per-task lock: the library branch is read → mutate → `await upsert`, and without
        // serialization a second edit of the same task interleaving between the read and the upsert would
        // be clobbered by the first's stale base. The local (session-task) branch has no `await` between
        // read and write, so it was already atomic; the lock just makes both branches uniform.
        await withTaskLock(id) { () async -> String? in
            if var task = tasks[id] {
                if let problem = body(&task) { return problem }
                tasks[id] = task
                didMutate()
                afterLocalCommit()
                return nil
            }
            guard let templateLibrary else { return "Task not found: \(id.uuidString)" }
            // Hold the library's per-id edit lock across read→mutate→upsert so a CROSS-session editor of
            // the same template can't interleave between the read and the upsert and clobber it (the
            // per-task lock above is per-session only). The body still runs HERE on the TaskStore actor,
            // so it may call TaskStore helpers (e.g. applyStepMutation); only the library read/write hops
            // across the actor boundary. No early return between acquire and release, so the lock can't leak.
            await templateLibrary.acquireEditLock(id)
            let outcome: String?
            if var template = await templateLibrary.template(id: id) {
                if let problem = body(&template) {
                    outcome = problem
                } else {
                    await templateLibrary.upsert(template)   // re-upsert preserves group membership
                    outcome = nil
                }
            } else {
                outcome = "Task not found: \(id.uuidString)"
            }
            await templateLibrary.releaseEditLock(id)
            return outcome
        }
    }


    /// - Parameter instanceID: The new instance's id. A runtime start mints it first so its place in the
    ///   queued-start record is on the instance before the instance exists.
    public func instantiateTemplate(templateID: UUID, inputValues: [String: String], instanceID: UUID = UUID()) async -> TemplateInstantiationResult {
        guard tasks[instanceID] == nil else {
            return .failure("A task with id \(instanceID.uuidString) already exists; a template instance needs a fresh id.")
        }
        // A template may live in this session's tasks (before the global migration) or in the shared
        // library (after it). Prefer a local copy, fall back to the library. The instance is always
        // minted into THIS per-session store (stamped with `sessionID`), wherever the template lives.
        let template: AgentTask
        if let local = tasks[templateID] {
            template = local
        } else if let fromLibrary = await templateLibrary?.template(id: templateID) {
            template = fromLibrary
        } else {
            return .failure("Template task not found: \(templateID.uuidString)")
        }
        guard template.isTemplate else {
            return .failure("Task '\(template.title)' is not a template and cannot accept template inputs.")
        }
        let resolvedInputs: TemplateInputValidation.ResolvedInputs
        switch TemplateInputValidation.resolveValues(definitions: template.templateInputDefinitions, rawValues: inputValues) {
        case .success(let resolved):
            resolvedInputs = resolved
        case .failure(let message):
            return .failure(message)
        }
        guard resolvedInputs.missingRequiredNames.isEmpty else {
            let details = template.templateInputDefinitions
                .filter { resolvedInputs.missingRequiredNames.contains($0.name) }
                .map { "- \($0.name): \($0.description)" }
                .joined(separator: "\n")
            return .failure("""
                Missing required template input(s): \(resolvedInputs.missingRequiredNames.joined(separator: ", ")).
                \(details)
                """)
        }
        // Substitution covers EVERY authored field the run is judged and executed against, not
        // just the title. A criterion reading "the binary must be named {{app_name}}" is put to a
        // validator verbatim, and a step reading "cd {{project_dir}}" is put to a worker verbatim;
        // both are as broken by a surviving placeholder as the description is. Unknown placeholders
        // pass through untouched — see `renderSubstitutingDefinedPlaceholders` for why that is
        // deliberate, and `TemplateInputValidation.placeholderProblem` for where a typo is caught
        // instead. This function is the definition of WHICH fields substitution covers; the
        // authoring checks mirror it field for field.
        let definedNames = Set(template.templateInputDefinitions.map(\.name))
        func substituted(_ text: String, layout: TemplateStringRenderer.Layout = .preserved) -> String {
            TemplateStringRenderer.renderSubstitutingDefinedPlaceholders(
                text,
                values: resolvedInputs.values,
                definedNames: definedNames,
                layout: layout
            )
        }
        // Tombstones belong to the TEMPLATE's authoring history, not to the run. Mapping the
        // whole array (which is what this used to do) reset every `.removed` step to `.pending`
        // and shipped it to the instance as live work the author had already deleted. A fresh
        // run gets the active plan and an empty removal record of its own.
        let clonedSteps = template.steps.filter(\.isActive).map { step in
            TaskStep(text: substituted(step.text), status: .pending, note: nil, origin: step.origin)
        }
        let clonedCriteria = template.acceptanceCriteria.map { criterion in
            AcceptanceCriterion(
                name: substituted(criterion.name),
                validationPrompt: substituted(criterion.validationPrompt),
                inputEnumeratorPrompt: criterion.inputEnumeratorPrompt.map { substituted($0) },
                waivable: criterion.waivable,
                origin: criterion.origin
            )
        }
        // Composed ONCE, because both title paths need it: the template's own title is what an
        // instance inherits, and it is equally what the instance falls back to when a title
        // template renders to nothing. This was composed twice and the copies disagreed — the
        // fallback handed back the RAW title, which stopped being correct the moment
        // `template.title` began rendering like every other authored field. A template titled
        // `Localize {{app_name}}` fronted by an optional `{{locale}}` title template showed a
        // placeholder for an input the run had actually supplied.
        //
        // An author who wrote placeholders straight into the title meant them just as much as the
        // ones in the description, so it renders single-line, like the title template it stands in
        // for. That is safe as the universal fallback because `.singleLine` collapses whitespace
        // ONLY when something substituted, so a title holding no placeholders comes back
        // byte-for-byte — the raw title, reached by a longer route.
        let renderedTemplateTitle = substituted(template.title, layout: .singleLine)
        // Empty means the title was nothing BUT placeholders and every one was left blank, so there
        // is no rendered text to inherit and the author's raw text stands in — it at least names
        // the template the run came from. Deliberately not an error: failing would let a cosmetic
        // title veto a recurring scheduled run forever, the same reason an omitted optional input
        // renders empty rather than erroring.
        //
        // Whitespace-only is not treated as empty, and cannot need to be: `collapsingWhitespace`
        // trims, so a whitespace-only result implies nothing substituted, which implies the value
        // already IS `template.title` — both sides of the ternary agree.
        let titleInheritedFromTemplate = renderedTemplateTitle.isEmpty ? template.title : renderedTemplateTitle
        let instanceTitle: String
        if let titleTemplate = template.templateInstanceTitleTemplate,
           !titleTemplate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            switch TemplateStringRenderer.render(
                titleTemplate,
                values: resolvedInputs.values,
                definedNames: definedNames
            ) {
            case .success(let rendered):
                let trimmed = rendered.trimmingCharacters(in: .whitespacesAndNewlines)
                instanceTitle = trimmed.isEmpty ? titleInheritedFromTemplate : trimmed
            case .failure(let message):
                return .failure(message)
            }
        } else {
            instanceTitle = titleInheritedFromTemplate
        }
        let instance = AgentTask(
            id: instanceID,
            title: instanceTitle,
            description: substituted(template.description),
            status: .pending,
            disposition: .active,
            descriptionAttachments: template.descriptionAttachments,
            userToolOverrides: template.userToolOverrides,
            // The sign-off gate is part of the acceptance contract the instance is cloned from: a
            // template whose author wanted every run signed off must not produce runs that complete
            // on their own.
            requiresUserAcceptance: template.requiresUserAcceptance,
            acceptanceCriteria: clonedCriteria,
            steps: clonedSteps,
            isTemplate: false,
            parentTaskID: template.id,
            sessionID: sessionID,
            templateInputDefinitions: template.templateInputDefinitions,
            templateInputValues: resolvedInputs.values,
            // Every item is part of the instance as written — it existed when the run was created —
            // but keeps its author, date and reason, so why a template needs it is never lost. An
            // item that renders blank (nothing but an omitted optional input) is no item.
            requiredCapabilities: template.requiredCapabilities.compactMap { capability in
                let text = substituted(capability.text).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return nil }
                return RequiredCapability(
                    text: text,
                    addedBy: capability.addedBy,
                    addedAt: capability.addedAt,
                    origin: .asWritten,
                    reason: capability.reason
                )
            },
            preconditions: template.preconditions.map { $0.copied(transformingText: { substituted($0) }) }
        )
        var withWatches = instance
        // A template's watches are blueprints: each run gets its own copy, with fresh identity and
        // no history (decision 5).
        withWatches.watches = template.watches.compactMap { $0.blueprintCopy() }
        tasks[withWatches.id] = withWatches
        didMutate()
        return .success(withWatches)
    }

    /// Clones `source` — a task that belongs to another session — into THIS session as a fresh
    /// pending task, so it can run here without splitting its transcript (#15). `source` may come
    /// from this store's active list or the global inactive store; it is never modified, re-homed
    /// or restored. One write.
    ///
    /// The clone carries what the work IS: title, description and its attachments, the acceptance
    /// contract (fresh criterion ids, no verdicts — nothing has been judged in this session), the
    /// active steps reset to pending, the user's tool overrides, the sign-off gate, required
    /// capabilities, and template lineage and inputs. It carries nothing about the earlier run:
    /// status, result, validation, updates, approved tools, saved worker context, queued worker
    /// messages, pending effects, watches, start holds, schedule, or the coordinator link (a
    /// coordinator in another session cannot be waiting on it).
    /// - Parameter cloneID: The clone's id. A runtime start mints it first so its queued-start reservation
    ///   is on the clone before the clone exists. Must be fresh.
    public func cloneForRunInThisSession(source: AgentTask, cloneID: UUID = UUID()) -> AgentTask {
        assert(tasks[cloneID] == nil, "cloneForRunInThisSession given an id already in use")
        let clone = AgentTask(
            id: cloneID,
            title: source.title,
            description: source.description,
            status: .pending,
            disposition: .active,
            updates: [AgentTask.TaskUpdate(message: "Cloned from task \(source.id.uuidString), which belongs to another session — a task runs only in the session its transcript lives in.")],
            descriptionAttachments: source.descriptionAttachments,
            userToolOverrides: source.userToolOverrides,
            requiresUserAcceptance: source.requiresUserAcceptance,
            acceptanceCriteria: source.acceptanceCriteria.map { criterion in
                AcceptanceCriterion(
                    name: criterion.name,
                    validationPrompt: criterion.validationPrompt,
                    inputEnumeratorPrompt: criterion.inputEnumeratorPrompt,
                    waivable: criterion.waivable,
                    origin: criterion.origin
                )
            },
            steps: source.steps.filter(\.isActive).map { step in
                TaskStep(text: step.text, status: .pending, note: nil, origin: step.origin)
            },
            isTemplate: false,
            parentTaskID: source.parentTaskID,
            clonedFromWorkerAuthoredTaskID: (source.coordinatorTaskID != nil || source.clonedFromWorkerAuthoredTaskID != nil) ? source.id : nil,
            sessionID: sessionID,
            templateInputDefinitions: source.templateInputDefinitions,
            templateInputValues: source.templateInputValues,
            requiredCapabilities: source.requiredCapabilities,
            preconditions: source.preconditions.map { $0.copied() }
        )
        tasks[clone.id] = clone
        if tasks[source.id] != nil {
            tasks[source.id]?.updates.append(AgentTask.TaskUpdate(message: "Run in this session as task \(clone.id.uuidString); this task belongs to another session and is left as it was."))
            tasks[source.id]?.updatedAt = Date()
        }
        didMutate()
        return clone
    }

    /// Adds a new task and returns it. When auto-archive is enabled (Settings), also sweeps any
    /// completed tasks older than the configured cutoff out to the Archived bucket first.
    /// When `scheduledRunAt` is non-nil and in the future the new task is created with status
    /// `.scheduled` so the auto-runner skips it; the runtime should pair the call with a
    /// matching wake bound to the new task's id.
    @discardableResult
    public func addTask(
        title: String,
        description: String,
        scheduledRunAt: Date? = nil,
        descriptionAttachments: [Attachment] = [],
        isTemplate: Bool = false,
        templateInputDefinitions: [TemplateInputDefinition] = [],
        requiresUserAcceptance: Bool = false,
        requiredCapabilities: [RequiredCapability] = [],
        preconditions: [TaskPrecondition] = []
    ) async -> AgentTask {
        await autoArchiveStaleCompletedIfEnabled()
        let definitions = isTemplate ? templateInputDefinitions : []
        let initialStatus: AgentTask.Status = (scheduledRunAt.map { $0 > Date() } ?? false) ? .scheduled : .pending
        // The sign-off gate is set HERE, in the write that creates the task: a new task can be started
        // (create_task's auto-start, auto-advance) before any follow-up edit lands, and a started task's
        // acceptance contract — gate included — is no longer editable.
        let task = AgentTask(
            title: title,
            description: description,
            status: initialStatus,
            scheduledRunAt: scheduledRunAt,
            descriptionAttachments: descriptionAttachments,
            requiresUserAcceptance: requiresUserAcceptance,
            isTemplate: isTemplate,
            sessionID: sessionID,
            templateInputDefinitions: definitions,
            requiredCapabilities: requiredCapabilities,
            preconditions: preconditions
        )
        // A new template belongs in the GLOBAL library (when one is wired AND persistable); everything
        // else is per-session. The returned id is the same either way, so the caller's follow-up setters
        // (criteria, steps, title template) dual-dispatch to wherever the task now lives. When the
        // library can't persist (rare corrupt-file case), a template is kept per-session so it isn't
        // lost on quit — the load-time straggler backstop re-migrates it once the library is healthy.
        if isTemplate, let templateLibrary, templateLibraryPersistable {
            await templateLibrary.upsert(task)
        } else {
            tasks[task.id] = task
            didMutate()
        }
        return task
    }

    /// What `addChildTask` did.
    public enum ChildTaskCreation: Sendable, Equatable {
        case created(AgentTask)
        /// The coordinator already created `limit` child tasks.
        case limitReached(limit: Int)
        /// The coordinator already has an unfinished child with this title — most likely the same
        /// piece of work created twice.
        case duplicateOfUnfinishedChild(AgentTask)
        /// The coordinator task is not in this session's active list.
        case coordinatorNotFound
    }

    /// Creates a child task of `coordinatorTaskID` — the whole task, criteria, steps and retrieved
    /// context included, in ONE write. A queued child is started by the runtime's drain whatever the
    /// auto-run setting, so a child written in stages could start before its contract, plan or
    /// context landed.
    ///
    /// Refused once the coordinator has created `limit` children (`AgentTask.childTasksCreated`,
    /// every child it ever created), and when one of its unfinished children already has this title.
    /// The checks, the counter and the insert happen with no suspension between them, so two
    /// concurrent calls can't both slip through.
    public func addChildTask(
        coordinatorTaskID: UUID,
        limit: Int,
        title: String,
        description: String,
        descriptionAttachments: [Attachment],
        acceptanceCriteria: [AcceptanceCriterion],
        steps: [TaskStep],
        requiredCapabilities: [RequiredCapability],
        relevantContext: RelevantTaskContext
    ) async -> ChildTaskCreation {
        await autoArchiveStaleCompletedIfEnabled()
        guard var coordinator = tasks[coordinatorTaskID] else { return .coordinatorNotFound }
        if let duplicate = tasks.values.first(where: {
            $0.coordinatorTaskID == coordinatorTaskID && !$0.status.isTerminal
                && $0.title.caseInsensitiveCompare(title) == .orderedSame
        }) {
            return .duplicateOfUnfinishedChild(duplicate)
        }
        guard coordinator.childTasksCreated < limit else { return .limitReached(limit: limit) }
        let task = AgentTask(
            title: title,
            description: description,
            status: .pending,
            relevantMemories: relevantContext.memories.isEmpty ? nil : relevantContext.memories,
            relevantPriorTasks: relevantContext.priorTasks.isEmpty ? nil : relevantContext.priorTasks,
            descriptionAttachments: descriptionAttachments,
            acceptanceCriteria: acceptanceCriteria,
            steps: steps,
            coordinatorTaskID: coordinatorTaskID,
            sessionID: sessionID,
            requiredCapabilities: requiredCapabilities
        )
        coordinator.childTasksCreated += 1
        tasks[coordinatorTaskID] = coordinator
        tasks[task.id] = task
        didMutate()
        return .created(task)
    }

    /// Every child task `coordinatorTaskID` created that still exists — active, archived or deleted
    /// — in `AgentTask.coordinationOrder`. The active list is read FIRST, with no suspension: a move
    /// to the inactive store writes there before removing here, so a child moving between them is
    /// read at least once.
    public func childTasks(ofCoordinator coordinatorTaskID: UUID) async -> [AgentTask] {
        let active = tasks.values.filter { $0.coordinatorTaskID == coordinatorTaskID }
        let inactive = await inactiveStore?.childTasks(ofCoordinator: coordinatorTaskID) ?? []
        return CoordinatorChildren.collect(active, inactive)
    }

    /// Fails a child because its coordinator ended (`coordinatorEnded`) — only while the coordinator
    /// is STILL not coordinating, checked in the same actor turn as the write, so a coordinator
    /// reopened after its children's stop was scheduled keeps them. False when the child is gone,
    /// finished, not a child, or its coordinator is coordinating again.
    public func failChildOfEndedCoordinator(id childID: UUID) -> Bool {
        guard let child = tasks[childID], let coordinatorID = child.coordinatorTaskID,
              !child.status.isTerminal,
              tasks[coordinatorID]?.isCoordinatingChildren != true else { return false }
        return applyStatus(id: childID, to: .failed, cause: .coordinatorEnded)
    }

    /// Promotes a `.scheduled` task to `.pending` so the queue (or `run_task`) can pick it up.
    /// No-op when the task is missing, already non-`.scheduled`, or has a future scheduledRunAt
    /// the caller didn't ask to bypass.
    @discardableResult
    public func promoteScheduledToPending(id: UUID) -> Bool {
        guard tasks[id]?.status == .scheduled else { return false }
        return applyStatus(id: id, to: .pending, cause: .scheduledTimeReached)
    }

    /// Archives all active completed tasks whose `updatedAt` is older than `interval` seconds,
    /// moving them out to the global inactive store. This is the pure mechanism, unconditional on
    /// the user's auto-archive Setting — the automatic triggers reach it via the gated
    /// `autoArchiveStaleCompletedIfEnabled`. `updatedAt` is intentionally not bumped, so the
    /// original completion time drives the archive sort order.
    public func archiveStaleCompleted(olderThan interval: TimeInterval = 4 * 3600) async {
        let cutoff = Date().addingTimeInterval(-interval)
        let stale = tasks.values.filter {
            $0.status == .completed && $0.disposition == .active && $0.updatedAt < cutoff
        }
        guard !stale.isEmpty else { return }
        guard let inactiveStore else {
            for task in stale {
                var moved = task
                moved.disposition = .archived
                tasks[task.id] = moved
            }
            didMutate()
            for task in stale {
                emit(.lifecycle(.leftActive(taskID: task.id, disposition: .archived)))
                emitDepartureIfCoordinated(task, .leftActive(.archived))
            }
            return
        }
        // Batch move with the same destination-durable-before-source-removal ordering as `move`,
        // but a SINGLE durable write for the whole batch (not one per task): insert every stale
        // task into the global store, durably persist it once, then strip them from active. A crash
        // in the gap leaves them in both files; load-time reconciliation drops the duplicate. On a
        // failed global write, roll the inserts back and leave the tasks active — the load-time
        // stale-archive path re-archives them safely next launch. `updatedAt` is intentionally NOT
        // bumped, preserving the original completion time as the archive sort key (and letting the
        // reconciliation's `>=` tiebreak still resolve an equal-timestamp crash-duplicate).
        for task in stale {
            var moved = droppingPendingEffects(task)
            moved.disposition = .archived
            await inactiveStore.insert(moved)
        }
        if let durablyPersistInactiveNow, await durablyPersistInactiveNow() == false {
            for task in stale { await inactiveStore.remove(id: task.id) }
            return
        }
        for task in stale {
            tasks.removeValue(forKey: task.id)
            forgetEffects(of: task)
        }
        didMutate()
        for task in stale {
            emit(.lifecycle(.leftActive(taskID: task.id, disposition: .archived)))
            emitDepartureIfCoordinated(task, .leftActive(.archived))
        }
    }

    /// Changes a task's status for `cause`. Returns whether the task is now in `status`: true when
    /// the write happened (or the task was already there — a no-op, which emits nothing), false when
    /// the task is missing or the change was refused.
    ///
    /// Refused when `cause` does not permit this move (`TaskTransitionCause.permits`) — a wrong
    /// cause is a bug and must not silently steer the subscribers that read it — or when entering
    /// `.awaitingReview` with no stored result (a validator park always carries the submission).
    @discardableResult
    public func updateStatus(id: UUID, status: AgentTask.Status, cause: TaskTransitionCause) -> Bool {
        applyStatus(id: id, to: status, cause: cause)
    }

    /// Atomically transitions a task to `newStatus` only if its current status equals
    /// `expected`, returning whether the transition was applied. The compare and the write
    /// run in a single synchronous actor hop (no `await` between them), so a caller acting on
    /// a stale snapshot cannot clobber a task that has since moved off `expected` — e.g. a
    /// `task_complete` landing `.completed` after a self-terminating agent snapshotted the
    /// task as `.running` and tried to fail it. Returns false when the write itself was refused,
    /// not only when the compare failed.
    @discardableResult
    public func updateStatus(id: UUID, ifCurrentlyEquals expected: AgentTask.Status, to newStatus: AgentTask.Status, cause: TaskTransitionCause) -> Bool {
        guard tasks[id]?.status == expected else { return false }
        return applyStatus(id: id, to: newStatus, cause: cause)
    }

    // MARK: - The status funnel

    /// The outcome of one status write.
    enum StatusChange {
        case applied(TaskStatusTransition)
        /// Already in the requested status: nothing written, nothing emitted.
        case unchanged
        case refused
    }

    /// THE status writer: every live status change in this store goes through here (the only other
    /// writer is `restore`, which replays persisted state and is not a live event). Writes the task
    /// back and emits the transition.
    @discardableResult
    private func applyStatus(id: UUID, to newStatus: AgentTask.Status, cause: TaskTransitionCause) -> Bool {
        guard var task = tasks[id] else { return false }
        switch changeStatus(of: &task, to: newStatus, cause: cause) {
        case .applied(let transition):
            tasks[id] = task
            didMutate()
            publish(transition)
            return true
        case .unchanged:
            return true
        case .refused:
            return false
        }
    }

    /// The status change itself, on a task VALUE: validation against the cause matrix, the
    /// bookkeeping every transition shares (`updatedAt`, `startedAt`, `completedAt`, disposition,
    /// `statusRevision`), and the transition record. Callers that change other fields in the same
    /// write (reset, reopen, help, validation park/release, template normalization) use this and
    /// then write the task back and `emit` the transition themselves — `applyStatus` for everyone
    /// else.
    func changeStatus(
        of task: inout AgentTask,
        to newStatus: AgentTask.Status,
        cause: TaskTransitionCause,
        effectRelease: TaskEffectRecord.Release = .released,
        now: Date = Date()
    ) -> StatusChange {
        let from = task.status
        let taskID = task.id
        guard from != newStatus else { return .unchanged }
        guard cause.permits(from: from, to: newStatus) else {
            Self.statusLogger.fault("Refused status change \(from.rawValue, privacy: .public) → \(newStatus.rawValue, privacy: .public) for task \(taskID.uuidString, privacy: .public): cause \(String(describing: cause), privacy: .public) does not permit it")
            return .refused
        }
        // A task in `.awaitingReview` MUST carry a non-empty result: validation parks a SUBMISSION
        // there, and the completion banner and the user's Accept both deliver it.
        if newStatus == .awaitingReview, !task.hasSubmittedResult {
            Self.statusLogger.fault("Refused .awaitingReview for task \(taskID.uuidString, privacy: .public): no stored result")
            return .refused
        }
        // A block carries its reason: the record is written in this same write, by
        // `blockOnPrecondition`, before the status.
        if case .preconditionUnmet = cause, task.preconditionFailure == nil {
            Self.statusLogger.fault("Refused precondition block for task \(taskID.uuidString, privacy: .public): no preconditionFailure record")
            return .refused
        }
        // An Accept records exactly the cause the park implies — sign-off granted, or an override —
        // decided from the park as it stands in THIS write, never from a caller's earlier snapshot.
        let impliedAcceptanceCause = task.acceptanceResolutionCause
        if cause.isUsersAcceptanceOfResult, cause != impliedAcceptanceCause {
            Self.statusLogger.fault("Refused \(String(describing: cause), privacy: .public) for task \(taskID.uuidString, privacy: .public): the park implies \(String(describing: impliedAcceptanceCause), privacy: .public)")
            return .refused
        }
        // A task gated on the user's acceptance completes ONLY on the user's acceptance — whatever
        // the writer (validation passing or switched off, `update_task`, anything added later).
        if newStatus == .completed, task.requiresUserAcceptance, !cause.isUsersAcceptanceOfResult {
            Self.statusLogger.fault("Refused .completed for gated task \(taskID.uuidString, privacy: .public): cause \(String(describing: cause), privacy: .public) is not the user's acceptance")
            return .refused
        }
        // WHY the task is parked is derived from the cause and written in this same write; a cause
        // that names no park cannot enter `.awaitingReview`, and a config park must carry its marker.
        var enteringReviewReason: AgentTask.AwaitingReviewReason?
        if newStatus == .awaitingReview {
            switch cause.awaitingReviewPark {
            case .review(let reason)?:
                enteringReviewReason = reason
            case .validationBlocked?:
                guard task.validationBlockedReason != nil else {
                    Self.statusLogger.fault("Refused validation-blocked park for task \(taskID.uuidString, privacy: .public): no validationBlockedReason")
                    return .refused
                }
            case nil:
                Self.statusLogger.fault("Refused .awaitingReview for task \(taskID.uuidString, privacy: .public): cause \(String(describing: cause), privacy: .public) names no park")
                return .refused
            }
        }
        task.status = newStatus
        task.updatedAt = now
        // A block describes this `.failed`; leaving it (a retry's reset, a status Smith sets) ends it,
        // and the next start checks every precondition afresh.
        if from == .failed { task.preconditionFailure = nil }
        if newStatus == .awaitingReview {
            task.awaitingReviewReason = enteringReviewReason
            task.awaitingReviewParkedAt = now
            // A review park is never a config park: heal a marker a previous park left behind.
            if enteringReviewReason != nil { task.validationBlockedReason = nil }
        } else if from == .awaitingReview {
            // Leaving a park ends it: its reason, start, and config marker describe nothing any more.
            task.awaitingReviewReason = nil
            task.awaitingReviewParkedAt = nil
            task.validationBlockedReason = nil
        }
        // Leaving a help park ends it: the request describes nothing any more. Without this, a task
        // the user Stopped while awaiting help would keep a `helpRequest`, so a later `provide_help`
        // would try to "answer" a task that is no longer waiting.
        if from == .awaitingHelp {
            task.helpRequest = nil
        }
        if newStatus == .running && task.startedAt == nil {
            task.startedAt = now
        }
        if newStatus.isTerminal {
            task.completedAt = now
        }
        if newStatus.isInProgress {
            task.disposition = .active
        }
        task.statusRevision += 1
        let transition = TaskStatusTransition(
            taskID: task.id,
            statusRevision: task.statusRevision,
            from: from,
            to: newStatus,
            at: now,
            cause: cause
        )
        // The durable subscribers record their effects in THIS write, so the status and its effects
        // reach disk together. A child task's outcome goes to its coordinator while the coordinator
        // is active, and the routine Smith notes it replaces are not written at all.
        let activeCoordinatorID = task.coordinatorTaskID.flatMap { id in
            tasks[id]?.isCoordinatingChildren == true ? id : nil
        }
        if let note = SmithTaskBriefing.note(for: transition, task: task),
           !(activeCoordinatorID != nil && CoordinatorTaskBriefing.replacesSmithBriefing(cause)) {
            task.pendingEffects.append(TaskEffectRecord(transition: transition, effect: .smithBriefing(note: note), release: effectRelease))
        }
        if let coordinatorID = activeCoordinatorID, let note = CoordinatorTaskBriefing.note(for: transition, task: task) {
            task.pendingEffects.append(TaskEffectRecord(
                transition: transition,
                effect: .coordinatorBriefing(coordinatorTaskID: coordinatorID, note: note),
                release: effectRelease
            ))
        }
        if let trigger = TaskWatchTrigger(transition: transition) {
            for index in task.watches.indices where task.watches[index].isActive && task.watches[index].triggers.contains(trigger) {
                let occurrence = task.watches[index].recordFiring(trigger: trigger, transition: transition)
                task.pendingEffects.append(TaskEffectRecord(
                    transition: transition,
                    effect: .watchFiring(watchID: task.watches[index].id, occurrence: occurrence),
                    release: effectRelease
                ))
            }
        }
        return .applied(transition)
    }

    private static let statusLogger = Logger(subsystem: "com.agentsmith", category: "TaskStore.status")

    /// Appends an update to a task copy. Caller writes back. Update history is unbounded.
    private func appendUpdate(to task: inout AgentTask, _ message: String) {
        task.updates.append(AgentTask.TaskUpdate(message: message))
    }

    /// Preserves a task's current result (and commentary) into its update history before that
    /// result is cleared or replaced, so re-running or re-completing a task doesn't silently
    /// erase the original deliverable — the user can still recover it after the live transcript
    /// is gone. No-op when there's no result to preserve.
    private func preserveResultIntoHistory(_ task: inout AgentTask) {
        guard let previous = task.result, !previous.isEmpty else { return }
        var line = "Replacing previous result:\n\(previous)"
        if let commentary = task.commentary, !commentary.isEmpty {
            line += "\n\nPrevious commentary:\n\(commentary)"
        }
        appendUpdate(to: &task, line)
    }

    /// Resets a failed task's terminal state so it can be retried via `run_task`. Clears
    /// `result`, `commentary`, and `completedAt`; the caller is responsible for transitioning
    /// the status back to `.pending` (or via run_task → restart). Returns false if the task
    /// is missing or not in `.failed` state.
    @discardableResult
    public func resetFailedTask(id: UUID) -> Bool {
        guard var task = tasks[id], task.status == .failed else { return false }
        guard case .applied(let transition) = changeStatus(of: &task, to: .pending, cause: .resetForRun) else { return false }
        preserveResultIntoHistory(&task)
        task.result = nil
        task.commentary = nil
        task.completedAt = nil
        task.disposition = .active
        // A retry is a fresh attempt at the whole plan, so the plan starts unstarted. Without
        // this the retry's worker inherits a fully-checked list from the run that FAILED and
        // reads it as "already done."
        resetActiveStepsForFreshAttempt(&task)
        // A fresh attempt against a discarded result gets a fresh ledger: counters reset (so a
        // stall-failed task doesn't insta-fail its first rejection) AND the sticky ACCEPTs are
        // dropped, so every criterion is re-judged against the NEW result rather than inheriting
        // an accept earned against the old one. A criterion is a reusable contract; a re-run is a
        // new run. (Pinned definitions are kept so the re-judge uses the same validator bodies.)
        // The REJECTION HISTORY survives untouched: "the criteria were weakened and then retried"
        // is the exact sequence it exists to make visible, and this is its second step.
        if var validation = task.validation {
            validation.round = 0
            validation.consecutiveValidationsWithoutNewApprovals = 0
            validation.verdictRecords.removeAll()
            task.validation = validation
        }
        tasks[id] = task
        didMutate()
        publish(transition)
        return true
    }

    /// Reopens a completed task so it can be re-run via `run_task` without creating a
    /// duplicate. Clears `result`, `commentary`, and `completedAt`; flips status back to
    /// `.pending`. Returns false if the task is missing or not in `.completed` state.
    ///
    /// Deliberately does NOT reset the step statuses, which is where it parts company with
    /// `resetFailedTask`. Reopening means the work landed but something was incomplete,
    /// broken, or needs more information — the completed steps really were completed, and
    /// the worker should see that rather than redo the lot. A user who wants a genuinely
    /// clean run uses "Run Again" (a brand-new task) or a template instance.
    @discardableResult
    public func reopenCompletedTask(id: UUID) -> Bool {
        guard var task = tasks[id], task.status == .completed else { return false }
        guard case .applied(let transition) = changeStatus(of: &task, to: .pending, cause: .reopenedForRun) else { return false }
        preserveResultIntoHistory(&task)
        task.result = nil
        task.commentary = nil
        task.completedAt = nil
        task.disposition = .active
        // Re-running a completed task is a NEW run against a discarded result, so its verdict ledger
        // is reset just like a failed-task retry (`resetFailedTask`): drop the sticky ACCEPTs so every
        // criterion is re-judged against the new result instead of the task completing instantly on
        // verdicts earned by the old one. Pinned validator definitions are kept for the re-judge.
        if var validation = task.validation {
            validation.round = 0
            validation.consecutiveValidationsWithoutNewApprovals = 0
            validation.verdictRecords.removeAll()
            task.validation = validation
        }
        tasks[id] = task
        didMutate()
        publish(transition)
        return true
    }

    /// Whether a task can be brought into a startable state, after `prepareForRun` has tried.
    public enum RunPreparation: Sendable, Equatable {
        /// The task is startable now. A `.failed`/`.completed` task was reset/reopened in place.
        case ready
        /// The task cannot start. The text names the reason, phrased for whoever asked.
        case refused(String)
    }

    /// Brings a task into a startable state, or says why it can't be — the SINGLE definition of
    /// "which statuses can start a worker, and what it takes to start them."
    ///
    /// It exists because that policy used to be written twice, in two places that disagreed.
    /// `RunTaskTool` accepted `.failed` (auto-reset) and `.completed` (reopen) on top of the
    /// runnable three; the scheduled-run drain gated on bare `Status.isRunnable` and silently
    /// `continue`d past everything else. So a wake whose own instruction text read "Call
    /// `run_task` on <id>" was dispatched down a path STRICTER than the tool it named — a
    /// scheduled retry of a failed task was discarded with no start, no log line, and no message
    /// to anyone. Both callers ask this one method now, so the two cannot drift apart again.
    ///
    /// The reset/reopen happens INSIDE the store, atomically with the decision, so no caller can
    /// read a status and then act on a stale answer. Neither reset destroys anything — both
    /// preserve the prior result into history first.
    ///
    /// Templates answer `.ready` untouched: starting one clones a fresh instance downstream
    /// (`restartForNewTask`), so the template's own state must not be reset or reopened.
    ///
    /// **This is a PER-SESSION method and callers must gate templates themselves.** A template can
    /// live in the GLOBAL library rather than `tasks`, in which case this answers `.refused` (it
    /// genuinely is not here) — correct for what it can see, wrong as a verdict on whether the task
    /// can run. So every caller resolves via `taskOrLibraryTemplate` and skips this call for a
    /// template; the `isTemplate` branch below covers only session-resident ones. Removing that
    /// call-site gate would break every recurring `schedule_task_action(run)`, since scheduling a
    /// recurrence PROMOTES the task to a template and promotion moves it into the library.
    @discardableResult
    public func prepareForRun(id: UUID) -> RunPreparation {
        guard let task = tasks[id] else {
            return .refused("task \(id.uuidString) is not in this session's active list")
        }
        if task.isTemplate { return .ready }
        // Like a template, a task from another session is cloned downstream (`resolveStartTarget`),
        // so its own state must not be reset or reopened here (#15).
        if task.belongsToAnotherSession(than: sessionID) { return .ready }
        if task.status.isRunnable { return .ready }
        switch task.status {
        case .failed:
            guard resetFailedTask(id: id), tasks[id]?.status.isRunnable == true else {
                return .refused("failed task '\(task.title)' could not be reset for a retry")
            }
            return .ready
        case .completed:
            guard reopenCompletedTask(id: id), tasks[id]?.status.isRunnable == true else {
                return .refused("completed task '\(task.title)' could not be reopened")
            }
            return .ready
        default:
            return .refused("task '\(task.title)' has status '\(task.status.rawValue)' — only pending, paused, interrupted, failed, or completed tasks can be started")
        }
    }

    /// Assigns an agent to a task.
    public func assignAgent(taskID: UUID, agentID: UUID) {
        guard var task = tasks[taskID] else { return }
        if !task.assigneeIDs.contains(agentID) {
            task.assigneeIDs.append(agentID)
            task.updatedAt = Date()
            tasks[taskID] = task
            didMutate()
        }
    }

    /// Removes an agent from a single task's assignee list.
    /// No-op if the task doesn't exist or the agent wasn't assigned.
    public func unassignAgent(taskID: UUID, agentID: UUID) {
        guard var task = tasks[taskID] else { return }
        guard let idx = task.assigneeIDs.firstIndex(of: agentID) else { return }
        task.assigneeIDs.remove(at: idx)
        task.updatedAt = Date()
        tasks[taskID] = task
        didMutate()
    }

    /// Removes an agent from every task's assignee list. Called when an agent is
    /// terminated so stale UUIDs don't accumulate across respawns.
    /// Returns the IDs of the tasks that were actually modified (for callers that
    /// want to log or persist just those).
    @discardableResult
    public func unassignAgentFromAllTasks(agentID: UUID) -> [UUID] {
        var modified: [UUID] = []
        let now = Date()
        for (taskID, task) in tasks {
            guard let idx = task.assigneeIDs.firstIndex(of: agentID) else { continue }
            var updated = task
            updated.assigneeIDs.remove(at: idx)
            updated.updatedAt = now
            tasks[taskID] = updated
            modified.append(taskID)
        }
        if !modified.isEmpty {
            didMutate()
        }
        return modified
    }

    /// Returns the oldest actionable task assigned to the given agent.
    ///
    /// Tasks are sorted by `createdAt` ascending so the result is deterministic
    /// regardless of dictionary iteration order.
    public func taskForAgent(agentID: UUID) -> AgentTask? {
        let actionableStatuses: Set<AgentTask.Status> = [.pending, .running, .paused, .awaitingReview, .awaitingHelp, .interrupted]
        return tasks.values
            .filter { $0.assigneeIDs.contains(agentID) && actionableStatuses.contains($0.status) }
            .sorted { $0.createdAt < $1.createdAt }
            .first
    }

    /// Appends a progress update to a task OR a library template (the "Started instance … from this
    /// template" note run_task/resolveStartTarget records lands on the template, which is now
    /// library-resident). Update history is unbounded.
    public func addUpdate(id: UUID, message: String, attachments: [Attachment] = []) async {
        _ = await mutateTaskOrTemplate(id: id) { task in    // see setSteps for the locking rationale
            task.updates.append(AgentTask.TaskUpdate(message: message, attachments: attachments))
            task.updatedAt = Date()
            return nil
        }
    }

    /// Replaces a task's description entirely.
    ///
    /// Allowed in any state where `Status.isDescriptionEditable` returns true: the runnable
    /// states (`pending`, `paused`, `interrupted`), the terminal states (`completed`,
    /// `failed`), and `scheduled`. Excluded: `running` and `awaitingReview` — editing the
    /// description while Brown is executing or while Smith is reviewing would change the
    /// shared context out from under them.
    ///
    /// On success, `status` is preserved (a completed task stays completed) and
    /// `lastEditedAt` is stamped so the UI can show an "edited" indicator. The body of the
    /// edit is also no-op'd if the new description is identical to the old one — no
    /// `lastEditedAt` change in that case.
    ///
    /// Returns a human-readable refusal, or nil on success — the caller used to invent its own
    /// reason from a bare `false`, which could only ever name one of the ways this can fail.
    @discardableResult
    public func updateDescription(id: UUID, description: String) async -> String? {
        await mutateTaskOrTemplate(id: id) { task in     // see setSteps for the locking rationale
            guard task.status.isDescriptionEditable else {
                return "Task \"\(task.title)\" can't be edited while it is \(task.status.rawValue)."
            }
            // No-op edit: return without touching `lastEditedAt`, so no "edited" badge appears. (Under
            // the shared dispatch this still rewrites the unchanged task; harmless — it's byte-identical.)
            guard task.description != description else { return nil }
            if task.isTemplate,
               let problem = TemplateInputValidation.placeholderProblem(
                   in: description,
                   field: "description",
                   definedNames: Set(task.templateInputDefinitions.map(\.name))
               ) {
                return problem
            }
            task.description = description
            let now = Date()
            task.updatedAt = now
            task.lastEditedAt = now
            return nil
        }
    }

    /// Appends a clearly-labeled amendment to a task's description, optionally adding
    /// attachments to the task's `descriptionAttachments`. Used by Smith to relay user
    /// clarifications so that Security Agent (which reads the live description on every approval)
    /// sees the updated context. This only mutates the stored task — delivering the
    /// amendment to a running Brown is `AmendTaskTool`'s responsibility, since Brown's
    /// briefing is a one-time spawn snapshot. Attachments appended here are also
    /// re-injected into Brown's briefing on any future respawn.
    /// Returns a human-readable refusal, or nil on success. On a TEMPLATE the AMENDMENT is checked
    /// for placeholders naming no defined input: this writes text that gets substituted at
    /// instantiation, so it carries the same authoring check as `updateDescription` and
    /// `updateDefinition` — and unlike those, a typo here welds into EVERY future clone. Only the
    /// amendment is checked, never the description it lands on; re-sweeping the existing text would
    /// leave a template already carrying an orphan placeholder from an earlier input rename
    /// permanently un-amendable, the deadlock documented in `setTemplateInputDefinitions`.
    ///
    /// Deliberately NOT `@discardableResult` — a silently dropped refusal is the whole defect.
    public func amendDescription(id: UUID, amendment: String, attachments: [Attachment] = []) async -> String? {
        await mutateTaskOrTemplate(id: id) { task in     // see setSteps for the locking rationale
            // Checked ABOVE the dedup: below it, re-sending an already-applied bad amendment would fall
            // into the no-op branch and report success for text the system rejected the first time.
            if task.isTemplate,
               let problem = TemplateInputValidation.placeholderProblem(
                   in: amendment,
                   field: "description amendment",
                   definedNames: Set(task.templateInputDefinitions.map(\.name))
               ) {
                return problem
            }
            // An amendment to an INSTANCE substitutes the run's supplied input values, so
            // "also sign {{app_name}}" reads like the rest of the rendered instance instead of
            // reaching the worker as a literal placeholder (2026-07-28, user decision; before this,
            // instance amendments were the one authored-text path substitution never touched).
            // `definedNames` is the VALUE key set because instances don't carry input definitions —
            // a name with no supplied value (an omitted optional, or a typo) stays literal, which
            // for an after-the-fact amendment is the visible outcome, not a silent empty gap.
            var amendment = amendment
            if !task.isTemplate, !task.templateInputValues.isEmpty {
                amendment = TemplateStringRenderer.renderSubstitutingDefinedPlaceholders(
                    amendment,
                    values: task.templateInputValues,
                    definedNames: Set(task.templateInputValues.keys),
                    layout: .preserved
                )
            }
            // Dedup: don't stack an [Amendment] identical to the one already at the end of the
            // description. `run_task` amends BEFORE it tries to spawn/scope, so a failed start
            // (e.g. a tool-scoping failure) leaves the amendment applied; retrying with the same
            // instructions would otherwise append the same block over and over. Compared AFTER
            // substitution, because the substituted text is what the previous send appended.
            if !task.description.hasSuffix("[Amendment]: \(amendment)") {
                task.description += "\n\n[Amendment]: \(amendment)"
            }
            if !attachments.isEmpty {
                task.descriptionAttachments.append(contentsOf: attachments)
            }
            task.updatedAt = Date()
            return nil
        }
    }

    /// Adds one item to a task's required capabilities, after the task was created — typically the
    /// unmet need of a running worker, which Smith records here instead of granting a tool. Marked
    /// `.addedLater` with its author and reason, and noted in the task's update history.
    ///
    /// Gated by `AgentTask.requiredCapabilitiesLockReason` (refused on a completed, validating, or
    /// archived/deleted task). The per-item rules — template placeholder check, instance
    /// substitution, dedup — are shared with `editRequiredCapabilities`.
    public func addRequiredCapability(
        id: UUID,
        text: String,
        addedBy author: TaskAuthorship,
        reason: String?
    ) async -> RequiredCapabilityAddition {
        let trimmedReason = reason?.trimmingCharacters(in: .whitespacesAndNewlines)
        let reason = (trimmedReason?.isEmpty ?? true) ? nil : trimmedReason
        var outcome = RequiredCapabilityAddition.refused("Task not found: \(id.uuidString)")
        let problem = await mutateTaskOrTemplate(id: id, { task in     // see setSteps for the locking rationale
            if let lock = task.requiredCapabilitiesLockReason { return lock.refusal(taskTitle: task.title) }
            let now = Date()
            outcome = Self.addRequiredCapability(text, reason: reason, to: &task, by: author, at: now)
            switch outcome {
            case .added:
                task.updatedAt = now
                return nil
            case .alreadyListed:
                return nil
            case .refused(let problem):
                return problem
            }
        }, afterLocalCommit: {
            if case .added = outcome { emit(.requiredCapabilitiesChanged(taskID: id)) }
        })
        if let problem { return .refused(problem) }
        return outcome
    }

    /// The batch writer of required-capability changes after creation (the task editor's diff,
    /// `RequiredCapabilityEdit.edits(from:to:)`). Shares every per-item rule with
    /// `addRequiredCapability`. Atomic: a refusal leaves the
    /// task untouched. One history line per change; one change event when anything changed.
    public func editRequiredCapabilities(id: UUID, _ edits: [RequiredCapabilityEdit], by author: TaskAuthorship) async -> String? {
        guard !edits.isEmpty else { return nil }
        var changed = false
        return await mutateTaskOrTemplate(id: id, { task in     // see setSteps for the locking rationale
            if let lock = task.requiredCapabilitiesLockReason { return lock.refusal(taskTitle: task.title) }
            let now = Date()
            for edit in edits {
                switch edit {
                case .add(let text, let reason):
                    switch Self.addRequiredCapability(text, reason: reason, to: &task, by: author, at: now) {
                    case .added: changed = true
                    case .alreadyListed: continue
                    case .refused(let problem): return problem
                    }
                case .reword(let itemID, let text):
                    switch Self.rewordRequiredCapability(itemID, to: text, in: &task, by: author, at: now) {
                    case .success(let didChange): changed = changed || didChange
                    case .failure(let problem): return problem.message
                    }
                case .remove(let itemID):
                    if Self.removeRequiredCapability(itemID, from: &task, by: author, at: now) { changed = true }
                }
            }
            if changed { task.updatedAt = now }
            return nil
        }, afterLocalCommit: {
            if changed { emit(.requiredCapabilitiesChanged(taskID: id)) }
        })
    }

    // The per-item rules, shared by `addRequiredCapability` and `editRequiredCapabilities` so the two
    // writers can't drift. Text written by an add or reword is trimmed, checked for undefined
    // placeholders on a template, and substituted with an instance's input values; a remove writes no
    // text and checks none. Every change appends an update naming its author.

    private static func addRequiredCapability(
        _ raw: String,
        reason: String?,
        to task: inout AgentTask,
        by author: TaskAuthorship,
        at now: Date
    ) -> RequiredCapabilityAddition {
        let text: String
        switch requiredCapabilityText(raw, position: task.requiredCapabilities.count + 1, of: task) {
        case .success(let value): text = value
        case .failure(let problem): return .refused(problem.message)
        }
        let key = RequiredCapability.comparisonKey(for: text)
        if let existing = task.requiredCapabilities.first(where: { $0.normalizedText == key }) {
            return .alreadyListed(existing)
        }
        let capability = RequiredCapability(text: text, addedBy: author, addedAt: now, origin: .addedLater, reason: reason)
        task.requiredCapabilities.append(capability)
        let because = reason.map { " — reason: \($0)" } ?? ""
        task.updates.append(AgentTask.TaskUpdate(date: now, message: "Required capability added by \(author.displayName): \(text)\(because)"))
        return .added(capability)
    }

    /// `.success(true)` when the text changed, `.success(false)` when it already read that way.
    private static func rewordRequiredCapability(
        _ itemID: UUID,
        to raw: String,
        in task: inout AgentTask,
        by author: TaskAuthorship,
        at now: Date
    ) -> Result<Bool, CapabilityTextProblem> {
        guard let index = task.requiredCapabilities.firstIndex(where: { $0.id == itemID }) else {
            return .failure(CapabilityTextProblem("A required capability you edited was removed while you were editing. Reopen the editor and try again."))
        }
        let text: String
        switch requiredCapabilityText(raw, position: index + 1, of: task) {
        case .success(let value): text = value
        case .failure(let problem): return .failure(problem)
        }
        let old = task.requiredCapabilities[index].text
        guard text != old else { return .success(false) }
        let key = RequiredCapability.comparisonKey(for: text)
        if let other = task.requiredCapabilities.first(where: { $0.id != itemID && $0.normalizedText == key }) {
            return .failure(CapabilityTextProblem("\"\(text)\" is already listed as \"\(other.text)\"."))
        }
        task.requiredCapabilities[index].text = text
        task.updates.append(AgentTask.TaskUpdate(date: now, message: "Required capability reworded by \(author.displayName): \"\(old)\" → \"\(text)\""))
        return .success(true)
    }

    /// Whether an item was removed. An id no longer listed is already the requested end state.
    private static func removeRequiredCapability(
        _ itemID: UUID,
        from task: inout AgentTask,
        by author: TaskAuthorship,
        at now: Date
    ) -> Bool {
        guard let index = task.requiredCapabilities.firstIndex(where: { $0.id == itemID }) else { return false }
        let removed = task.requiredCapabilities.remove(at: index)
        task.updates.append(AgentTask.TaskUpdate(date: now, message: "Required capability removed by \(author.displayName): \(removed.text)"))
        return true
    }

    private static func requiredCapabilityText(_ raw: String, position: Int, of task: AgentTask) -> Result<String, CapabilityTextProblem> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(CapabilityTextProblem("The capability text is empty.")) }
        if task.isTemplate,
           let problem = TemplateInputValidation.placeholderProblem(
               in: trimmed,
               field: "required capability \(position)",
               definedNames: Set(task.templateInputDefinitions.map(\.name))
           ) {
            return .failure(CapabilityTextProblem(problem))
        }
        guard !task.isTemplate, !task.templateInputValues.isEmpty else { return .success(trimmed) }
        let substituted = TemplateStringRenderer.renderSubstitutingDefinedPlaceholders(
            trimmed,
            values: task.templateInputValues,
            definedNames: Set(task.templateInputValues.keys),
            layout: .preserved
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !substituted.isEmpty else {
            return .failure(CapabilityTextProblem("The capability text is empty once the run's input values are filled in."))
        }
        return .success(substituted)
    }

    // MARK: - Preconditions (#18)

    /// Replaces a task's preconditions — the ONE writer after creation. Refused while the task can't
    /// take a contract edit (`Status.isValidationContractEditable`: never under a running worker or
    /// validator), for an authored kind that can't be checked (`TaskPrecondition.authoringProblem`, an
    /// undefined template placeholder, two with one id), and when it would remove or change a
    /// precondition the user wrote unless the user is the author. Returns the refusal, or nil on
    /// success. Changing the one a task is blocked on is allowed — a wrong precondition is fixed this
    /// way — and the next start checks the list afresh.
    public func setPreconditions(id: UUID, _ newPreconditions: [TaskPrecondition], by author: TaskAuthorship) async -> String? {
        await mutateTaskOrTemplate(id: id) { task in
            guard task.status.isValidationContractEditable else {
                return "Task '\(task.title)' is \(task.status.displayName); its preconditions can be changed only while it isn't running or being validated."
            }
            let accepted: [TaskPrecondition]
            switch Self.validatedPreconditions(newPreconditions, for: task) {
            case .success(let value): accepted = value
            case .failure(let problem): return problem.message
            }
            guard Set(accepted.map(\.id)).count == accepted.count else {
                return "Each precondition must appear once; two share an id."
            }
            let byID = Dictionary(uniqueKeysWithValues: accepted.map { ($0.id, $0) })
            for existing in task.preconditions where existing.origin == .user && author != .user && byID[existing.id] != existing {
                return "The precondition \"\(existing.kind.summary)\" was set by the user; only the user can change or remove it."
            }
            guard accepted != task.preconditions else { return nil }
            task.preconditions = accepted
            task.updatedAt = Date()
            let list = accepted.isEmpty ? "none" : accepted.map(\.kind.summary).joined(separator: "; ")
            task.updates.append(AgentTask.TaskUpdate(message: "Preconditions set by \(author.displayName): \(list)"))
            return nil
        }
    }

    /// An authored list, each checked as `authoredPrecondition` describes — what `setPreconditions`
    /// stores, and what `create_task` checks before the write that creates its task.
    static func validatedPreconditions(_ preconditions: [TaskPrecondition], for task: AgentTask) -> Result<[TaskPrecondition], PreconditionAuthoringProblem> {
        var accepted: [TaskPrecondition] = []
        for (index, precondition) in preconditions.enumerated() {
            switch authoredPrecondition(precondition, position: index + 1, of: task) {
            case .success(let value): accepted.append(value)
            case .failure(let problem): return .failure(PreconditionAuthoringProblem(problem.message))
            }
        }
        return .success(accepted)
    }

    /// One authored precondition, checked and — for a template's run — with its input values filled
    /// in, the same rule every other authored field follows. Its id and origin are kept.
    private static func authoredPrecondition(_ precondition: TaskPrecondition, position: Int, of task: AgentTask) -> Result<TaskPrecondition, CapabilityTextProblem> {
        var result = precondition
        func filled(_ text: String, field: String) -> Result<String, CapabilityTextProblem> {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if task.isTemplate {
                if let problem = TemplateInputValidation.placeholderProblem(
                    in: trimmed, field: "precondition \(position) \(field)",
                    definedNames: Set(task.templateInputDefinitions.map(\.name))) {
                    return .failure(CapabilityTextProblem(problem))
                }
                return .success(trimmed)
            }
            guard !task.templateInputValues.isEmpty else { return .success(trimmed) }
            return .success(Self.substitutingInputValues(trimmed, of: task))
        }
        switch precondition.kind {
        case .fileExists(let path):
            switch filled(path, field: "path") {
            case .success(let value): result.kind = .fileExists(path: value)
            case .failure(let problem): return .failure(problem)
            }
        case .commandAvailable(let name):
            switch filled(name, field: "command") {
            case .success(let value): result.kind = .commandAvailable(name: value)
            case .failure(let problem): return .failure(problem)
            }
        case .workerAttested(let statement):
            switch filled(statement, field: "statement") {
            case .success(let value): result.kind = .workerAttested(statement: value)
            case .failure(let problem): return .failure(problem)
            }
        case .workerModelSupports, .unknown:
            break
        }
        if let message = precondition.failureMessage {
            switch filled(message, field: "failure message") {
            case .success(let value): result.failureMessage = value.isEmpty ? nil : value
            case .failure(let problem): return .failure(problem)
            }
        }
        // A template's text may still hold placeholders, so only a runnable task's is checked as a gate.
        if !task.isTemplate, let problem = TaskPrecondition.authoringProblem(in: result.kind) {
            return .failure(CapabilityTextProblem("Precondition \(position): \(problem)."))
        }
        return .success(result)
    }

    private static func substitutingInputValues(_ text: String, of task: AgentTask) -> String {
        TemplateStringRenderer.renderSubstitutingDefinedPlaceholders(
            text,
            values: task.templateInputValues,
            definedNames: Set(task.templateInputValues.keys),
            layout: .preserved
        ).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Blocks the task on an unmet precondition (#18): writes `failure` and the `.failed` status
    /// (`.preconditionUnmet`) in ONE write, if the task is still in one of `allowed`, with its effects
    /// HELD for the caller to release once its own update and banner exist (as
    /// `updateStatusHoldingEffects`). Nil when the task moved on, or the move isn't permitted.
    /// `ifStatusRevision` makes a check that ran while the task could move (a start-time lookup takes
    /// seconds) apply only if nothing changed its status meanwhile — a pause during the lookup wins.
    /// A precondition that is no longer declared (edited away meanwhile) blocks nothing.
    public func blockOnPrecondition(id: UUID, failure: PreconditionFailureRecord, ifCurrentlyIn allowed: Set<AgentTask.Status>,
                                    ifStatusRevision expectedRevision: Int? = nil) -> TransitionEffectTicket? {
        guard let original = tasks[id], allowed.contains(original.status) else { return nil }
        if let expectedRevision, original.statusRevision != expectedRevision { return nil }
        guard original.preconditions.contains(where: { $0.id == failure.preconditionID }) else { return nil }
        tasks[id]?.preconditionFailure = failure
        guard let ticket = commitStatusHoldingEffects(id: id, to: .failed, cause: .preconditionUnmet(failure.checkedBy)) else {
            tasks[id] = original
            return nil
        }
        return ticket
    }

    private struct CapabilityTextProblem: Error {
        let message: String
        init(_ message: String) { self.message = message }
    }

    /// Records a help-request escalation from Brown and parks the task in `.awaitingHelp`, its own
    /// state (Brown stays alive, blocked, holding its slot). `helpRequest` marks it as a blocker
    /// (not a result); Smith answers via `provide_help`. Deliberately does NOT touch `result` —
    /// there is no completed work to deliver, which is exactly why this is NOT `.awaitingReview`
    /// (that state's invariant requires a result).
    // MARK: - Acceptance criteria (requester-owned)

    /// The SINGLE writer of an authoring edit to a task's acceptance contract: its criteria (a
    /// wholesale replace or a batch of per-criterion actions), its user-acceptance gate, or both —
    /// validated together on a working copy and written together, or not at all. A refusal leaves
    /// the task exactly as it was: a half-applied contract edit is not a state anyone can reason about.
    ///
    /// Gated on status (and, for a replace, evidence) HERE rather than at the tool layer: a tool reads
    /// the task and mutates later, so its check is TOCTOU. Reaches library-resident templates via
    /// `mutateTaskOrTemplate`. Changing ONLY the gate leaves the validation ledger and
    /// `contractVersion` untouched — it changes how an all-settled round ends, not what is judged,
    /// and it can only be written while no round is in flight (`isValidationContractEditable`
    /// excludes `.validating`). Returns a human-readable refusal, or nil on success.
    public func editAcceptanceContract(id: UUID, _ edit: AcceptanceContractEdit) async -> String? {
        guard !edit.isEmpty else { return "No acceptance-contract change was given." }
        var reopenedForValidation: TaskStatusTransition?
        return await mutateTaskOrTemplate(id: id, { task in     // see setSteps for the locking rationale
            // Captured before the edit: only a park the validator judged can be re-judged (a
            // validation-skipped park judged nothing, and stays the user's call).
            let wasParkedForSignOffWithValidation = task.isParkedForUserAcceptance
                && task.awaitingReviewReason == .userAcceptanceRequested
            guard task.status.isValidationContractEditable else {
                let subject = edit.criteria == nil ? "acceptance contract" : "acceptance criteria"
                return "Task \"\(task.title)\" is \(task.status.rawValue) — its \(subject) can't be edited while a worker or validator is active."
            }
            let gateChange = edit.userAcceptanceGate.flatMap { $0.requiresUserAcceptance == task.requiresUserAcceptance ? nil : $0 }
            if let gateChange {
                // The worker being judged never holds the pen on its own acceptance contract.
                guard gateChange.author != .worker else {
                    return "The worker can't change its own task's user sign-off gate."
                }
                // Turning the gate off cannot resolve the park it created — nothing re-runs validation,
                // so the task would sit parked under a gate that no longer exists. The park is the user's.
                if !gateChange.requiresUserAcceptance, task.isParkedForUserAcceptance {
                    return """
                        Task "\(task.title)" is parked awaiting the user's explicit acceptance, so its sign-off gate \
                        can't be turned off now — that would not complete it, and nothing would ask the user again. \
                        The user resolves it from the task row; if they have told you their decision, relay it with \
                        `respond_to_user_acceptance`. Nothing was changed.
                        """
                }
            }
            if let change = edit.criteria {
                let criteria: [AcceptanceCriterion]
                switch change {
                case .replace(let replacement):
                    if let problem = Self.replacementProblem(replacement, for: task) { return problem }
                    criteria = replacement
                case .apply(let actions):
                    switch Self.criteriaApplying(actions, to: task) {
                    case .failure(let refusal): return refusal.message
                    case .success(let applied): criteria = applied
                    }
                }
                writeAcceptanceContract(criteria, to: &task)
            }
            // Writes only after every refusal above: a refused edit returns before touching `task`.
            if let gateChange {
                task.requiresUserAcceptance = gateChange.requiresUserAcceptance
                appendUpdate(to: &task, Self.userAcceptanceGateUpdate(gateChange))
            }
            task.updatedAt = Date()
            // A sign-off park promises the user that every criterion was judged. An edit that leaves a
            // criterion unjudged (added, or its judging text changed) breaks that promise, so the task
            // goes back to validation in this same write; the runtime starts the run on this cause.
            // Settled verdicts are sticky, so only what changed is judged before it parks again.
            if wasParkedForSignOffWithValidation, !task.isAwaitingOnlyUserSignOff {
                guard case .applied(let transition) = changeStatus(of: &task, to: .validating, cause: .signOffContractChanged) else {
                    return "Task \"\(task.title)\" could not be sent back to validation after its criteria changed. Nothing was changed."
                }
                appendUpdate(to: &task, "Acceptance criteria changed while waiting for the user's sign-off — re-validating the changed criteria before asking again.")
                reopenedForValidation = transition
            }
            return nil
        }, afterLocalCommit: {
            if let reopenedForValidation { publish(reopenedForValidation) }
        })
    }

    /// Replaces the task's acceptance criteria. Any criterion whose validation prompt,
    /// input enumerator, or waivable flag CHANGED — and any
    /// new criterion — loses its sticky verdict (its
    /// records stay in the audit ledger; only the "settled" reading resets, because the
    /// contract it was judged against no longer exists). Unchanged criteria keep their
    /// verdicts. Gated on status AND evidence (`editAcceptanceContract`, which it delegates to).
    /// Returns a human-readable refusal, or nil on success.
    @discardableResult
    public func setAcceptanceCriteria(id: UUID, criteria: [AcceptanceCriterion]) async -> String? {
        await editAcceptanceContract(id: id, AcceptanceContractEdit(criteria: .replace(criteria)))
    }

    /// Applies a batch of per-criterion edits ATOMICALLY: every action is validated and applied to a
    /// working copy, and nothing is written unless all of them succeed. A half-applied contract edit
    /// is the specific failure this shape exists to prevent — the contract is what the work is judged
    /// against, so "three of your four edits landed" is not a state anyone can reason about.
    /// Delegates to `editAcceptanceContract`. Returns a human-readable error, or nil on success.
    @discardableResult
    public func applyCriterionActions(taskID: UUID, actions: [CriterionAction]) async -> String? {
        await editAcceptanceContract(id: taskID, AcceptanceContractEdit(criteria: .apply(actions)))
    }

    /// Sets the task's (or library template's) user sign-off gate alone. See `editAcceptanceContract`.
    public func setRequiresUserAcceptance(id: UUID, value: Bool, by author: TaskAuthorship) async -> String? {
        await editAcceptanceContract(id: id, AcceptanceContractEdit(
            userAcceptanceGate: UserAcceptanceGateChange(requiresUserAcceptance: value, author: author)
        ))
    }

    /// Why a wholesale replacement is refused, or nil. Evidence first: once a task has been validated,
    /// a replacement that drops a criterion would throw away its verdicts and rejection history.
    private static func replacementProblem(_ criteria: [AcceptanceCriterion], for task: AgentTask) -> String? {
        guard task.canReplaceAcceptanceContract(with: criteria) else {
            let dropped = task.acceptanceCriteria.filter { existing in !criteria.contains { $0.id == existing.id } }
            return """
                Task "\(task.title)" has already been validated, so its contract can't be replaced wholesale — \
                this list drops \(dropped.count) criterion(s) that carry a verdict or rejection history \
                (\(dropped.map { "\"\($0.name)\"" }.joined(separator: ", "))). \
                Use `actions` with `update` (which keeps a criterion's id, and its verdict when the contract text \
                is unchanged) and `delete` (which says so plainly) instead.
                """
        }
        if task.isTemplate {
            let definedNames = Set(task.templateInputDefinitions.map(\.name))
            for criterion in criteria {
                if let problem = TemplateInputValidation.placeholderProblem(inCriterion: criterion, definedNames: definedNames) {
                    return problem
                }
            }
        }
        return nil
    }

    struct CriterionEditRefusal: Error { let message: String }

    /// The batch applied to a working copy of the task's criteria, or the first refusal.
    private static func criteriaApplying(_ actions: [CriterionAction], to task: AgentTask) -> Result<[AcceptanceCriterion], CriterionEditRefusal> {
        guard !actions.isEmpty else { return .failure(.init(message: "No criterion actions were given.")) }
        var criteria = task.acceptanceCriteria
        let templateInputNames = task.isTemplate ? Set(task.templateInputDefinitions.map(\.name)) : []
        for action in actions {
            switch action {
            case .add(let name, let validationPrompt, let inputEnumeratorPrompt, let waivable, let origin):
                let criterion = AcceptanceCriterion(
                    name: name,
                    validationPrompt: validationPrompt,
                    inputEnumeratorPrompt: inputEnumeratorPrompt,
                    waivable: waivable,
                    origin: origin
                )
                if let problem = TemplateInputValidation.placeholderProblem(inCriterion: criterion, definedNames: templateInputNames) {
                    return .failure(.init(message: problem))
                }
                criteria.append(criterion)
            case .update(let criterionID, let name, let validationPrompt, let inputEnumeratorPrompt, let waivable):
                guard let index = criteria.firstIndex(where: { $0.id == criterionID }) else {
                    return .failure(.init(message: "No acceptance criterion with id \(criterionID.uuidString)."))
                }
                // id and origin are deliberately untouched: preserving identity across an edit is
                // the whole reason this verb exists.
                var edited = criteria[index]
                edited.name = name
                edited.validationPrompt = validationPrompt
                edited.inputEnumeratorPrompt = inputEnumeratorPrompt
                edited.waivable = waivable
                if let problem = TemplateInputValidation.placeholderProblem(inCriterion: edited, definedNames: templateInputNames) {
                    return .failure(.init(message: problem))
                }
                criteria[index] = edited
            case .delete(let criterionID):
                guard let index = criteria.firstIndex(where: { $0.id == criterionID }) else {
                    return .failure(.init(message: "No acceptance criterion with id \(criterionID.uuidString)."))
                }
                criteria.remove(at: index)
            }
        }
        // Names must stay distinct because a name is how the user and Smith tell criteria apart —
        // in Task Detail, the PDF, and every message that names one. Identity across edits is not at
        // stake here: the replace-all path matches criteria by id (`canReplaceAcceptanceContract`).
        guard Set(criteria.map(\.name)).count == criteria.count else {
            return .failure(.init(message: "Duplicate criterion names — each display name must be distinct."))
        }
        return .success(criteria)
    }

    /// The update-history line for a sign-off gate change, naming who changed it.
    private static func userAcceptanceGateUpdate(_ change: UserAcceptanceGateChange) -> String {
        let author: String
        switch change.author {
        case .user: author = "the user"
        case .smith: author = "Smith"
        case .worker: author = "the worker"
        case .system: author = "the system"
        }
        return change.requiresUserAcceptance
            ? "User sign-off gate turned ON by \(author): once every acceptance criterion settles, this task waits for the user's explicit acceptance instead of completing on its own."
            : "User sign-off gate turned OFF by \(author): this task completes on its own once every acceptance criterion settles."
    }

    /// The SINGLE writer of a task's acceptance contract. Both authoring paths — a wholesale replace
    /// and a batch of per-criterion actions — land here, so verdict retirement and contract
    /// versioning cannot drift between them. Does not stamp `updatedAt` or notify; the caller owns
    /// the write-back.
    private func writeAcceptanceContract(_ criteria: [AcceptanceCriterion], to task: inout AgentTask) {
        let previousByID = Dictionary(task.acceptanceCriteria.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var changedIDs: Set<UUID> = []
        for criterion in criteria {
            if let previous = previousByID[criterion.id] {
                if !criterion.statesSameContract(as: previous) {
                    changedIDs.insert(criterion.id)
                }
            } else {
                changedIDs.insert(criterion.id)
            }
        }
        let previousIDs = Set(previousByID.keys)
        let currentIDs = Set(criteria.map(\.id))
        let contractChanged = !changedIDs.isEmpty || previousIDs != currentIDs
        task.acceptanceCriteria = criteria
        if var validation = task.validation {
            // Drop records for changed criteria (stickiness reset) AND for criteria no
            // longer on the task — orphaned records otherwise haunt every settled-count
            // ("4 of 3 settled", observed 2026-07-09 after Smith rewrote a criterion,
            // which mints new IDs and strands the old IDs' accepts in the ledger).
            //
            // `criterionRejections` is deliberately NOT pruned alongside them. It is the record of
            // what a criterion was rejected for BEFORE this edit, which is precisely what makes an
            // edit that follows a failure auditable — pruning it by the same rule would erase the
            // evidence with the action most likely to warrant it.
            validation.verdictRecords.removeAll {
                changedIDs.contains($0.criterionID) || !currentIDs.contains($0.criterionID)
            }
            // An edited contract gets a fresh convergence budget: rejections under the
            // OLD criteria must not count toward failing the task under the new ones
            // (agy review finding). Unchanged lists keep their counters — including the
            // version, so a no-op save can't invalidate a round that is judging correctly.
            if contractChanged {
                validation.round = 0
                validation.consecutiveValidationsWithoutNewApprovals = 0
                validation.bumpContractVersion()
            }
            task.validation = validation
        }
    }

    // MARK: - Steps (worker-owned, tombstone semantics)

    /// Replaces the task's step list wholesale — used by Smith's initial seeding at
    /// creation. Worker mutations go through `applyStepAction`.
    ///
    /// Callers editing an EXISTING plan must pass the tombstones back through, not drop
    /// them: this writes exactly what it is given, so an "active steps only" array silently
    /// erases the append-only record validators are promised.
    ///
    /// Returns a human-readable refusal, or nil on success.
    @discardableResult
    public func setSteps(id: UUID, steps: [TaskStep]) async -> String? {
        // Dual-dispatch via mutateTaskOrTemplate: it holds the per-task lock (within-session) AND the
        // library edit lock (cross-session) across the read→mutate→write, closing the lost-update hole
        // this editor's old inline flag-pattern had. The body runs on this actor.
        await mutateTaskOrTemplate(id: id) { task in
            if task.isTemplate {
                let definedNames = Set(task.templateInputDefinitions.map(\.name))
                for (position, step) in steps.filter(\.isActive).enumerated() {
                    if let problem = TemplateInputValidation.placeholderProblem(
                        inStep: step.text,
                        atPosition: position + 1,
                        definedNames: definedNames
                    ) {
                        return problem
                    }
                }
            }
            task.steps = steps
            task.updatedAt = Date()
            return nil
        }
    }

    /// Returns the active steps to unstarted for a fresh attempt: status back to `.pending`,
    /// skip note cleared. Tombstones are left tombstoned — a removed step was judged
    /// unnecessary, and reviving it re-adds work the plan already dropped.
    private func resetActiveStepsForFreshAttempt(_ task: inout AgentTask) {
        for index in task.steps.indices where task.steps[index].isActive {
            task.steps[index].status = .pending
            task.steps[index].note = nil
        }
    }

    /// One mutation of the step list (from Brown on its own task, or Smith on an inactive
    /// task's plan). Removal is a TOMBSTONE (status `.removed`, note required) and `.delete`
    /// is its ONLY producer — the underlying record is append-only so the validator always
    /// sees what was skipped or removed and why. Returns a human-readable error, or nil on
    /// success.
    ///
    /// Each action is a POINT MUTATION — it writes only the field it is about.
    ///
    /// This used to copy the whole task out (`guard var task = tasks[taskID]`), mutate the copy,
    /// and write the entire record back. That is safe only for as long as the function contains no
    /// suspension point, and nothing enforces that invariant: adding a single `await` anywhere
    /// between the read and the write-back — to persist, to notify, to look one thing up — would
    /// silently turn concurrent step edits into lost updates, each caller clobbering the others'
    /// fields from its own stale copy. Four steps being marked complete in parallel is an ordinary
    /// thing for this tool to be asked to do, so the window is not hypothetical.
    ///
    /// `task` below is therefore a read-only snapshot used to VALIDATE and to compute new
    /// orderings; every write goes through `tasks[taskID]?` directly and touches only its own
    /// field. There is no whole-record write-back left to go stale.
    @discardableResult
    public func applyStepAction(taskID: UUID, action: TaskStepAction) async -> String? {
        // Dual-dispatch to whichever store owns the task (local session task or global library
        // template) via the shared editing seam. The mutation (`applyStepMutation`) is SYNCHRONOUS,
        // so `mutateTaskOrTemplate`'s local branch does read → mutate → write with no `await` in
        // between — preserving the no-lost-update guarantee the old point-mutation design provided
        // (the actor cannot interleave two calls at a non-suspension point). A library template is
        // never executed, so its edits have no concurrent writer regardless.
        await mutateTaskOrTemplate(id: taskID) { applyStepMutation(action, to: &$0) }
    }

    /// Applies one step mutation to `task` in place, returning a human-readable refusal or nil on
    /// success. Extracted so the local-task and library-template paths share one implementation. Each
    /// case validates against the current state and mutates only the step field it is about.
    private func applyStepMutation(_ action: TaskStepAction, to task: inout AgentTask) -> String? {
        // Only the two actions that author TEXT can introduce a placeholder; the rest move,
        // status, or tombstone steps whose text was checked when it was written.
        let templateInputNames = task.isTemplate ? Set(task.templateInputDefinitions.map(\.name)) : []
        switch action {
        case .add(let text, let origin):
            if let problem = TemplateInputValidation.placeholderProblem(
                inStep: text,
                atPosition: task.steps.filter(\.isActive).count + 1,
                definedNames: templateInputNames
            ) {
                return problem
            }
            task.steps.append(TaskStep(text: text, origin: origin))
        case .update(let stepID, let newText):
            guard let index = task.steps.firstIndex(where: { $0.id == stepID }) else { return "No step with id \(stepID)." }
            guard task.steps[index].status != .removed else { return "Step \(stepID) was removed and cannot be edited." }
            // Position among the ACTIVE steps, which is the numbering everything else reports.
            // Total, not defaulted: the guard above already established this step is active.
            if let problem = TemplateInputValidation.placeholderProblem(
                inStep: newText,
                atPosition: task.steps[..<index].filter(\.isActive).count + 1,
                definedNames: templateInputNames
            ) {
                return problem
            }
            task.steps[index].text = newText
        case .setStatus(let stepID, let status, let note):
            // `delete` is the single source of tombstoning. Letting `setStatus` write `.removed`
            // too meant two code paths for one irreversible mutation, and advertised removal as
            // just another interchangeable status when it is in fact terminal.
            guard status != .removed else {
                return "Use the `delete` action to remove a step. `set_status` covers only the reversible states: pending, in_progress, completed, skipped."
            }
            guard let index = task.steps.firstIndex(where: { $0.id == stepID }) else { return "No step with id \(stepID)." }
            guard task.steps[index].status != .removed else { return "Step \(stepID) was removed and cannot be changed." }
            if status == .skipped && (note ?? "").trimmingCharacters(in: .whitespaces).isEmpty {
                return "Skipping a step requires a note explaining why."
            }
            task.steps[index].status = status
            if let note { task.steps[index].note = note }
        case .delete(let stepID, let note):
            guard let index = task.steps.firstIndex(where: { $0.id == stepID }) else { return "No step with id \(stepID)." }
            guard task.steps[index].status != .removed else { return "Step \(stepID) was already removed." }
            guard !note.trimmingCharacters(in: .whitespaces).isEmpty else { return "Deleting a step requires a note explaining why." }
            task.steps[index].status = .removed
            task.steps[index].note = note
        case .purge(let stepID):
            // Enforced here as well as at the tool layer: this is the one step mutation that
            // leaves no trace, so the guard belongs at the point of mutation, not only at the
            // point of authorization.
            guard task.isStepPlanPurgeable else {
                return "Task \"\(task.title)\" has already been run or validated — its step record can't be hard-deleted. Use `delete` to tombstone the step instead."
            }
            guard let index = task.steps.firstIndex(where: { $0.id == stepID }) else { return "No step with id \(stepID)." }
            task.steps.remove(at: index)
        case .move(let stepID, let destination):
            var active = task.steps.filter(\.isActive)
            guard let from = active.firstIndex(where: { $0.id == stepID }) else {
                guard task.steps.contains(where: { $0.id == stepID }) else { return "No step with id \(stepID)." }
                return "Step \(stepID) was removed and cannot be moved."
            }
            // Resolve the destination against the list WITHOUT the moved step, so "before X" and
            // "after X" mean the same thing whether the step is travelling up or down.
            let moved = active.remove(at: from)
            let insertionIndex: Int
            switch destination {
            case .before(let anchorID):
                guard let anchor = active.firstIndex(where: { $0.id == anchorID }) else {
                    return anchorID == stepID
                        ? "`before_step_id` must name a different step than `step_id`."
                        : "No active step with id \(anchorID) to move before. Call `list` to see the current ids."
                }
                insertionIndex = anchor
            case .after(let anchorID):
                guard let anchor = active.firstIndex(where: { $0.id == anchorID }) else {
                    return anchorID == stepID
                        ? "`after_step_id` must name a different step than `step_id`."
                        : "No active step with id \(anchorID) to move after. Call `list` to see the current ids."
                }
                insertionIndex = anchor + 1
            case .position(let oneBased):
                // 1-based to match the numbering the worker sees; the upper bound is the count
                // INCLUDING the moved step, so "move to position <count>" means "make it last".
                guard oneBased >= 1 && oneBased <= active.count + 1 else {
                    return "`position` must be between 1 and \(active.count + 1) (1-based, among the \(active.count + 1) active step(s))."
                }
                insertionIndex = oneBased - 1
            }
            active.insert(moved, at: insertionIndex)
            task.steps = active + task.steps.filter { !$0.isActive }
        case .reorder(let orderedActiveIDs):
            let active = task.steps.filter(\.isActive)
            let activeIDs = Set(active.map(\.id))
            guard Set(orderedActiveIDs) == activeIDs, orderedActiveIDs.count == active.count else {
                return "reorder requires EXACTLY the current active step ids, each once, in the desired order. Call `list` to see them."
            }
            let byID = Dictionary(uniqueKeysWithValues: task.steps.map { ($0.id, $0) })
            // Reordered active steps first (in the requested order), then removed tombstones in
            // their original relative order — the record of removed steps is preserved.
            let reordered = orderedActiveIDs.compactMap { byID[$0] }
            let removed = task.steps.filter { !$0.isActive }
            task.steps = reordered + removed
        }
        task.updatedAt = Date()
        return nil
    }

    // MARK: - Queued worker messages

    /// Queues a message for a task's worker to receive when it next starts.
    ///
    /// For messages Smith sends to a task whose worker isn't alive yet — most often immediately
    /// after `create_task` or `run_task`, which both return before the worker is spawned. Point
    /// mutation: appends to this task's queue and touches nothing else.
    public func enqueueWorkerMessage(taskID: UUID, message: QueuedWorkerMessage) -> Bool {
        guard tasks[taskID] != nil else { return false }
        tasks[taskID]?.pendingWorkerMessages.append(message)
        tasks[taskID]?.updatedAt = Date()
        didMutate()
        return true
    }

    /// Returns this task's queued worker messages AND clears them, atomically.
    ///
    /// Read-and-clear is one operation on purpose: a separate read then write would let a message
    /// queued in between be dropped, which is the failure this queue exists to prevent. Called when
    /// a worker's briefing is composed, so each message is delivered once and does not resurface on
    /// a later restart.
    public func takePendingWorkerMessages(taskID: UUID) -> [QueuedWorkerMessage] {
        guard let queued = tasks[taskID]?.pendingWorkerMessages, !queued.isEmpty else { return [] }
        tasks[taskID]?.pendingWorkerMessages = []
        tasks[taskID]?.updatedAt = Date()
        didMutate()
        return queued
    }

    // MARK: - Validation ledger

    /// Begins the next validation round and returns the token identifying it — the round number AND
    /// the contract version it will judge, captured together so they cannot disagree. The caller
    /// hands this back to every mutation it makes for the rest of the round; each one refuses if the
    /// world moved while the round was awaiting an LLM.
    public func beginValidationRound(id: UUID) -> ValidationRoundToken? {
        guard var task = tasks[id] else { return nil }
        var validation = task.validation ?? TaskValidationState()
        validation.round += 1
        task.validation = validation
        task.updatedAt = Date()
        tasks[id] = task
        didMutate()
        return validation.currentRoundToken
    }

    /// Whether a round-scoped caller may still act on `task`. A nil token means the caller is making
    /// no round-scoped claim (a pause, a stop, a user resolution — none of them belong to a round),
    /// which is a different thing from a stale one.
    private func validationRoundIsCurrent(_ token: ValidationRoundToken?, on task: AgentTask) -> Bool {
        guard let token else { return true }
        return (task.validation ?? TaskValidationState()).isCurrentRound(token)
    }

    /// Resets the validation counters (round + consecutive-validations-without-new-approvals) for a
    /// fresh rework cycle — a user "send back to Brown"/re-validate, or `run_task`'s auto-reset of a
    /// failed task. Without this, a resubmission would instantly re-fail on a counter earned by the
    /// previous cycle. Sticky accepts, the verdict ledger, and the rejection history all survive —
    /// only the counters refresh. This is the deliberate escape hatch from an otherwise durable
    /// convergence budget.
    public func resetValidationRound(id: UUID) {
        guard var task = tasks[id], var validation = task.validation else { return }
        validation.round = 0
        validation.consecutiveValidationsWithoutNewApprovals = 0
        task.validation = validation
        task.updatedAt = Date()
        tasks[id] = task
        didMutate()
    }

    /// Records whether a rejection round newly APPROVED anything (reached ACCEPT or WAIVE on any
    /// criterion). Returns the updated count of consecutive validations without a new approval: 0
    /// after a round that approved something, incremented after one that didn't. The coordinator
    /// fails the task when this hits `maxConsecutiveValidationsWithoutNewApprovals`.
    ///
    /// `nil` when the task is gone (a Stop-then-Delete can land between the coordinator reading the
    /// task and this call), when it has no ledger, or when `judgedInRound` has been superseded — the
    /// caller abandons the round rather than acting on a fabricated number. Unlike
    /// `recordCriterionVerdicts`, one nil for all three is honest here: every one of them means
    /// "abandon", and none of them means "carry on". Returning `0` instead meant returning the value
    /// that also means "progress was made", and synthesizing a ledger meant a task with no validation
    /// history acquired one whose entire content was a stall count.
    public func updateValidationStall(id: UUID, progressed: Bool, judgedInRound token: ValidationRoundToken) -> Int? {
        guard var task = tasks[id], var validation = task.validation else { return nil }
        // Checked HERE, not from the caller's snapshot: an edit landing at any of the round's
        // suspension points grants the NEW contract a fresh convergence budget, and incrementing
        // this counter would spend a round of it on a contract we never judged.
        guard validation.isCurrentRound(token) else { return nil }
        let updated = progressed ? 0 : validation.validationsWithoutNewApprovals + 1
        validation.consecutiveValidationsWithoutNewApprovals = updated
        task.validation = validation
        tasks[id] = task
        didMutate()
        return updated
    }

    /// Appends verdict records to the task's audit ledger — but ONLY for records whose criterion
    /// still has the SAME contract (validator / prepare / waivable) it was judged against, per the
    /// `judgedAgainst` snapshot. If a `set_acceptance_criteria` edit changed a same-text criterion
    /// mid-round (the ID is retained and the old records are dropped by `setAcceptanceCriteria`), a
    /// record produced by the now-stale validator would otherwise settle the edited criterion on an
    /// obsolete verdict and skip the new validator. The check runs HERE, on the actor that owns the
    /// live criteria, so it's atomic against a concurrent edit. Dropped criteria stay unjudged and are
    /// re-judged against the new contract next round.
    ///
    /// Returns `.recorded` with the records that landed, or `.superseded` when this run no longer
    /// owns the ledger — see `VerdictRecordingOutcome` for why those must not be the same answer.
    /// Deliberately NOT `@discardableResult`: ignoring the outcome is precisely the defect this
    /// return type exists to make impossible.
    public func recordCriterionVerdicts(id: UUID, records: [CriterionVerdictRecord], judgedAgainst: [AcceptanceCriterion], judgedInRound token: ValidationRoundToken) -> VerdictRecordingOutcome {
        // A vanished task is not "nothing qualified" either — a Stop-then-Delete can land while the
        // caller awaits an LLM, and there is no ledger left to reason about.
        guard var task = tasks[id] else { return .superseded }
        guard !records.isEmpty else { return .recorded([]) }
        // Round guard, checked HERE for the same reason the contract filter below is: this actor
        // owns the truth, so the check is atomic against whatever moved while the caller was awaiting
        // an LLM. A validation run that was cancelled and superseded (performStopAll clears the
        // reentrancy guard without awaiting in-flight runs, and a restart re-enqueues .validating
        // tasks) otherwise appends its stale verdict AFTER the live run's fresh one — and both
        // readers select by array position, so the stale record wins. Dropped records leave their
        // criteria unjudged and are re-judged next round; no evidence is lost.
        guard validationRoundIsCurrent(token, on: task) else { return .superseded }
        let judgedByID = Dictionary(judgedAgainst.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let currentByID = Dictionary(task.acceptanceCriteria.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let fresh = records.filter { record in
            guard let judged = judgedByID[record.criterionID], let current = currentByID[record.criterionID] else { return false }
            return current.statesSameContract(as: judged)
        }
        guard !fresh.isEmpty else { return .recorded([]) }
        var validation = task.validation ?? TaskValidationState()
        validation.verdictRecords.append(contentsOf: fresh)
        // Every rejection also lands in the append-only history, captured from the criterion AS
        // JUDGED (`judgedByID`) rather than its current state — the point of the record is what the
        // validator was actually asked. Written here because this is the sole producer of verdict
        // records, so the history cannot fall out of step with the ledger.
        let rejections = fresh.compactMap { record -> CriterionRejection? in
            guard case .rejected(let reason) = record.verdict,
                  let judged = judgedByID[record.criterionID] else { return nil }
            return CriterionRejection(judged: judged, rejectionText: reason, recordedAt: record.recordedAt)
        }
        if !rejections.isEmpty {
            validation.criterionRejections = validation.rejectionHistory + rejections
        }
        task.validation = validation
        task.updatedAt = Date()
        tasks[id] = task
        didMutate()
        return .recorded(fresh)
    }

    /// Materializes the implicit default criterion for a criterion-less task at first
    /// validation, making the contract visible to the user like any other criterion.
    public func materializeImplicitCriterion(id: UUID, criterion: AcceptanceCriterion) {
        guard var task = tasks[id], task.acceptanceCriteria.isEmpty else { return }
        task.acceptanceCriteria = [criterion]
        // Materializing IS a criteria mutation, so it versions the contract like any other. It runs
        // before the round begins, so the round's token already carries the bumped version.
        if var validation = task.validation {
            validation.bumpContractVersion()
            task.validation = validation
        }
        task.updatedAt = Date()
        tasks[id] = task
        didMutate()
    }

    /// Parks a task on a help request. Returns whether it is now awaiting help.
    @discardableResult
    public func requestHelp(id: UUID, request: String) -> Bool {
        guard var task = tasks[id] else { return false }
        // A worker may have started its turn before the user disabled help.
        guard task.userToolOverrides?[RequestHelpTool.toolName] != false else { return false }
        if task.status == .awaitingHelp { return task.helpRequest == request }
        let change = changeStatus(of: &task, to: .awaitingHelp, cause: .helpRequested)
        if case .refused = change { return false }
        task.helpRequest = request
        task.updatedAt = Date()
        tasks[id] = task
        didMutate()
        if case .applied(let transition) = change { publish(transition) }
        return true
    }

    /// Claims the question that was displayed, after worker preparation has finished.
    /// Binding a new worker and resuming in one actor turn keeps Stop from missing that worker.
    func resumeAfterHelp(for request: AgentTask, workerID: UUID, newlySpawned: Bool) -> Bool {
        guard let task = tasks[request.id], task.status == .awaitingHelp,
              task.statusRevision == request.statusRevision, task.helpRequest == request.helpRequest,
              task.helpRequest != nil, newlySpawned || task.assigneeIDs.contains(workerID) else { return false }
        if newlySpawned { assignAgent(taskID: task.id, agentID: workerID) }
        return applyStatus(id: task.id, to: .running, cause: .helpProvided)
    }

    /// Withdraws only the question the user confirmed in the sheet.
    public func stopHelpRequest(_ request: AgentTask) -> Bool {
        guard let current = tasks[request.id], current.status == .awaitingHelp,
              current.statusRevision == request.statusRevision else { return false }
        return applyStatus(id: request.id, to: .interrupted, cause: .userStopped)
    }

    /// Clears a task's pending help request. Called when Smith answers via `provide_help`
    /// (which also returns the task to running) or otherwise resolves the escalation.
    public func clearHelpRequest(id: UUID) {
        guard var task = tasks[id], task.helpRequest != nil else { return }
        task.helpRequest = nil
        task.updatedAt = Date()
        tasks[id] = task
        didMutate()
    }

    /// Parks a task that cannot be validated for a CONFIGURATION reason. CAS-guarded on
    /// `.validating` like every other validation exit, so a pause/stop that landed after the
    /// coordinator's snapshot is never overwritten. Returns true if the task was parked.
    @discardableResult
    public func blockValidation(id: UUID, reason: String) -> Bool {
        guard var task = tasks[id], task.status == .validating else { return false }
        task.validationBlockedReason = reason
        guard case .applied(let transition) = changeStatus(of: &task, to: .awaitingReview, cause: .validationBlocked) else { return false }
        tasks[id] = task
        didMutate()
        publish(transition)
        return true
    }

    /// Releases every task parked by `blockValidation` back to `.validating`. Called when the
    /// missing configuration appears (a validator model is assigned); the caller re-enqueues
    /// the returned ids. Tasks the user has since paused, stopped, or failed are left alone —
    /// only ones still sitting in the parked state are released.
    @discardableResult
    public func releaseValidationBlockedTasks() -> [UUID] {
        var released: [UUID] = []
        var transitions: [TaskStatusTransition] = []
        // A task from another session isn't validated here (#15): its verdicts would land in this
        // session's transcript.
        for (id, task) in tasks where task.validationBlockedReason != nil && task.status == .awaitingReview
            && !task.belongsToAnotherSession(than: sessionID) {
            var updated = task
            // `changeStatus` clears the config marker on the way out of the park.
            guard case .applied(let transition) = changeStatus(of: &updated, to: .validating, cause: .validationReleased) else { continue }
            tasks[id] = updated
            released.append(id)
            transitions.append(transition)
        }
        if !released.isEmpty { didMutate() }
        for transition in transitions { publish(transition) }
        return released
    }

    /// Stores a result (and optional commentary) on a task.
    public func setResult(id: UUID, result: String, commentary: String?, attachments: [Attachment] = [], resultItems: [ResultItem] = []) {
        guard var task = tasks[id] else { return }
        task.result = result
        task.commentary = commentary
        task.resultAttachments = attachments
        task.resultItems = resultItems
        task.updatedAt = Date()
        tasks[id] = task
        didMutate()
    }

    /// Records the security-approved tool set on a task (per-task tool scoping). This is a
    /// **record**, not the enforcement gate — the live `ToolRegistry` enforces. When the set
    /// changes from a previously-recorded one, a labeled update is appended for history.
    public func setApprovedTools(id: UUID, approvedTools: [String]) {
        guard var task = tasks[id] else { return }
        // Persist in a stable, sorted order (callers pass `Array(Set)`, whose order is
        // nondeterministic). The change check below is set-based, so ordering never fabricates a
        // diff; sorting just keeps the on-disk list stable across writes.
        let approvedTools = approvedTools.sorted()
        let previous = task.approvedTools
        task.approvedTools = approvedTools
        if let previous, Set(previous) != Set(approvedTools) {
            // Log only the DELTA, not both full lists — the old before/after dump ran on
            // every re-scope and swamped the actual findings (and now the embedding).
            let added = Set(approvedTools).subtracting(previous).sorted()
            let removed = Set(previous).subtracting(approvedTools).sorted()
            var changes: [String] = []
            if !added.isEmpty { changes.append("+\(added.joined(separator: ", +"))") }
            if !removed.isEmpty { changes.append("-\(removed.joined(separator: ", -"))") }
            let line = "Approved tool list updated (\(changes.joined(separator: ", ")))."
            task.updates.append(AgentTask.TaskUpdate(message: line))
        }
        task.updatedAt = Date()
        tasks[id] = task
        didMutate()
    }

    /// Sets (or clears) a per-task user override for a single tool. `enabled == nil` removes the
    /// override (the tool reverts to the global policy / automatic verdict). User overrides survive
    /// re-evaluation — the live registry re-applies them after every scoping pass.
    public func setUserToolOverride(id: UUID, tool: String, enabled: Bool?) async {
        _ = await mutateTaskOrTemplate(id: id) { task in     // see setSteps for the locking rationale
            var overrides = task.userToolOverrides ?? [:]
            if let enabled {
                overrides[tool] = enabled
            } else {
                overrides.removeValue(forKey: tool)
            }
            task.userToolOverrides = overrides.isEmpty ? nil : overrides
            task.updatedAt = Date()
            return nil
        }
    }

    /// Bulk variant of `setUserToolOverride`: applies the same `enabled` value to many tools in a
    /// single mutation (one persist, one `onChange`). `enabled == nil` clears the override for each.
    /// Backs the per-MCP-server Auto/On/Off shortcut so toggling a whole server doesn't fan out into
    /// N separate writes. No-op when `tools` is empty.
    public func setUserToolOverrides(id: UUID, tools: [String], enabled: Bool?) async {
        guard !tools.isEmpty else { return }
        _ = await mutateTaskOrTemplate(id: id) { task in     // see setSteps for the locking rationale
            var overrides = task.userToolOverrides ?? [:]
            for tool in tools {
                if let enabled {
                    overrides[tool] = enabled
                } else {
                    overrides.removeValue(forKey: tool)
                }
            }
            task.userToolOverrides = overrides.isEmpty ? nil : overrides
            task.updatedAt = Date()
            return nil
        }
    }

    /// Saves a compressed summary of Brown's last working state for resumability.
    public func setLastBrownContext(id: UUID, context: String) {
        guard var task = tasks[id] else { return }
        task.lastBrownContext = context
        task.updatedAt = Date()
        tasks[id] = task
        didMutate()
    }

    /// Records a worker's first-turn acknowledgement and returns the new count, so a respawned
    /// worker can tell a first acknowledgement from a continuation without the fragile
    /// `updates.isEmpty` heuristic. Counts only while the task is still `.running` AND assigned to
    /// that worker, checked in the same actor step as the write. Nil otherwise: a task paused,
    /// stopped or finished since the worker was briefed is not acknowledged, and its status is
    /// never touched here (an acknowledgement is not a transition).
    public func acknowledgeTask(id: UUID, byAgent agentID: UUID) -> Int? {
        guard var task = tasks[id], task.status == .running, task.assigneeIDs.contains(agentID) else { return nil }
        task.acknowledgmentCount += 1
        task.updatedAt = Date()
        let newCount = task.acknowledgmentCount
        tasks[id] = task
        didMutate()
        return newCount
    }

    /// Stores an LLM-generated summary on a completed or failed task. If the task already had a
    /// (different) summary — e.g. it was re-completed after a follow-up — the prior summary is
    /// preserved into the update history first, so re-summarization doesn't erase the original.
    public func setSummary(id: UUID, summary: String) {
        guard var task = tasks[id] else { return }
        if let previous = task.summary, !previous.isEmpty, previous != summary {
            appendUpdate(to: &task, "Replacing previous summary:\n\(previous)")
        }
        task.summary = summary
        task.updatedAt = Date()
        tasks[id] = task
        didMutate()
    }

    /// Stores relevant memories and prior tasks on a task (set at creation time).
    public func setRelevantContext(
        id: UUID,
        memories: [RelevantMemory]?,
        priorTasks: [RelevantPriorTask]?
    ) {
        guard var task = tasks[id] else { return }
        task.relevantMemories = memories
        task.relevantPriorTasks = priorTasks
        task.updatedAt = Date()
        tasks[id] = task
        didMutate()
    }

    /// Clears the stored result and commentary on a task. Preserves the prior result into the
    /// task's update history first (used by the review "request changes" path), so re-work
    /// doesn't erase the original deliverable.
    public func clearResult(id: UUID) {
        guard var task = tasks[id] else { return }
        preserveResultIntoHistory(&task)
        task.result = nil
        task.commentary = nil
        task.updatedAt = Date()
        tasks[id] = task
        didMutate()
    }

    // MARK: - Disposition management

    /// Moves a task to the (global) archive bucket.
    /// Returns false without making changes if the task is currently in progress, or if the
    /// task can't be found in either this session's active list or the global inactive store.
    @discardableResult
    public func archive(id: UUID) async -> Bool {
        if let task = tasks[id] {
            guard !task.status.isInProgress else { return false }
            guard let inactiveStore else {
                setDisposition(id: id, disposition: .archived)
                emit(.lifecycle(.leftActive(taskID: id, disposition: .archived)))
                emitDepartureIfCoordinated(task, .leftActive(.archived))
                return true
            }
            return await move(task, to: .archived, in: inactiveStore)
        }
        // A library-resident template → the archive bucket (kept as a template, restorable to the library).
        if await templateLibrary?.template(id: id) != nil {
            return await moveTemplateFromLibrary(id: id, to: .archived)
        }
        // Already out in the global store (e.g. re-archiving, or archiving a deleted task).
        if let inactiveStore { return await inactiveStore.setDisposition(id: id, to: .archived) }
        return false
    }

    /// Moves an active task out to the global inactive store with the destination-durable-before-
    /// source-removal ordering that keeps a crash from losing it from both files. Inserts the task
    /// (with its new disposition) into the global store, durably persists that store, and only then
    /// removes the active copy. If the durable write fails, rolls the insert back and leaves the
    /// task active — nothing is lost. A crash between the durable global write and the (coalesced)
    /// active-file write leaves the task in both files; load-time reconciliation drops the duplicate
    /// by newest `updatedAt`, which the global copy always wins here.
    private func move(_ task: AgentTask, to disposition: AgentTask.TaskDisposition, in inactiveStore: InactiveTaskStore) async -> Bool {
        var moved = droppingPendingEffects(task)
        moved.disposition = disposition
        moved.updatedAt = Date()
        await inactiveStore.insert(moved)
        if let durablyPersistInactiveNow, await durablyPersistInactiveNow() == false {
            await inactiveStore.remove(id: moved.id)   // roll back; keep the task active
            return false
        }
        tasks.removeValue(forKey: task.id)
        forgetEffects(of: task)
        didMutate()
        emit(.lifecycle(.leftActive(taskID: task.id, disposition: disposition)))
        emitDepartureIfCoordinated(task, .leftActive(disposition))
        return true
    }

    /// Moves a library-resident TEMPLATE out to the global inactive store (archived or recently-deleted,
    /// `isTemplate` preserved so it restores back into the library), with the same destination-durable-
    /// before-source-removal ordering as `move`. Returns false (changing nothing) if it can't be found
    /// or the durable write fails.
    private func moveTemplateFromLibrary(id: UUID, to disposition: AgentTask.TaskDisposition) async -> Bool {
        guard let templateLibrary, let inactiveStore else { return false }
        // Hold the library edit lock across read→move→remove so a concurrent library-template editor
        // (which holds the same lock via mutateTaskOrTemplate) can't interleave and re-insert this
        // template right after we remove it — which would leave it in BOTH the library and the inactive
        // store (un-archived). Single acquire/release; a result var avoids leaking the lock on an early exit.
        await templateLibrary.acquireEditLock(id)
        let result: Bool
        if let template = await templateLibrary.template(id: id) {
            var moved = template
            moved.disposition = disposition
            moved.updatedAt = Date()
            await inactiveStore.insert(moved)
            if let durablyPersistInactiveNow, await durablyPersistInactiveNow() == false {
                await inactiveStore.remove(id: moved.id)   // roll back; leave it in the library
                result = false
            } else {
                _ = await templateLibrary.removeTemplate(id: id)
                // Durably persist the SOURCE (library) after removal, not just the destination. Unlike
                // active↔inactive — where a transient both-files duplicate is dedup'd by load-time
                // reconciliation (newest `updatedAt`) — a library↔inactive crash between the durable
                // destination write and the coalesced library write has NO reconciler, so a stale library
                // file would show the template in both the Library and Recently Deleted/Archived. Making
                // the removal durable closes that window. (Same reasoning at the other library moves.)
                _ = await durablyPersistLibraryNow?()
                emit(.lifecycle(.leftActive(taskID: id, disposition: disposition)))
                result = true
            }
        } else {
            result = false
        }
        await templateLibrary.releaseEditLock(id)
        return result
    }

    /// Soft-deletes a task by moving it to the (global) Deleted bucket.
    /// Returns false without making changes if the task is currently in progress, or if the
    /// task can't be found in either this session's active list or the global inactive store.
    @discardableResult
    public func softDelete(id: UUID) async -> Bool {
        if let task = tasks[id] {
            guard !task.status.isInProgress else { return false }
            guard let inactiveStore else {
                setDisposition(id: id, disposition: .recentlyDeleted)
                emit(.lifecycle(.leftActive(taskID: id, disposition: .recentlyDeleted)))
                emitDepartureIfCoordinated(task, .leftActive(.recentlyDeleted))
                return true
            }
            return await move(task, to: .recentlyDeleted, in: inactiveStore)
        }
        // A library-resident template → the Recently Deleted bucket (restorable to the library).
        if await templateLibrary?.template(id: id) != nil {
            return await moveTemplateFromLibrary(id: id, to: .recentlyDeleted)
        }
        // Already out in the global store (e.g. deleting an archived task).
        if let inactiveStore { return await inactiveStore.setDisposition(id: id, to: .recentlyDeleted) }
        return false
    }

    /// Returns an archived task to this (the current) session's active list. Returns whether the
    /// task was restored.
    @discardableResult
    public func unarchive(id: UUID) async -> Bool {
        await restoreFromInactive(id: id)
    }

    /// Recovers a recently-deleted task back to this (the current) session's active list. Returns
    /// whether the task was restored — false when it is no longer in the inactive store or the
    /// restore could not be made durable.
    @discardableResult
    public func undelete(id: UUID) async -> Bool {
        await restoreFromInactive(id: id)
    }

    /// Restores a task from the global inactive store to this (the current) session's active list,
    /// regardless of whether it was archived or deleted. Used by `run_task` to "redo" a task the
    /// agent referenced by ID that has since been auto-archived (or deleted).
    @discardableResult
    public func restoreToActive(id: UUID) async -> Bool {
        await restoreFromInactive(id: id)
    }

    /// Pulls a task out of the global inactive store and into this session's active list. Returns
    /// false when the task isn't there or a durable write failed (the task is then left where it
    /// was). With no inactive store (legacy in-place fallback) it flips the disposition in place.
    private func restoreFromInactive(id: UUID) async -> Bool {
        guard let inactiveStore else {
            guard tasks[id] != nil else { return false }
            setDisposition(id: id, disposition: .active)
            emit(.lifecycle(.restoredToActive(taskID: id)))
            return true
        }
        guard let existing = await inactiveStore.task(id: id) else { return false }
        // A template restores to the GLOBAL library (where templates live), not this session's active
        // list — UNLESS the library can't persist (then fall through to the session path so it isn't
        // lost, mirroring `addTask`). Destination-durable-before-source-removal, same as the task path.
        if existing.isTemplate, let templateLibrary, templateLibraryPersistable {
            // Under the library edit lock (see moveTemplateFromLibrary): serialize the restore's upsert
            // against any concurrent editor of the same id. Released before each return.
            await templateLibrary.acquireEditLock(id)
            var restored = existing
            restored.disposition = .active
            restored.updatedAt = Date()
            await templateLibrary.upsert(restored)
            if let durablyPersistLibraryNow, await durablyPersistLibraryNow() == false {
                await templateLibrary.removeTemplate(id: id)   // roll back; leave it in the inactive store
                await templateLibrary.releaseEditLock(id)
                return false
            }
            await inactiveStore.remove(id: id)
            _ = await durablyPersistInactiveNow?()   // make the source removal durable (no reconciler here)
            await templateLibrary.releaseEditLock(id)
            emit(.lifecycle(.restoredToActive(taskID: id)))
            return true
        }
        var task = existing
        task.disposition = .active
        task.updatedAt = Date()
        task.assigneeIDs.removeAll()
        tasks[task.id] = task
        // Symmetric to `move`: durably land the task in this session's active file BEFORE removing
        // it from the global store, so a crash can't lose it from both. On a failed active write,
        // roll back and leave it in the global store. A crash between the durable active write and
        // the (coalesced) global-removal write leaves it in both files; load-time reconciliation
        // keeps the newer copy, which the freshly-stamped active copy always wins here.
        if await persistDurablyNow() == false {
            tasks.removeValue(forKey: task.id)
            didMutate()
            return false
        }
        await inactiveStore.remove(id: id)
        didMutate()
        emit(.lifecycle(.restoredToActive(taskID: id)))
        return true
    }

    /// Permanently removes a task. Unrecoverable. Looks in this session's active list first,
    /// then the global inactive store (the usual case — only deleted tasks get permanently
    /// deleted). Returns false without making changes if an active task is currently in progress.
    @discardableResult
    public func permanentlyDelete(id: UUID) async -> Bool {
        if let task = tasks[id] {
            guard !task.status.isInProgress else { return false }
            tasks.removeValue(forKey: id)
            forgetEffects(of: task)
            didMutate()
            emit(.lifecycle(.permanentlyDeleted(taskID: id)))
            emitDepartureIfCoordinated(task, .permanentlyDeleted)
            return true
        }
        // A library-resident template → gone from the library. Under the library edit lock so a concurrent
        // editor's upsert can't re-insert it right after we remove it (see moveTemplateFromLibrary).
        if let templateLibrary {
            await templateLibrary.acquireEditLock(id)
            var handled: Bool?
            if await templateLibrary.template(id: id) != nil {
                handled = await templateLibrary.removeTemplate(id: id) != nil
                _ = await durablyPersistLibraryNow?()   // durable removal, so a crash can't resurrect it
            }
            await templateLibrary.releaseEditLock(id)
            if let handled {
                if handled { emit(.lifecycle(.permanentlyDeleted(taskID: id))) }
                return handled
            }
        }
        if let inactiveStore, await inactiveStore.permanentlyDelete(id: id) {
            emit(.lifecycle(.permanentlyDeleted(taskID: id)))
            return true
        }
        return false
    }

    /// Atomically transition a task's status ONLY IF it is currently one of `allowed`,
    /// returning whether it applied. Validation transitions use this: a user pause/stop can
    /// flip a `.validating` task to `.paused`/`.interrupted` between the coordinator's status
    /// snapshot and its transition, and this prevents the transition from clobbering that.
    /// Atomic because the guard and the `updateStatus` call run with no actor suspension
    /// between them.
    ///
    /// `ifValidationRoundIs` adds the same atomicity for the OTHER thing that moves under a
    /// validation round: the acceptance contract. Status alone is not enough — a criteria edit
    /// leaves the task `.validating`, so a round that has been superseded still passes the status
    /// gate and completes, escalates, or fails the task on a verdict about a contract that no longer
    /// exists. Pass the round's token from every transition a validation round makes; leave it nil
    /// when the caller does not belong to a round (pause, stop, a user resolution).
    @discardableResult
    public func updateStatus(
        id: UUID,
        to newStatus: AgentTask.Status,
        ifCurrentlyIn allowed: Set<AgentTask.Status>,
        ifValidationRoundIs token: ValidationRoundToken? = nil,
        ifResolvableBy resolver: AgentTask.EscalationResolver? = nil,
        cause: TaskTransitionCause
    ) -> Bool {
        guard let task = tasks[id], allowed.contains(task.status) else { return false }
        guard validationRoundIsCurrent(token, on: task) else { return false }
        // A resolution of a review park re-checks WHO may resolve it in this same actor turn: the
        // park may have changed (a re-park for another reason, a criteria edit) since the caller looked.
        if let resolver, !task.admitsEscalationResolution(by: resolver) { return false }
        return applyStatus(id: id, to: newStatus, cause: cause)
    }

    /// `updateStatus(id:to:ifCurrentlyIn:cause:)`, returning the status revision the write produced
    /// (nil when refused). Read in the same actor turn as the write, so a later write can never be
    /// mistaken for this one.
    public func updateStatusReturningRevision(
        id: UUID,
        to newStatus: AgentTask.Status,
        ifCurrentlyIn allowed: Set<AgentTask.Status>,
        cause: TaskTransitionCause
    ) -> Int? {
        guard updateStatus(id: id, to: newStatus, ifCurrentlyIn: allowed, cause: cause) else { return nil }
        return tasks[id]?.statusRevision
    }

    // MARK: - Bulk operations

    /// Restores tasks from a persisted list (e.g., on app launch).
    ///
    /// Clears every restored task's `assigneeIDs` — persisted agent UUIDs are
    /// all stale at this point (the agents they refer to died with the previous
    /// process). The runtime will re-populate the list as it spawns fresh agents
    /// and assigns them via `assignAgent`.
    public func restore(_ persistedTasks: [AgentTask]) {
        for var task in persistedTasks {
            task.assigneeIDs.removeAll()
            // Migration: help requests used to park in `.awaitingReview` alongside validator
            // escalations. They now have their own `.awaitingHelp` state (no result requirement).
            // A persisted `.awaitingReview` task carrying a `helpRequest` is an old help park —
            // move it to the correct state so it isn't treated as a reviewable submission.
            if task.status == .awaitingReview && task.helpRequest != nil {
                task.status = .awaitingHelp
            }
            // Park markers describe only the CURRENT park. Builds before the status writer owned
            // them could leave one behind on a task that had already moved on — including the help
            // park just migrated out above.
            if task.status != .awaitingReview {
                task.awaitingReviewReason = nil
                task.awaitingReviewParkedAt = nil
                task.validationBlockedReason = nil
            }
            tasks[task.id] = task
        }
        didMutate()
        // Restored effects are delivered only once THIS store's copy is durable: the state being
        // restored may have come from a store whose last write had not landed.
        for task in persistedTasks {
            for record in task.pendingEffects { effectDurabilitySeq[record.id] = mutationSeq }
            for delivery in task.pendingUpdateDeliveries { updateDeliveryDurabilitySeq[delivery.updateID] = mutationSeq }
        }
        if persistedTasks.contains(where: { $0.pendingEffects.contains { $0.release == .released } || !$0.pendingUpdateDeliveries.isEmpty }) {
            emit(.effectsReady)
        }
    }

    /// Applies the launch-time repairs to tasks whose worker cannot have survived: a `.running` task
    /// gets `ColdBootRunningRecovery` (a durably submitted result resumes validation, anything else
    /// is interrupted), and a `.starting` task returns to `.pending` for a fresh start. Each repair is
    /// an ordinary transition with a typed cause, so subscribers see it. Runs at session load and
    /// again at runtime start (a task can reach `.running` in between, and a runtime restart leaves
    /// its workers behind). Returns whether anything changed.
    @discardableResult
    public func reconcileAfterLaunch(excluding excludedTaskID: UUID? = nil) -> Bool {
        var changed = releaseEffectsHeldAcrossLaunch()
        for task in allTasks() where task.disposition == .active && task.id != excludedTaskID {
            if let recovery = ColdBootRunningRecovery.recovery(for: task) {
                guard var updated = tasks[task.id],
                      case .applied(let transition) = changeStatus(of: &updated, to: recovery.recoveredStatus, cause: .coldBootRecovery(recovery)) else { continue }
                if let note = recovery.progressNote {
                    appendUpdate(to: &updated, note)
                }
                tasks[task.id] = updated
                didMutate()
                publish(transition)
                changed = true
            } else if task.status == .starting {
                changed = applyStatus(id: task.id, to: .pending, cause: .coldBootSpawnAbandoned) || changed
            }
        }
        return changed
    }

    /// Removes all tasks.
    public func clear() {
        tasks.removeAll()
        didMutate()
    }

    // MARK: - Private

    private func setDisposition(id: UUID, disposition: AgentTask.TaskDisposition) {
        guard var task = tasks[id] else { return }
        task.disposition = disposition
        task.updatedAt = Date()
        tasks[id] = task
        didMutate()
    }
}
