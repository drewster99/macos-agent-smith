import Foundation

/// The notification `payload.type` strings this app itself produces. A FIRST-PARTY convenience
/// only — the broker keys handlers on a raw `String` and knows nothing about this enum, so a new
/// source can register a handler for a brand-new type without touching it.
///
/// Its two jobs: (1) typo-safe constants at our own `post` / `registerHandler` call sites instead
/// of scattered string literals; (2) backing the startup guard — iterate `allCases` and assert
/// every rawValue has a registered handler ("every first-party type is handled").
public enum KnownNotificationType: String, CaseIterable, Sendable {
    /// Mechanical task timer: run / pause / interrupt. Dispatch `.acted`, recipient `.runtime`.
    case taskAction = "task_action"
    /// Scheduled progress report on one task. Dispatch `.deliver`, recipient `.smith`.
    case taskSummary = "task_summary"
    /// Smith's self-directed timer (schedule_reminder). Dispatch `.deliver`, recipient `.smith`.
    case reminder
    /// Inbound external message observed by a worker. Dispatch `.deliver`, recipient `.smith`.
    case userMessage = "user_message"
    /// A task status change Smith is told about (`SmithTaskBriefing`). Dispatch `.deliver`,
    /// recipient `.smith`.
    case taskBriefing = "task_briefing"
    /// One firing of a task watch. `.acted` for `startTask` (recipient `.runtime`), `.deliver` for
    /// the notifying actions (recipient `.smith`, or `.external(macOSNotificationTarget)`).
    case taskWatch = "task_watch"
    /// A note for a coordinating worker about one of its child tasks (`CoordinatorTaskBriefing`):
    /// an outcome, a stall, or a departure. Dispatch `.deliver`, recipient `.taskWorker`.
    case coordinatorBriefing = "coordinator_briefing"
    /// A child task's `task_update` (`ChildTaskUpdateDelivery`). Dispatch `.deliver`, recipient
    /// `.taskWorker` (its coordinator's worker), or `.smith` when the coordinator stopped
    /// coordinating before reading it.
    case childTaskUpdate = "child_task_update"
    /// A periodic digest of a coordinator's unfinished child tasks' activity, for its worker parked on
    /// `wait_for_child_tasks` (`CoordinatorDigestDelivery`). Dispatch `.deliver`, recipient
    /// `.taskWorker`. Bound to the worker instance and park that asked for it: obsolete for any other,
    /// and discarded (never rerouted) when the coordinator stops coordinating.
    case coordinatorDigest = "coordinator_digest"
}
