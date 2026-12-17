import Foundation

/// What a worker is waiting on, as the runtime sees it when a digest is built. A waiting worker is
/// quiet for a reason, so a digest reports it as waiting rather than as possibly stuck.
public enum BrownActivityWait: Sendable, Equatable {
    /// Parked on `wait_for_child_tasks`, coordinating children of its own.
    case onChildTasks
    /// Sleeping before a retry of a model provider call (`ProviderWaitBoard`) — its own turn, or a
    /// Security Agent review of its call.
    case onModelProvider
}

/// One task a digest covers: the task as it is now, and what its worker is waiting on, if anything.
public struct BrownActivityDigestSubject: Sendable {
    public let task: AgentTask
    public let wait: BrownActivityWait?

    public init(task: AgentTask, wait: BrownActivityWait?) {
        self.task = task
        self.wait = wait
    }
}

/// Who a digest is for. The aggregation is the same; what is reported differs.
public enum BrownActivityDigestAudience: Sendable, Equatable {
    /// Smith's periodic digest of the tasks Smith supervises: only tasks with activity in the window
    /// are listed, and a digest with none is suppressed (a "0 tool calls" digest once woke Smith into
    /// a text-only loop).
    case smith
    /// A coordinating worker's digest of its unfinished child tasks. Every child is listed when the
    /// digest is sent; a running child with no activity in the window is reported as possibly stuck
    /// ONCE — `silentTasksAlreadyReported` are the children an earlier digest already reported, which
    /// are not reported again until they show activity.
    case coordinator(silentTasksAlreadyReported: Set<UUID>)
}

/// A built digest.
public struct BrownActivityDigest: Sendable, Equatable {
    /// The digest body, or nil when nothing new is reportable (no wake).
    public let text: String?
    /// The subjects reported as silent so far — by this digest or an earlier one — still silent and
    /// still in scope. A coordinator passes this back with its next request. Always empty for Smith.
    public let silentTasksReported: Set<UUID>
}

extension OrchestrationRuntime {
    /// The `securityDisposition` tags of a REFUSED call (UNSAFE or ABORT), from the one producer of
    /// those tags. A call blocked without a verdict (reviewer unavailable, review cancelled) is not
    /// a denial and is not counted.
    static let refusalDispositionTags: Set<String> = [
        SecurityDisposition(outcome: .refused(.unsafe)).channelTag,
        SecurityDisposition(outcome: .refused(.abort)).channelTag
    ]

    /// Smith's periodic digest of the tasks Smith supervises (`supervising`), from channel history
    /// since `since`. Returns nil when none of them did anything in the window, so the digest wake is
    /// suppressed. A thin entry point over `buildBrownActivityDigest`, the one digest builder.
    static func assembleBrownActivityDigest(
        channel: MessageChannel,
        since: Date,
        supervising tasks: [AgentTask],
        now: Date = Date()
    ) async -> String? {
        buildBrownActivityDigest(
            messages: await channel.allMessages(),
            since: since,
            now: now,
            subjects: tasks.map { BrownActivityDigestSubject(task: $0, wait: nil) },
            audience: .smith
        ).text
    }

    /// The one digest builder, for Smith and for a coordinating worker.
    ///
    /// Attribution is by each message's stamped `ChannelMessage.taskID`, set when it was posted —
    /// never by who is assigned now (`assigneeIDs` is current state and drives orphan detection) and
    /// never by title. A message with no task, or another task's, is not in the digest: one worker's
    /// activity can never be reported as another's, which is what mixed concurrent workers and
    /// child-task workers into one "Brown made N tool calls" line before.
    ///
    /// The window is `[since, …]`. "Last tool call" is the task's latest tool call anywhere in
    /// `messages` (the channel's retained history), not only in the window — a child quiet for the
    /// whole window still has a last call to report. Security Agent denials are counted only on the
    /// review row addressed to the worker (`attributedRole == .brown`): the Security Agent's own
    /// ABORT row is the same denial, and a validator's evidence review is stamped with the task too.
    static func buildBrownActivityDigest(
        messages: [ChannelMessage],
        since: Date,
        now: Date,
        subjects: [BrownActivityDigestSubject],
        audience: BrownActivityDigestAudience
    ) -> BrownActivityDigest {
        let scope = Set(subjects.map(\.task.id))
        var activity: [UUID: TaskActivity] = [:]
        for message in messages {
            guard let taskID = message.taskID, scope.contains(taskID) else { continue }
            activity[taskID, default: TaskActivity()].record(message, inWindow: message.timestamp >= since, audience: audience)
        }
        switch audience {
        case .smith:
            let sections = subjects.compactMap { subject -> String? in
                guard let taskActivity = activity[subject.task.id], taskActivity.hasActivityInWindow else { return nil }
                return smithSection(for: subject.task, activity: taskActivity)
            }
            return BrownActivityDigest(text: sections.isEmpty ? nil : sections.joined(separator: "\n\n"), silentTasksReported: [])
        case .coordinator(let alreadyReported):
            return coordinatorDigest(subjects: subjects, activity: activity, since: since, now: now, alreadyReported: alreadyReported)
        }
    }

    /// One task's activity, aggregated from its stamped messages.
    struct TaskActivity {
        var toolCallCount = 0
        var toolBuckets: [String: Int] = [:]
        var lastToolCallAt: Date?
        var updateCount = 0
        var lastUpdate: (text: String, at: Date)?
        var denials = 0
        var lastDenial: String?
        var messagesToSmith: [String] = []

        var hasActivityInWindow: Bool {
            toolCallCount > 0 || updateCount > 0 || denials > 0 || !messagesToSmith.isEmpty
        }

        mutating func record(_ message: ChannelMessage, inWindow: Bool, audience: BrownActivityDigestAudience) {
            if case .agent(let role) = message.sender, role == .brown {
                if message.kind == .toolRequest {
                    lastToolCallAt = message.timestamp
                    guard inWindow else { return }
                    toolCallCount += 1
                    if let name = message.toolName { toolBuckets[name, default: 0] += 1 }
                    return
                }
                guard inWindow else { return }
                if message.toolName != nil {
                    // A tool's output: the call was counted on its request.
                    return
                }
                if let kind = message.kind {
                    if kind == .taskUpdate, countsUpdate(message, for: audience) {
                        updateCount += 1
                        lastUpdate = (message.content, message.timestamp)
                    } else if kind == .taskComplete, audience == .smith {
                        messagesToSmith.append("task_complete: " + String(message.content.prefix(120)))
                    }
                } else if message.recipientID != nil, audience == .smith {
                    // A private Brown→Smith message other than the structured kinds above.
                    messagesToSmith.append(String(message.content.prefix(120)))
                }
                return
            }
            guard inWindow, message.attributedRole == .brown,
                  case .string(let tag)? = message.metadata?["securityDisposition"],
                  OrchestrationRuntime.refusalDispositionTags.contains(tag) else { return }
            denials += 1
            lastDenial = message.content
        }

        /// A coordinated child's update row is transcript-only: its coordinator receives the update
        /// through the broker, so Smith's digest does not relay it. The coordinator's digest counts it
        /// — it is that coordinator's child.
        private func countsUpdate(_ message: ChannelMessage, for audience: BrownActivityDigestAudience) -> Bool {
            switch audience {
            case .smith: return !message.isTranscriptOnly
            case .coordinator: return true
            }
        }

        var topTools: String? {
            guard !toolBuckets.isEmpty else { return nil }
            return toolBuckets
                .sorted { ($0.value, $1.key) > ($1.value, $0.key) }
                .prefix(5)
                .map { "\($0.key)×\($0.value)" }
                .joined(separator: ", ")
        }
    }

    private static func smithSection(for task: AgentTask, activity: TaskActivity) -> String {
        var lines = ["Task \"\(task.title)\" (ID: \(task.id.uuidString)):"]
        lines.append("- Brown made \(activity.toolCallCount) tool call(s) and sent \(activity.updateCount) task_update(s).")
        if let topTools = activity.topTools {
            lines.append("- Top tools: \(topTools)")
        }
        if let lastUpdate = activity.lastUpdate {
            lines.append("- Last task_update at \(RuntimeDateFormatters.clock.string(from: lastUpdate.at)): \(preview(of: lastUpdate.text))")
        } else {
            lines.append("- No task_update from Brown in this window — likely deep in tool work or stuck.")
        }
        if activity.denials > 0 {
            lines.append("- Security Agent denied \(activity.denials) call(s). Latest reason snippet: \((activity.lastDenial ?? "").prefix(160))")
        }
        for text in activity.messagesToSmith.prefix(3) {
            lines.append("- Brown→Smith: \(text)")
        }
        return lines.joined(separator: "\n")
    }

    private static func coordinatorDigest(
        subjects: [BrownActivityDigestSubject],
        activity: [UUID: TaskActivity],
        since: Date,
        now: Date,
        alreadyReported: Set<UUID>
    ) -> BrownActivityDigest {
        var sections: [String] = []
        var silentReported: Set<UUID> = []
        var hasNews = false
        for subject in subjects {
            let task = subject.task
            let taskActivity = activity[task.id] ?? TaskActivity()
            var lines = [coordinatorHeader(for: task, now: now)]
            if taskActivity.hasActivityInWindow {
                hasNews = true
                lines.append(contentsOf: coordinatorActivityLines(taskActivity, now: now))
            } else if task.status == .running, subject.wait == nil {
                // Silent while it should be working. Said once; a child already reported is not
                // reported again until it shows activity (it then leaves the set above).
                silentReported.insert(task.id)
                if !alreadyReported.contains(task.id) {
                    hasNews = true
                    lines.append("- No activity in the last \(durationPhrase(now.timeIntervalSince(since))) — possibly stuck. \(lastToolCallPhrase(taskActivity, now: now))")
                }
            }
            switch subject.wait {
            case .onChildTasks?: lines.append("- Waiting on its own child tasks.")
            case .onModelProvider?: lines.append("- Waiting on its model provider (retrying a call).")
            case nil: break
            }
            sections.append(lines.joined(separator: "\n"))
        }
        guard hasNews else { return BrownActivityDigest(text: nil, silentTasksReported: silentReported) }
        let body = "Your unfinished child tasks, past \(durationPhrase(now.timeIntervalSince(since))):\n\n"
            + sections.joined(separator: "\n\n")
        return BrownActivityDigest(text: body, silentTasksReported: silentReported)
    }

    private static func coordinatorHeader(for task: AgentTask, now: Date) -> String {
        var header = "Child task \"\(task.title)\" (ID: \(task.id.uuidString)) — \(task.status.displayName)"
        if task.status == .running, let startedAt = task.startedAt {
            header += " for \(durationPhrase(now.timeIntervalSince(startedAt)))"
        }
        return header + "."
    }

    private static func coordinatorActivityLines(_ activity: TaskActivity, now: Date) -> [String] {
        var lines: [String] = []
        var toolLine = "- \(activity.toolCallCount) tool call(s) in this window."
        if let topTools = activity.topTools { toolLine += " Top tools: \(topTools)." }
        lines.append(toolLine)
        lines.append("- \(lastToolCallPhrase(activity, now: now))")
        if let lastUpdate = activity.lastUpdate {
            // The child's own words go inside the same boundary as a direct update, so quoted text
            // cannot pass for the digest's framing (`preview` neutralizes the markers inside it).
            lines.append("- \(activity.updateCount) task_update(s) in this window; the last at \(RuntimeDateFormatters.clock.string(from: lastUpdate.at)): \(ChildTaskUpdateDelivery.openingMarker)\(preview(of: lastUpdate.text))\(ChildTaskUpdateDelivery.closingMarker)")
        } else {
            lines.append("- No task_update in this window.")
        }
        if activity.denials > 0 {
            lines.append("- The Security Agent denied \(activity.denials) of its call(s); the latest: \(preview(of: activity.lastDenial ?? ""))")
        }
        return lines
    }

    private static func lastToolCallPhrase(_ activity: TaskActivity, now: Date) -> String {
        guard let last = activity.lastToolCallAt else { return "No tool call on record." }
        return "Last tool call \(durationPhrase(now.timeIntervalSince(last))) ago."
    }

    /// One line, at most 200 characters, with the boundary markers a child's update is delivered in
    /// neutralized so quoted text cannot open or close one.
    private static func preview(of text: String) -> String {
        let oneLine = ChildTaskUpdateDelivery.neutralizingBoundaryMarkers(in: text).replacingOccurrences(of: "\n", with: " ")
        return oneLine.count > 200 ? String(oneLine.prefix(200)) + "…" : oneLine
    }

    /// Whole minutes, or "under a minute".
    static func durationPhrase(_ seconds: TimeInterval) -> String {
        let minutes = Int(seconds / 60)
        return minutes < 1 ? "under a minute" : "\(minutes) min"
    }
}
