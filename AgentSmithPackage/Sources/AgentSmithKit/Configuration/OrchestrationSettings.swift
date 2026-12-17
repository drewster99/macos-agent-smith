import Foundation

// MARK: - Retrieval toggle (one memory/prior-task switch pair)

/// The memory + prior-task retrieval switch pair for a single retrieval point. The two corpora are
/// gated independently because they carry different cost and different value: a prior-task search
/// needs its own query embedding *and* a second corpus scan, so it is affordable to leave off at a
/// point where a memory-only lookup is still worthwhile.
public struct RetrievalToggle: Codable, Sendable, Equatable {
    /// Whether to inject relevant semantic memories at this point.
    public var memory: Bool
    /// Whether to inject relevant prior-task summaries at this point.
    public var task: Bool

    public init(memory: Bool, task: Bool) {
        self.memory = memory
        self.task = task
    }
}

/// The sparse override of a ``RetrievalToggle``. `nil` on either axis means "inherit whatever the
/// lower layer resolved for that axis."
public struct RetrievalToggleOverride: Codable, Sendable, Equatable {
    public var memory: Bool?
    public var task: Bool?

    public init(memory: Bool? = nil, task: Bool? = nil) {
        self.memory = memory
        self.task = task
    }

    /// Whether nothing is overridden — both axes inherit. An empty override should not be persisted.
    public var isEmpty: Bool { memory == nil && task == nil }
}

extension RetrievalToggle {
    /// The effective toggle = this resolved pair with `override`'s set axes overlaid.
    public func applying(_ override: RetrievalToggleOverride) -> RetrievalToggle {
        RetrievalToggle(memory: override.memory ?? memory, task: override.task ?? task)
    }
}

// MARK: - Retrieval settings (all six points)

/// Memory / prior-task retrieval, per point in the orchestration where a lookup can run. Each point
/// is its own ``RetrievalToggle``; the injection SITE and cost differ per point (see the individual
/// doc comments) but the switch shape is uniform so the UI can render them as one grid.
public struct RetrievalSettings: Codable, Sendable, Equatable {
    /// When a new task is created or started (memory + prior-task briefing context).
    public var newTask: RetrievalToggle
    /// On every user message to Smith.
    public var userMessage: RetrievalToggle
    /// Before a validator judges a criterion. Injecting memories here makes a verdict depend on the
    /// live memory corpus, which the validator audit hash does NOT cover — hence the conservative
    /// default (see ``OrchestrationSettings/builtIn``).
    public var beforeValidatorReview: RetrievalToggle
    /// Before the Security Agent scopes the tool set on task start.
    public var beforeSecurityScoping: RetrievalToggle
    /// Before the Security Agent reviews an individual tool call. This point runs on EVERY tool call
    /// in the system, on a query dominated by the task description, so its cost is the highest of the six — a
    /// query embedding + corpus scan per reviewed call.
    public var beforeSecurityToolReview: RetrievalToggle
    /// After a worker's tool call executes: memories hit by the call (tool name + arguments) and, for
    /// an error result, by the error, carried on that result (`WorkerToolMemoryRetrieval`). Runs once
    /// or twice per executed worker call, on a short call-only query (~55 ms, measured 2026-12-12), so
    /// it is far cheaper than the security review's description-dominated query.
    public var beforeWorkerToolResult: RetrievalToggle

    public init(
        newTask: RetrievalToggle,
        userMessage: RetrievalToggle,
        beforeValidatorReview: RetrievalToggle,
        beforeSecurityScoping: RetrievalToggle,
        beforeSecurityToolReview: RetrievalToggle,
        beforeWorkerToolResult: RetrievalToggle
    ) {
        self.newTask = newTask
        self.userMessage = userMessage
        self.beforeValidatorReview = beforeValidatorReview
        self.beforeSecurityScoping = beforeSecurityScoping
        self.beforeSecurityToolReview = beforeSecurityToolReview
        self.beforeWorkerToolResult = beforeWorkerToolResult
    }

    /// Explicit decoding so a settings file written before a retrieval point existed still loads: a
    /// missing point resolves to its documented shipped default (``OrchestrationSettings/builtIn``),
    /// never a decode failure that would discard the whole file. Encoding stays synthesized.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let shipped = OrchestrationSettings.builtIn.retrieval
        newTask = try container.decodeIfPresent(RetrievalToggle.self, forKey: .newTask) ?? shipped.newTask
        userMessage = try container.decodeIfPresent(RetrievalToggle.self, forKey: .userMessage) ?? shipped.userMessage
        beforeValidatorReview = try container.decodeIfPresent(RetrievalToggle.self, forKey: .beforeValidatorReview)
            ?? shipped.beforeValidatorReview
        beforeSecurityScoping = try container.decodeIfPresent(RetrievalToggle.self, forKey: .beforeSecurityScoping)
            ?? shipped.beforeSecurityScoping
        beforeSecurityToolReview = try container.decodeIfPresent(RetrievalToggle.self, forKey: .beforeSecurityToolReview)
            ?? shipped.beforeSecurityToolReview
        beforeWorkerToolResult = try container.decodeIfPresent(RetrievalToggle.self, forKey: .beforeWorkerToolResult)
            ?? shipped.beforeWorkerToolResult
    }
}

/// The sparse override of ``RetrievalSettings``. A `nil` point (or a point whose override is empty)
/// inherits the lower layer entirely.
public struct RetrievalSettingsOverride: Codable, Sendable, Equatable {
    public var newTask: RetrievalToggleOverride
    public var userMessage: RetrievalToggleOverride
    public var beforeValidatorReview: RetrievalToggleOverride
    public var beforeSecurityScoping: RetrievalToggleOverride
    public var beforeSecurityToolReview: RetrievalToggleOverride
    public var beforeWorkerToolResult: RetrievalToggleOverride

    public init(
        newTask: RetrievalToggleOverride = .init(),
        userMessage: RetrievalToggleOverride = .init(),
        beforeValidatorReview: RetrievalToggleOverride = .init(),
        beforeSecurityScoping: RetrievalToggleOverride = .init(),
        beforeSecurityToolReview: RetrievalToggleOverride = .init(),
        beforeWorkerToolResult: RetrievalToggleOverride = .init()
    ) {
        self.newTask = newTask
        self.userMessage = userMessage
        self.beforeValidatorReview = beforeValidatorReview
        self.beforeSecurityScoping = beforeSecurityScoping
        self.beforeSecurityToolReview = beforeSecurityToolReview
        self.beforeWorkerToolResult = beforeWorkerToolResult
    }

    public var isEmpty: Bool {
        newTask.isEmpty && userMessage.isEmpty && beforeValidatorReview.isEmpty
            && beforeSecurityScoping.isEmpty && beforeSecurityToolReview.isEmpty
            && beforeWorkerToolResult.isEmpty
    }

    /// Explicit decoding: an override written before a retrieval point existed has no key for it,
    /// and an absent point means INHERIT (an empty point override), never a decode failure.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        newTask = try container.decodeIfPresent(RetrievalToggleOverride.self, forKey: .newTask) ?? .init()
        userMessage = try container.decodeIfPresent(RetrievalToggleOverride.self, forKey: .userMessage) ?? .init()
        beforeValidatorReview = try container.decodeIfPresent(RetrievalToggleOverride.self, forKey: .beforeValidatorReview) ?? .init()
        beforeSecurityScoping = try container.decodeIfPresent(RetrievalToggleOverride.self, forKey: .beforeSecurityScoping) ?? .init()
        beforeSecurityToolReview = try container.decodeIfPresent(RetrievalToggleOverride.self, forKey: .beforeSecurityToolReview) ?? .init()
        beforeWorkerToolResult = try container.decodeIfPresent(RetrievalToggleOverride.self, forKey: .beforeWorkerToolResult) ?? .init()
    }
}

extension RetrievalSettings {
    public func applying(_ override: RetrievalSettingsOverride) -> RetrievalSettings {
        RetrievalSettings(
            newTask: newTask.applying(override.newTask),
            userMessage: userMessage.applying(override.userMessage),
            beforeValidatorReview: beforeValidatorReview.applying(override.beforeValidatorReview),
            beforeSecurityScoping: beforeSecurityScoping.applying(override.beforeSecurityScoping),
            beforeSecurityToolReview: beforeSecurityToolReview.applying(override.beforeSecurityToolReview),
            beforeWorkerToolResult: beforeWorkerToolResult.applying(override.beforeWorkerToolResult)
        )
    }

    /// The toggle governing retrieval at `source`.
    public func toggle(for source: RetrievalSource) -> RetrievalToggle {
        switch source {
        case .newTask: return newTask
        case .smithUserMessage: return userMessage
        case .validatorReview: return beforeValidatorReview
        case .securityScoping: return beforeSecurityScoping
        case .securityToolReview: return beforeSecurityToolReview
        case .workerToolResult: return beforeWorkerToolResult
        }
    }
}

/// The point in orchestration at which a retrieval runs. The `rawValue` is the provenance string
/// recorded on the memory query (kept identical to the pre-unification `source:` strings so query
/// logs stay continuous), and it selects the per-point ``RetrievalToggle``. One call shape at every
/// point — only the source (and thus the resolved limits) differs.
public enum RetrievalSource: String, Sendable, CaseIterable {
    case newTask = "task-context"
    case smithUserMessage = "auto-context"
    case validatorReview = "validator-review"
    case securityScoping = "security-scoping"
    case securityToolReview = "security-tool-review"
    case workerToolResult = "worker-tool-result"
}

// MARK: - Coordinator digest interval

/// How often a coordinating worker parked on `wait_for_child_tasks` is sent a digest of its unfinished
/// child tasks' activity (user decision 2026-12-11: "like Smith's digest, default every 15 minutes").
///
/// OFF is its own case rather than a nil or a zero: in an override `nil` already means "inherit", so
/// OFF must be a value a layer can set. On disk it is the string `"off"` or a whole number of minutes.
public enum CoordinatorDigestInterval: Sendable, Equatable, Codable {
    /// No digest: a parked coordinator wakes only on its children's notes and updates.
    case off
    /// A digest after this many minutes without a wake (``allowedMinutes``).
    case minutes(Int)

    /// The shipped default interval.
    public static let defaultMinutes = 15
    /// The interval a layer may set. Below a minute the digest would be the polling it replaces;
    /// above four hours a stuck child holds a worker slot for most of a working day unreported.
    public static let allowedMinutes = 1...240
    /// The on-disk spelling of ``off``.
    static let offWireValue = "off"

    /// The interval in seconds, or nil when OFF.
    public var seconds: TimeInterval? {
        switch self {
        case .off: return nil
        case .minutes(let minutes): return TimeInterval(minutes) * 60
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let minutes: Int
        do {
            minutes = try container.decode(Int.self)
        } catch DecodingError.typeMismatch {
            let word = try container.decode(String.self)
            guard word == Self.offWireValue else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "coordinator digest interval must be a number of minutes or \"\(Self.offWireValue)\", not \"\(word)\"")
            }
            self = .off
            return
        }
        guard Self.allowedMinutes.contains(minutes) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "coordinator digest interval \(minutes) is outside \(Self.allowedMinutes) minutes")
        }
        self = .minutes(minutes)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .off: try container.encode(Self.offWireValue)
        case .minutes(let minutes): try container.encode(minutes)
        }
    }
}

// MARK: - Orchestration settings (the resolved value)

/// The complete, resolved set of orchestration behavior switches — the sibling of a resolved
/// ``ModelConfiguration``. This is BOTH the shape of the shipped/downloaded defaults and the shape
/// the engine reads at each chokepoint. It is never persisted as a user override directly; the user
/// layers (app-wide, per-session) are sparse ``OrchestrationSettingsOverride`` deltas resolved onto
/// a baseline via ``applying(_:)``.
///
/// Every switch defaults ON in ``builtIn`` (retrieval points carry their per-point historical
/// defaults). "OFF" never removes a call from the system — the subsystem is still invoked and reads
/// its resolved switch, then takes its disabled branch and reports that it did so. See the per-field
/// doc comments and the OFF-behavior chokepoints for what each disabled branch does.
public struct OrchestrationSettings: Codable, Sendable, Equatable {

    // Task auto-run

    /// Auto-start the next pending task after one completes. OFF → completion does not auto-advance;
    /// the user starts the next task manually.
    public var autoRunNextTask: Bool
    /// Resume interrupted tasks on launch. OFF → an interrupted task stays stopped until a manual run.
    public var autoRunInterruptedTasks: Bool

    // Summarizer

    /// Summarize completed/failed tasks (feeds prior-task semantic search). OFF → the summarizer
    /// returns nothing and no summary entry is written.
    public var summarizeCompletedTasks: Bool
    /// Use the summarizer to compact Smith's context at task boundaries. OFF → the LLM compaction is
    /// skipped; the deterministic run-loop prune remains the reduction mechanism.
    public var summarizeForContextCompaction: Bool

    // Memory & task search

    public var retrieval: RetrievalSettings

    // Validator

    /// Run acceptance-validation on task completion. OFF → the task completes WITHOUT its criteria
    /// being judged, flagged as completed-without-validation.
    public var enableTaskCompletionValidators: Bool

    // Security Agent

    /// Scope the worker's tool set on task start. OFF → the worker gets the full candidate tool set
    /// (the full set is still persisted as the task's approved tools).
    public var scopeToolSetOnTaskStart: Bool
    /// Review Smith's tool calls. OFF → Smith's calls auto-approve, still recorded/posted as
    /// review-disabled rather than as a genuine verdict.
    public var reviewSmithToolCalls: Bool
    /// Review Brown's tool calls. OFF → as above, for the worker's calls.
    public var reviewBrownToolCalls: Bool
    /// Review validator evidence-tool calls. OFF → as above, for the read-only evidence reads.
    public var reviewValidatorToolCalls: Bool

    // Coordinator tasks

    /// How often a coordinator parked on `wait_for_child_tasks` gets a child-activity digest. OFF →
    /// the worker's digest check takes its disabled branch (logged once per wait) and the coordinator
    /// wakes only on its children's notes and updates.
    public var coordinatorDigestInterval: CoordinatorDigestInterval

    public init(
        autoRunNextTask: Bool,
        autoRunInterruptedTasks: Bool,
        summarizeCompletedTasks: Bool,
        summarizeForContextCompaction: Bool,
        retrieval: RetrievalSettings,
        enableTaskCompletionValidators: Bool,
        scopeToolSetOnTaskStart: Bool,
        reviewSmithToolCalls: Bool,
        reviewBrownToolCalls: Bool,
        reviewValidatorToolCalls: Bool,
        coordinatorDigestInterval: CoordinatorDigestInterval
    ) {
        self.autoRunNextTask = autoRunNextTask
        self.autoRunInterruptedTasks = autoRunInterruptedTasks
        self.summarizeCompletedTasks = summarizeCompletedTasks
        self.summarizeForContextCompaction = summarizeForContextCompaction
        self.retrieval = retrieval
        self.enableTaskCompletionValidators = enableTaskCompletionValidators
        self.scopeToolSetOnTaskStart = scopeToolSetOnTaskStart
        self.reviewSmithToolCalls = reviewSmithToolCalls
        self.reviewBrownToolCalls = reviewBrownToolCalls
        self.reviewValidatorToolCalls = reviewValidatorToolCalls
        self.coordinatorDigestInterval = coordinatorDigestInterval
    }

    /// Explicit decoding so a COMPLETE settings file (the shipped or downloaded defaults) written
    /// before a field existed still loads: each missing field resolves to its documented shipped
    /// default in ``builtIn``, never a decode failure that would discard the whole file. A present
    /// but malformed field still throws. Encoding stays synthesized.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let shipped = Self.builtIn
        autoRunNextTask = try container.decodeIfPresent(Bool.self, forKey: .autoRunNextTask) ?? shipped.autoRunNextTask
        autoRunInterruptedTasks = try container.decodeIfPresent(Bool.self, forKey: .autoRunInterruptedTasks)
            ?? shipped.autoRunInterruptedTasks
        summarizeCompletedTasks = try container.decodeIfPresent(Bool.self, forKey: .summarizeCompletedTasks)
            ?? shipped.summarizeCompletedTasks
        summarizeForContextCompaction = try container.decodeIfPresent(Bool.self, forKey: .summarizeForContextCompaction)
            ?? shipped.summarizeForContextCompaction
        retrieval = try container.decodeIfPresent(RetrievalSettings.self, forKey: .retrieval) ?? shipped.retrieval
        enableTaskCompletionValidators = try container.decodeIfPresent(Bool.self, forKey: .enableTaskCompletionValidators)
            ?? shipped.enableTaskCompletionValidators
        scopeToolSetOnTaskStart = try container.decodeIfPresent(Bool.self, forKey: .scopeToolSetOnTaskStart)
            ?? shipped.scopeToolSetOnTaskStart
        reviewSmithToolCalls = try container.decodeIfPresent(Bool.self, forKey: .reviewSmithToolCalls) ?? shipped.reviewSmithToolCalls
        reviewBrownToolCalls = try container.decodeIfPresent(Bool.self, forKey: .reviewBrownToolCalls) ?? shipped.reviewBrownToolCalls
        reviewValidatorToolCalls = try container.decodeIfPresent(Bool.self, forKey: .reviewValidatorToolCalls)
            ?? shipped.reviewValidatorToolCalls
        coordinatorDigestInterval = try container.decodeIfPresent(CoordinatorDigestInterval.self, forKey: .coordinatorDigestInterval)
            ?? shipped.coordinatorDigestInterval
    }

    /// Whether the Security Agent reviews tool calls from `role`. Fail-closed: any role not carrying
    /// its own switch (the Security Agent's own inline evidence tools, the Summarizer, which makes no
    /// tool calls) reviews by default, so a new emitter is reviewed until someone deliberately clears it.
    public func reviewsToolCalls(by role: AgentRole) -> Bool {
        switch role {
        case .smith: return reviewSmithToolCalls
        case .brown: return reviewBrownToolCalls
        case .validator: return reviewValidatorToolCalls
        case .securityAgent, .summarizer: return true
        }
    }

    /// The compile-time shipped defaults. Everything ON except the retrieval points, which carry
    /// their per-point historical defaults: new-task memory+task ON; user-message memory ON / task
    /// OFF; validator-review both OFF (memory OFF preserves validator determinism — its audit hash
    /// does not cover injected memories); security-scoping both OFF; security-tool-review memory ON /
    /// task OFF; worker-tool-result memory ON / task OFF (user decision 2026-12-11). The coordinator digest runs every ``CoordinatorDigestInterval/defaultMinutes``. This is
    /// the ultimate fallback when no shipped/downloaded defaults file loads.
    public static let builtIn = OrchestrationSettings(
        autoRunNextTask: true,
        autoRunInterruptedTasks: true,
        summarizeCompletedTasks: true,
        summarizeForContextCompaction: true,
        retrieval: RetrievalSettings(
            newTask: RetrievalToggle(memory: true, task: true),
            userMessage: RetrievalToggle(memory: true, task: false),
            beforeValidatorReview: RetrievalToggle(memory: false, task: false),
            beforeSecurityScoping: RetrievalToggle(memory: false, task: false),
            beforeSecurityToolReview: RetrievalToggle(memory: true, task: false),
            beforeWorkerToolResult: RetrievalToggle(memory: true, task: false)
        ),
        enableTaskCompletionValidators: true,
        scopeToolSetOnTaskStart: true,
        reviewSmithToolCalls: true,
        reviewBrownToolCalls: true,
        reviewValidatorToolCalls: true,
        coordinatorDigestInterval: .minutes(CoordinatorDigestInterval.defaultMinutes)
    )
}

// MARK: - Orchestration settings override (a sparse user delta)

/// A sparse per-layer override of ``OrchestrationSettings`` — the app-wide user layer and the
/// per-session layer are both this type. Every field is optional: `nil` means "inherit the resolved
/// value from the layer below." Empty overrides are not persisted (indistinguishable from absent).
public struct OrchestrationSettingsOverride: Codable, Sendable, Equatable {
    public var autoRunNextTask: Bool?
    public var autoRunInterruptedTasks: Bool?
    public var summarizeCompletedTasks: Bool?
    public var summarizeForContextCompaction: Bool?
    public var retrieval: RetrievalSettingsOverride
    public var enableTaskCompletionValidators: Bool?
    public var scopeToolSetOnTaskStart: Bool?
    public var reviewSmithToolCalls: Bool?
    public var reviewBrownToolCalls: Bool?
    public var reviewValidatorToolCalls: Bool?
    /// `nil` inherits; ``CoordinatorDigestInterval/off`` is an explicit OFF.
    public var coordinatorDigestInterval: CoordinatorDigestInterval?

    public init(
        autoRunNextTask: Bool? = nil,
        autoRunInterruptedTasks: Bool? = nil,
        summarizeCompletedTasks: Bool? = nil,
        summarizeForContextCompaction: Bool? = nil,
        retrieval: RetrievalSettingsOverride = .init(),
        enableTaskCompletionValidators: Bool? = nil,
        scopeToolSetOnTaskStart: Bool? = nil,
        reviewSmithToolCalls: Bool? = nil,
        reviewBrownToolCalls: Bool? = nil,
        reviewValidatorToolCalls: Bool? = nil,
        coordinatorDigestInterval: CoordinatorDigestInterval? = nil
    ) {
        self.autoRunNextTask = autoRunNextTask
        self.autoRunInterruptedTasks = autoRunInterruptedTasks
        self.summarizeCompletedTasks = summarizeCompletedTasks
        self.summarizeForContextCompaction = summarizeForContextCompaction
        self.retrieval = retrieval
        self.enableTaskCompletionValidators = enableTaskCompletionValidators
        self.scopeToolSetOnTaskStart = scopeToolSetOnTaskStart
        self.reviewSmithToolCalls = reviewSmithToolCalls
        self.reviewBrownToolCalls = reviewBrownToolCalls
        self.reviewValidatorToolCalls = reviewValidatorToolCalls
        self.coordinatorDigestInterval = coordinatorDigestInterval
    }

    /// Explicit decoding: an override written before a field existed has no key for it, and an
    /// absent field means INHERIT (`nil`, or an empty retrieval override), never a decode failure.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        autoRunNextTask = try container.decodeIfPresent(Bool.self, forKey: .autoRunNextTask)
        autoRunInterruptedTasks = try container.decodeIfPresent(Bool.self, forKey: .autoRunInterruptedTasks)
        summarizeCompletedTasks = try container.decodeIfPresent(Bool.self, forKey: .summarizeCompletedTasks)
        summarizeForContextCompaction = try container.decodeIfPresent(Bool.self, forKey: .summarizeForContextCompaction)
        retrieval = try container.decodeIfPresent(RetrievalSettingsOverride.self, forKey: .retrieval) ?? .init()
        enableTaskCompletionValidators = try container.decodeIfPresent(Bool.self, forKey: .enableTaskCompletionValidators)
        scopeToolSetOnTaskStart = try container.decodeIfPresent(Bool.self, forKey: .scopeToolSetOnTaskStart)
        reviewSmithToolCalls = try container.decodeIfPresent(Bool.self, forKey: .reviewSmithToolCalls)
        reviewBrownToolCalls = try container.decodeIfPresent(Bool.self, forKey: .reviewBrownToolCalls)
        reviewValidatorToolCalls = try container.decodeIfPresent(Bool.self, forKey: .reviewValidatorToolCalls)
        coordinatorDigestInterval = try container.decodeIfPresent(CoordinatorDigestInterval.self, forKey: .coordinatorDigestInterval)
    }

    /// Whether nothing is overridden — every field inherits. An empty override should not be persisted
    /// (the session sheet normalizes an empty one back to nil), so a field missing here is a setting
    /// whose override is silently thrown away.
    public var isEmpty: Bool {
        autoRunNextTask == nil && autoRunInterruptedTasks == nil
            && summarizeCompletedTasks == nil && summarizeForContextCompaction == nil
            && retrieval.isEmpty && enableTaskCompletionValidators == nil
            && scopeToolSetOnTaskStart == nil && reviewSmithToolCalls == nil
            && reviewBrownToolCalls == nil && reviewValidatorToolCalls == nil
            && coordinatorDigestInterval == nil
    }
}

extension OrchestrationSettings {
    /// The effective settings = this resolved baseline with `override`'s set fields overlaid. Pure and
    /// cheap — the four-layer chain is `shipped`→`downloaded`→`appWide`→`session`, each step a call to
    /// this on the layer below's result.
    public func applying(_ override: OrchestrationSettingsOverride) -> OrchestrationSettings {
        OrchestrationSettings(
            autoRunNextTask: override.autoRunNextTask ?? autoRunNextTask,
            autoRunInterruptedTasks: override.autoRunInterruptedTasks ?? autoRunInterruptedTasks,
            summarizeCompletedTasks: override.summarizeCompletedTasks ?? summarizeCompletedTasks,
            summarizeForContextCompaction: override.summarizeForContextCompaction ?? summarizeForContextCompaction,
            retrieval: retrieval.applying(override.retrieval),
            enableTaskCompletionValidators: override.enableTaskCompletionValidators ?? enableTaskCompletionValidators,
            scopeToolSetOnTaskStart: override.scopeToolSetOnTaskStart ?? scopeToolSetOnTaskStart,
            reviewSmithToolCalls: override.reviewSmithToolCalls ?? reviewSmithToolCalls,
            reviewBrownToolCalls: override.reviewBrownToolCalls ?? reviewBrownToolCalls,
            reviewValidatorToolCalls: override.reviewValidatorToolCalls ?? reviewValidatorToolCalls,
            coordinatorDigestInterval: override.coordinatorDigestInterval ?? coordinatorDigestInterval
        )
    }
}
