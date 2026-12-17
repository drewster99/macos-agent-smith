import Foundation
import Testing
import SwiftLLMKit
@testable import AgentSmithKit

/// A worker's tool-call memories in the live agent loop (Phase 6 Part B): retrieved only for calls
/// that executed, on a call-only query, carried on that call's result in the REQUEST (never the saved
/// history), resolved in batch order for parallel calls, recorded on the tool-output row; and the
/// task-level memories pinned on the briefing, re-seeded by a size-limit rebuild but not by an
/// overflow rebuild. Retrieval is injected through `ToolContext.lookUpWorkerToolMemories`.
@Suite("Worker tool-call memories in the agent loop", .serialized)
struct WorkerToolMemoryAgentTests {

    private static let sharedEngine = SemanticSearchEngine()

    // MARK: - Fixtures

    /// Replays scripted steps, recording every request, then stays mid-call until stopped so the
    /// worker never runs past what the test inspects.
    private final class RecordingProvider: LLMProvider, @unchecked Sendable {
        private let lock = NSLock()
        private var steps: [ScriptedProvider.Step]
        private var requests: [[LLMMessage]] = []

        init(_ steps: [ScriptedProvider.Step]) { self.steps = steps }

        var receivedRequests: [[LLMMessage]] { lock.withLock { requests } }

        func send(messages: [LLMMessage], tools: [LLMToolDefinition], overrides: LLMCallOverrides) async throws -> LLMResponse {
            let step: ScriptedProvider.Step? = lock.withLock {
                requests.append(messages)
                return steps.isEmpty ? nil : steps.removeFirst()
            }
            switch step {
            case .respond(let response): return response
            case .fail(let error): throw error
            case nil:
                try await Task.sleep(for: .seconds(24 * 3600))
                throw CancellationError()
            }
        }
    }

    /// Records every query; answers from `answer`.
    private final class Lookup: @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [String] = []
        private let answer: @Sendable (String) -> WorkerToolMemoryLookup
        init(answer: @escaping @Sendable (String) -> WorkerToolMemoryLookup) { self.answer = answer }
        var queries: [String] { lock.withLock { recorded } }
        func callAsFunction(_ query: String) -> WorkerToolMemoryLookup {
            lock.withLock { recorded.append(query) }
            return answer(query)
        }
    }

    /// A tool that waits `delay`, then returns `output` with `succeeded`.
    private struct ProbeTool: AgentTool {
        let name: String
        let toolDescription = "Test probe."
        let parameters: [String: AnyCodable] = [
            "type": .string("object"),
            "properties": .dictionary([:]),
            "required": .array([])
        ]
        var output = "probe output"
        var succeeded = true
        var delay: Duration = .zero

        func execute(arguments: [String: AnyCodable], context: ToolContext) async throws -> ToolExecutionResult {
            if delay > .zero { try await Task.sleep(for: delay) }
            return ToolExecutionResult(output: output, succeeded: succeeded)
        }
    }

    private struct Harness {
        let agent: AgentActor
        let channel: MessageChannel
        let taskStore: TaskStore
        let provider: RecordingProvider
        let lookup: Lookup
    }

    private static func memory(_ content: String) -> MemoryEntry {
        MemoryEntry(content: content, embedding: [1, 0], source: .user, tags: ["t"])
    }

    private static func found(_ memories: [MemoryEntry], similarity: Double = 0.9) -> WorkerToolMemoryLookup {
        .retrieved(SemanticSearchResults(
            memories: memories.map { MemorySearchResult(memory: $0, similarity: similarity, textScore: 0.5, rrfScore: 0.1) },
            taskSummaries: []
        ))
    }

    private static let nothing = WorkerToolMemoryLookup.retrieved(SemanticSearchResults(memories: [], taskSummaries: []))

    private static func makeWorker(
        steps: [ScriptedProvider.Step],
        tools: [any AgentTool],
        securityVerdict: String = "SAFE",
        lookup: Lookup,
        maxContextTokens: Int = 100_000,
        maxOutputTokens: Int = 1024,
        composeTaskBriefing: (@Sendable (TaskStore, UUID) async -> String?)? = nil
    ) -> Harness {
        let channel = MessageChannel()
        let taskStore = TaskStore()
        let agentID = UUID()
        let provider = RecordingProvider(steps)
        let context = ToolContext(
            agentID: agentID,
            agentRole: .brown,
            channel: channel,
            taskStore: taskStore,
            spawnBrown: { _ in nil },
            terminateAgent: { _, _ in false },
            abort: { _, _ in },
            agentRoleForID: { _ in .brown },
            composeTaskBriefing: { [taskStore] taskID in await composeTaskBriefing?(taskStore, taskID) },
            memoryStore: MemoryStore(engine: sharedEngine),
            lookUpWorkerToolMemories: { lookup($0) },
            setToolExecutionStatus: { _, _ in },
            hasToolSucceeded: { _ in false },
            hasToolFailed: { _ in false }
        )
        let agent = AgentActor(
            id: agentID,
            configuration: AgentConfiguration(
                role: .brown,
                llmConfig: ModelConfiguration(name: "test", providerID: "test", modelID: "test-model",
                                              maxOutputTokens: maxOutputTokens, maxContextTokens: maxContextTokens),
                systemPrompt: "test-system",
                requiresToolApproval: true,
                pollInterval: 0.2,
                messageDebounceInterval: 0
            ),
            provider: provider,
            tools: tools,
            toolContext: context
        )
        return Harness(agent: agent, channel: channel, taskStore: taskStore, provider: provider, lookup: lookup)
    }

    private static func evaluator(_ verdict: String) -> SecurityEvaluator {
        SecurityEvaluator(
            provider: MockLLMProvider(responses: Array(repeating: LLMResponse(text: verdict), count: 16)),
            systemPrompt: "security gatekeeper",
            channel: MessageChannel(),
            abort: { _, _ in },
            hasToolSucceeded: { _ in false },
            hasToolFailed: { _ in false }
        )
    }

    /// Starts the worker on `message` and waits for request `count`, then stops it.
    private static func run(_ harness: Harness, securityVerdict: String = "SAFE", message: String = "go", untilRequest count: Int) async throws {
        await harness.agent.setSecurityEvaluator(evaluator(securityVerdict))
        await harness.agent.appendUserMessage(message)
        await harness.agent.start()
        try await waitForRequests(harness, count)
        await harness.agent.stop()
    }

    private static func waitForRequests(_ harness: Harness, _ count: Int) async throws {
        let deadline = Date().addingTimeInterval(10)
        while harness.provider.receivedRequests.count < count, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(harness.provider.receivedRequests.count >= count, "the worker never sent request \(count)")
    }

    private static func text(_ message: LLMMessage) -> String {
        switch message.content {
        case .text(let text): return text
        case .mixed(let text, _): return text
        case .toolResult(_, let content): return content
        case .toolCalls: return ""
        }
    }

    private static func occurrences(of needle: String, in messages: [LLMMessage]) -> Int {
        messages.reduce(0) { $0 + text($1).components(separatedBy: needle).count - 1 }
    }

    private static func toolResults(_ messages: [LLMMessage]) -> [LLMMessage] {
        messages.filter { if case .toolResult = $0.content { return true } else { return false } }
    }

    private static func call(_ name: String, id: String, arguments: String = "{}") -> LLMToolCall {
        LLMToolCall(id: id, name: name, arguments: arguments)
    }

    private static func outputRows(_ harness: Harness) async -> [ChannelMessage] {
        await harness.channel.allMessages().filter { $0.kind == .toolOutput }
    }

    private static let opening = MemoryContextBoundary.retrievedMemory.opening

    // MARK: - Tool-call retrieval

    /// Protects: an executed call runs the call-only query — never the task description — and its
    /// hit rides on that call's result in the request only; the tool-output row records it.
    /// Fails if: the query carries the description, the block is written into the history, or the
    /// row lacks the memory ID.
    @Test("an executed call's hit rides on its result in the request, not the history; the query is the call only")
    func executedCallCarriesHit() async throws {
        let hit = Self.memory("Use --no-pager with git log.")
        let lookup = Lookup { $0.hasPrefix("probe") ? Self.found([hit]) : Self.nothing }
        let harness = Self.makeWorker(
            steps: [.respond(LLMResponse(toolCalls: [Self.call("probe", id: "c1", arguments: #"{"path":"/tmp/x"}"#)]))],
            tools: [ProbeTool(name: "probe")],
            lookup: lookup
        )
        let task = await harness.taskStore.addTask(title: "Probe task", description: "SECRET-DESCRIPTION-TEXT")
        await harness.taskStore.driveStatus(id: task.id, to: .running)
        await harness.taskStore.assignAgent(taskID: task.id, agentID: harness.agent.id)
        try await Self.run(harness, untilRequest: 2)

        #expect(lookup.queries == [#"probe {"path":"/tmp/x"}"#])
        #expect(!lookup.queries.contains { $0.contains("SECRET-DESCRIPTION-TEXT") })

        let sent = harness.provider.receivedRequests[1]
        let result = try #require(Self.toolResults(sent).last)
        #expect(Self.text(result).hasPrefix("probe output"))
        #expect(Self.text(result).contains(Self.opening))
        #expect(Self.text(result).contains(hit.content))
        #expect(Self.occurrences(of: hit.content, in: sent) == 1)

        let saved = await harness.agent.contextSnapshot()
        #expect(Self.occurrences(of: Self.opening, in: saved) == 0, "the block must never enter the saved history")

        let row = try #require(await Self.outputRows(harness).first)
        #expect(try row.retrievedMemoryContext()?.memoryIDs == [hit.id])
        #expect(!row.content.contains(Self.opening), "the transcript row shows the tool's output only")
    }

    /// Protects: an error result adds the error retrieval under its own heading, and a memory both
    /// retrievals hit is shown once, under the error.
    /// Fails if: no error query runs, the heading is missing, or the shared memory appears twice.
    @Test("an error result gets a separate error section; a shared hit is shown once, there")
    func errorResultGetsErrorSection() async throws {
        let shared = Self.memory("Gotcha: the build needs Xcode selected.")
        let errorOnly = Self.memory("Fix: run xcode-select -s.")
        let lookup = Lookup { query in
            query.contains("boom-error") ? Self.found([shared, errorOnly]) : Self.found([shared])
        }
        let harness = Self.makeWorker(
            steps: [.respond(LLMResponse(toolCalls: [Self.call("failing", id: "c1")]))],
            tools: [ProbeTool(name: "failing", output: "boom-error: xcrun failed", succeeded: false)],
            lookup: lookup
        )
        try await Self.run(harness, untilRequest: 2)

        #expect(lookup.queries == ["failing {}", "failing boom-error: xcrun failed"])
        let result = try #require(Self.toolResults(harness.provider.receivedRequests[1]).last)
        let text = Self.text(result)
        #expect(text.contains("FOR THE ERROR"))
        #expect(text.components(separatedBy: shared.content).count - 1 == 1)
        let heading = try #require(text.range(of: "FOR THE ERROR"))
        let sharedLine = try #require(text.range(of: shared.content))
        #expect(heading.lowerBound < sharedLine.lowerBound)
        #expect(text.contains(errorOnly.content))
    }

    /// Protects: a call that did not execute (here, a Security Agent denial) gets no retrieval at all
    /// (Antigravity review #8).
    /// Fails if: a refused call is looked up or carries memories.
    @Test("a denied call gets no retrieval")
    func deniedCallGetsNothing() async throws {
        let lookup = Lookup { _ in Self.found([Self.memory("never shown")]) }
        let harness = Self.makeWorker(
            steps: [.respond(LLMResponse(toolCalls: [Self.call("probe", id: "c1")]))],
            tools: [ProbeTool(name: "probe")],
            lookup: lookup
        )
        try await Self.run(harness, securityVerdict: "UNSAFE: not allowed", untilRequest: 2)
        #expect(lookup.queries.isEmpty)
        #expect(Self.occurrences(of: Self.opening, in: harness.provider.receivedRequests[1]) == 0)
    }

    /// Protects: an exempt tool's result gets no retrieval in the loop either.
    /// Fails if: the exempt list is not consulted on the execution path.
    @Test("an exempt tool's result gets no retrieval")
    func exemptToolInLoop() async throws {
        let lookup = Lookup { _ in Self.found([Self.memory("never shown")]) }
        let harness = Self.makeWorker(
            steps: [.respond(LLMResponse(toolCalls: [Self.call("search_memory", id: "c1")]))],
            tools: [ProbeTool(name: "search_memory", output: "no memories")],
            lookup: lookup
        )
        try await Self.run(harness, untilRequest: 2)
        #expect(lookup.queries.isEmpty)
        #expect(Self.occurrences(of: Self.opening, in: harness.provider.receivedRequests[1]) == 0)
    }

    /// Protects: hits below the worker floor are not carried, even when the lookup returns them.
    @Test("a hit below the worker floor is not carried")
    func belowFloorNotCarried() async throws {
        let weak = Self.memory("barely related")
        let lookup = Lookup { _ in Self.found([weak], similarity: 0.6) }
        let harness = Self.makeWorker(
            steps: [.respond(LLMResponse(toolCalls: [Self.call("probe", id: "c1")]))],
            tools: [ProbeTool(name: "probe")],
            lookup: lookup
        )
        try await Self.run(harness, untilRequest: 2)
        #expect(Self.occurrences(of: weak.content, in: harness.provider.receivedRequests[1]) == 0)
        #expect(try await Self.outputRows(harness).first?.retrievedMemoryContext() == nil)
    }

    /// Protects: with the setting OFF nothing is carried (the disabled branch).
    @Test("the setting OFF carries nothing")
    func settingOffCarriesNothing() async throws {
        let lookup = Lookup { _ in .settingOff }
        let harness = Self.makeWorker(
            steps: [.respond(LLMResponse(toolCalls: [Self.call("probe", id: "c1")]))],
            tools: [ProbeTool(name: "probe")],
            lookup: lookup
        )
        try await Self.run(harness, untilRequest: 2)
        #expect(lookup.queries.count == 1, "the call asked, and was told the point is off")
        #expect(Self.occurrences(of: Self.opening, in: harness.provider.receivedRequests[1]) == 0)
    }

    /// Protects: parallel calls are resolved in BATCH order (Codex review #14): a memory both calls hit
    /// lands on the LATER position even though that call finished first; each call's row records its
    /// raw hits.
    /// Fails if: completion order decides the anchor, or the memory is carried twice.
    @Test("parallel calls resolve in batch order, not completion order")
    func parallelBatchOrder() async throws {
        let shared = Self.memory("Shared gotcha for both calls.")
        let lookup = Lookup { _ in Self.found([shared]) }
        let harness = Self.makeWorker(
            steps: [.respond(LLMResponse(toolCalls: [
                Self.call("slow_probe", id: "c1"),
                Self.call("probe", id: "c2")
            ]))],
            tools: [
                ProbeTool(name: "slow_probe", output: "slow output", delay: .milliseconds(400)),
                ProbeTool(name: "probe", output: "fast output")
            ],
            lookup: lookup
        )
        try await Self.run(harness, untilRequest: 2)

        let rows = await Self.outputRows(harness)
        #expect(rows.map(\.content) == ["fast output", "slow output"], "precondition: the later position finished first")
        for row in rows {
            #expect(try row.retrievedMemoryContext()?.memoryIDs == [shared.id])
        }

        let results = Self.toolResults(harness.provider.receivedRequests[1])
        try #require(results.count == 2)
        #expect(Self.text(results[0]).hasPrefix("slow output"))
        #expect(!Self.text(results[0]).contains(shared.content))
        #expect(Self.text(results[1]).contains(shared.content))
        #expect(Self.occurrences(of: shared.content, in: harness.provider.receivedRequests[1]) == 1)
    }

    /// Protects: an empty result that carried memories still gets a minimal tool-output row, the
    /// durable record of what it carried (Antigravity review #8).
    /// Fails if: the row is skipped because the output was empty.
    @Test("an empty result that carried memories still gets a row")
    func emptyResultRow() async throws {
        let hit = Self.memory("Empty output means the file was empty.")
        let lookup = Lookup { _ in Self.found([hit]) }
        let harness = Self.makeWorker(
            steps: [.respond(LLMResponse(toolCalls: [Self.call("probe", id: "c1")]))],
            tools: [ProbeTool(name: "probe", output: "")],
            lookup: lookup
        )
        try await Self.run(harness, untilRequest: 2)
        let row = try #require(await Self.outputRows(harness).first)
        #expect(row.content == AgentActor.emptyToolOutputRowText)
        #expect(try row.retrievedMemoryContext()?.memoryIDs == [hit.id])
    }

    // MARK: - Briefing seeds and rebuilds

    private static func taskWithMemories(in store: TaskStore, agentID: UUID, memoryText: String) async -> AgentTask {
        let task = await store.addTask(title: "Seeded task", description: "do it")
        await store.setRelevantContext(
            id: task.id,
            memories: [RelevantMemory(content: memoryText, tags: ["seed"], similarity: 0.8, memoryID: UUID())],
            priorTasks: [RelevantPriorTask(taskID: UUID(), title: "Earlier run", summary: "PRIOR-SUMMARY", similarity: 0.75)]
        )
        await store.driveStatus(id: task.id, to: .running)
        await store.assignAgent(taskID: task.id, agentID: agentID)
        return await store.task(id: task.id) ?? task
    }

    private static let overflow = LLMProviderError.httpError(
        statusCode: 400,
        body: #"{"error":{"message":"This model's maximum context length is 100 tokens. Reduce the length of the messages and try again."}}"#,
        url: nil
    )

    /// Protects: the task's memories ride PINNED on the briefing message of the request and never
    /// enter the history; an overflow rebuild does NOT seed them again (Antigravity review #7).
    /// Fails if: the briefing text holds the memories, the seeds are missing, or an overflow rebuild
    /// re-sends them.
    @Test("briefing seeds ride on the briefing in the request only, and an overflow rebuild does not re-seed")
    func briefingSeedsAndOverflowRebuild() async throws {
        let memoryText = "SEEDED-MEMORY-TEXT"
        let harness = Self.makeWorker(
            steps: [.fail(Self.overflow)],
            tools: [],
            lookup: Lookup { _ in Self.nothing },
            composeTaskBriefing: { store, id in await store.task(id: id).map { "Task: \($0.title)" } }
        )
        let task = await Self.taskWithMemories(in: harness.taskStore, agentID: harness.agent.id, memoryText: memoryText)
        await harness.agent.setSecurityEvaluator(Self.evaluator("SAFE"))
        await harness.agent.receiveTaskBriefing("BRIEFING for \(task.title)", attachments: [], pinnedMemories: CarriedMemoryEntry.taskBriefingEntries(for: task))
        await harness.agent.start()
        try await Self.waitForRequests(harness, 2)
        await harness.agent.stop()

        let first = harness.provider.receivedRequests[0]
        let briefing = try #require(first.first { Self.text($0).hasPrefix("BRIEFING for") })
        #expect(Self.text(briefing).contains(Self.opening))
        #expect(Self.text(briefing).contains(memoryText))
        #expect(Self.text(briefing).contains("PRIOR-SUMMARY"))
        #expect(Self.occurrences(of: memoryText, in: first) == 1)

        let afterOverflow = harness.provider.receivedRequests[1]
        #expect(Self.occurrences(of: "cleared after a context overflow error", in: afterOverflow) == 1, "precondition: an overflow rebuild ran")
        #expect(Self.occurrences(of: memoryText, in: afterOverflow) == 0)
        #expect(Self.occurrences(of: memoryText, in: await harness.agent.contextSnapshot()) == 0)
    }

    /// Protects: a size-limit rebuild seeds the task's memories again, pinned on the new briefing.
    /// Fails if: the rebuild loses them for the rest of the task.
    @Test("a size-limit rebuild re-seeds the task's memories")
    func sizeLimitRebuildReseeds() async throws {
        let memoryText = "RESEEDED-MEMORY-TEXT"
        let harness = Self.makeWorker(
            steps: [],
            tools: [],
            lookup: Lookup { _ in Self.nothing },
            maxContextTokens: 8_000,
            maxOutputTokens: 1_000,
            composeTaskBriefing: { store, id in await store.task(id: id).map { "Task: \($0.title)" } }
        )
        _ = await Self.taskWithMemories(in: harness.taskStore, agentID: harness.agent.id, memoryText: memoryText)
        try await Self.run(harness, message: String(repeating: "filler ", count: 6_000), untilRequest: 1)

        let sent = harness.provider.receivedRequests[0]
        #expect(Self.occurrences(of: "grew past the context size limit", in: sent) == 1, "precondition: a size-limit rebuild ran")
        #expect(Self.occurrences(of: memoryText, in: sent) == 1)
        let rebuilt = try #require(sent.dropFirst().first)
        #expect(Self.text(rebuilt).contains(memoryText), "pinned on the rebuilt briefing")
        #expect(Self.occurrences(of: memoryText, in: await harness.agent.contextSnapshot()) == 0)
    }

    /// Protects: the rebuild budgets the seeds and drops them when they alone would put the rebuilt
    /// context over the threshold (Antigravity review #7).
    /// Fails if: the seeds are carried into a context they overflow, rebuilding on every turn.
    @Test("a rebuild with no room for the seeds drops them")
    func rebuildDropsSeedsOverBudget() async throws {
        let harness = Self.makeWorker(
            steps: [],
            tools: [],
            lookup: Lookup { _ in Self.nothing },
            maxContextTokens: 1_200,
            maxOutputTokens: 100,
            composeTaskBriefing: { store, id in await store.task(id: id).map { "Task: \($0.title)" } }
        )
        let store = harness.taskStore
        let task = await store.addTask(title: "Seeded task", description: "do it")
        let memories = (0..<6).map { index in
            RelevantMemory(content: "BIG-SEED-\(index) " + String(repeating: "m", count: 700), tags: [], similarity: 0.8, memoryID: UUID())
        }
        await store.setRelevantContext(id: task.id, memories: memories, priorTasks: nil)
        await store.driveStatus(id: task.id, to: .running)
        await store.assignAgent(taskID: task.id, agentID: harness.agent.id)
        try await Self.run(harness, message: String(repeating: "filler ", count: 2_000), untilRequest: 1)

        let sent = harness.provider.receivedRequests[0]
        #expect(Self.occurrences(of: "grew past the context size limit", in: sent) == 1, "precondition: a size-limit rebuild ran")
        #expect(Self.occurrences(of: "BIG-SEED-", in: sent) == 0)
    }
}
