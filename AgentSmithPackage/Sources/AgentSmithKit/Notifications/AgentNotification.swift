import Foundation
import SwiftLLMKit

/// The deterministic dedup key for a notification occurrence. Derived from the producing
/// source's namespace plus the source-supplied idempotency key, so the SAME occurrence
/// re-posted after a crash yields the SAME id and the delivery ledger recognizes the duplicate.
/// A caller-minted random id would defeat that, so this is never random.
public struct NotificationID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let raw: String

    public init(namespace: String, key: String) {
        self.raw = "\(namespace)|\(key)"
    }

    /// Only for decoding / tests — prefer `init(namespace:key:)` so ids stay deterministic.
    public init(raw: String) {
        self.raw = raw
    }

    public var description: String { raw }
}

/// Which SUBSYSTEM produced a notification — for audit and route-back. This is NOT the semantic
/// source (`payload.data["source"]` carries "iMessage"/"Slack" for a `user_message`). The
/// `namespace` is what the id derivation uses; associated values are audit detail.
public enum TriggerSource: Sendable, Codable, Equatable {
    case timer(scheduleID: UUID, occurrence: Date)
    case inboundMessageObserver
    /// A task's status transition — its durable effects (`TaskEffectRecord`) are delivered through
    /// the broker. `statusRevision` names the transition within the task.
    case taskTransition(taskID: UUID, statusRevision: Int)
    /// One firing of a task watch (`TaskWatch`).
    case taskWatch(watchID: UUID, occurrence: Int)
    /// A task leaving the active list (archive, delete) — not a status transition.
    case taskLifecycle(taskID: UUID)
    /// One progress update a task's worker posted with `task_update` (`AgentTask.TaskUpdate.id`).
    case taskUpdate(taskID: UUID, updateID: UUID)
    /// One child-activity digest for a coordinating worker parked on `wait_for_child_tasks`
    /// (`CoordinatorDigestDelivery`): the coordinating task, the worker instance that parked, which
    /// of that worker's parks, and which interval of that park.
    case coordinatorDigest(taskID: UUID, agentInstanceID: UUID, parkGeneration: Int, window: Int)
    /// Forward-compat: a trigger written by a NEWER build decodes here rather than throwing.
    /// Sources are added freely, so an old build must tolerate an unrecognized trigger without
    /// bricking the decode of a whole persisted array — hence the custom `Codable` below, NOT the
    /// synthesized one (which throws on an unknown case).
    case unknown

    /// Stable id-namespace, insensitive to associated values. Two occurrences of the same timer
    /// differ only by their idempotency key, never by namespace.
    public var namespace: String {
        switch self {
        case .timer: return "timer"
        case .inboundMessageObserver: return "inbox"
        case .taskTransition: return "tasktransition"
        case .taskWatch: return "taskwatch"
        case .taskLifecycle: return "tasklifecycle"
        case .taskUpdate: return "taskupdate"
        case .coordinatorDigest: return "coordinatordigest"
        case .unknown: return "unknown"
        }
    }

    private enum Kind: String, Codable { case timer, inboundMessageObserver, taskTransition, taskWatch, taskLifecycle, taskUpdate, coordinatorDigest, unknown }
    private enum CodingKeys: String, CodingKey { case kind, scheduleID, occurrence, taskID, statusRevision, watchID, watchOccurrence, updateID, agentInstanceID, parkGeneration, window }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // An unrecognized (or absent) kind → `.unknown`, never a throw. A `try?` here is justified:
        // the alternative is a hard failure that discards every co-persisted notification.
        let kind = (try? container.decode(Kind.self, forKey: .kind)) ?? .unknown
        switch kind {
        case .timer:
            self = .timer(
                scheduleID: try container.decode(UUID.self, forKey: .scheduleID),
                occurrence: try container.decode(Date.self, forKey: .occurrence)
            )
        case .inboundMessageObserver:
            self = .inboundMessageObserver
        case .taskTransition:
            self = .taskTransition(
                taskID: try container.decode(UUID.self, forKey: .taskID),
                statusRevision: try container.decode(Int.self, forKey: .statusRevision)
            )
        case .taskWatch:
            self = .taskWatch(
                watchID: try container.decode(UUID.self, forKey: .watchID),
                occurrence: try container.decode(Int.self, forKey: .watchOccurrence)
            )
        case .taskLifecycle:
            self = .taskLifecycle(taskID: try container.decode(UUID.self, forKey: .taskID))
        case .taskUpdate:
            self = .taskUpdate(
                taskID: try container.decode(UUID.self, forKey: .taskID),
                updateID: try container.decode(UUID.self, forKey: .updateID)
            )
        case .coordinatorDigest:
            self = .coordinatorDigest(
                taskID: try container.decode(UUID.self, forKey: .taskID),
                agentInstanceID: try container.decode(UUID.self, forKey: .agentInstanceID),
                parkGeneration: try container.decode(Int.self, forKey: .parkGeneration),
                window: try container.decode(Int.self, forKey: .window)
            )
        case .unknown:
            self = .unknown
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .timer(let scheduleID, let occurrence):
            try container.encode(Kind.timer, forKey: .kind)
            try container.encode(scheduleID, forKey: .scheduleID)
            try container.encode(occurrence, forKey: .occurrence)
        case .inboundMessageObserver:
            try container.encode(Kind.inboundMessageObserver, forKey: .kind)
        case .taskTransition(let taskID, let statusRevision):
            try container.encode(Kind.taskTransition, forKey: .kind)
            try container.encode(taskID, forKey: .taskID)
            try container.encode(statusRevision, forKey: .statusRevision)
        case .taskWatch(let watchID, let occurrence):
            try container.encode(Kind.taskWatch, forKey: .kind)
            try container.encode(watchID, forKey: .watchID)
            try container.encode(occurrence, forKey: .watchOccurrence)
        case .taskLifecycle(let taskID):
            try container.encode(Kind.taskLifecycle, forKey: .kind)
            try container.encode(taskID, forKey: .taskID)
        case .taskUpdate(let taskID, let updateID):
            try container.encode(Kind.taskUpdate, forKey: .kind)
            try container.encode(taskID, forKey: .taskID)
            try container.encode(updateID, forKey: .updateID)
        case .coordinatorDigest(let taskID, let agentInstanceID, let parkGeneration, let window):
            try container.encode(Kind.coordinatorDigest, forKey: .kind)
            try container.encode(taskID, forKey: .taskID)
            try container.encode(agentInstanceID, forKey: .agentInstanceID)
            try container.encode(parkGeneration, forKey: .parkGeneration)
            try container.encode(window, forKey: .window)
        case .unknown:
            try container.encode(Kind.unknown, forKey: .kind)
        }
    }
}

/// A notification's routing target. Typed and CLOSED — the broker must resolve it exhaustively,
/// which is why it never lives inside the open `data`. `RecipientKind` is the target-registration
/// key (kind without the per-notification payload).
public enum Recipient: Sendable, Codable, Hashable {
    /// No conversation — handled mechanically by the runtime (only `.acted` outcomes carry this).
    case runtime
    /// The long-lived orchestrator.
    case smith
    /// Whichever worker (Brown) is running a task — a PULL recipient: its queue waits for the task's
    /// next worker when none is live. Today only a coordinator's notes about its child tasks
    /// (`KnownNotificationType.coordinatorBriefing`), its children's progress updates
    /// (`KnownNotificationType.childTaskUpdate`) and its child-activity digests
    /// (`KnownNotificationType.coordinatorDigest`).
    case taskWorker(taskID: UUID)
    /// An outward bridge (e.g. deliver back out to iMessage/Slack), named by target key.
    case external(String)

    public var kind: RecipientKind {
        switch self {
        case .runtime: return .runtime
        case .smith: return .smith
        case .taskWorker: return .taskWorker
        case .external(let name): return .external(name)
        }
    }
}

/// The registration key for a `RecipientTarget` — a recipient's kind without its per-notification
/// payload (a `.taskWorker` target handles every task's worker; the specific `taskID` rides on the
/// notification).
public enum RecipientKind: Sendable, Hashable {
    case runtime
    case smith
    case taskWorker
    case external(String)
}

/// The open, self-describing content of a notification. Stored and serialized as-is; decoded into a
/// typed struct only at the handler boundary. The broker/ledger never reach inside `data`.
public struct Payload: Sendable, Codable, Equatable {
    /// Stable CONTRACT identifier — e.g. "task_action", "user_message". Authored as identity,
    /// versioned, single-source. The broker's handler-registry key.
    public var type: String
    /// Schema version for `type`; default 1. Per-type `data` migrations key on this.
    public var version: Int
    /// Type-specific content, decoded by the registered handler. `AnyCodable` matches the tool-arg
    /// currency so producers/handlers speak the same value language everywhere.
    public var data: [String: AnyCodable]

    public init(type: String, version: Int = 1, data: [String: AnyCodable] = [:]) {
        self.type = type
        self.version = version
        self.data = data
    }
}

/// A notification: a typed envelope wrapping an open payload. The envelope's fields are everything
/// the delivery core must reason about (identity, routing, audit); only `payload` is open.
public struct AgentNotification: Sendable, Codable, Identifiable, Equatable {
    /// Deterministic per occurrence — the dedup key. Never in `data`.
    public let id: NotificationID
    public var triggerSource: TriggerSource
    public var recipient: Recipient
    /// ≤80 chars. Transcript / debug chrome ONLY. Never parsed for behavior.
    public var title: String
    public var createdAt: Date
    public var deliveredAt: Date?
    /// Undelivered past this → dropped (app was off; no longer relevant). Nil = never expires.
    public var expiresAt: Date?
    public var payload: Payload

    public init(
        id: NotificationID,
        triggerSource: TriggerSource,
        recipient: Recipient,
        title: String,
        createdAt: Date,
        deliveredAt: Date? = nil,
        expiresAt: Date? = nil,
        payload: Payload
    ) {
        self.id = id
        self.triggerSource = triggerSource
        self.recipient = recipient
        self.title = String(title.prefix(Self.maxTitleCharacters))
        self.createdAt = createdAt
        self.deliveredAt = deliveredAt
        self.expiresAt = expiresAt
        self.payload = payload
    }

    /// Display-title ceiling. Titles are chrome; over-long ones are truncated at construction.
    public static let maxTitleCharacters = 80
}
