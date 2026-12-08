import Foundation
import Testing
@testable import AgentSmithKit

@Suite("Help answer delivery")
struct HelpAnswerRaceTests {
    /// A delayed relay must never answer the next question, even if its wording is identical.
    @Test func relayForPreviousRequestLeavesNewRequestIntact() async throws {
        let store = TaskStore()
        let channel = MessageChannel()
        let task = await store.addTask(title: "Review", description: "")
        let brown = UUID()
        await store.assignAgent(taskID: task.id, agentID: brown)
        #expect(await store.requestHelp(id: task.id, request: "Proceed?"))
        let original = try #require(await store.task(id: task.id))
        #expect(await store.updateStatus(id: task.id, status: .running, cause: .helpProvided))
        #expect(await store.requestHelp(id: task.id, request: "Proceed?"))
        let context = ToolContext(
            agentID: UUID(), agentRole: .smith, channel: channel, taskStore: store,
            spawnBrown: { _ in nil }, terminateAgent: { _, _ in false }, abort: { _, _ in },
            agentRoleForID: { id in id == brown ? .brown : nil },
            memoryStore: MemoryStore(engine: SemanticSearchEngine())
        )
        let result = try await ProvideHelpTool().execute(arguments: [
            "task_id": .string(task.id.uuidString), "request_revision": .int(original.statusRevision),
            "response": .string("Yes")
        ], context: context)
        #expect(!result.succeeded)
        #expect(await store.task(id: task.id)?.helpRequest == "Proceed?")
        #expect(await channel.allMessages().isEmpty)
    }

    /// Stop can land while the respawned worker's briefing is prepared. Only that worker needs cleanup.
    @Test func stopDuringRespawnWithdrawsDeliveryAndRetiresWorker() async throws {
        let store = TaskStore()
        let channel = MessageChannel()
        let task = await store.addTask(title: "Review", description: "")
        #expect(await store.requestHelp(id: task.id, request: "Proceed?"))
        let brown = UUID()
        let cleanup = WorkerRetirement()
        let context = ToolContext(
            agentID: UUID(), agentRole: .smith, channel: channel, taskStore: store,
            spawnBrown: { _ in brown },
            terminateAgent: { id, _ in await cleanup.retire(id); return true },
            abort: { _, _ in }, agentRoleForID: { _ in nil },
            composeTaskBriefing: { id in
                #expect(await store.updateStatus(id: id, status: .interrupted, cause: .userStopped))
                return "Briefing"
            },
            memoryStore: MemoryStore(engine: SemanticSearchEngine())
        )
        let result = try await ProvideHelpTool().execute(arguments: [
            "task_id": .string(task.id.uuidString), "response": .string("Yes")
        ], context: context)
        #expect(!result.succeeded)
        #expect(await cleanup.retired == [brown])
        #expect(await store.task(id: task.id)?.assigneeIDs.isEmpty == true)
        #expect(await store.task(id: task.id)?.status == .interrupted)
        #expect(await channel.allMessages().isEmpty)
    }

    /// A retry may repeat the same question. Replacing it under the same revision would
    /// make a delayed answer appear valid for both questions.
    @Test func concurrentHelpRequestsKeepTheFirstQuestion() async throws {
        let store = TaskStore()
        let task = await store.addTask(title: "Review", description: "")
        #expect(await store.requestHelp(id: task.id, request: "First?"))
        #expect(await store.requestHelp(id: task.id, request: "First?"))
        #expect(await store.requestHelp(id: task.id, request: "Second?") == false)
        #expect(await store.task(id: task.id)?.helpRequest == "First?")
    }

    /// Stopping from an old confirmation must leave a later question untouched.
    @Test func oldConfirmationCannotStopTheNewRequest() async throws {
        let store = TaskStore()
        let task = await store.addTask(title: "Review", description: "")
        #expect(await store.requestHelp(id: task.id, request: "Proceed?"))
        let original = try #require(await store.task(id: task.id))
        #expect(await store.updateStatus(id: task.id, status: .running, cause: .helpProvided))
        #expect(await store.requestHelp(id: task.id, request: "Proceed again?"))
        #expect(await store.stopHelpRequest(original) == false)
        #expect(await store.task(id: task.id)?.helpRequest == "Proceed again?")
    }

    private actor WorkerRetirement {
        var retired: [UUID] = []
        func retire(_ id: UUID) { retired.append(id) }
    }
}
