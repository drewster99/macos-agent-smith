import Foundation
import Testing
import SwiftLLMKit
@testable import AgentSmithKit

/// The carried-memory table (`CarriedMemories`): memory blocks ride on a COPY of the history at
/// request time, move on a re-hit, expire, are capped, follow or drop on a history rewrite, are counted
/// once per anchoring, and invalidate preserved thinking only where the endpoint needs it stripped.
@Suite("Carried memories")
struct CarriedMemoriesTests {

    // MARK: Fixtures

    private static let sharedCallID = "call_0"

    private static func memory(_ text: String, id: UUID = UUID()) -> CarriedMemoryEntry {
        CarriedMemoryEntry(identity: .memory(id), section: .memories, renderedLine: "- \(text)")
    }

    private static func thinkingAssistant(_ label: String) -> LLMMessage {
        .assistant(from: LLMResponse(
            toolCalls: [LLMToolCall(id: sharedCallID, name: "bash", arguments: "{\"n\":\"\(label)\"}")],
            continuation: ProviderContinuation(anthropicThinkingBlocks: [
                AnthropicThinkingBlock(thinking: "thinking \(label)", signature: "sig-\(label)")
            ])
        ))
    }

    /// `[system, user, assistant(call_0), result, assistant(call_0), result]` — both results answer a
    /// call named `call_0`, as servers that reuse the id every turn produce.
    private static func history(turns: Int = 2) -> [LLMMessage] {
        var messages: [LLMMessage] = [.system("system"), .user("do the task")]
        for turn in 0..<turns {
            messages.append(thinkingAssistant("\(turn)"))
            messages.append(.toolResult("result \(turn)", callID: sharedCallID))
        }
        return messages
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

    private static func anchor(_ index: Int, generation: Int = 0) -> CarriedMemoryAnchor {
        CarriedMemoryAnchor(historyIndex: index, historyRewriteCount: generation)
    }

    private static func prepare(
        _ table: inout CarriedMemories,
        _ history: [LLMMessage],
        generation: Int = 0,
        replay: PreservedThinkingReplay = .requestMustOmitInvalidatedBlocks
    ) -> CarriedMemoryRequest {
        table.prepareRequest(from: history, historyRewriteCount: generation, thinkingReplay: replay)
    }

    // MARK: Placement

    /// Protects: a block is appended to its anchor message in the request copy only — a tool result's
    /// content and a user turn's text both END with it; no other message changes.
    /// Fails if: the block is written elsewhere, prepended, or the copy is not the request.
    @Test("a carried block ends its anchor message in the request and touches nothing else")
    func blockEndsAnchorInRequestCopy() {
        var table = CarriedMemories()
        let history = Self.history()
        table.record([Self.memory("tool fact")], anchoredAt: Self.anchor(3), framing: .smithAutoContext, pinned: false)
        table.record([Self.memory("user fact")], anchoredAt: Self.anchor(1), framing: .smithAutoContext, pinned: false)

        let request = Self.prepare(&table, history)

        for index in [1, 3] {
            let sent = Self.text(request.messages[index])
            #expect(sent.hasPrefix(Self.text(history[index]) + "\n\n" + MemoryContextBoundary.autoMemory.opening))
            #expect(sent.hasSuffix(MemoryContextBoundary.autoMemory.closing))
        }
        #expect(Self.text(request.messages[3]).contains("- tool fact"))
        #expect(Self.text(request.messages[1]).contains("- user fact"))
        for index in [0, 2, 4, 5] {
            #expect(request.messages[index] == history[index])
        }
        #expect(request.carriedCharacterCount
            == (Self.text(request.messages[1]).count - Self.text(history[1]).count)
            + (Self.text(request.messages[3]).count - Self.text(history[3]).count))
    }

    /// Protects: anchors are history indexes, so two results answering a reused `call_0` keep their
    /// memories apart.
    /// Fails if: anchoring keys on the tool-call id (both results would match).
    @Test("two results with the same call_0 id: the memory stays on the result it was anchored on")
    func reusedToolCallIDsKeepTheirOwnMemory() {
        var table = CarriedMemories()
        let history = Self.history()
        table.record([Self.memory("second only")], anchoredAt: Self.anchor(5), framing: .smithAutoContext, pinned: false)

        let request = Self.prepare(&table, history)

        #expect(Self.text(request.messages[5]).contains("- second only"))
        #expect(request.messages[3] == history[3])
    }

    /// Protects: a message that cannot carry a block (assistant turn) or an index past the history
    /// drops its entries instead of corrupting the request.
    /// Fails if: the anchor check is removed (a block on an assistant turn, or an out-of-range trap).
    @Test("an anchor that names no carrying message drops its entries", arguments: [2, 9])
    func unanchorableEntriesAreDropped(index: Int) {
        var table = CarriedMemories()
        let history = Self.history()
        table.record([Self.memory("lost")], anchoredAt: Self.anchor(index), framing: .smithAutoContext, pinned: false)

        let request = Self.prepare(&table, history)

        #expect(request.messages == history)
        #expect(table.isEmpty)
    }

    // MARK: Moves, expiry, cap

    /// Protects: a re-hit MOVES an entry — one copy, on the newest anchor.
    /// Fails if: a re-hit adds a second copy or leaves the entry on its old anchor.
    @Test("a re-hit moves the entry to the newest anchor: exactly one copy")
    func reHitMoves() {
        var table = CarriedMemories()
        let id = UUID()
        table.record([Self.memory("gotcha", id: id)], anchoredAt: Self.anchor(3), framing: .smithAutoContext, pinned: false)
        _ = table.requestDelivered(Self.prepare(&table, Self.history(turns: 1)), currentHistoryRewriteCount: 0)

        let longer = Self.history(turns: 2)
        table.record([Self.memory("gotcha", id: id)], anchoredAt: Self.anchor(5), framing: .smithAutoContext, pinned: false)
        let request = Self.prepare(&table, longer)

        #expect(Self.occurrences(of: "- gotcha", in: request.messages) == 1)
        #expect(Self.text(request.messages[5]).contains("- gotcha"))
        #expect(request.messages[3] == longer[3])
    }

    /// Protects: an entry without a re-hit rides exactly `carriedMemoryMaximumTurns` delivered
    /// requests, then is dropped.
    /// Fails if: the expiry is off by one, or never happens.
    @Test("an entry with no re-hit rides 10 turns, then disappears from the request")
    func expiresAfterMaximumTurns() {
        var table = CarriedMemories()
        let history = Self.history()
        table.record([Self.memory("fading")], anchoredAt: Self.anchor(3), framing: .smithAutoContext, pinned: false)

        for _ in 1...CarriedMemories.carriedMemoryMaximumTurns {
            let request = Self.prepare(&table, history)
            #expect(Self.occurrences(of: "- fading", in: request.messages) == 1)
            _ = table.requestDelivered(request, currentHistoryRewriteCount: 0)
        }
        let expired = Self.prepare(&table, history)
        #expect(Self.occurrences(of: "- fading", in: expired.messages) == 0)
        #expect(table.isEmpty)
    }

    /// Protects: a turn is a DELIVERED request — failed attempts (a retry streak) do not age an entry
    /// the model has not seen.
    /// Fails if: `prepareRequest` advances the turn.
    @Test("failed attempts do not age a carried entry")
    func failedAttemptsDoNotAge() {
        var table = CarriedMemories()
        let history = Self.history()
        table.record([Self.memory("patient")], anchoredAt: Self.anchor(3), framing: .smithAutoContext, pinned: false)

        for _ in 0..<(CarriedMemories.carriedMemoryMaximumTurns * 2) {
            _ = Self.prepare(&table, history)
        }
        #expect(Self.occurrences(of: "- patient", in: Self.prepare(&table, history).messages) == 1)
    }

    /// Protects: at most 9 entries; the oldest last hit is evicted first, and within one batch the
    /// earlier position.
    /// Fails if: the cap is missing, or the newest is evicted.
    @Test("more than 9 carried: the oldest last hit is dropped first")
    func capEvictsOldestHit() {
        var table = CarriedMemories()
        let ids = (0..<11).map { _ in UUID() }
        let entries = ids.enumerated().map { Self.memory("m\($0.offset)", id: $0.element) }
        // Nine across separate batches, then two more in one batch.
        for entry in entries.prefix(9) {
            table.record([entry], anchoredAt: Self.anchor(3), framing: .smithAutoContext, pinned: false)
        }
        table.record(Array(entries.suffix(2)), anchoredAt: Self.anchor(5), framing: .smithAutoContext, pinned: false)

        #expect(table.count == CarriedMemories.carriedMemoryMaximumCount)
        #expect(table.anchor(of: .memory(ids[0])) == nil)
        #expect(table.anchor(of: .memory(ids[1])) == nil)
        #expect(table.anchor(of: .memory(ids[2])) != nil)
        #expect(table.anchor(of: .memory(ids[10])) != nil)
    }

    /// Protects: pinned briefing entries do not count toward the cap, so a task's six pins leave all
    /// nine slots for hits, and eviction still takes the oldest unpinned hit.
    /// Fails if: pins count toward the cap (a failed call's error hits would evict its own call hits
    /// before any request carried them).
    @Test("pinned entries do not count toward the cap")
    func pinnedEntriesDoNotCountTowardCap() {
        var table = CarriedMemories()
        let pinnedIDs = (0..<6).map { _ in UUID() }
        table.record(pinnedIDs.enumerated().map { Self.memory("pin\($0.offset)", id: $0.element) },
                     anchoredAt: Self.anchor(1), framing: .workerTaskBriefing, pinned: true)
        let hitIDs = (0..<10).map { _ in UUID() }
        for (offset, id) in hitIDs.prefix(9).enumerated() {
            table.record([Self.memory("hit\(offset)", id: id)], anchoredAt: Self.anchor(3), framing: .workerToolResult, pinned: false)
        }
        #expect(table.count == 6 + CarriedMemories.carriedMemoryMaximumCount)

        table.record([Self.memory("hit9", id: hitIDs[9])], anchoredAt: Self.anchor(5), framing: .workerToolResult, pinned: false)
        #expect(table.count == 6 + CarriedMemories.carriedMemoryMaximumCount)
        #expect(table.anchor(of: .memory(hitIDs[0])) == nil)
        #expect(table.anchor(of: .memory(hitIDs[9])) != nil)
        #expect(pinnedIDs.allSatisfy { table.anchor(of: .memory($0)) == Self.anchor(1) })
    }

    /// Protects: a re-hit refreshes an entry's age for eviction, so it is not the oldest any more.
    /// Fails if: eviction orders by first hit instead of last hit.
    @Test("a re-hit entry is not evicted ahead of entries hit after its first hit")
    func reHitRefreshesEvictionOrder() {
        var table = CarriedMemories()
        let ids = (0..<10).map { _ in UUID() }
        for (offset, id) in ids.prefix(9).enumerated() {
            table.record([Self.memory("m\(offset)", id: id)], anchoredAt: Self.anchor(3), framing: .smithAutoContext, pinned: false)
        }
        table.record([Self.memory("m0", id: ids[0])], anchoredAt: Self.anchor(5), framing: .smithAutoContext, pinned: false)
        table.record([Self.memory("m9", id: ids[9])], anchoredAt: Self.anchor(5), framing: .smithAutoContext, pinned: false)

        #expect(table.anchor(of: .memory(ids[0])) != nil)
        #expect(table.anchor(of: .memory(ids[1])) == nil)
    }

    /// Protects: a pinned entry (briefing memories) never expires, is never moved by an ordinary hit,
    /// and is never evicted.
    /// Fails if: pins are aged, moved or evicted like ordinary entries.
    @Test("a pinned entry never expires, moves or is evicted")
    func pinnedEntryStays() {
        var table = CarriedMemories()
        let pinnedID = UUID()
        let history = Self.history()
        table.record([Self.memory("pinned", id: pinnedID)], anchoredAt: Self.anchor(1), framing: .smithAutoContext, pinned: true)
        table.record([Self.memory("pinned", id: pinnedID)], anchoredAt: Self.anchor(5), framing: .smithAutoContext, pinned: false)
        for offset in 0..<CarriedMemories.carriedMemoryMaximumCount {
            table.record([Self.memory("other \(offset)")], anchoredAt: Self.anchor(3), framing: .smithAutoContext, pinned: false)
        }
        for _ in 0..<(CarriedMemories.carriedMemoryMaximumTurns + 2) {
            _ = table.requestDelivered(Self.prepare(&table, history), currentHistoryRewriteCount: 0)
        }

        #expect(table.anchor(of: .memory(pinnedID)) == Self.anchor(1))
        #expect(Self.text(Self.prepare(&table, history).messages[1]).contains("- pinned"))
    }

    // MARK: Rewrites

    /// Protects: a history rewrite that removes or reorders messages drops every carried entry.
    /// Fails if: entries survive a rewrite and ride on whatever message now has their index.
    @Test("a history rewrite drops every carried entry")
    func rewriteDropsAll() {
        var table = CarriedMemories()
        table.record([Self.memory("old")], anchoredAt: Self.anchor(3), framing: .smithAutoContext, pinned: true)
        table.historyRewritten(to: 1, anchors: .dropAll)

        let request = Self.prepare(&table, Self.history(), generation: 1)

        #expect(table.isEmpty)
        #expect(Self.occurrences(of: "- old", in: request.messages) == 0)
    }

    /// Protects: a rebuild that keeps the last exchange remaps the anchors inside it to their new
    /// indexes and drops the rest (Antigravity #3).
    /// Fails if: the remap is ignored (the just-retrieved hit is wiped) or misapplied.
    @Test("a rebuild that keeps the last exchange remaps its anchors")
    func rebuildRemapsKeptExchange() {
        var table = CarriedMemories()
        let keptID = UUID()
        let droppedID = UUID()
        table.record([Self.memory("dropped", id: droppedID)], anchoredAt: Self.anchor(3), framing: .smithAutoContext, pinned: false)
        table.record([Self.memory("kept", id: keptID)], anchoredAt: Self.anchor(5), framing: .smithAutoContext, pinned: false)

        // Old exchange 4..<6 lands at 2..<4 after [system, briefing].
        table.historyRewritten(to: 1, anchors: .remap { (4..<6).contains($0) ? 2 + ($0 - 4) : nil })
        let rebuilt: [LLMMessage] = [.system("system"), .user("briefing"), Self.thinkingAssistant("1"), .toolResult("result 1", callID: Self.sharedCallID)]
        let request = Self.prepare(&table, rebuilt, generation: 1)

        #expect(table.anchor(of: .memory(keptID)) == Self.anchor(3, generation: 1))
        #expect(table.anchor(of: .memory(droppedID)) == nil)
        #expect(Self.text(request.messages[3]).contains("- kept"))
    }

    // MARK: Injection counting

    /// Protects: `requestDelivered` returns a memory once when first anchored, not when carried again,
    /// and again after a move; only entries with a memory ID are counted; an undelivered attempt
    /// counts nothing.
    /// Fails if: counting moves to prepare, repeats on every carry, or counts prior tasks.
    @Test("injections count a first delivery and a move, never a carry")
    func injectionCounting() {
        var table = CarriedMemories()
        let memoryID = UUID()
        let entries = [
            Self.memory("counted", id: memoryID),
            CarriedMemoryEntry(identity: .priorTask(UUID()), section: .priorTasks, renderedLine: "- task"),
            CarriedMemoryEntry(identity: .unattributedMemory(content: "legacy"), section: .memories, renderedLine: "- legacy")
        ]
        table.record(entries, anchoredAt: Self.anchor(3), framing: .smithAutoContext, pinned: false)

        _ = Self.prepare(&table, Self.history())   // an attempt that failed: never delivered
        #expect(table.requestDelivered(Self.prepare(&table, Self.history()), currentHistoryRewriteCount: 0) == [memoryID])
        #expect(table.requestDelivered(Self.prepare(&table, Self.history()), currentHistoryRewriteCount: 0).isEmpty)

        table.record([Self.memory("counted", id: memoryID)], anchoredAt: Self.anchor(5), framing: .smithAutoContext, pinned: false)
        #expect(table.requestDelivered(Self.prepare(&table, Self.history()), currentHistoryRewriteCount: 0) == [memoryID])
    }

    // MARK: Preserved thinking

    /// Protects: when a block BEFORE an assistant turn changes after that turn was generated, the
    /// turn's Anthropic thinking is stripped from the request when the endpoint has no
    /// `block_binding`, and kept when it does (Antigravity #1); earlier turns keep theirs, and the
    /// stripping persists.
    /// Fails if: invalidation is not tracked, strips the wrong turns, or ignores the endpoint.
    @Test("a moved block strips later thinking only without block_binding", arguments: [
        PreservedThinkingReplay.requestMustOmitInvalidatedBlocks, .endpointDropsInvalidatedBlocks
    ])
    func movedBlockInvalidatesLaterThinking(replay: PreservedThinkingReplay) {
        var table = CarriedMemories()
        let id = UUID()
        table.record([Self.memory("moving", id: id)], anchoredAt: Self.anchor(3), framing: .smithAutoContext, pinned: false)
        _ = table.requestDelivered(Self.prepare(&table, Self.history(turns: 1), replay: replay), currentHistoryRewriteCount: 0)

        // The model answered (turn at 4, generated WITH the block at 3); its result re-hits the memory.
        table.record([Self.memory("moving", id: id)], anchoredAt: Self.anchor(5), framing: .smithAutoContext, pinned: false)
        let request = Self.prepare(&table, Self.history(turns: 2), replay: replay)
        _ = table.requestDelivered(request, currentHistoryRewriteCount: 0)
        let later = Self.prepare(&table, Self.history(turns: 3), replay: replay)

        #expect(request.messages[2].continuation?.anthropicThinkingBlocks != nil)
        for sent in [request, later] {
            let stripped = sent.messages[4].continuation?.anthropicThinkingBlocks == nil
            #expect(stripped == (replay == .requestMustOmitInvalidatedBlocks))
        }
        #expect(later.messages[6].continuation?.anthropicThinkingBlocks != nil)
    }

    /// Protects: a block added to the newest result (a message the delivered request did not have)
    /// invalidates nothing.
    /// Fails if: every rendering change strips thinking, losing reasoning on every hit.
    @Test("a block on the newest result strips no thinking")
    func newAnchorStripsNothing() {
        var table = CarriedMemories()
        _ = table.requestDelivered(Self.prepare(&table, Self.history(turns: 1)), currentHistoryRewriteCount: 0)
        table.record([Self.memory("fresh")], anchoredAt: Self.anchor(5), framing: .smithAutoContext, pinned: false)

        let request = Self.prepare(&table, Self.history(turns: 2))

        #expect(request.messages[2].continuation?.anthropicThinkingBlocks != nil)
        #expect(request.messages[4].continuation?.anthropicThinkingBlocks != nil)
    }

    /// Protects: the mapping follows SwiftLLMKit's `block_binding` decision.
    /// Fails if: a third-party Anthropic-compatible endpoint is treated as dropping blocks itself.
    @Test("only Anthropic's own API drops invalidated thinking itself", arguments: [
        ("https://api.anthropic.com", true),
        ("https://API.Anthropic.com/v1/messages", true),
        ("https://api.z.ai/api/anthropic", false),
        ("http://localhost:4000", false)
    ])
    func endpointMapping(endpoint: String, drops: Bool) throws {
        let provider = ModelProvider(id: "p", name: "p", apiType: .anthropic, endpoint: try #require(URL(string: endpoint)))
        #expect((PreservedThinkingReplay(provider: provider) == .endpointDropsInvalidatedBlocks) == drops)
    }

    // MARK: Context accounting

    /// Protects: the usage baseline already counts the blocks its request carried, so an estimate
    /// adds only the NET change (Codex #15): zero right after delivery, the new block for a new hit,
    /// negative once a block will expire; a range counts only the anchors inside it.
    /// Fails if: the baseline is not recorded, or the full carried size is added twice.
    @Test("context accounting applies only the net carried change since the usage baseline")
    func netCarriedAccounting() {
        var table = CarriedMemories()
        let history = Self.history()
        table.record([Self.memory("first")], anchoredAt: Self.anchor(3), framing: .smithAutoContext, pinned: false)
        let delivered = Self.prepare(&table, history)
        _ = table.requestDelivered(delivered, currentHistoryRewriteCount: 0)
        let baseline = table.carriedCharactersAtUsageBaseline
        #expect(baseline == delivered.carriedCharacterCount)
        #expect(table.upcomingCarriedCharacterCount(history: history, historyRewriteCount: 0) == baseline)
        #expect(table.upcomingCarriedCharacterCount(history: history, historyRewriteCount: 0, anchorRange: 0..<3) == 0)

        table.record([Self.memory("second")], anchoredAt: Self.anchor(5), framing: .smithAutoContext, pinned: false)
        let added = table.upcomingCarriedCharacterCount(history: history, historyRewriteCount: 0, anchorRange: 5..<6)
        #expect(added > 0)
        #expect(table.upcomingCarriedCharacterCount(history: history, historyRewriteCount: 0) - baseline == added)

        for _ in 1..<CarriedMemories.carriedMemoryMaximumTurns {
            _ = table.requestDelivered(Self.prepare(&table, history), currentHistoryRewriteCount: 0)
        }
        // "first" expires with the next request; "second" (hit one turn later) still rides.
        let net = table.upcomingCarriedCharacterCount(history: history, historyRewriteCount: 0) - table.carriedCharactersAtUsageBaseline
        #expect(net == -baseline)
    }

    // MARK: Smith framing

    /// Protects: one anchor lists memories before prior tasks whatever the hit order, inside one
    /// `[AUTO_MEMORY_CONTEXT]` block.
    /// Fails if: entries render in raw hit order or as one block per hit.
    @Test("an anchor's block lists memories, then prior tasks, in one block")
    func smithBlockSections() throws {
        var table = CarriedMemories()
        table.record([
            CarriedMemoryEntry(identity: .priorTask(UUID()), section: .priorTasks, renderedLine: "- task line"),
            Self.memory("memory line")
        ], anchoredAt: Self.anchor(1), framing: .smithAutoContext, pinned: false)

        let sent = Self.text(Self.prepare(&table, Self.history()).messages[1])

        #expect(Self.occurrences(of: MemoryContextBoundary.autoMemory.opening, in: [.user(sent)]) == 1)
        let memoryRange = try #require(sent.range(of: "- memory line"))
        let taskRange = try #require(sent.range(of: "- task line"))
        #expect(memoryRange.lowerBound < taskRange.lowerBound)
    }
}
