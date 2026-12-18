import Foundation
import Testing
@testable import AgentSmithKit

/// Smith's per-user-message auto-context rides as a CARRIED memory (`AgentActor` +
/// `CarriedMemories`): the block is on the final user message of each request's copy, never in the
/// saved history or the transcript, moves on a re-hit, survives a model switch, and is dropped by
/// `/clear`. Counted in `injectionCount` once per anchoring, at send time.
@Suite("Carried memories in the agent loop", .serialized)
struct CarriedMemoryAgentTests {

    private static let sharedEngine = SemanticSearchEngine()
    private static let hitWord = "deploy"
    private static let memoryText = "The staging host is reached through the bastion."

    private struct Harness {
        let agent: AgentActor
        let channel: MessageChannel
        let memoryStore: MemoryStore
        let memoryID: UUID
        let events: EventCollector
    }

    private static func llmConfig(modelID: String) -> ModelConfiguration {
        ModelConfiguration(name: "test", providerID: "test", modelID: modelID, maxOutputTokens: 1024, maxContextTokens: 100_000)
    }

    /// A Smith whose retrieval (a design seam: `ToolContext.retrieveContext`) returns the stored memory
    /// for any message mentioning `hitWord`, and nothing otherwise.
    private static func makeSmith(
        provider: any LLMProvider,
        memoryText: String = memoryText,
        llmConfig: ModelConfiguration = llmConfig(modelID: "model-a")
    ) async -> Harness {
        let channel = MessageChannel()
        let memoryStore = MemoryStore(engine: sharedEngine)
        let memory = MemoryEntry(content: memoryText, embedding: [1, 0], source: .user, tags: ["infra"])
        await memoryStore.restore(memories: [memory], taskSummaries: [])
        let agentID = UUID()
        let context = ToolContext(
            agentID: agentID,
            agentRole: .smith,
            channel: channel,
            taskStore: TaskStore(),
            spawnBrown: { _ in nil },
            terminateAgent: { _, _ in false },
            abort: { _, _ in },
            agentRoleForID: { _ in .smith },
            memoryStore: memoryStore,
            retrieveContext: { source, query in
                guard source == .smithUserMessage, query.contains(hitWord) else {
                    return SemanticSearchResults(memories: [], taskSummaries: [])
                }
                return SemanticSearchResults(
                    memories: [MemorySearchResult(memory: memory, similarity: 0.9, textScore: 0.5, rrfScore: 0.1)],
                    taskSummaries: []
                )
            },
            setToolExecutionStatus: { _, _ in },
            hasToolSucceeded: { _ in false },
            hasToolFailed: { _ in false }
        )
        let agent = AgentActor(
            id: agentID,
            configuration: AgentConfiguration(
                role: .smith,
                llmConfig: llmConfig,
                systemPrompt: "test-system",
                pollInterval: 0.2,
                messageDebounceInterval: 0
            ),
            provider: provider,
            tools: [],
            toolContext: context
        )
        let events = EventCollector()
        await agent.setOnLLMCallRecorded { events.record($0) }
        return Harness(agent: agent, channel: channel, memoryStore: memoryStore, memoryID: memory.id, events: events)
    }

    /// Posts a user message to the transcript and delivers it to Smith, then waits for the request it
    /// causes.
    private static func sendUserMessage(_ text: String, to harness: Harness, awaitingRequestCount count: Int, from provider: ScriptedProvider) async throws {
        let message = ChannelMessage(sender: .user, content: text)
        await harness.channel.post(message)
        await harness.agent.receiveChannelMessage(message)
        let deadline = Date().addingTimeInterval(5)
        while provider.receivedRequests.count < count, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(provider.receivedRequests.count >= count, "Smith never sent request \(count)")
        // Let the turn finish (response handled, injections recorded) before the caller inspects it.
        try await Task.sleep(for: .milliseconds(100))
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

    private static func injectionCount(_ harness: Harness) async -> Int? {
        await harness.memoryStore.allMemories().first { $0.id == harness.memoryID }?.injectionCount
    }

    private static func replies(_ count: Int) -> [ScriptedProvider.Step] {
        Array(repeating: .respond(LLMResponse(text: "ok")), count: count)
    }

    /// Protects: the block rides on the FINAL user message of the request copy, never in the saved
    /// history (`contextSnapshot()`, the compaction input) or the transcript, while the turn record's
    /// snapshot shows what was sent; the search banner is still posted.
    /// Fails if: the block is written into the pending message or the history (the old mutation), or
    /// the turn record shows the saved history instead of the request.
    @Test("Smith's auto-context rides on the final user message of the request only")
    func autoContextOnFinalUserMessageOnly() async throws {
        let provider = ScriptedProvider(Self.replies(1))
        let harness = await Self.makeSmith(provider: provider)
        await harness.agent.start()
        let userText = "please \(Self.hitWord) the site"
        try await Self.sendUserMessage(userText, to: harness, awaitingRequestCount: 1, from: provider)
        await harness.agent.stop()

        let sent = try #require(provider.receivedRequests.first)
        let last = try #require(sent.last)
        #expect(last.role == .user)
        #expect(Self.text(last).contains(userText))
        #expect(Self.text(last).hasSuffix(MemoryContextBoundary.autoMemory.closing))
        #expect(Self.occurrences(of: Self.memoryText, in: sent) == 1)

        let saved = await harness.agent.contextSnapshot()
        #expect(Self.occurrences(of: MemoryContextBoundary.autoMemory.opening, in: saved) == 0)
        let turn = try #require(harness.events.turns.first)
        #expect(turn.contextSnapshot == sent)

        let transcript = await harness.channel.allMessages()
        #expect(transcript.contains { message in
            guard case .user = message.sender else { return false }
            return message.content == userText
        })
        #expect(!transcript.contains { $0.content.contains(MemoryContextBoundary.autoMemory.opening) })
        #expect(transcript.contains { $0.kind == .memorySearched })
    }

    /// Protects: a later user message that retrieves the same memory MOVES the block (one copy, on the
    /// newest user message); a request that merely carries it does not recount it; a move counts again.
    /// Fails if: a re-hit duplicates the block, or `recordInjections` runs per request or per retrieval.
    @Test("a re-hit moves Smith's block to the newest user message and counts once per anchoring")
    func reHitMovesAndCounts() async throws {
        let provider = ScriptedProvider(Self.replies(3))
        let harness = await Self.makeSmith(provider: provider)
        await harness.agent.start()
        try await Self.sendUserMessage("\(Self.hitWord) to staging", to: harness, awaitingRequestCount: 1, from: provider)
        #expect(await Self.injectionCount(harness) == 1)

        try await Self.sendUserMessage("how long will it take?", to: harness, awaitingRequestCount: 2, from: provider)
        let carried = provider.receivedRequests[1]
        #expect(Self.occurrences(of: Self.memoryText, in: carried) == 1)
        let carryingLast = try #require(carried.last)
        #expect(!Self.text(carryingLast).contains(Self.memoryText))
        #expect(await Self.injectionCount(harness) == 1)

        try await Self.sendUserMessage("then \(Self.hitWord) to production", to: harness, awaitingRequestCount: 3, from: provider)
        await harness.agent.stop()
        let moved = provider.receivedRequests[2]
        #expect(Self.occurrences(of: Self.memoryText, in: moved) == 1)
        let newest = try #require(moved.last)
        #expect(Self.text(newest).contains(Self.memoryText))
        #expect(await Self.injectionCount(harness) == 2)
    }

    /// Protects: a model switch rewrites messages in place (`ModelSwitchHistory.adapt`) and appends
    /// its note, so the carried block stays on its anchor (Antigravity #16).
    /// Fails if: the switch is treated as a dropping rewrite, or the anchor shifts onto the note.
    @Test("a model switch keeps carried memories on their anchors")
    func modelSwitchKeepsCarriedMemories() async throws {
        let firstProvider = ScriptedProvider(Self.replies(1))
        let secondProvider = ScriptedProvider(Self.replies(1))
        let harness = await Self.makeSmith(provider: firstProvider)
        await harness.agent.start()
        let firstText = "\(Self.hitWord) to staging"
        try await Self.sendUserMessage(firstText, to: harness, awaitingRequestCount: 1, from: firstProvider)
        let anchorIndex = try #require(firstProvider.receivedRequests.first?.count) - 1

        await harness.agent.scheduleModelChange(AgentActor.ModelChange(
            provider: secondProvider,
            llmConfig: Self.llmConfig(modelID: "model-b"),
            providerAPIType: .openAICompatible,
            supportsVision: nil,
            supportsDocuments: nil,
            generation: 1
        ))
        try await Self.sendUserMessage("status?", to: harness, awaitingRequestCount: 1, from: secondProvider)
        await harness.agent.stop()

        let switched = try #require(secondProvider.receivedRequests.first)
        #expect(Self.text(switched[anchorIndex]).contains(firstText))
        #expect(Self.text(switched[anchorIndex]).contains(Self.memoryText))
        #expect(Self.occurrences(of: Self.memoryText, in: switched) == 1)
        #expect(Self.occurrences(of: "This conversation is now continued by", in: switched) == 1)
    }

    /// Protects: `/clear` is a history rewrite: the carried block goes with the history.
    /// Fails if: entries outlive the rewrite and land on whatever message takes their index.
    @Test("/clear drops carried memories")
    func clearDropsCarriedMemories() async throws {
        let provider = ScriptedProvider(Self.replies(2))
        let harness = await Self.makeSmith(provider: provider)
        await harness.agent.start()
        try await Self.sendUserMessage("\(Self.hitWord) to staging", to: harness, awaitingRequestCount: 1, from: provider)
        await harness.agent.resetConversationHistory(orientation: nil)
        try await Self.sendUserMessage("anything new?", to: harness, awaitingRequestCount: 2, from: provider)
        await harness.agent.stop()

        #expect(Self.occurrences(of: Self.memoryText, in: provider.receivedRequests[1]) == 0)
    }

    /// Protects: the prune check counts the block Smith carries AFTER the iteration's first prune (the
    /// block alone can push the request over the threshold), and a sliding-window prune keeps the block
    /// on the final user message it kept.
    /// Fails if: the request goes out unpruned (the carry is not re-checked), or the prune drops the
    /// block it was triggered by (dropAll instead of remapping the kept tail).
    @Test("a carry that crosses the prune threshold prunes, and the block survives the prune")
    func carryCrossingThresholdPrunesAndKeepsBlock() async throws {
        // Budget 2,000 tokens, threshold 1,600 (~4,800 characters). Before the carry the history is
        // about 3,900 characters; the 2,000-character memory takes the request past the threshold.
        let longMemory = "Bastion host notes: " + String(repeating: "x", count: 2_000)
        let config = ModelConfiguration(name: "test", providerID: "test", modelID: "small", maxOutputTokens: 1_000, maxContextTokens: 3_000)
        let provider = ScriptedProvider(Self.replies(2))
        let harness = await Self.makeSmith(provider: provider, memoryText: longMemory, llmConfig: config)
        await harness.agent.start()
        try await Self.sendUserMessage("background " + String(repeating: "a", count: 2_400), to: harness, awaitingRequestCount: 1, from: provider)
        let hitText = "\(Self.hitWord) now " + String(repeating: "b", count: 1_500)
        try await Self.sendUserMessage(hitText, to: harness, awaitingRequestCount: 2, from: provider)
        await harness.agent.stop()

        let first = provider.receivedRequests[0]
        #expect(Self.occurrences(of: "earlier messages were pruned", in: first) == 0)
        let second = provider.receivedRequests[1]
        #expect(Self.occurrences(of: "earlier messages were pruned", in: second) == 1)
        let last = try #require(second.last)
        #expect(Self.text(last).contains(hitText))
        #expect(Self.text(last).contains(longMemory))
        #expect(Self.occurrences(of: longMemory, in: second) == 1)
    }

    /// Protects: the sliding prune sizes its kept tail with the blocks carried on it, since a remapped
    /// block survives the prune.
    /// Fails if: the prune budgets message text alone, keeps a short message carrying a large block,
    /// and sends a request still over the threshold it pruned for.
    @Test("the sliding prune counts carried blocks on the messages it keeps")
    func slidingPruneCountsCarriedBlocks() async throws {
        // Budget 2,000 tokens, threshold 1,600 (~4,800 characters), kept-tail target 700 tokens
        // (~2,100 characters). The short hit message carries a ~3,200-character block; the request
        // after the last message is ~6,000 characters. Counting text only, the tail from the first
        // reply fits the target and the block stays, leaving the request over the threshold.
        let longMemory = "Bastion host notes: " + String(repeating: "x", count: 2_800)
        let config = ModelConfiguration(name: "test", providerID: "test", modelID: "small", maxOutputTokens: 1_000, maxContextTokens: 3_000)
        let provider = ScriptedProvider(Self.replies(3))
        let harness = await Self.makeSmith(provider: provider, memoryText: longMemory, llmConfig: config)
        await harness.agent.start()
        try await Self.sendUserMessage("background " + String(repeating: "a", count: 1_000), to: harness, awaitingRequestCount: 1, from: provider)
        try await Self.sendUserMessage("\(Self.hitWord) now", to: harness, awaitingRequestCount: 2, from: provider)
        #expect(Self.occurrences(of: longMemory, in: provider.receivedRequests[1]) == 1)
        try await Self.sendUserMessage("later " + String(repeating: "c", count: 1_900), to: harness, awaitingRequestCount: 3, from: provider)
        await harness.agent.stop()

        let third = provider.receivedRequests[2]
        #expect(Self.occurrences(of: "earlier messages were pruned", in: third) == 1)
        let thresholdCharacters = 1_600 * 3
        #expect(third.reduce(0) { $0 + Self.text($1).count } <= thresholdCharacters)
    }
}
