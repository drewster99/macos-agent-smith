import Foundation
import Synchronization
import Testing
import SemanticSearch
@testable import AgentSmithKit

/// Phase 2 of the memory-visibility plan: which memories and prior tasks reached each security review,
/// tool-scoping pass and validator verdict — recorded with the result, stamped on the durable channel
/// rows, and counted once per logical prompt.
@Suite("Retrieved memory provenance")
struct RetrievedMemoryProvenanceTests {

    // MARK: - Fixtures

    private static let engine = SemanticSearchEngine()

    private static func memory(_ content: String, tags: [String] = ["t"]) -> MemoryEntry {
        MemoryEntry(content: content, embedding: [1, 0], source: .brown, tags: tags)
    }

    private static func summary(_ title: String, _ text: String) -> TaskSummaryEntry {
        TaskSummaryEntry(id: UUID(), title: title, summary: text, embeddingSourceText: text,
                         embedding: [1, 0], status: .completed, taskCreatedAt: Date())
    }

    private static func results(memories: [MemoryEntry], summaries: [TaskSummaryEntry] = []) -> SemanticSearchResults {
        SemanticSearchResults(
            memories: memories.map { MemorySearchResult(memory: $0, similarity: 0.9, textScore: 0.5, rrfScore: 0.1) },
            taskSummaries: summaries.map { TaskSummarySearchResult(summary: $0, similarity: 0.8, textScore: 0.5, rrfScore: 0.1) }
        )
    }

    /// Counts retrievals and the IDs handed to `recordInjections`.
    private final class MemoryAccessProbe: Sendable {
        private struct State {
            var retrievals: [RetrievalSource] = []
            var recordedBatches: [[UUID]] = []
        }
        private let state = Mutex(State())
        let results: SemanticSearchResults
        let store: MemoryStore

        init(results: SemanticSearchResults, store: MemoryStore) {
            self.results = results
            self.store = store
        }

        var retrievals: [RetrievalSource] { state.withLock { $0.retrievals } }
        var recordedBatches: [[UUID]] { state.withLock { $0.recordedBatches } }

        var access: EvaluationMemoryAccess {
            EvaluationMemoryAccess(
                retrieve: { source, _ in
                    self.state.withLock { $0.retrievals.append(source) }
                    return self.results
                },
                recordInjections: { ids in
                    self.state.withLock { $0.recordedBatches.append(ids) }
                    await self.store.recordInjections(memoryIDs: ids)
                }
            )
        }
    }

    /// A provider that rejects every request as permanent, so no response ever exists.
    private final class RejectingProvider: LLMProvider, @unchecked Sendable {
        func send(messages: [LLMMessage], tools: [LLMToolDefinition], overrides: LLMCallOverrides) async throws -> LLMResponse {
            throw LLMProviderError.invalidRequest(detail: "rejected for the test")
        }
    }

    private static func seededStore(_ memories: [MemoryEntry]) async -> MemoryStore {
        let store = MemoryStore(engine: engine)
        await store.restore(memories: memories, taskSummaries: [])
        return store
    }

    private static func injectionCount(of id: UUID, in store: MemoryStore) async -> Int? {
        await store.allMemories().first { $0.id == id }?.injectionCount
    }

    private static func makeEvaluator(provider: any LLMProvider, access: EvaluationMemoryAccess,
                                      channel: MessageChannel = MessageChannel()) -> SecurityEvaluator {
        SecurityEvaluator(
            provider: provider,
            systemPrompt: "test system prompt",
            channel: channel,
            abort: { _, _ in },
            hasToolSucceeded: { _ in false },
            hasToolFailed: { _ in false },
            memoryAccess: access
        )
    }

    private static func review(_ evaluator: SecurityEvaluator, toolName: String = "bash") async -> SecurityDisposition {
        await evaluator.evaluate(
            toolName: toolName,
            toolParams: "{\"command\":\"ls\"}",
            toolDescription: "Run a shell command",
            toolParameterDefs: "",
            taskTitle: "Test task",
            taskID: UUID().uuidString,
            taskDescription: "Test desc",
            siblingCalls: nil,
            agentRoleName: "Brown",
            callerRole: .brown,
            toolGroupDescription: nil,
            toolCallID: "call-1",
            evaluatingForAgentID: UUID()
        )
    }

    // MARK: - Security tool review

    @Test("a reviewed call with hits: the record and disposition carry the IDs, and each memory is counted once despite a parse retry")
    func reviewWithHitsRecordsAndCountsOnce() async throws {
        let first = Self.memory("deploys go through make release")
        let second = Self.memory("never touch ~/prod")
        let prior = Self.summary("Earlier deploy", "It worked.")
        let store = await Self.seededStore([first, second])
        let probe = MemoryAccessProbe(results: Self.results(memories: [first, second], summaries: [prior]), store: store)
        // An unparseable answer first: the retry is the same logical prompt and must not recount.
        let provider = MockLLMProvider(responses: [LLMResponse(text: "hmm, thinking"), LLMResponse(text: "SAFE read-only")])
        let evaluator = Self.makeEvaluator(provider: provider, access: probe.access)

        let disposition = await Self.review(evaluator)

        #expect(disposition.approved)
        #expect(provider.callCount == 2)
        #expect(disposition.retrievedContext.memoryIDs == [first.id, second.id])
        #expect(disposition.retrievedContext.taskSummaryIDs == [prior.id])
        let record = try #require(await evaluator.evaluationHistory().last)
        #expect(record.retrievedMemoryIDs == [first.id, second.id])
        #expect(record.retrievedTaskSummaryIDs == [prior.id])
        #expect(probe.recordedBatches == [[first.id, second.id]])
        #expect(await Self.injectionCount(of: first.id, in: store) == 1)
        #expect(await Self.injectionCount(of: second.id, in: store) == 1)
    }

    @Test("an auto-approved call retrieves nothing, records no IDs, counts nothing")
    func autoApprovedCallHasNoProvenance() async throws {
        let entry = Self.memory("irrelevant")
        let store = await Self.seededStore([entry])
        let probe = MemoryAccessProbe(results: Self.results(memories: [entry]), store: store)
        let provider = MockLLMProvider(responses: [LLMResponse(text: "SAFE")])
        let evaluator = Self.makeEvaluator(provider: provider, access: probe.access)
        #expect(SecurityEvaluator.isAutoApproved(toolName: "read_tool_output", role: .brown))

        let disposition = await Self.review(evaluator, toolName: "read_tool_output")

        #expect(disposition.outcome == .autoApproved)
        #expect(disposition.retrievedContext == .nothingRetrieved)
        #expect(probe.retrievals.isEmpty)
        #expect(probe.recordedBatches.isEmpty)
        #expect(try #require(await evaluator.evaluationHistory().last).retrievedMemoryIDs.isEmpty)
        #expect(await Self.injectionCount(of: entry.id, in: store) == 0)
    }

    @Test("a review whose retrieval finds nothing records empty IDs and counts nothing")
    func emptyRetrievalRecordsNothing() async throws {
        let store = await Self.seededStore([])
        let probe = MemoryAccessProbe(results: Self.results(memories: []), store: store)
        let evaluator = Self.makeEvaluator(provider: MockLLMProvider(responses: [LLMResponse(text: "SAFE")]), access: probe.access)

        let disposition = await Self.review(evaluator)

        #expect(disposition.approved)
        #expect(probe.retrievals == [.securityToolReview])
        #expect(disposition.retrievedContext.isEmpty)
        #expect(probe.recordedBatches.isEmpty)
    }

    @Test("a review whose request never gets a response counts nothing, but its record still names what the prompt carried")
    func failedRequestCountsNothing() async throws {
        let entry = Self.memory("deploy notes")
        let store = await Self.seededStore([entry])
        let probe = MemoryAccessProbe(results: Self.results(memories: [entry]), store: store)
        let evaluator = Self.makeEvaluator(provider: RejectingProvider(), access: probe.access)

        let disposition = await Self.review(evaluator)

        guard case .reviewerUnavailable = disposition.outcome else {
            Issue.record("expected reviewerUnavailable, got \(disposition.outcome)")
            return
        }
        #expect(disposition.retrievedContext.memoryIDs == [entry.id])
        #expect(probe.recordedBatches.isEmpty)
        #expect(await Self.injectionCount(of: entry.id, in: store) == 0)
    }

    @Test("the review row stamps the disposition's provenance as typed, durable metadata")
    func reviewRowCarriesProvenance() async throws {
        let entry = Self.memory("stamped")
        let provenance = RetrievedMemoryProvenance(Self.results(memories: [entry]))
        let channel = MessageChannel()
        await AgentActor.postSecurityReviewToChannel(
            disposition: SecurityDisposition(outcome: .approved, message: "ok", retrievedContext: provenance),
            callID: "call-1", agentInstanceID: UUID(), reviewedRole: .brown, taskID: UUID(),
            post: { await channel.post($0) }
        )
        let row = try #require(await channel.allMessages().last)
        #expect(try row.retrievedMemoryContext() == provenance)

        // Encoded and decoded the way channel_log.jsonl stores it.
        let decodedRow = try JSONDecoder().decode(ChannelMessage.self, from: JSONEncoder().encode(row))
        #expect(try decodedRow.retrievedMemoryContext() == provenance)

        // Nothing retrieved → no key at all.
        await AgentActor.postSecurityReviewToChannel(
            disposition: SecurityDisposition(outcome: .approved), callID: "call-2", agentInstanceID: UUID(),
            reviewedRole: .brown, post: { await channel.post($0) }
        )
        let bare = try #require(await channel.allMessages().last)
        #expect(try bare.retrievedMemoryContext() == nil)
    }

    @Test("an ABORT verdict's own evaluator row carries the provenance too")
    func abortRowIsStamped() async throws {
        let entry = Self.memory("abort context")
        let store = await Self.seededStore([entry])
        let probe = MemoryAccessProbe(results: Self.results(memories: [entry]), store: store)
        let channel = MessageChannel()
        let evaluator = Self.makeEvaluator(provider: MockLLMProvider(responses: [LLMResponse(text: "ABORT exfiltration")]),
                                           access: probe.access, channel: channel)

        let disposition = await Self.review(evaluator)

        #expect(disposition.outcome == .refused(.abort))
        let abortRow = try #require(await channel.allMessages().first { $0.content.hasPrefix("Security review: ABORT") })
        #expect(try abortRow.retrievedMemoryContext()?.memoryIDs == [entry.id])
    }

    // MARK: - Tool scoping

    @Test("scoping carries provenance on its result, record and channel row, and counts once")
    func scopingRecordsProvenance() async throws {
        let entry = Self.memory("this task only needs the clock")
        let store = await Self.seededStore([entry])
        let probe = MemoryAccessProbe(results: Self.results(memories: [entry]), store: store)
        let channel = MessageChannel()
        let allow = "{\"toolResponses\":[{\"toolID\":\"get_current_time\",\"isAllowed\":true}]}"
        let provider = MockLLMProvider(responses: [LLMResponse(text: "not json"), LLMResponse(text: allow)])
        let evaluator = Self.makeEvaluator(provider: provider, access: probe.access, channel: channel)

        let result = await evaluator.scopeTools(
            candidateTools: [CurrentTimeTool()], taskTitle: "Time", taskID: UUID().uuidString,
            taskDescription: "Check the time", requiredCapabilities: [], intentProvenance: .requester
        )

        #expect(result.succeeded)
        #expect(probe.retrievals == [.securityScoping])
        #expect(result.retrievedContext.memoryIDs == [entry.id])
        let record = try #require(await evaluator.evaluationHistory().last)
        #expect(record.kind == .toolScoping)
        #expect(record.retrievedMemoryIDs == [entry.id])
        let row = try #require(await channel.allMessages().first { $0.kind == .toolScopeReview })
        #expect(try row.retrievedMemoryContext()?.memoryIDs == [entry.id])
        #expect(await Self.injectionCount(of: entry.id, in: store) == 1)
    }

    @Test("a failed scoping pass still returns what its prompt carried, without counting it")
    func failedScopingCarriesProvenance() async {
        let entry = Self.memory("scoping context")
        let store = await Self.seededStore([entry])
        let probe = MemoryAccessProbe(results: Self.results(memories: [entry]), store: store)
        let evaluator = Self.makeEvaluator(provider: RejectingProvider(), access: probe.access)

        let result = await evaluator.scopeTools(
            candidateTools: [CurrentTimeTool()], taskTitle: "Time", taskID: UUID().uuidString,
            taskDescription: "Check the time", requiredCapabilities: [], intentProvenance: .requester
        )

        #expect(result.succeeded == false)
        #expect(result.retrievedContext.memoryIDs == [entry.id])
        #expect(await Self.injectionCount(of: entry.id, in: store) == 0)
    }

    // MARK: - Accounting rule

    @Test("one logical prompt counts each memory once; a retry that retrieves a new one adds only that one")
    func accountingCountsEachIDOncePerPrompt() async {
        let a = Self.memory("a"), b = Self.memory("b")
        let batches = Mutex<[[UUID]]>([])
        let accounting = MemoryInjectionAccounting { ids in batches.withLock { $0.append(ids) } }
        let firstAttempt = RetrievedMemoryProvenance(Self.results(memories: [a]))
        let retry = RetrievedMemoryProvenance(Self.results(memories: [a, b]))

        await accounting.recordDelivery(of: firstAttempt)   // first response
        await accounting.recordDelivery(of: firstAttempt)   // evidence round of the same attempt
        await accounting.recordDelivery(of: retry)          // the retry's first response
        await accounting.recordDelivery(of: .nothingRetrieved)

        #expect(batches.withLock { $0 } == [[a.id], [b.id]])
    }

    // MARK: - Validator verdict records

    @Test("CriterionVerdictRecord decodes JSON written before provenance existed as unknown with empty IDs")
    func verdictRecordDecodesWithoutNewKey() throws {
        let legacy = """
        {"id":"\(UUID().uuidString)","criterionID":"\(UUID().uuidString)","verdict":{"accepted":{}},
         "validatorName":"default","validatorHash":"h","round":1,"recordedAt":0}
        """
        let record = try JSONDecoder().decode(CriterionVerdictRecord.self, from: Data(legacy.utf8))
        #expect(record.retrievedContext == nil)
        #expect(record.retrievedMemoryIDs.isEmpty)
        #expect(record.retrievedTaskSummaryIDs.isEmpty)
    }

    @Test("CriterionVerdictRecord round-trips its provenance through tasks.json encoding")
    func verdictRecordRoundTrips() throws {
        let provenance = RetrievedMemoryProvenance(Self.results(memories: [Self.memory("m")], summaries: [Self.summary("t", "s")]))
        let record = CriterionVerdictRecord(criterionID: UUID(), verdict: .accepted, validatorName: "default",
                                            validatorHash: "h", round: 1, retrievedContext: provenance)
        let decoded = try JSONDecoder().decode(CriterionVerdictRecord.self, from: JSONEncoder().encode(record))
        #expect(decoded == record)
        #expect(decoded.retrievedMemoryIDs == provenance.memoryIDs)
        #expect(decoded.retrievedTaskSummaryIDs == provenance.taskSummaryIDs)
    }

    @Test("a validator verdict's provenance is the ordered, de-duplicated union of its contributing runs")
    func unionKeepsFirstOccurrenceOrder() {
        let a = Self.memory("a"), b = Self.memory("b"), c = Self.memory("c")
        let prepare = RetrievedMemoryProvenance(Self.results(memories: [b, a]))
        let item = RetrievedMemoryProvenance(Self.results(memories: [a, c]))

        let union = RetrievedMemoryProvenance.union([prepare, item, .nothingRetrieved])

        #expect(union.memoryIDs == [b.id, a.id, c.id])
        #expect(RetrievedMemoryProvenance.union([]) == .nothingRetrieved)
    }

    // MARK: - Snapshot, status lookup, metadata codec

    @Test("snapshots cap the preview and hash content and tags")
    func snapshotPreviewAndHash() {
        let long = Self.memory(String(repeating: "x", count: 500))
        let snapshot = InjectedMemorySnapshot(memory: long)
        #expect(snapshot.preview.count == InjectedMemorySnapshot.previewCharacterLimit + 1)
        #expect(snapshot.preview.hasSuffix("…"))
        #expect(InjectedMemorySnapshot(memory: Self.memory("short")).preview == "short")

        let split = MemoryEntry(id: long.id, content: "c", embedding: [], source: .user, tags: ["a", "b"])
        let joined = MemoryEntry(id: long.id, content: "c", embedding: [], source: .user, tags: ["a b"])
        #expect(InjectedMemorySnapshot.contentHash(of: split) != InjectedMemorySnapshot.contentHash(of: joined))
    }

    @Test("status lookup marks entries unchanged, edited since, or deleted since")
    func statusLookup() {
        let kept = Self.memory("kept")
        let edited = Self.memory("before")
        let removed = Self.memory("gone")
        let prior = Self.summary("Prior", "summary")
        let recorded = RetrievedMemoryProvenance(Self.results(memories: [kept, edited, removed], summaries: [prior]))
        let editedNow = MemoryEntry(id: edited.id, content: "after", embedding: [1, 0], source: .user, tags: edited.tags)

        let lookup = InjectedMemoryStatusLookup(memories: [kept, editedNow], taskSummaries: [prior])

        #expect(recorded.memories.map(lookup.status(ofMemory:)) == [.current, .changed, .deleted])
        #expect(recorded.priorTasks.map(lookup.status(ofPriorTask:)) == [.current])
        #expect(InjectedMemoryStatusLookup(memories: [], taskSummaries: []).status(ofPriorTask: recorded.priorTasks[0]) == .deleted)
    }

    @Test("metadata codec round-trips, and a damaged stamp throws instead of reading as nothing")
    func metadataCodec() throws {
        let provenance = RetrievedMemoryProvenance(Self.results(memories: [Self.memory("m")], summaries: [Self.summary("t", "s")]))
        #expect(try RetrievedMemoryProvenance(metadataValue: provenance.metadataValue) == provenance)

        #expect(throws: RetrievedMemoryProvenance.MetadataDecodingError.notADictionary) {
            try RetrievedMemoryProvenance(metadataValue: .string("x"))
        }
        #expect(throws: RetrievedMemoryProvenance.MetadataDecodingError.missingList("priorTasks")) {
            try RetrievedMemoryProvenance(metadataValue: .dictionary(["memories": .array([])]))
        }
        #expect(throws: RetrievedMemoryProvenance.MetadataDecodingError.malformedEntry(list: "memories", index: 0)) {
            try RetrievedMemoryProvenance(metadataValue: .dictionary([
                "memories": .array([.dictionary(["id": .string("not-a-uuid"), "preview": .string("p"), "contentHash": .string("h")])]),
                "priorTasks": .array([])
            ]))
        }
        let damaged = ChannelMessage(sender: .system, content: "x",
                                     metadata: [ChannelMessage.retrievedMemoryContextMetadataKey: .int(3)])
        #expect(throws: RetrievedMemoryProvenance.MetadataDecodingError.notADictionary) {
            try damaged.retrievedMemoryContext()
        }
    }
}

/// The validator end to end with `.validatorReview` OFF (the shipped default): verdicts record that
/// nothing was retrieved — an empty provenance, not an unknown one.
@Suite("Retrieved memory provenance — validator", .serialized)
struct ValidatorRetrievedMemoryProvenanceTests {

    private func makeRuntime(verdictScript: [String]) -> OrchestrationRuntime {
        let tmpRoot = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("agent-smith-provenance-tests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let testConfiguration = ModelConfiguration(name: "test", providerID: "test", modelID: "test-model")
        let providers: [AgentRole: any LLMProvider] = [
            .smith: MockLLMProvider(responses: [LLMResponse(text: "Standing by.")]),
            .brown: StillThinkingLLMProvider(),
            .securityAgent: MockLLMProvider(responses: [LLMResponse(text: "SAFE")]),
            .summarizer: MockLLMProvider(responses: [LLMResponse(text: "Summarized.")]),
            .validator: MockLLMProvider(responses: verdictScript.map { LLMResponse(text: $0) })
        ]
        let configurations: [AgentRole: ModelConfiguration] = [
            .smith: testConfiguration, .brown: testConfiguration, .securityAgent: testConfiguration,
            .summarizer: testConfiguration, .validator: testConfiguration
        ]
        return OrchestrationRuntime(
            providers: providers,
            configurations: configurations,
            semanticSearchEngine: SemanticSearchEngine(),
            usageStore: UsageStore(persistence: PersistenceManager(testingRoot: tmpRoot)),
            autoAdvanceEnabled: false,
            autoRunInterruptedTasks: false
        )
    }

    @Test("with .validatorReview off, every verdict records an empty (not unknown) provenance")
    func validatorReviewOffRecordsEmpty() async throws {
        let runtime = makeRuntime(verdictScript: ["ACCEPT"])
        #expect(OrchestrationSettings.builtIn.retrieval.beforeValidatorReview == RetrievalToggle(memory: false, task: false))
        let store = await runtime.taskStore
        let task = await store.addTask(title: "Validated task", description: "Do the thing properly.")
        await store.setResult(id: task.id, result: "The thing was done.", commentary: nil, attachments: [])
        await store.setApprovedTools(id: task.id, approvedTools: ["bash", "file_read", "task_complete"])
        await store.driveStatus(id: task.id, to: .validating)

        await runtime.startTaskValidation(taskID: task.id)
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline, await store.task(id: task.id)?.status == .validating {
            try await Task.sleep(nanoseconds: 30_000_000)
        }

        let records = try #require(await store.task(id: task.id)?.validation?.verdictRecords)
        #expect(!records.isEmpty)
        for record in records {
            #expect(record.retrievedContext == .nothingRetrieved)
            #expect(record.retrievedMemoryIDs.isEmpty)
        }
        await runtime.stopAll()
    }
}
