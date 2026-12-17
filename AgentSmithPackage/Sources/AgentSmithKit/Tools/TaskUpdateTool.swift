import Foundation

/// Brown tool: sends a progress update about the current task to the agent that started it — the
/// worker of the task that created it while that task is coordinating, otherwise Smith (user decision
/// 2026-12-11). The routing decision is `CoordinatorTaskBriefing.route`, taken by the store in the
/// same write that records the update.
public struct TaskUpdateTool: AgentTool {
    /// Re-arms Brown's silence nudge — its supervisor has just heard from it.
    public var successEffects: Set<ToolEffect> { [.reportedTaskProgress] }

    public static let toolName = "task_update"
    public let name = Self.toolName
    public let toolDescription = """
        Send a progress update about your current task. It goes to Smith — or, if your task is a \
        child task, to the worker of the task that created it. No status change occurs. Optionally \
        attach files via `attachment_ids` (IDs of attachments already known to the task or session) \
        or `attachment_paths` (local file paths you want to include — each is read, persisted into \
        the per-session attachments dir, and forwarded with the update).
        """

    public let parameters: [String: AnyCodable] = [
        "type": .string("object"),
        "properties": .dictionary([
            "message": .dictionary([
                "type": .string("string"),
                "description": .string("The progress update message.")
            ]),
            "attachment_ids": .dictionary([
                "type": .string("array"),
                "items": .dictionary(["type": .string("string")]),
                "description": .string("Optional UUID strings of existing attachments to forward with the update. Use when relaying an attachment already known to the task (the task's description attachments or a prior update's attachments).")
            ]),
            "attachment_paths": .dictionary([
                "type": .string("array"),
                "items": .dictionary(["type": .string("string")]),
                "description": .string("Optional local file paths to read and attach. Each path is loaded, persisted under the per-session attachments directory, and forwarded with the update. Use for screenshots, generated artifacts, or output files produced during the task.")
            ])
        ]),
        "required": .array([.string("message")])
    ]

    public init() {}

    public func isAvailable(in context: ToolAvailabilityContext) -> Bool {
        context.agentRole == .brown
    }

    public func execute(arguments: [String: AnyCodable], context: ToolContext) async throws -> ToolExecutionResult {
        guard case .string(let message) = arguments["message"] else {
            throw ToolCallError.missingRequiredArgument("message")
        }
        // A blank update says nothing, and a coordinator's delivery refuses one after it is recorded.
        guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ToolCallError.missingRequiredArgument("message")
        }

        guard let task = await context.taskStore.taskForAgent(agentID: context.agentID) else {
            return .failure("No active task assigned to you.")
        }

        let resolution = await Self.collectAttachments(arguments: arguments, context: context)
        if let failureMessage = resolution.failure {
            return .failure(failureMessage)
        }
        let attachments = resolution.attachments

        // Persisted on the task so it survives restarts; the store decides the recipient in the
        // same write, and for a coordinator records the delivery it owes.
        guard let recorded = await context.taskStore.addWorkerUpdate(taskID: task.id, message: message, attachments: attachments) else {
            return .failure("Your task \"\(task.title)\" is no longer in the task list, so the update could not be recorded.")
        }

        let recipientName: String
        switch recorded.recipient {
        case .coordinatorWorker:
            // The coordinator gets the update through the notification broker (queued by the
            // store write above). This row is for the user only — no agent consumes it.
            var metadata: [String: AnyCodable] = ["messageKind": .kind(.taskUpdate)]
            ChannelMessage.stampingTranscriptOnly(into: &metadata)
            let destination = recorded.coordinatorTitle.map { " (to the task that created it, \"\($0)\")" } ?? " (to the task that created it)"
            await context.post(ChannelMessage(
                sender: .agent(context.agentRole),
                content: "Task update for '\(task.title)'\(destination): \(message)",
                attachments: attachments,
                metadata: metadata,
                taskID: task.id
            ))
            recipientName = "the task that created this one"

        case .smith:
            guard let smithID = await context.agentIDForRole(.smith) else {
                return .failure("Agent Smith is not available.")
            }
            // Post Brown's update as clean content — no system guidance embedded in it,
            // so Brown cannot craft text that manipulates the guidance via prompt injection.
            await context.post(ChannelMessage(
                sender: .agent(context.agentRole),
                recipientID: smithID,
                recipient: .agent(.smith),
                content: "Task update for '\(task.title)': \(message)",
                attachments: attachments,
                metadata: ["messageKind": .kind(.taskUpdate)],
                taskID: task.id
            ))

            // Post guidance as a separate system message so it cannot be influenced by Brown's text.
            await context.post(ChannelMessage(
                sender: .system,
                recipientID: smithID,
                recipient: .agent(.smith),
                content: "Scrutinize Brown's task update above CAREFULLY in the context of the user's intent AND the task description and details. Make sure Brown is on track and hasn't veered off course. Offer assistance or helpful suggestions if Brown appears to NEED it. DO NOT REPLY if do not have MEANINGFUL input to add. The user ALREADY SEES Brown's task update directly in the channel — DO NOT repeat, summarize, paraphrase, or relay Brown's update to the user via message_user. Doing so is duplicative noise.",
                metadata: ["messageKind": .kind(.taskUpdateGuidance)],
                taskID: task.id
            ))
            recipientName = "Agent Smith"
        }

        if attachments.isEmpty {
            return .success("Update sent to \(recipientName).")
        }
        let names = attachments.map { $0.filename }.joined(separator: ", ")
        return .success("Update sent to \(recipientName) with \(attachments.count) attachment(s): \(names)")
    }

    /// Resolves both `attachment_ids` (existing) and `attachment_paths` (new local files)
    /// into a single `[Attachment]` list. On any resolution failure (unknown ID,
    /// file-not-found, too-large) returns a tool failure message rather than silently
    /// dropping attachments — Brown should retry with a corrected list.
    ///
    /// Enforces the runtime's per-message aggregate cap by summing `byteCount` across
    /// the resolved set. The check runs after both id-resolution and path-ingestion so
    /// the LLM gets a single accurate "too big" message rather than a partial-then-fail.
    fileprivate static func collectAttachments(
        arguments: [String: AnyCodable],
        context: ToolContext,
        pathIngestions: AttachmentPathIngestions = AttachmentPathIngestions()
    ) async -> (attachments: [Attachment], failure: String?) {
        var collected: [Attachment] = []

        switch ToolArguments.strictOptionalStringList(arguments, "attachment_ids") {
        case .absent:
            break
        case .malformed(let problem):
            return (collected, problem)
        case .value(let idStrings):
            let outcome = await context.resolveAttachments(idStrings)
            if !outcome.rejected.isEmpty {
                return (collected, "Unknown attachment_ids: \(outcome.rejected.joined(separator: ", ")). The IDs must come from a `[filename](file://…) … id=<UUID>` markdown link Smith or Brown previously saw — do not invent them.")
            }
            collected.append(contentsOf: outcome.resolved)
        }

        if let raw = ToolArguments.optionalArray(arguments, "attachment_paths") {
            let paths: [String] = raw.compactMap {
                if case .string(let s) = $0 { return s }
                return nil
            }
            for path in paths {
                if let already = pathIngestions.attachment(forPath: path) {
                    collected.append(already)
                    continue
                }
                let outcome = await context.ingestAttachmentFile(path)
                if let attachment = outcome.attachment {
                    pathIngestions.record(attachment, forPath: path)
                    collected.append(attachment)
                } else {
                    return (collected, outcome.error ?? "Failed to ingest attachment at path: \(path)")
                }
            }
        }

        // One file named twice (two ids, or a path repeated) is one attachment, and counts once
        // toward the size cap.
        var seenIDs = Set<UUID>()
        collected = collected.filter { seenIDs.insert($0.id).inserted }

        // Aggregate-size guard: reject the call if the resolved set exceeds the
        // runtime's per-message cap. Applies across both `attachment_ids` and
        // `attachment_paths` because the LLM doesn't necessarily know individual sizes.
        let cap = await context.maxAttachmentBytesPerMessage()
        let total = collected.reduce(0) { $0 + $1.byteCount }
        if cap > 0, total > cap {
            let totalMB = Double(total) / 1_048_576.0
            let capMB = Double(cap) / 1_048_576.0
            return (collected, String(
                format: "Attachments exceed the per-message size cap: %.1f MB total, %.1f MB cap. Reduce the number of files or use smaller variants. Configurable in Settings → Attachments.",
                totalMB, capMB
            ))
        }

        return (collected, nil)
    }
}

/// Bridge so `TaskCompleteTool` can reuse the same id+path resolution logic without
/// duplicating it. Internal to the package.
extension TaskUpdateTool {
    static func resolveAttachments(
        arguments: [String: AnyCodable],
        context: ToolContext,
        pathIngestions: AttachmentPathIngestions = AttachmentPathIngestions()
    ) async -> (attachments: [Attachment], failure: String?) {
        await collectAttachments(arguments: arguments, context: context, pathIngestions: pathIngestions)
    }
}

/// The files one tool call has already ingested, by canonical path, so a file named in several
/// places in that call (top-level `attachment_paths` and a deliverable, say) becomes ONE attachment
/// rather than a copy per mention. Scoped to a single call and used sequentially within it.
final class AttachmentPathIngestions {
    private var byCanonicalPath: [String: Attachment] = [:]

    func attachment(forPath path: String) -> Attachment? {
        byCanonicalPath[Self.canonical(path)]
    }

    func record(_ attachment: Attachment, forPath path: String) {
        byCanonicalPath[Self.canonical(path)] = attachment
    }

    private static func canonical(_ path: String) -> String {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .path
    }
}
