import Foundation
import Testing
import SwiftLLMKit
@testable import AgentSmithKit

/// Every path that briefs a fresh worker goes through the ONE delivery
/// (`OrchestrationRuntime.deliverTaskBriefing`, Antigravity review #6): the worker's first request
/// carries the composed briefing with the task's memories PINNED on it as a labeled block, and the
/// memories are never in the briefing text — so never in the saved history or the transcript.
@Suite("Worker briefing delivery", .serialized)
struct WorkerBriefingDeliveryTests {

    private static let seedText = "SEED-MEMORY-FOR-DELIVERY"

    /// Records every request and stays mid-call, so the worker sends exactly its first request.
    private final class RecordingStillThinkingProvider: LLMProvider, @unchecked Sendable {
        private let lock = NSLock()
        private var requests: [[LLMMessage]] = []
        var receivedRequests: [[LLMMessage]] { lock.withLock { requests } }

        func send(messages: [LLMMessage], tools: [LLMToolDefinition], overrides: LLMCallOverrides) async throws -> LLMResponse {
            lock.withLock { requests.append(messages) }
            try await Task.sleep(for: .seconds(24 * 3600))
            throw CancellationError()
        }
    }

    private static func makeRuntime(brown: RecordingStillThinkingProvider, validatorScript: [String] = [], autoRunInterruptedTasks: Bool = false) async -> OrchestrationRuntime {
        let tmpRoot = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("agent-smith-briefing-delivery", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
        let configuration = ModelConfiguration(name: "test", providerID: "test", modelID: "test-model")
        var providers: [AgentRole: any LLMProvider] = [
            .smith: MockLLMProvider(responses: [LLMResponse(text: "Standing by.")]),
            .securityAgent: MockLLMProvider(responses: [LLMResponse(text: "SAFE")]),
            .summarizer: MockLLMProvider(responses: [LLMResponse(text: "Summarized.")]),
            .brown: brown
        ]
        var configurations: [AgentRole: ModelConfiguration] = [
            .smith: configuration, .securityAgent: configuration, .summarizer: configuration, .brown: configuration
        ]
        if !validatorScript.isEmpty {
            providers[.validator] = MockLLMProvider(responses: validatorScript.map { LLMResponse(text: $0) })
            configurations[.validator] = configuration
        }
        let runtime = OrchestrationRuntime(
            providers: providers,
            configurations: configurations,
            providerAPITypes: [:],
            agentTuning: [
                .brown: AgentTuningConfig(pollInterval: 3600),
                .smith: AgentTuningConfig(pollInterval: 3600),
                .securityAgent: AgentTuningConfig(pollInterval: 3600)
            ],
            semanticSearchEngine: SemanticSearchEngine(),
            usageStore: UsageStore(persistence: PersistenceManager(testingRoot: tmpRoot)),
            autoAdvanceEnabled: false,
            autoRunInterruptedTasks: autoRunInterruptedTasks,
            memoryStore: nil
        )
        await runtime.setOrchestrationSettings(OrchestrationSettings.builtIn.applying(OrchestrationSettingsOverride(
            autoRunNextTask: false,
            autoRunInterruptedTasks: autoRunInterruptedTasks,
            scopeToolSetOnTaskStart: false
        )))
        return runtime
    }

    private static func seed(_ taskID: UUID, in store: TaskStore) async {
        await store.setRelevantContext(
            id: taskID,
            memories: [RelevantMemory(content: seedText, tags: ["seed"], similarity: 0.8, memoryID: UUID())],
            priorTasks: nil
        )
    }

    private static func text(_ message: LLMMessage) -> String {
        switch message.content {
        case .text(let text): return text
        case .mixed(let text, _): return text
        case .toolResult(_, let content): return content
        case .toolCalls: return ""
        }
    }

    /// Waits for the worker's first request and checks the delivery's shape there, in the saved
    /// history and in the transcript.
    private static func expectSeededBriefing(
        runtime: OrchestrationRuntime,
        brown: RecordingStillThinkingProvider,
        taskID: UUID,
        sourceLocation: Testing.SourceLocation = #_sourceLocation
    ) async throws {
        let deadline = Date().addingTimeInterval(10)
        while brown.receivedRequests.isEmpty, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let first = try #require(brown.receivedRequests.first, "the worker never sent a request", sourceLocation: sourceLocation)
        let briefing = try #require(
            first.first { Self.text($0).contains("## Your working directories") },
            "the request has no composed briefing",
            sourceLocation: sourceLocation
        )
        let briefingText = Self.text(briefing)
        #expect(briefingText.hasSuffix(MemoryContextBoundary.retrievedMemory.closing), sourceLocation: sourceLocation)
        #expect(briefingText.contains(Self.seedText), sourceLocation: sourceLocation)
        #expect(first.reduce(0) { $0 + Self.text($1).components(separatedBy: Self.seedText).count - 1 } == 1, sourceLocation: sourceLocation)

        let workerID = try #require(await runtime.liveWorkerID(taskID: taskID), sourceLocation: sourceLocation)
        let worker = try #require(await runtime.liveAgent(id: workerID), sourceLocation: sourceLocation)
        let saved = await worker.contextSnapshot()
        #expect(!saved.contains { Self.text($0).contains(Self.seedText) }, "the seeds never enter the history", sourceLocation: sourceLocation)
        let transcript = await runtime.channel.allMessages()
        #expect(!transcript.contains { $0.content.contains(Self.seedText) }, "nor the transcript", sourceLocation: sourceLocation)
    }

    /// Protects: a first start seeds the briefing.
    @Test("a first start delivers the seeded briefing")
    func firstStart() async throws {
        let brown = RecordingStillThinkingProvider()
        let runtime = await Self.makeRuntime(brown: brown)
        await runtime.start()
        let store = await runtime.taskStore
        let task = await store.addTask(title: "First start", description: "d")
        await Self.seed(task.id, in: store)
        await runtime.restartForNewTask(taskID: task.id, origin: .explicitUser)
        await runtime.waitForPendingRestarts()
        try await Self.expectSeededBriefing(runtime: runtime, brown: brown, taskID: task.id)
        await runtime.stopAll()
    }

    /// Protects: a task resumed at launch (cold resume) seeds the briefing.
    @Test("a launch resume delivers the seeded briefing")
    func launchResume() async throws {
        let brown = RecordingStillThinkingProvider()
        let runtime = await Self.makeRuntime(brown: brown, autoRunInterruptedTasks: true)
        let store = await runtime.taskStore
        let task = await store.addTask(title: "Interrupted", description: "d")
        await Self.seed(task.id, in: store)
        await store.driveStatus(id: task.id, to: .running)
        await store.driveStatus(id: task.id, to: .interrupted)
        await runtime.start()
        await runtime.waitForPendingRestarts()
        try await Self.expectSeededBriefing(runtime: runtime, brown: brown, taskID: task.id)
        await runtime.stopAll()
    }

    /// Protects: the user's send-back respawn seeds the briefing.
    @Test("a user send-back respawn delivers the seeded briefing")
    func userSendBack() async throws {
        let brown = RecordingStillThinkingProvider()
        let runtime = await Self.makeRuntime(brown: brown)
        await runtime.start()
        let store = await runtime.taskStore
        let task = await store.addTask(title: "Sent back", description: "d")
        await Self.seed(task.id, in: store)
        let criterion = AcceptanceCriterion(name: "c", origin: .user)
        await store.setAcceptanceCriteria(id: task.id, criteria: [criterion])
        await store.setResult(id: task.id, result: "work", commentary: nil, attachments: [])
        let token = try #require(await store.beginValidationRound(id: task.id))
        _ = await store.recordCriterionVerdicts(id: task.id, records: [
            CriterionVerdictRecord(criterionID: criterion.id, verdict: .rejected(reason: "no"), validatorName: "default", validatorHash: "x", round: token.round)
        ], judgedAgainst: [criterion], judgedInRound: token)
        await store.driveStatus(id: task.id, to: .awaitingReview)
        await runtime.sendEscalatedTaskBackToBrown(taskID: task.id, feedback: "add the section")
        try await Self.expectSeededBriefing(runtime: runtime, brown: brown, taskID: task.id)
        let first = try #require(brown.receivedRequests.first)
        #expect(first.contains { Self.text($0).contains("## Changes required by the user") })
        await runtime.stopAll()
    }

    /// Protects: a validation rejection's respawn goes through the composer (it built a thin briefing
    /// of its own) and seeds it; the rejection row stays in the transcript, transcript-only.
    @Test("a rejection respawn delivers the composed, seeded briefing")
    func rejectionRespawn() async throws {
        let brown = RecordingStillThinkingProvider()
        let runtime = await Self.makeRuntime(brown: brown, validatorScript: ["REJECT: the log file was never written"])
        await runtime.start()
        let store = await runtime.taskStore
        let task = await store.addTask(title: "Rejected", description: "d")
        await Self.seed(task.id, in: store)
        await store.setAcceptanceCriteria(id: task.id, criteria: [AcceptanceCriterion(name: "log written", origin: .user)])
        await store.setResult(id: task.id, result: "done", commentary: nil, attachments: [])
        await store.setApprovedTools(id: task.id, approvedTools: ["bash", "task_complete"])
        await store.driveStatus(id: task.id, to: .validating)
        await runtime.startTaskValidation(taskID: task.id)
        try await Self.expectSeededBriefing(runtime: runtime, brown: brown, taskID: task.id)
        let first = try #require(brown.receivedRequests.first)
        #expect(first.contains { Self.text($0).contains("## Acceptance validation — changes required") })
        let row = await runtime.channel.allMessages().first { $0.kind == .changesRequested }
        #expect(row?.isTranscriptOnly == true)
        await runtime.stopAll()
    }

    /// Protects: `provide_help`'s respawn delivers through the runtime (the channel row stays for the
    /// user, transcript-only, so the worker does not take the briefing in twice).
    @Test("a help respawn delivers the seeded briefing once")
    func helpRespawn() async throws {
        let brown = RecordingStillThinkingProvider()
        let runtime = await Self.makeRuntime(brown: brown)
        await runtime.start()
        let store = await runtime.taskStore
        let task = await store.addTask(title: "Blocked", description: "d")
        await Self.seed(task.id, in: store)
        await store.driveStatus(id: task.id, to: .running)
        #expect(await store.requestHelp(id: task.id, request: "Which file?"))
        let smithID = try #require(await runtime.agentIDForRole(.smith))
        let context = await runtime.makeToolContext(agentID: smithID, role: .smith)
        let result = try await ProvideHelpTool().execute(
            arguments: ["task_id": .string(task.id.uuidString), "response": .string("HELP-ANSWER: use a.txt")],
            context: context
        )
        #expect(result.succeeded, "\(result.output)")
        try await Self.expectSeededBriefing(runtime: runtime, brown: brown, taskID: task.id)
        let first = try #require(brown.receivedRequests.first)
        #expect(first.reduce(0) { $0 + Self.text($1).components(separatedBy: "HELP-ANSWER").count - 1 } == 1)
        let row = await runtime.channel.allMessages().first { $0.kind == .helpProvided }
        #expect(row?.isTranscriptOnly == true)
        await runtime.stopAll()
    }
}
