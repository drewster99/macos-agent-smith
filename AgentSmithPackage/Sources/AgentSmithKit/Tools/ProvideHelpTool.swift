import Foundation

/// Smith tool: answers a help request Brown raised via `request_help`.
///
/// The counterpart to `request_help`. It clears the task's help flag, returns it to `running`, and
/// delivers Smith's answer to Brown — waking it to continue with the new information. Only valid for a
/// task that is actually a help request (`.awaitingHelp`); completed-work submissions are judged by
/// acceptance validation, never by Smith.
struct ProvideHelpTool: AgentTool {
    let name = "provide_help"
    let toolDescription = """
        Answer a help request Brown raised via `request_help`. Provide everything Brown needs to \
        continue in `response` — the missing information, the decision, the clarification. This \
        returns the task to running and delivers your answer to Brown. If you still need \
        something from the user first, call `message_user` to ask, and only call `provide_help` \
        once you have the answer. (You do not review completed work — acceptance validation does that.)
        """

    let parameters: [String: AnyCodable] = [
        "type": .string("object"),
        "properties": .dictionary([
            "task_id": .dictionary([
                "type": .string("string"),
                "description": .string("The UUID of the task Brown requested help on.")
            ]),
            "request_revision": .dictionary([
                "type": .string("integer"),
                "description": .string("When relaying an answer from the app, copy the request_revision supplied with that answer.")
            ]),
            "response": .dictionary([
                "type": .string("string"),
                "description": .string("Your answer to Brown's blocker — the information, decision, or clarification needed to proceed. Be specific and complete.")
            ])
        ]),
        "required": .array([.string("task_id"), .string("response")])
    ]

    public init() {}

    public func isAvailable(in context: ToolAvailabilityContext) -> Bool {
        context.agentRole == .smith && context.hasAwaitingReviewTasks
    }

    public func execute(arguments: [String: AnyCodable], context: ToolContext) async throws -> ToolExecutionResult {
        guard case .string(let taskIDString) = arguments["task_id"] else {
            throw ToolCallError.missingRequiredArgument("task_id")
        }
        guard let taskID = UUID(uuidString: taskIDString) else {
            return .failure("Invalid task ID format: \(taskIDString)")
        }
        guard case .string(let response) = arguments["response"] else {
            throw ToolCallError.missingRequiredArgument("response")
        }
        let trimmedResponse = response.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedResponse.isEmpty else {
            return .failure("Error: `response` must not be empty. Provide the information Brown needs to proceed.")
        }

        guard let task = await context.taskStore.task(id: taskID) else {
            return .failure("Task not found: \(taskIDString)")
        }
        guard task.status == .awaitingHelp, task.helpRequest != nil else {
            return .failure("""
                Task '\(task.title)' is not a help request. `provide_help` only answers a blocker \
                Brown raised via `request_help`. Completed work is judged by acceptance validation, not you.
                """)
        }

        if arguments["request_revision"] != nil {
            guard case .value(let revision) = ToolArguments.strictOptionalInt(arguments, "request_revision"),
                  revision == task.statusRevision else {
                return .failure("This answer is for a different help request. Ask for an answer to the current question.")
            }
        }

        // Secure the worker BEFORE consuming the help request or flipping status — otherwise a spawn
        // that fails at capacity (e.g. after a restart, all slots busy) leaves the task `.running`
        // with no Brown AND no recoverable help request. Find an existing Brown, or auto-spawn one.
        var brownID: UUID?
        var brownWasSpawned = false
        for agentID in task.assigneeIDs {
            if let role = await context.agentRoleForID(agentID), role == .brown {
                brownID = agentID
                break
            }
        }
        // A new worker would run on a model that can't be used, fail at once and put the task on
        // hold — with the help request already consumed. Keep the request and say why.
        if brownID == nil, let outage = await context.workerProviderOutage() {
            return .failure("Couldn't resume this task: the worker's model '\(outage.modelID)' can't be used (\(outage.kind.displayDescription)). The task stays parked awaiting help, with its help request intact; answer again once the user has changed the worker's model.")
        }
        if brownID == nil, let newBrownID = await context.spawnBrown(task) {
            brownID = newBrownID
            brownWasSpawned = true
        }

        if brownID == nil, let blocked = await context.taskStore.task(id: taskID)?.preconditionFailure {
            return .failure("The task did not resume: it is BLOCKED — \(blocked.reason). The help request is moot until that's fixed; tell the user what is missing.")
        }
        guard let brownID else {
            return .failure("Couldn't spawn a Brown to resume this task — worker slots may all be busy, or a provider is misconfigured. The task stays parked awaiting help; try again once a slot frees.")
        }

        let content: String
        var briefingMissing = false
        if brownWasSpawned {
            // New Brown has no prior conversation — give it the ONE worker briefing (criteria,
            // steps, capabilities, working directories, progress) plus the answer. A thinner copy
            // composed here used to drop the contract the worker is judged against.
            let answer = "## Help you requested\n\(trimmedResponse)"
            if let briefing = await context.composeTaskBriefing(taskID) {
                content = "\(briefing)\n\n\(answer)"
            } else {
                briefingMissing = true
                content = "Task: \"\(task.title)\" (ID: \(taskID.uuidString))\n\n\(answer)"
            }
        } else {
            content = "Response to your help request on task '\(task.title)':\n\n\(trimmedResponse)"
        }

        guard await context.taskStore.resumeAfterHelp(for: task, workerID: brownID, newlySpawned: brownWasSpawned) else {
            if brownWasSpawned { _ = await context.terminateAgent(brownID, context.agentID) }
            return .failure("The request or its worker changed while preparing the answer. The answer was not delivered.")
        }
        var metadata: [String: AnyCodable] = [
            "messageKind": .kind(.helpProvided),
            "taskTitle": .string(task.title)
        ]
        if brownWasSpawned {
            // A new worker gets its briefing through the runtime's one delivery, which also hands
            // over the task's attachments and its pinned memories — a channel message carries
            // neither. The row below stays for the user, marked so no agent takes it in twice.
            guard await context.deliverTaskBriefing(brownID, taskID, content) else {
                return .failure("A new Brown was spawned for the answer, but it ended (or the task was removed) before it received it. The answer was not delivered.")
            }
            ChannelMessage.stampingTranscriptOnly(into: &metadata)
        }
        await context.post(ChannelMessage(
            sender: .agent(context.agentRole),
            recipientID: brownID,
            recipient: .agent(.brown),
            content: content,
            metadata: metadata
        ))

        if briefingMissing {
            return .success("Help delivered to a newly spawned Brown, but its task briefing could not be composed, so it received only the task title and your answer. Tell it anything else it needs with notify_brown.")
        }
        return .success(brownWasSpawned
            ? "Help delivered. A new Brown was spawned, briefed with the full task context and your answer, and is back at work."
            : "Help delivered to Brown. The task is back to running.")
    }
}
