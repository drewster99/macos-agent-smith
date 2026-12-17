import Foundation
import SwiftLLMKit

/// Result of a tool execution. The `output` string is the message presented to the LLM as
/// the tool result; `succeeded` is the domain-level outcome propagated to the
/// `ToolExecutionTracker` so the security evaluator can tell a legitimate retry-after-failure
/// from a duplicate operation.
public struct ToolExecutionResult: Sendable {
    public let output: String
    public let succeeded: Bool

    public init(output: String, succeeded: Bool) {
        self.output = output
        self.succeeded = succeeded
    }

    public static func success(_ output: String) -> ToolExecutionResult {
        ToolExecutionResult(output: output, succeeded: true)
    }

    public static func failure(_ output: String) -> ToolExecutionResult {
        ToolExecutionResult(output: output, succeeded: false)
    }
}

/// A user-authored message observed by a worker task outside the live chat UI.
public struct InboundUserMessageReport: Sendable, Equatable {
    /// Human-readable provenance for where the message came from.
    public let source: String
    /// The observed external message body, treated as untrusted data by the runtime.
    public let message: String
    /// Optional observed sender identity or account.
    public let sender: String?
    /// Optional observed subject, title, or thread label.
    public let subject: String?
    /// Optional observed timestamp reported by the source system.
    public let receivedAt: String?

    /// Creates an inbound user message report for runtime injection into Smith.
    public init(source: String, message: String, sender: String? = nil, subject: String? = nil, receivedAt: String? = nil) {
        self.source = source
        self.message = message
        self.sender = sender
        self.subject = subject
        self.receivedAt = receivedAt
    }
}

/// A consequence of a tool call SUCCEEDING that the agent run loop has to react to.
///
/// The run loop needs facts about a completed call that the tool's output text cannot safely
/// carry. Before this existed it asked by matching the tool's human-facing prose —
/// `result == "Message sent to user."` — which breaks the moment any of that wording moves. Two
/// of those comparisons were already dead when this was introduced (2026-07-27): `message_brown`
/// had been reworded to name the task ("Message sent to the worker on \"…\"") so its match never
/// fired, and every message sent WITH an attachment returns a different sentence and so never
/// counted either. Nothing failed loudly; the agent simply stopped parking and kept talking.
///
/// Effects are declared per TOOL rather than per call, because that is what they are: `message_user`
/// always delivers a message when it succeeds. Pair with the call's `succeeded` flag — a failed
/// call has no effects.
public enum ToolEffect: Sendable, Hashable, CaseIterable {
    /// The tool delivered a message to someone. The agent then stops and waits for a reply rather
    /// than continuing to act, so it can't repeat itself before anyone has had a chance to answer.
    case deliveredMessage

    /// The tool reported task progress to Smith (`task_update`, `task_complete`). Re-arms Brown's
    /// silence nudge and resets its "tool calls since I last said anything" counter.
    case reportedTaskProgress

    /// The tool caused the runtime to restart this agent with a fresh context. The run loop must
    /// stop immediately rather than race the restart and trigger it a second time.
    case triggeredRuntimeRestart

    /// The worker is now waiting on child tasks it created (`wait_for_child_tasks`). Its run loop
    /// parks — no turns, no nudges — until a child's outcome (or any other message addressed to
    /// it) arrives. Its task stays running and keeps its worker slot.
    case waitsForChildTasks
}

/// A tool that an agent can invoke via LLM tool calling.
public protocol AgentTool: Sendable {
    /// Unique name for this tool (must match the LLM tool definition).
    var name: String { get }

    /// What a SUCCESSFUL call of this tool causes that the run loop must react to. Default: none.
    ///
    /// Declare the effect here rather than letting the run loop infer it from output text. Output
    /// text is written for the model and gets reworded; an effect is a fact about the tool.
    var successEffects: Set<ToolEffect> { get }

    /// Human-readable description of what the tool does.
    var toolDescription: String { get }

    /// JSON Schema parameters definition.
    var parameters: [String: AnyCodable] { get }

    /// Executes the tool with the given arguments and returns the output plus a domain-level
    /// success/failure flag. Tools that wrap external processes (bash, gh) MUST mark the
    /// result as failed when the underlying process exited non-zero or timed out; tools
    /// that detect their own domain failures (file-not-found, invalid input, etc.) should
    /// likewise return `.failure(...)` so Security Agent's recent-tool-calls context is accurate.
    func execute(arguments: [String: AnyCodable], context: ToolContext) async throws -> ToolExecutionResult

    /// Whether this tool should be included in the LLM's tool definitions for this turn.
    /// Default is `true`. Override to conditionally hide tools based on context.
    func isAvailable(in context: ToolAvailabilityContext) -> Bool

    /// The description presented to an agent of `role`. Defaults to `toolDescription`.
    ///
    /// A protocol REQUIREMENT, like `parameters(for:)` below, so an override dispatches through
    /// `any AgentTool`. They were extension-only helpers from 2026-03 to 2026-10: every override was
    /// statically bypassed, so `manage_steps` never showed Smith its `purge` action.
    func description(for role: AgentRole) -> String

    /// The parameter schema presented to an agent of `role`. Defaults to `parameters`.
    func parameters(for role: AgentRole) -> [String: AnyCodable]

    /// The definition offered to the LLM THIS turn. Defaults to `definition(for:)`; override when an
    /// option must leave the tool while the situation makes it unusable (e.g. `update_task` drops
    /// `completed` while a task is being validated), so the model is never offered a move the
    /// runtime would refuse. A protocol requirement so the override dispatches through `any AgentTool`.
    func definition(for role: AgentRole, in context: ToolAvailabilityContext) -> LLMToolDefinition

    /// Maximum wall-clock time a single invocation of this tool may take. After this
    /// `AgentActor` cancels the tool's task and synthesizes a "Tool execution exceeded N s —
    /// cancelled" result for the LLM. Default is 120 s. Tools that legitimately need longer
    /// (e.g. a future `download_file`) should override.
    /// Note: cancellation is cooperative *and* structured — `runToolWithTimeout` awaits the
    /// cancelled task, so a tool that never checks `Task.isCancelled` / never hits a
    /// cancellation-aware `await` will keep running and delay the agent loop until it finishes
    /// on its own. A long-running tool must poll cancellation in its hot loop.
    var executionTimeout: Duration { get }

    /// Whether invoking this tool can cause destructive or hard-to-reverse effects (data loss,
    /// irreversible state change). Surfaced to the security agent (Security Agent) when scoping a task's
    /// tool set. Defaults to the central `ToolSafetyClassification`, which is fail-closed —
    /// an unrecognized name is treated as destructive. MCP tools override this from the
    /// server's (untrusted) `destructiveHint`.
    var isDestructive: Bool { get }

    /// Whether the tool reaches an open/external world beyond a closed local system (arbitrary
    /// network access, external app control, the internet). Surfaced to Security Agent when scoping.
    /// Same fail-closed default as `isDestructive`; MCP tools override from `openWorldHint`.
    var isOpenWorld: Bool { get }

    /// A stable identity salt folded into the per-task scoping fingerprint, so a tool whose
    /// *provenance* changes (not just its name/description/schema) forces a re-scope. Built-in
    /// tools return `nil` (their name is their identity). MCP tools return their server's
    /// install-stable UUID, so deleting a server and reinstalling a same-named one — even with a
    /// byte-identical tool spec — produces a different fingerprint and never inherits the prior
    /// approval. Not part of the dispatch name and never persisted.
    var identityToken: String? { get }
}

/// Contextual information for determining tool availability before an LLM call.
public struct ToolAvailabilityContext: Sendable {
    /// When the user last sent a direct message to this agent, if ever.
    public let lastDirectUserMessageAt: Date?
    /// The role of the agent whose tools are being evaluated.
    public let agentRole: AgentRole
    /// Whether the task store contains any active tasks with a runnable status (pending, paused, or interrupted).
    public let hasRunnableTasks: Bool
    /// Whether any active task has a Brown blocked on a `request_help` (`.awaitingHelp`) — gates
    /// Smith's `provide_help` (offered) and `notify_brown` (disabled). Despite the legacy name it no
    /// longer keys on `.awaitingReview`: that is now a user-owned validator-error park with no live
    /// worker, and must not gate Smith's messaging of unrelated running workers.
    public let hasAwaitingReviewTasks: Bool
    /// Whether any active task is parked waiting only on the user's sign-off, with a known park start
    /// (`AgentTask.relayableSignOffPark`) — gates `respond_to_user_acceptance`.
    public let hasTasksAwaitingUserSignOff: Bool
    /// Whether any active task is being judged by acceptance validation right now — removes
    /// `completed` from `update_task`'s choices, since completing a validating task is refused.
    public let hasTasksInValidation: Bool
    public init(
        lastDirectUserMessageAt: Date? = nil,
        agentRole: AgentRole,
        hasRunnableTasks: Bool = false,
        hasAwaitingReviewTasks: Bool = false,
        hasTasksAwaitingUserSignOff: Bool = false,
        hasTasksInValidation: Bool = false
    ) {
        self.lastDirectUserMessageAt = lastDirectUserMessageAt
        self.agentRole = agentRole
        self.hasRunnableTasks = hasRunnableTasks
        self.hasAwaitingReviewTasks = hasAwaitingReviewTasks
        self.hasTasksAwaitingUserSignOff = hasTasksAwaitingUserSignOff
        self.hasTasksInValidation = hasTasksInValidation
    }
}

extension AgentTool {
    /// Default: tool is always available.
    public func isAvailable(in context: ToolAvailabilityContext) -> Bool { true }

    /// Default: the same definition every turn.
    public func definition(for role: AgentRole, in context: ToolAvailabilityContext) -> LLMToolDefinition {
        definition(for: role)
    }

    /// Default: no run-loop-visible effects. Most tools read or compute and the loop carries on.
    public var successEffects: Set<ToolEffect> { [] }

    /// Default per-tool wall-clock cap. Picked so that the slowest legitimate in-process
    /// tools (large `glob`, deep `grep`, schema introspection of a heavy app) finish
    /// comfortably while a tool that overruns gets cancelled (and, if it polls cancellation,
    /// actually stops) instead of pinning the agent loop on a stuck call.
    public var executionTimeout: Duration { .seconds(120) }

    /// Default classification from the central built-in table (fail-closed for unknown names).
    public var isDestructive: Bool { ToolSafetyClassification.isDestructive(toolName: name) }

    /// Default classification from the central built-in table (fail-closed for unknown names).
    public var isOpenWorld: Bool { ToolSafetyClassification.isOpenWorld(toolName: name) }

    /// Default: built-in tools have no separate identity salt (their name is their identity).
    public var identityToken: String? { nil }

    /// One-line summary of what the tool does, suitable for inclusion in *another* agent's
    /// system prompt (notably Smith's "Brown's tools" manifest). Returns the first sentence
    /// of `toolDescription` with intra-line wrapping collapsed — strips parameter detail and
    /// the Brown-only safety/approval-gate framing that lives further down most descriptions.
    /// Override on tools whose first sentence is awkward or uninformative for cross-agent use.
    public var smithFacingSummary: String {
        let collapsed = toolDescription
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        if let firstSentenceEnd = collapsed.range(of: ". ") {
            return String(collapsed[..<firstSentenceEnd.lowerBound]) + "."
        }
        return collapsed
    }

    /// Default: the same description for every role.
    public func description(for role: AgentRole) -> String {
        toolDescription
    }

    /// Default: the same parameter schema for every role.
    public func parameters(for role: AgentRole) -> [String: AnyCodable] {
        parameters
    }

    /// Builds an `LLMToolDefinition` with description and parameters tailored for the given agent role.
    public func definition(for role: AgentRole) -> LLMToolDefinition {
        LLMToolDefinition(
            name: name,
            description: description(for: role),
            parameters: parameters(for: role)
        )
    }
}

/// Canonical reasons used when draining pending tool requests due to system-level cancellations.
/// Both the producer (OrchestrationRuntime drain sites) and consumer (AgentActor status filtering)
/// reference these constants to avoid fragile hardcoded string matching.
public enum SystemCancellationReason: String, CaseIterable, Sendable {
    case agentTerminated = "Agent terminated"
    case agentSelfTerminated = "Agent self-terminated"
    case systemShuttingDown = "System shutting down"

    /// Pre-computed set of all raw values for O(1) membership checks.
    public static let allMessages: Set<String> = Set(allCases.map(\.rawValue))
}

/// Contextual information passed to tools during execution.
public struct ToolContext: Sendable {
    public let agentID: UUID
    public let agentRole: AgentRole
    public let channel: MessageChannel
    /// This session's task store. Holds only *active* tasks; the archived + deleted buckets are
    /// global and reached through `taskStore.allInactiveTasks()` / `taskStore.taskAnyDisposition(id:)`.
    public let taskStore: TaskStore
    /// Full snapshot of the ModelConfiguration the owning agent is using. Used to stamp channel
    /// messages with provider/model/config provenance.
    ///
    /// Seeded at context construction and kept current by `AgentActor.applyPendingModelChange`,
    /// which rewrites it in the same breath as the agent's own configuration. Without that, an
    /// agent retuned in place would keep labelling every message it posted for the rest of the
    /// session with the parameters it was spawned with.
    public var currentConfiguration: ModelConfiguration?
    /// Provider API type (e.g. "anthropic", "openAICompatible") for the owning
    /// agent's current configuration. Not derivable from ModelConfiguration alone.
    public var currentProviderType: String?
    /// Spawns a worker FOR `task` — scoped, with the user's tool policy and the task's overrides,
    /// set to acknowledge the task on its first turn, exactly like a normal start — and returns its
    /// ID. The caller delivers the briefing. Never task-less: a task-less worker skips
    /// scoping and every tool policy, so a Never tool would be offered to it.
    public let spawnBrown: @Sendable (AgentTask) async -> UUID?
    /// Callback to terminate an agent by ID. Second parameter is the caller's agent ID.
    public let terminateAgent: @Sendable (UUID, UUID) async -> Bool
    /// A deliberate stop can interrupt a pending start. Routine worker cleanup uses terminateAgent.
    public let stopWorker: @Sendable (UUID, UUID) async -> Bool
    /// Emergency abort: stops all agents. Requires user interaction to restart.
    /// Second parameter is the caller's role for attribution.
    public let abort: @Sendable (String, AgentRole?) async -> Void
    /// Resolves an agent ID to its role, used for access-control checks.
    public let agentRoleForID: @Sendable (UUID) async -> AgentRole?
    /// Resolves a role to the currently active agent's UUID, used for role-based addressing.
    ///
    /// **Single-instance roles only** (`.smith`, `.summarizer`, `.securityAgent`). Passing
    /// `.brown` returns the OLDEST live worker, which is an arbitrary answer once the pool
    /// holds more than one. To address a worker, use `workerIDForTask`.
    public let agentIDForRole: @Sendable (AgentRole) async -> UUID?
    /// Resolves a task to the live worker running it, or nil if none is. The task-scoped
    /// counterpart to `agentIDForRole(.brown)` and the only correct way to address a worker
    /// while `maxConcurrentWorkers > 1`.
    public let workerIDForTask: @Sendable (UUID) async -> UUID?
    /// Called when the agent's run loop exits naturally (errors or self-termination).
    /// Allows the runtime to clean up subscriptions and registry entries.
    public let onSelfTerminate: @Sendable () async -> Void
    /// Hands a just-submitted task to the acceptance-validation system. Called by
    /// `task_complete` after setting the result and the `.validating` status.
    public let beginTaskValidation: @Sendable (UUID) async -> Void
    /// The calling worker reports one of its task's declared preconditions false
    /// (`report_precondition_unmet`, #18): the runtime checks the report, blocks the task, and ends
    /// the worker. The answer says what happened.
    public let reportPreconditionUnmet: @Sendable (_ preconditionID: UUID, _ evidence: String) async -> PreconditionReportOutcome
    /// Recomposes the worker briefing for a task — byte-for-byte the same text a freshly
    /// spawned worker is seeded with (acceptance criteria, step plan, working directories,
    /// prior progress, last working state). Returns nil when the task is unknown.
    ///
    /// Exists so `rebuildContextFromTask` can re-seed a compacted worker from the ONE
    /// briefing composer instead of a thinner parallel copy of it. The parallel copy silently
    /// dropped the criteria, the step plan, the workspace paths, and the template-input
    /// substitution, so a worker that compacted mid-task came back missing the contract it
    /// was being judged against and the directories it was supposed to write evidence into.
    public let composeTaskBriefing: @Sendable (UUID) async -> String?
    /// How many tasks may run concurrently (each with its own worker). Task-starting
    /// tools compare in-progress task counts against this. Defaults to 1 for contexts
    /// built outside the runtime.
    public let workerCapacity: @Sendable () async -> Int
    /// Tasks with a start queued on the runtime's lifecycle queue that has not finished
    /// (`OrchestrationRuntime.taskIDsWithQueuedStart`). A queued start takes a slot when it runs, so
    /// a tool deciding whether a slot is free counts these too (#37). Empty outside the runtime.
    public let tasksWithQueuedStart: @Sendable () async -> Set<UUID>
    /// Liveness lease check: returns true while the runtime still tracks this agent as a
    /// live, current agent. The agent's run loop consults this around every LLM turn and
    /// self-stops on false — the dead-man's switch that kills an agent whose runtime
    /// moved on without stopping it (the "zombie agent" class). Defaults to always-true
    /// for contexts built outside the runtime (tests).
    public let isAgentCurrent: @Sendable () async -> Bool
    /// Called with `true` when the agent begins an LLM API call, and `false` when it completes.
    public let onProcessingStateChange: @Sendable (Bool) -> Void
    /// Called with `true` when Security Agent begins a security evaluation LLM call, `false` when it completes.
    public let onSecurityAgentProcessingStateChange: @Sendable (Bool) -> Void
    /// Called when a tool execution starts or finishes. `started == true` adds the tool's
    /// name to the in-flight set for this agent; `started == false` removes it. Allows the
    /// UI to show a "Working" / "Tool: <name>" indicator distinct from the LLM "Thinking"
    /// state — important when a slow tool blocks the agent for minutes after the LLM call
    /// has returned. Multiple concurrent calls (parallel-tool batches) are fine; ordering
    /// of starts/ends is preserved per call ID.
    public let onToolExecutionStateChange: @Sendable (_ toolName: String, _ started: Bool) -> Void
    /// Schedules a deferred wake-up, described by a `WakeRequest`. Returns `.scheduled(wake)` or
    /// `.error(...)`. Set `survivesTaskTermination: true` for wakes whose intent is to act on a
    /// task whose previous run has already terminated (e.g. `run`, `summarize`), and set `action`
    /// so the fired wake dispatches structurally rather than by parsing its prose.
    let scheduleWake: @Sendable (WakeRequest) async -> ScheduleWakeOutcome
    /// Returns all currently-scheduled wakes for the calling agent (sorted by `wakeAt`).
    public let listScheduledWakes: @Sendable () async -> [ScheduledWake]
    /// Cancels a single wake by id. Returns true on success.
    public let cancelScheduledWake: @Sendable (UUID) async -> Bool
    /// Reports an externally observed user message to the runtime, which wraps it with
    /// provenance and injects it into Smith's private queue.
    public let reportInboundUserMessage: @Sendable (InboundUserMessageReport) async -> ToolExecutionResult
    /// Resolves a task parked in `.awaitingReview` waiting ONLY on the user's sign-off
    /// (`AgentTask.isAwaitingOnlyUserSignOff` — every criterion passed, or validation is switched off)
    /// — Smith relays the ACTUAL user's own accept/reject decision, conveyed conversationally rather
    /// than through the task-row buttons. Authorized only by a user message typed into the app AFTER
    /// the task parked and read by the calling Smith in its current stretch of activity
    /// (`AgentTask.userAcceptanceRelayAuthorization`); the runtime binds the caller's agent id, so the
    /// tool cannot name someone else's evidence. Refuses (`ToolExecutionResult.failure`) anything
    /// else, and the store re-checks the park inside its CAS, so this can never self-resolve a
    /// validator-error park. `feedback` is required when `accept == false` and becomes the "send back"
    /// message to Brown.
    public let respondToUserAcceptance: @Sendable (_ taskID: UUID, _ accept: Bool, _ feedback: String?) async -> ToolExecutionResult
    /// Signals a full system restart for a new task. Called by create_task and run_task. The
    /// optional `amendment` is applied to the *started* task — for a template start that means the
    /// cloned instance, never the reusable template itself (pass nil for a non-template, whose
    /// amendment is applied in place by the caller before the restart).
    public let restartForNewTask: @Sendable (UUID, String?) async -> Void
    /// Starts a child task the calling worker created (`create_child_task`), with origin
    /// `.coordinatorTool`. Never stops the caller: a child start never takes the cold path, and the
    /// capacity gate queues it (or, when every live worker is a coordinator waiting on its children,
    /// lets one start above capacity).
    public let startChildTask: @Sendable (UUID) async -> Void
    /// Reports that the calling worker started (true) or stopped (false) waiting on its child tasks.
    public let setWaitingOnChildTasks: @Sendable (Bool) async -> Void
    /// The most child tasks one task may create (Settings "Max child tasks per task"). Nil when the
    /// runtime is gone: refuse rather than assume a limit.
    public let maxChildTasksPerTask: @Sendable () async -> Int?
    /// The interrupted child tasks the runtime resumes on its own
    /// (`OrchestrationRuntime.automaticallyResumingChildTaskIDs`). Nil when the runtime is gone.
    public let automaticallyResumingChildTaskIDs: @Sendable () async -> Set<UUID>?
    /// Reports that the calling agent's model can't be used (`ProviderOutage`), BEFORE the agent
    /// stops: a worker's task is put on hold rather than failed, and no task starts on that model
    /// until it changes or the user retries. Returns what happened to the agent's task.
    public let reportProviderUnavailable: @Sendable (ProviderOutage) async -> ProviderOutageHandling
    /// The worker model's outage, if one stands (`OrchestrationRuntime.workerProviderOutage`): a
    /// start then waits instead of running, and the tools must not claim otherwise.
    public let workerProviderOutage: @Sendable () async -> ProviderOutage?
    /// Whether the Security Agent scopes a worker's tool set from its task (the resolved
    /// orchestration setting). Decides what adding a required capability will change.
    public let scopesToolSetOnTaskStart: @Sendable () async -> Bool
    /// The task ID that the current session was started/restarted for, if any.
    /// Used by `run_task` to prevent restart loops when Smith re-invokes it on the same task.
    public let currentResumingTaskID: UUID?
    /// Semantic memory store for saving and searching memories and task summaries.
    public let memoryStore: MemoryStore
    /// Decides whether a new memory should merge into a similar existing one, and if so
    /// produces the reconciled text (newer info wins conflicts). The LLM is the decider; any
    /// failure is reported as its own non-merge outcome. The runtime attaches the calling agent's
    /// task.
    public let reconcileMemory: @Sendable (MemoryReconciliationRequest) async -> MemoryReconciliation
    /// Runs a prompt against fetched web-page content via the summarizer's LLM and returns the
    /// extracted answer, or nil if unavailable or the call fails. Backs `web_fetch`'s hybrid
    /// extraction mode. Parameters: (content, prompt). The runtime attaches the calling agent's
    /// task.
    public let extractWebContent: @Sendable (String, String) async -> String?
    /// Whether Smith should automatically run the next pending task after completing one.
    /// Closure so the value reflects the current setting, not the value at init time.
    public let autoAdvanceEnabled: @Sendable () async -> Bool
    /// The one memory/prior-task retrieval entry point (resolved-setting-driven). The CALL is uniform
    /// at every point; the source selects the per-point limits (both off = a cheap empty result).
    public let retrieveContext: @Sendable (RetrievalSource, String) async -> SemanticSearchResults
    /// The worker tool-result retrieval point (`RetrievalSource.workerToolResult`) for one query. Its
    /// own entry because the caller must tell OFF from "nothing matched": a worker reports its
    /// disabled branch (`WorkerToolMemoryRetrieval`).
    public let lookUpWorkerToolMemories: @Sendable (String) async -> WorkerToolMemoryLookup
    /// Delivers a task briefing to a freshly spawned worker: `(workerID, taskID, briefingText)`. The
    /// runtime's ONE delivery (`OrchestrationRuntime.deliverTaskBriefing`), which also hands over the
    /// task's attachments and its pinned task-level memories and arranges the first-turn
    /// acknowledgement — a channel message can carry none of the last two. For `provide_help`'s respawn.
    /// Returns false when nothing was delivered: the worker is no longer live, or the task left the store.
    public let deliverTaskBriefing: @Sendable (UUID, UUID, String) async -> Bool
    /// Records that a file at the given path was successfully read during this agent session.
    public let recordFileRead: @Sendable (String) -> Void
    /// Returns true if the file at the given path was read during this agent session.
    public let hasFileBeenRead: @Sendable (String) -> Bool
    /// Records the execution status of a tool call for security agent inspection.
    public let setToolExecutionStatus: @Sendable (String, Bool) async -> Void
    /// Checks if a tool call has already succeeded. Async because the underlying
    /// store is actor-isolated.
    public let hasToolSucceeded: @Sendable (String) async -> Bool
    /// Checks if a tool call has already failed after being approved. Async because
    /// the underlying store is actor-isolated.
    public let hasToolFailed: @Sendable (String) async -> Bool
    /// Resolves a list of attachment-ID strings (UUID strings) to live `Attachment`
    /// records via the per-session `AttachmentRegistry`. Returns the resolved attachments
    /// and a list of any IDs that couldn't be resolved (for tool error messages).
    /// Used by `create_task`, `task_update`, and `task_complete` to forward user-attached
    /// or task-attached files when the LLM references them by ID.
    public let resolveAttachments: @Sendable ([String]) async -> (resolved: [Attachment], rejected: [String])
    /// Reads a local file from disk, mints a fresh `Attachment`, persists its bytes to
    /// the per-session attachments directory, and registers it for later ID-based lookup.
    /// Used by Brown's lifecycle tools (`task_update`, `task_complete`) to attach files
    /// produced during the task. Returns the new `Attachment` on success; on failure
    /// returns nil with a human-readable error string.
    public let ingestAttachmentFile: @Sendable (String) async -> (attachment: Attachment?, error: String?)
    /// Mints an `Attachment` from bytes already in memory (`data`, `filename`, `mimeType`),
    /// persists + registers it, and returns it. Used by `web_fetch` when a fetched URL returns
    /// binary content (image / PDF) downloaded into memory rather than read from a path.
    /// Mirrors `ingestAttachmentFile` but for in-hand bytes. Returns the new `Attachment` on
    /// success; on failure returns nil with a human-readable error string.
    public let ingestAttachmentData: @Sendable (_ data: Data, _ filename: String, _ mimeType: String) async -> (attachment: Attachment?, error: String?)
    /// Synchronous resolver for the on-disk URL of an attachment by `(id, filename)`.
    /// Used by sync-only paths in `AgentActor` (e.g. `drainPendingMessages`) to produce
    /// `file://` markdown links without an actor hop. Returns nil when no per-session
    /// path is wired (tests, in-memory contexts). The URL is purely informational —
    /// callers MUST NOT assume the file exists; bytes still go through the registry.
    public let attachmentURLProvider: @Sendable (UUID, String) -> URL?
    /// Stages attachments into the calling agent's next user turn. The runtime drains
    /// these into the assembled LLM message — image attachments become content blocks at
    /// the requested detail tier; non-image attachments become markdown reference lines.
    /// Used by the `attach_file` tool so an agent can pull a previously-known
    /// attachment into its visual context on demand. The string parameter is the
    /// detail tier ("thumbnail" / "standard" / "full"); unknown values fall back to
    /// "standard".
    public let stageAttachmentsForNextTurn: @Sendable ([Attachment], String) async -> Void
    /// The current task's persistent evidence directory, when one exists. Files the worker writes
    /// here are auto-ingested as attachments (`FileWriteTool`), so evidence artifacts become
    /// clickable references instead of untracked files in the user's project. Nil for agents/tasks
    /// without a workspace (Smith, tests).
    public let taskEvidenceDirectory: URL?
    /// The current task's ephemeral scratch directory, when one exists. The worker may write
    /// throwaway intermediates here. Like `taskEvidenceDirectory`, this is a sanctioned app-created
    /// location, so `FileWriteTool` permits writes here even though it sits under the OS temp tree
    /// (`/var/folders/…`) that writes are otherwise blocked from.
    public let taskTemporaryDirectory: URL?
    /// Where this agent's oversized tool results are saved, and where `read_tool_output` reads them
    /// back from. The cap and the tool both go through this one store, so a handle the agent was
    /// given always resolves — and only ever inside this owner's folder.
    let spilledToolOutputs: SpilledToolOutputStore
    /// Per-message aggregate attachment cap in bytes. Tool resolvers sum
    /// `Attachment.byteCount` across the resolved set and reject when the total exceeds
    /// this cap. Sourced from `OrchestrationRuntime.maxAttachmentBytesPerMessage`, which
    /// the app layer drives from `SharedAppState.maxAttachmentBytesPerMessage`. The
    /// tool-side check is independent of the per-file cap enforced by the registry's
    /// `ingestFile`.
    public let maxAttachmentBytesPerMessage: @Sendable () async -> Int
    /// Invoked when a backend rejects a request because the configured output-token cap
    /// exceeds the model's true maximum, reporting that maximum as `(providerID, modelID,
    /// limit)`. The app layer persists it as a catalog override so future provider builds
    /// clamp to it (and the Settings UI reflects the corrected limit). No-op by default.
    public let onLearnedModelOutputLimit: @Sendable (_ providerID: String, _ modelID: String, _ limit: Int) -> Void

    init(
        agentID: UUID,
        agentRole: AgentRole,
        channel: MessageChannel,
        taskStore: TaskStore,
        currentConfiguration: ModelConfiguration? = nil,
        currentProviderType: String? = nil,
        spawnBrown: @escaping @Sendable (AgentTask) async -> UUID?,
        terminateAgent: @escaping @Sendable (UUID, UUID) async -> Bool,
        stopWorker: (@Sendable (UUID, UUID) async -> Bool)? = nil,
        abort: @escaping @Sendable (String, AgentRole?) async -> Void,
        agentRoleForID: @escaping @Sendable (UUID) async -> AgentRole?,
        agentIDForRole: @escaping @Sendable (AgentRole) async -> UUID? = { _ in nil },
        workerIDForTask: @escaping @Sendable (UUID) async -> UUID? = { _ in nil },
        onSelfTerminate: @escaping @Sendable () async -> Void = {},
        beginTaskValidation: @escaping @Sendable (UUID) async -> Void = { _ in },
        reportPreconditionUnmet: @escaping @Sendable (UUID, String) async -> PreconditionReportOutcome = { _, _ in
            .refused("Precondition reports aren't available in this context.")
        },
        // Unlike the trackers below, an unwired composer does NOT `assertionFailure`: nil is a
        // meaningful answer here, and `rebuildContextFromTask` already reports it as a channel
        // error and falls back to pruning the agent's own history. Aborting the process would
        // be a harsher response than the condition warrants, and the diagnostic is already loud.
        composeTaskBriefing: @escaping @Sendable (UUID) async -> String? = { _ in nil },
        workerCapacity: @escaping @Sendable () async -> Int = { 1 },
        tasksWithQueuedStart: @escaping @Sendable () async -> Set<UUID> = { [] },
        isAgentCurrent: @escaping @Sendable () async -> Bool = { true },
        onProcessingStateChange: @escaping @Sendable (Bool) -> Void = { _ in },
        onSecurityAgentProcessingStateChange: @escaping @Sendable (Bool) -> Void = { _ in },
        onToolExecutionStateChange: @escaping @Sendable (String, Bool) -> Void = { _, _ in },
        scheduleWake: @escaping @Sendable (WakeRequest) async -> ScheduleWakeOutcome = { _ in .error("Scheduling not configured.") },
        listScheduledWakes: @escaping @Sendable () async -> [ScheduledWake] = { [] },
        cancelScheduledWake: @escaping @Sendable (UUID) async -> Bool = { _ in false },
        reportInboundUserMessage: @escaping @Sendable (InboundUserMessageReport) async -> ToolExecutionResult = { _ in .failure("Inbound message reporting is not configured.") },
        respondToUserAcceptance: @escaping @Sendable (UUID, Bool, String?) async -> ToolExecutionResult = { _, _, _ in .failure("User-acceptance resolution is not configured.") },
        restartForNewTask: @escaping @Sendable (UUID, String?) async -> Void = { _, _ in },
        startChildTask: @escaping @Sendable (UUID) async -> Void = { _ in },
        setWaitingOnChildTasks: @escaping @Sendable (Bool) async -> Void = { _ in },
        maxChildTasksPerTask: @escaping @Sendable () async -> Int? = { nil },
        automaticallyResumingChildTaskIDs: @escaping @Sendable () async -> Set<UUID>? = { nil },
        scopesToolSetOnTaskStart: @escaping @Sendable () async -> Bool = { OrchestrationSettings.builtIn.scopeToolSetOnTaskStart },
        reportProviderUnavailable: @escaping @Sendable (ProviderOutage) async -> ProviderOutageHandling = { _ in .noTaskHeld },
        workerProviderOutage: @escaping @Sendable () async -> ProviderOutage? = { nil },
        currentResumingTaskID: UUID? = nil,
        memoryStore: MemoryStore,
        reconcileMemory: @escaping @Sendable (MemoryReconciliationRequest) async -> MemoryReconciliation = { _ in
            .unavailable(errorDescription: "no memory reconciler is configured")
        },
        extractWebContent: @escaping @Sendable (String, String) async -> String? = { _, _ in nil },
        autoAdvanceEnabled: @escaping @Sendable () async -> Bool = { true },
        retrieveContext: @escaping @Sendable (RetrievalSource, String) async -> SemanticSearchResults = { _, _ in SemanticSearchResults(memories: [], taskSummaries: []) },
        // Unwired (no runtime): the point reads as switched off, so nothing is retrieved and the
        // worker's disabled branch says so.
        lookUpWorkerToolMemories: @escaping @Sendable (String) async -> WorkerToolMemoryLookup = { _ in .settingOff },
        // Unwired (no runtime, so no worker that can be torn down): nothing to deliver to and nothing
        // that can fail; the help row posted to the channel is the only record.
        deliverTaskBriefing: @escaping @Sendable (UUID, UUID, String) async -> Bool = { _, _, _ in true },
        recordFileRead: @escaping @Sendable (String) -> Void = { _ in },
        hasFileBeenRead: @escaping @Sendable (String) -> Bool = { _ in false },
        // Every production code path wires these through to the shared ToolExecutionTracker.
        // A missing wiring is a programming error — `assertionFailure` surfaces it loudly in
        // debug/tests, but a release build degrades (the boolean queries return `false`, the
        // neutral "outcome not yet recorded" state) rather than crashing.
        setToolExecutionStatus: @escaping @Sendable (String, Bool) async -> Void = { _, _ in
            assertionFailure("ToolContext.setToolExecutionStatus was not configured — wire it through to a ToolExecutionTracker.")
        },
        hasToolSucceeded: @escaping @Sendable (String) async -> Bool = { _ in
            assertionFailure("ToolContext.hasToolSucceeded was not configured — wire it through to a ToolExecutionTracker.")
            return false
        },
        hasToolFailed: @escaping @Sendable (String) async -> Bool = { _ in
            assertionFailure("ToolContext.hasToolFailed was not configured — wire it through to a ToolExecutionTracker.")
            return false
        },
        resolveAttachments: @escaping @Sendable ([String]) async -> (resolved: [Attachment], rejected: [String]) = { _ in ([], []) },
        ingestAttachmentFile: @escaping @Sendable (String) async -> (attachment: Attachment?, error: String?) = { _ in
            (nil, "ToolContext.ingestAttachmentFile was not configured.")
        },
        ingestAttachmentData: @escaping @Sendable (Data, String, String) async -> (attachment: Attachment?, error: String?) = { _, _, _ in
            (nil, "ToolContext.ingestAttachmentData was not configured.")
        },
        attachmentURLProvider: @escaping @Sendable (UUID, String) -> URL? = { _, _ in nil },
        stageAttachmentsForNextTurn: @escaping @Sendable ([Attachment], String) async -> Void = { _, _ in },
        taskEvidenceDirectory: URL? = nil,
        taskTemporaryDirectory: URL? = nil,
        // Nil means the agent is bound to no task, so it owns its saved output itself.
        spilledToolOutputs: SpilledToolOutputStore? = nil,
        maxAttachmentBytesPerMessage: @escaping @Sendable () async -> Int = { 50 * 1024 * 1024 },
        onLearnedModelOutputLimit: @escaping @Sendable (String, String, Int) -> Void = { _, _, _ in }
    ) {
        self.agentID = agentID
        self.agentRole = agentRole
        self.channel = channel
        self.taskStore = taskStore
        self.currentConfiguration = currentConfiguration
        self.currentProviderType = currentProviderType
        self.spawnBrown = spawnBrown
        self.terminateAgent = terminateAgent
        self.stopWorker = stopWorker ?? terminateAgent
        self.abort = abort
        self.agentRoleForID = agentRoleForID
        self.agentIDForRole = agentIDForRole
        self.workerIDForTask = workerIDForTask
        self.onSelfTerminate = onSelfTerminate
        self.beginTaskValidation = beginTaskValidation
        self.reportPreconditionUnmet = reportPreconditionUnmet
        self.composeTaskBriefing = composeTaskBriefing
        self.workerCapacity = workerCapacity
        self.tasksWithQueuedStart = tasksWithQueuedStart
        self.isAgentCurrent = isAgentCurrent
        self.onProcessingStateChange = onProcessingStateChange
        self.onSecurityAgentProcessingStateChange = onSecurityAgentProcessingStateChange
        self.onToolExecutionStateChange = onToolExecutionStateChange
        self.scheduleWake = scheduleWake
        self.listScheduledWakes = listScheduledWakes
        self.cancelScheduledWake = cancelScheduledWake
        self.reportInboundUserMessage = reportInboundUserMessage
        self.respondToUserAcceptance = respondToUserAcceptance
        self.restartForNewTask = restartForNewTask
        self.startChildTask = startChildTask
        self.setWaitingOnChildTasks = setWaitingOnChildTasks
        self.maxChildTasksPerTask = maxChildTasksPerTask
        self.automaticallyResumingChildTaskIDs = automaticallyResumingChildTaskIDs
        self.scopesToolSetOnTaskStart = scopesToolSetOnTaskStart
        self.reportProviderUnavailable = reportProviderUnavailable
        self.workerProviderOutage = workerProviderOutage
        self.currentResumingTaskID = currentResumingTaskID
        self.memoryStore = memoryStore
        self.reconcileMemory = reconcileMemory
        self.extractWebContent = extractWebContent
        self.autoAdvanceEnabled = autoAdvanceEnabled
        self.retrieveContext = retrieveContext
        self.lookUpWorkerToolMemories = lookUpWorkerToolMemories
        self.deliverTaskBriefing = deliverTaskBriefing
        self.recordFileRead = recordFileRead
        self.hasFileBeenRead = hasFileBeenRead
        self.setToolExecutionStatus = setToolExecutionStatus
        self.hasToolSucceeded = hasToolSucceeded
        self.hasToolFailed = hasToolFailed
        self.resolveAttachments = resolveAttachments
        self.ingestAttachmentFile = ingestAttachmentFile
        self.ingestAttachmentData = ingestAttachmentData
        self.attachmentURLProvider = attachmentURLProvider
        self.stageAttachmentsForNextTurn = stageAttachmentsForNextTurn
        self.taskEvidenceDirectory = taskEvidenceDirectory
        self.taskTemporaryDirectory = taskTemporaryDirectory
        self.spilledToolOutputs = spilledToolOutputs ?? .forAgent(agentID)
        self.maxAttachmentBytesPerMessage = maxAttachmentBytesPerMessage
        self.onLearnedModelOutputLimit = onLearnedModelOutputLimit
    }

    /// Posts a message to the channel, auto-stamping it with the owning agent's
    /// context: `taskID` (looked up via `taskStore.taskForAgent`), `providerID`,
    /// `modelID`, and `configuration` (from `currentConfiguration`). `sessionID`
    /// is filled in by `MessageChannel.post` itself. Fields already set on the
    /// incoming message are left alone — callers can override any stamp by
    /// pre-populating the field.
    ///
    /// Prefer this over `channel.post(...)` directly whenever a `ToolContext`
    /// is in scope so that every ChannelMessage carries full provenance.
    public func post(_ message: ChannelMessage) async {
        var stamped = message
        // Brown is bound to one task, so its messages carry that task's id. Smith is not — and
        // with several tasks running concurrently there is no single "current" task to attribute
        // a Smith message to, so Smith's channel messages are left un-task-stamped. A worker's
        // stamp is load-bearing: `OrchestrationRuntime.buildBrownActivityDigest` attributes each
        // task's activity by it, for Smith's digest and a coordinator's. This is why
        // `TaskStore.currentActiveTask()` was retired.
        if stamped.taskID == nil, agentRole != .smith {
            stamped.taskID = await taskStore.taskForAgent(agentID: agentID)?.id
        }
        if stamped.providerID == nil {
            stamped.providerID = currentConfiguration?.providerID
        }
        if stamped.modelID == nil {
            stamped.modelID = currentConfiguration?.model
        }
        if stamped.configuration == nil {
            stamped.configuration = currentConfiguration
        }
        await channel.post(stamped)
    }
}
