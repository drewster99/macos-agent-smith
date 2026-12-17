import Foundation
import Testing
@testable import AgentSmithKit

/// The retrieval rules for a worker's tool calls (`WorkerToolMemoryRetrieval`), without an agent: the
/// call-only query, the worker floor, the per-retrieval cap, the error section and its de-duplication,
/// the exempt tools, the OFF branch, entry truncation, and the task-level briefing entries.
@Suite("Worker tool memory retrieval rules")
struct WorkerToolMemoryRetrievalTests {

    private static func memory(_ content: String) -> MemoryEntry {
        MemoryEntry(content: content, embedding: [1, 0], source: .user, tags: ["t"])
    }

    private static func hit(_ memory: MemoryEntry, _ similarity: Double) -> MemorySearchResult {
        MemorySearchResult(memory: memory, similarity: similarity, textScore: 0.5, rrfScore: 0.1)
    }

    private static func results(_ hits: [MemorySearchResult]) -> SemanticSearchResults {
        SemanticSearchResults(memories: hits, taskSummaries: [])
    }

    private static let empty = SemanticSearchResults(memories: [], taskSummaries: [])

    /// Records every query and answers each with `answer`.
    private final class LookupRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [String] = []
        let answer: @Sendable (String) -> WorkerToolMemoryLookup
        init(answer: @escaping @Sendable (String) -> WorkerToolMemoryLookup) { self.answer = answer }
        var queries: [String] { lock.withLock { recorded } }
        func lookUp(_ query: String) -> WorkerToolMemoryLookup {
            lock.withLock { recorded.append(query) }
            return answer(query)
        }
    }

    /// Protects: the call query is tool name + arguments and nothing else (the task description
    /// dominated the security review's query and returned the same memories on every call).
    /// Fails if: the query gains other context, or long arguments are embedded whole.
    @Test("the call query is the tool name and arguments, capped")
    func callQueryIsCallOnly() {
        #expect(WorkerToolMemoryRetrieval.callQuery(toolName: "bash", arguments: #"{"command":"ls"}"#) == #"bash {"command":"ls"}"#)
        let long = String(repeating: "x", count: 10_000)
        let query = WorkerToolMemoryRetrieval.callQuery(toolName: "file_write", arguments: long)
        #expect(query.count == WorkerToolMemoryRetrieval.queryCharacterLimit)
        #expect(query.hasPrefix("file_write x"))
    }

    /// Protects: the error query keeps the END of a long error, where a failing command prints it.
    /// Fails if: the head of the output is kept and the error itself is cut away.
    @Test("the error query is the tool name and the tail of the error text")
    func errorQueryKeepsTail() {
        let output = String(repeating: "noise ", count: 1_000) + "fatal: not a git repository"
        let query = WorkerToolMemoryRetrieval.errorQuery(toolName: "bash", errorText: output)
        #expect(query.hasPrefix("bash "))
        #expect(query.hasSuffix("fatal: not a git repository"))
        #expect(query.count <= WorkerToolMemoryRetrieval.queryCharacterLimit)
    }

    /// Protects: the worker floor (stricter than the general gate) and the cap of three hits per
    /// retrieval, memories first.
    /// Fails if: a hit below 0.66 is carried, or a retrieval contributes more than three entries.
    @Test("hits below the worker floor are dropped and each retrieval keeps at most three")
    func floorAndCap() {
        #expect(WorkerToolMemoryRetrieval.cosineFloor == 0.66)
        #expect(WorkerToolMemoryRetrieval.cosineFloor > MemoryStore.memoryInjectionCosineGate)
        let weak = Self.memory("weak")
        let strong = (0..<5).map { Self.memory("strong \($0)") }
        let memories = WorkerToolMemoryRetrieval.memories(
            callResults: Self.results([Self.hit(weak, 0.65)] + strong.map { Self.hit($0, 0.9) }),
            errorResults: Self.empty
        )
        #expect(memories.entries.map(\.identity) == strong.prefix(3).map { .memory($0.id) })
        #expect(memories.provenance.memoryIDs == strong.prefix(3).map(\.id))
        #expect(memories.entries.allSatisfy { $0.section == .memories })
    }

    /// Protects: error hits are listed under their own section, and a memory both retrievals hit on
    /// one call is shown ONCE, under the error.
    /// Fails if: the shared memory appears twice, or under the call heading.
    @Test("an error retrieval gets its own section and wins a memory both retrievals hit")
    func errorSectionAndDedup() {
        let callOnly = Self.memory("call only")
        let shared = Self.memory("shared")
        let errorOnly = Self.memory("error only")
        let memories = WorkerToolMemoryRetrieval.memories(
            callResults: Self.results([Self.hit(callOnly, 0.9), Self.hit(shared, 0.8)]),
            errorResults: Self.results([Self.hit(shared, 0.85), Self.hit(errorOnly, 0.7)])
        )
        #expect(memories.entries.map(\.identity) == [.memory(callOnly.id), .memory(shared.id), .memory(errorOnly.id)])
        #expect(memories.entries.map(\.section) == [.memories, .forError, .forError])
        #expect(memories.provenance.memoryIDs == [callOnly.id, shared.id, errorOnly.id])

        let block = CarriedMemoryFraming.workerToolResult.block(rendering: memories.entries)
        #expect(block.hasPrefix(MemoryContextBoundary.retrievedMemory.opening))
        #expect(block.hasSuffix(MemoryContextBoundary.retrievedMemory.closing))
        #expect(block.components(separatedBy: "shared").count - 1 == 1)
        let errorHeading = try? #require(block.range(of: "FOR THE ERROR"))
        let sharedLine = block.range(of: "shared")
        if let errorHeading, let sharedLine {
            #expect(errorHeading.lowerBound < sharedLine.lowerBound, "the shared memory is listed under the error heading")
        }
    }

    /// Protects: a successful call runs ONE retrieval (the call query); an error runs a second one on
    /// the error text.
    /// Fails if: a success also runs the error query, or an error skips it.
    @Test("a success runs the call query only; an error adds the error query")
    func errorRunsSecondLookup() async {
        let recorder = LookupRecorder { _ in .retrieved(Self.empty) }
        _ = await WorkerToolMemoryRetrieval.retrieve(toolName: "grep", arguments: "{}", output: "found", succeeded: true, lookUp: { recorder.lookUp($0) })
        #expect(recorder.queries == ["grep {}"])
        _ = await WorkerToolMemoryRetrieval.retrieve(toolName: "grep", arguments: "{}", output: "no such file", succeeded: false, lookUp: { recorder.lookUp($0) })
        #expect(recorder.queries == ["grep {}", "grep {}", "grep no such file"])
    }

    /// Protects: a failed call with no error text runs no error lookup.
    /// Fails if: the error query (the bare tool name) runs, labelling generic hits "for the error" and
    /// displacing the call's own hits.
    @Test("a failure with empty output runs the call query only", arguments: ["", "  \n\t "])
    func emptyErrorSkipsErrorLookup(output: String) async {
        let recorder = LookupRecorder { _ in .retrieved(Self.empty) }
        _ = await WorkerToolMemoryRetrieval.retrieve(toolName: "bash", arguments: "{}", output: output, succeeded: false, lookUp: { recorder.lookUp($0) })
        #expect(recorder.queries == ["bash {}"])
    }

    /// Protects: the memory tools, `read_tool_output` and the orchestration tools get no retrieval.
    /// Fails if: any of them is looked up.
    @Test("exempt tools are never looked up", arguments: [
        "save_memory", "search_memory", "read_tool_output", "task_update", "task_complete",
        "request_help", "report_precondition_unmet", "reply_to_user", "wait_for_child_tasks"
    ])
    func exemptTools(toolName: String) async {
        let recorder = LookupRecorder { _ in .retrieved(Self.empty) }
        let outcome = await WorkerToolMemoryRetrieval.retrieve(toolName: toolName, arguments: "{}", output: "x", succeeded: false, lookUp: { recorder.lookUp($0) })
        #expect(outcome == .notRetrieved)
        #expect(recorder.queries.isEmpty)
    }

    /// Protects: OFF is reported as its own outcome (the disabled branch), never as "nothing matched",
    /// and an OFF call retrieval runs no error retrieval.
    /// Fails if: OFF reads as an empty retrieval.
    @Test("an OFF retrieval point is the disabled branch")
    func settingOff() async {
        let recorder = LookupRecorder { _ in .settingOff }
        let outcome = await WorkerToolMemoryRetrieval.retrieve(toolName: "bash", arguments: "{}", output: "boom", succeeded: false, lookUp: { recorder.lookUp($0) })
        #expect(outcome == .settingOff)
        #expect(outcome.provenance.isEmpty)
        #expect(recorder.queries.count == 1)
    }

    /// Protects: a long entry is cut to the fixed length and says where the full text is.
    /// Fails if: entries ride whole, or a cut entry does not name `search_memory`.
    @Test("long entries are cut and point at search_memory")
    func truncation() {
        let long = Self.memory(String(repeating: "a", count: 2_000))
        let memories = WorkerToolMemoryRetrieval.memories(callResults: Self.results([Self.hit(long, 0.9)]), errorResults: Self.empty)
        let line = try? #require(memories.entries.first?.renderedLine)
        #expect(line?.contains("full text: `search_memory`") == true)
        #expect((line?.count ?? .max) < WorkerToolMemoryRetrieval.entryCharacterLimit + 120)
        #expect(WorkerToolMemoryRetrieval.truncatedEntryText("short") == "short")
    }

    /// Protects: the task-level entries come from the task's stored copies, typed — a copy without a
    /// source ID is `.unattributedMemory` (not counted), a prior task is `.priorTask`.
    /// Fails if: an unattributed copy is dropped or given a made-up memory ID.
    @Test("briefing entries are typed from the task's stored memories and prior tasks")
    func briefingEntries() async {
        let store = TaskStore()
        let task = await store.addTask(title: "T", description: "d")
        let attributedID = UUID(), priorID = UUID()
        await store.setRelevantContext(
            id: task.id,
            memories: [
                RelevantMemory(content: "attributed", tags: [], similarity: 0.8, memoryID: attributedID),
                RelevantMemory(content: "legacy copy", tags: [], similarity: 0.7)
            ],
            priorTasks: [RelevantPriorTask(taskID: priorID, title: "Earlier", summary: "did it", similarity: 0.75)]
        )
        let stored = try? #require(await store.task(id: task.id))
        let entries = stored.map(CarriedMemoryEntry.taskBriefingEntries(for:)) ?? []
        #expect(entries.map(\.identity) == [.memory(attributedID), .unattributedMemory(content: "legacy copy"), .priorTask(priorID)])
        #expect(entries.map(\.section) == [.memories, .memories, .priorTasks])
        #expect(CarriedMemoryEntry.taskBriefingEntries(for: task).isEmpty, "a task with no stored context seeds nothing")
    }

    /// Protects: `search_memory` is offered to a worker whatever scoping picked, and a global Never or
    /// a per-task Off still removes it.
    /// Fails if: it is missing from the default set, or a restriction no longer wins.
    @Test("search_memory is approved for workers by default; Never and per-task Off remove it")
    func searchMemoryApprovedByDefault() {
        let name = "search_memory"
        let candidates: Set<String> = [name, "bash"]
        let base = Set(["bash"]).union(ToolPolicy.workerToolsApprovedByDefault)
        #expect(ToolPolicy.effectiveApprovedTools(base: base, candidates: candidates, globalPolicies: [:], taskOverrides: [:]).contains(name))
        #expect(!ToolPolicy.effectiveApprovedTools(base: base, candidates: candidates, globalPolicies: [name: .never], taskOverrides: [:]).contains(name))
        #expect(!ToolPolicy.effectiveApprovedTools(base: base, candidates: candidates, globalPolicies: [:], taskOverrides: [name: false]).contains(name))
        #expect(!SecurityEvaluator.isAutoApproved(toolName: name, role: .brown), "its calls stay reviewed (user decision 2026-12-16)")
    }
}

/// `beforeWorkerToolResult` decodes like every other retrieval point: a resolved file missing it gets
/// the built-in default, an override missing it inherits.
@Suite("Worker tool-result retrieval setting")
struct WorkerToolResultRetrievalSettingTests {

    private static func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(type, from: Data(json.utf8))
    }

    /// Protects: the shipped default (memory ON, prior tasks OFF) and the source wiring.
    @Test("the built-in default is memory on, prior tasks off")
    func builtInDefault() {
        #expect(OrchestrationSettings.builtIn.retrieval.beforeWorkerToolResult == RetrievalToggle(memory: true, task: false))
        #expect(OrchestrationSettings.builtIn.retrieval.toggle(for: .workerToolResult) == RetrievalToggle(memory: true, task: false))
        #expect(RetrievalSource.workerToolResult.rawValue == "worker-tool-result")
    }

    /// Protects: a settings file (session state, downloaded defaults) written before the point existed.
    /// Fails if: the missing key throws or resolves to anything but the built-in default.
    @Test("a resolved retrieval block without the key gets the built-in default")
    func resolvedMissingKey() throws {
        let decoded = try Self.decode(RetrievalSettings.self, """
            {"newTask":{"memory":true,"task":true},"userMessage":{"memory":true,"task":false},
             "beforeValidatorReview":{"memory":false,"task":false},"beforeSecurityScoping":{"memory":false,"task":false},
             "beforeSecurityToolReview":{"memory":false,"task":false}}
            """)
        #expect(decoded.beforeWorkerToolResult == OrchestrationSettings.builtIn.retrieval.beforeWorkerToolResult)
        #expect(decoded.beforeSecurityToolReview == RetrievalToggle(memory: false, task: false))
    }

    /// Protects: an app-wide or session override written before the point existed inherits it.
    /// Fails if: the missing key throws or overrides the lower layer.
    @Test("an override without the key inherits")
    func overrideMissingKey() throws {
        let decoded = try Self.decode(OrchestrationSettingsOverride.self, #"{"retrieval":{"userMessage":{"memory":false}}}"#)
        #expect(decoded.retrieval.beforeWorkerToolResult.isEmpty)
        #expect(OrchestrationSettings.builtIn.applying(decoded).retrieval.beforeWorkerToolResult == RetrievalToggle(memory: true, task: false))
    }

    /// Protects: an override that sets only this point is not normalized away as empty, applies, and
    /// round-trips.
    @Test("an override of only this point is kept, applies and round-trips")
    func overrideRoundTrip() throws {
        let override = OrchestrationSettingsOverride(retrieval: RetrievalSettingsOverride(beforeWorkerToolResult: RetrievalToggleOverride(memory: false)))
        #expect(!override.isEmpty)
        #expect(OrchestrationSettings.builtIn.applying(override).retrieval.beforeWorkerToolResult == RetrievalToggle(memory: false, task: false))
        let roundTripped = try JSONDecoder().decode(OrchestrationSettingsOverride.self, from: JSONEncoder().encode(override))
        #expect(roundTripped == override)
        let resolved = try JSONDecoder().decode(OrchestrationSettings.self, from: JSONEncoder().encode(OrchestrationSettings.builtIn))
        #expect(resolved == OrchestrationSettings.builtIn)
    }

    /// Protects: the shipped defaults file carries the point with the documented default.
    /// Fails if: the bundled JSON and `builtIn` disagree.
    @Test("the shipped defaults file carries the point")
    func shippedDefaultsFile() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("AgentSmith/AgentSmith/Resources/orchestration_defaults.json")
        let decoded = try JSONDecoder().decode(OrchestrationSettings.self, from: Data(contentsOf: url))
        #expect(decoded.retrieval.beforeWorkerToolResult == RetrievalToggle(memory: true, task: false))
        #expect(decoded == OrchestrationSettings.builtIn)
    }

    /// Protects: the runtime answers OFF as the disabled branch, read from its resolved settings.
    /// Fails if: OFF reaches the search or reads as "nothing matched".
    @Test("the runtime reports OFF as the disabled branch")
    func runtimeOff() async {
        let runtime = OrchestrationRuntime(
            providers: [:],
            configurations: [:],
            providerAPITypes: [:],
            agentTuning: [:],
            semanticSearchEngine: SemanticSearchEngine(),
            usageStore: UsageStore(persistence: PersistenceManager(testingRoot: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))),
            autoAdvanceEnabled: false,
            autoRunInterruptedTasks: false,
            memoryStore: nil
        )
        await runtime.setOrchestrationSettings(OrchestrationSettings.builtIn.applying(OrchestrationSettingsOverride(
            retrieval: RetrievalSettingsOverride(beforeWorkerToolResult: RetrievalToggleOverride(memory: false, task: false))
        )))
        guard case .settingOff = await runtime.lookUpWorkerToolMemories(query: "bash {}") else {
            Issue.record("OFF was not reported as the disabled branch")
            return
        }
    }
}
