import Foundation

/// What the worker tool-result retrieval point (`RetrievalSource.workerToolResult`) answered for one
/// query.
public enum WorkerToolMemoryLookup: Sendable {
    /// The point is switched off in the resolved orchestration settings (both corpora): the disabled
    /// branch, which the worker reports rather than reading as "nothing matched".
    case settingOff
    /// The search ran. Empty results mean nothing was found, or the search failed (which the runtime
    /// reports itself, `retrieveContext`).
    case retrieved(SemanticSearchResults)
}

/// The memories one executed worker tool call carries on its result: the hits of the CALL retrieval
/// and, for an error result, of the ERROR retrieval, already gated, capped and de-duplicated.
struct WorkerToolCallMemories: Sendable, Equatable {
    /// In carrying order: call hits, then error hits. An entry both retrievals hit appears once, as an
    /// error hit — the error is the more specific reason it was found.
    let entries: [CarriedMemoryEntry]
    /// The same entries as typed provenance for the transcript's tool-output row: the RAW hits of
    /// this call, before any later call in the batch moved one of them elsewhere.
    let provenance: RetrievedMemoryProvenance

    var isEmpty: Bool { entries.isEmpty }
}

/// Memory retrieval for a worker's tool calls (Phase 6 Part B; user decision 2026-12-11, query design
/// 2026-12-16 after the 2026-12-12 measurement).
///
/// Every worker tool call that EXECUTED gets one call retrieval on a call-only query (tool name +
/// arguments — never the task description, which dominated the security review's query and returned
/// the same three memories on nearly every call). An error result also gets an error retrieval (tool
/// name + error text), shown under its own heading. Calls that did not execute — a denial, an
/// unavailable or cancelled review, an unknown tool — get none: there is no result to explain, and
/// retrieving for a refused call would only advertise ways around the refusal.
///
/// The hits are carried (`CarriedMemories`, framing `.workerToolResult`) on the call's tool-result
/// message: never written into the history, so they cannot pile up or spill with the output
/// (`ToolResultCap` applies to the tool's own output; the block is added to each request's copy).
enum WorkerToolMemoryRetrieval {

    /// Tools whose results get no memories: the memory tools themselves (their result IS memory),
    /// `read_tool_output` (the call's own earlier output), and the orchestration tools, whose results
    /// are bookkeeping. Attaching memories to them is noise.
    static let exemptToolNames: Set<String> = [
        SaveMemoryTool.toolName, SearchMemoryTool.toolName, ReadToolOutputTool.toolName,
        TaskUpdateTool.toolName, TaskCompleteTool.toolName, RequestHelpTool.toolName,
        ReportPreconditionUnmetTool.toolName, ReplyToUserTool.toolName, WaitForChildTasksTool.toolName
    ]

    /// The most hits one retrieval (call or error) contributes. The carried table's own cap
    /// (`CarriedMemories.carriedMemoryMaximumCount`) bounds everything carried at once.
    static let hitLimitPerRetrieval = 3

    /// The relevance floor applied to every hit, memories and prior tasks alike
    /// (`MemoryStore.workerToolMemoryCosineGate`).
    static let cosineFloor = MemoryStore.workerToolMemoryCosineGate

    /// The longest memory content or prior-task summary shown in a worker block. A carried block
    /// rides on many requests, so each entry is kept short; the full text is one `search_memory` away.
    static let entryCharacterLimit = 600

    /// What ends an entry that was cut at `entryCharacterLimit`.
    static let truncationMarker = "… (cut; full text: `search_memory`)"

    /// The longest query text embedded. Embedding cost grows with length, and a call's arguments can
    /// be a whole file (`file_write`); the tool name and the leading arguments identify the call.
    static let queryCharacterLimit = 2_000

    /// Whether `toolName`'s results never get memories (`exemptToolNames`).
    static func isExempt(_ toolName: String) -> Bool {
        exemptToolNames.contains(toolName)
    }

    /// The CALL query: tool name + arguments, never the task description. The production builder the
    /// retrieval eval should use (`ToolCallRetrievalEvalRunner`).
    static func callQuery(toolName: String, arguments: String) -> String {
        String("\(toolName) \(arguments)".prefix(queryCharacterLimit))
    }

    /// The ERROR query: tool name + the error text. The END of a long error output is kept, because a
    /// failing command prints its error last.
    static func errorQuery(toolName: String, errorText: String) -> String {
        let trimmed = errorText.trimmingCharacters(in: .whitespacesAndNewlines)
        let room = max(0, queryCharacterLimit - toolName.count - 1)
        return "\(toolName) \(trimmed.suffix(room))"
    }

    /// The outcome of retrieving for one executed call.
    enum Outcome: Sendable, Equatable {
        /// No retrieval ran: an exempt tool, or a caller that is not a worker.
        case notRetrieved
        /// The retrieval point is OFF (`WorkerToolMemoryLookup.settingOff`).
        case settingOff
        /// The retrieval ran; the memories may be empty.
        case retrieved(WorkerToolCallMemories)

        /// The provenance to stamp on the call's tool-output row.
        var provenance: RetrievedMemoryProvenance {
            if case .retrieved(let memories) = self { return memories.provenance }
            return .nothingRetrieved
        }
    }

    /// Runs the call retrieval and, when `succeeded` is false, the error retrieval for one EXECUTED
    /// call. `output` is the tool's raw output, before `ToolResultCap`.
    static func retrieve(
        toolName: String,
        arguments: String,
        output: String,
        succeeded: Bool,
        lookUp: @Sendable (String) async -> WorkerToolMemoryLookup
    ) async -> Outcome {
        guard !isExempt(toolName) else { return .notRetrieved }
        guard case .retrieved(let callResults) = await lookUp(callQuery(toolName: toolName, arguments: arguments)) else {
            return .settingOff
        }
        var errorResults = SemanticSearchResults(memories: [], taskSummaries: [])
        // An empty error has nothing to match: its query would be the bare tool name, whose generic
        // hits would be labelled "for the error" and displace the call's own hits.
        if !succeeded, !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // Both lookups read the same resolved setting; one turned OFF between them leaves the
            // error retrieval empty, never a half-reported state.
            if case .retrieved(let results) = await lookUp(errorQuery(toolName: toolName, errorText: output)) {
                errorResults = results
            }
        }
        return .retrieved(memories(callResults: callResults, errorResults: errorResults))
    }

    /// Gates, caps and de-duplicates one call's hits. Pure, so the rules are testable without a
    /// retrieval engine.
    static func memories(callResults: SemanticSearchResults, errorResults: SemanticSearchResults) -> WorkerToolCallMemories {
        let errorHits = gatedHits(errorResults)
        let errorIdentities = Set(errorHits.map(\.entry.identity))
        let callHits = gatedHits(callResults).filter { !errorIdentities.contains($0.entry.identity) }

        let callEntries = callHits.map(\.entry)
        let errorEntries = errorHits.map { hit in
            CarriedMemoryEntry(identity: hit.entry.identity, section: .forError, renderedLine: hit.entry.renderedLine)
        }
        let all = callHits + errorHits
        return WorkerToolCallMemories(
            entries: callEntries + errorEntries,
            provenance: RetrievedMemoryProvenance(
                memories: all.compactMap(\.memorySnapshot),
                priorTasks: all.compactMap(\.priorTaskSnapshot)
            )
        )
    }

    /// One gated hit, with the snapshot its provenance records.
    private struct Hit {
        let entry: CarriedMemoryEntry
        let memorySnapshot: InjectedMemorySnapshot?
        let priorTaskSnapshot: InjectedMemorySnapshot?
    }

    /// The hits at or above `cosineFloor`, memories first, at most `hitLimitPerRetrieval`.
    private static func gatedHits(_ results: SemanticSearchResults) -> [Hit] {
        let memories = results.memories
            .filter { $0.similarity >= cosineFloor }
            .map { hit in
                Hit(
                    entry: CarriedMemoryEntry(
                        identity: .memory(hit.memory.id),
                        section: .memories,
                        renderedLine: MemoryContextEntryFormatter.memoryLine(
                            content: truncatedEntryText(hit.memory.content),
                            tags: hit.memory.tags,
                            similarity: hit.similarity
                        )
                    ),
                    memorySnapshot: InjectedMemorySnapshot(memory: hit.memory),
                    priorTaskSnapshot: nil
                )
            }
        let priorTasks = results.taskSummaries
            .filter { $0.similarity >= cosineFloor }
            .map { hit in
                Hit(
                    entry: CarriedMemoryEntry(
                        identity: .priorTask(hit.summary.id),
                        section: .priorTasks,
                        renderedLine: MemoryContextEntryFormatter.priorTaskLine(
                            title: hit.summary.title,
                            summary: truncatedEntryText(hit.summary.summary),
                            similarity: hit.similarity,
                            status: hit.summary.status,
                            date: hit.summary.createdAt,
                            taskID: hit.summary.id
                        )
                    ),
                    memorySnapshot: nil,
                    priorTaskSnapshot: InjectedMemorySnapshot(taskSummary: hit.summary)
                )
            }
        return Array((memories + priorTasks).prefix(hitLimitPerRetrieval))
    }

    /// `text` cut to `entryCharacterLimit` characters, ending in `truncationMarker` when cut.
    static func truncatedEntryText(_ text: String) -> String {
        guard text.count > entryCharacterLimit else { return text }
        return String(text.prefix(entryCharacterLimit)) + truncationMarker
    }
}

extension CarriedMemoryEntry {
    /// The task-level memories a worker's briefing carries PINNED (`CarriedMemoryFraming
    /// .workerTaskBriefing`): the memories and prior tasks retrieved when the task was created, in
    /// stored order. A memory copied before copies kept their source ID is `.unattributedMemory`.
    /// The one source of these seeds for every briefing path and for a rebuild.
    static func taskBriefingEntries(for task: AgentTask) -> [CarriedMemoryEntry] {
        let memories = (task.relevantMemories ?? []).map { memory in
            CarriedMemoryEntry(
                identity: memory.memoryID.map(CarriedMemoryIdentity.memory) ?? .unattributedMemory(content: memory.content),
                section: .memories,
                renderedLine: MemoryContextEntryFormatter.memoryLine(
                    content: WorkerToolMemoryRetrieval.truncatedEntryText(memory.content),
                    tags: memory.tags,
                    similarity: memory.similarity
                )
            )
        }
        // The task ID is left out of the line, as in `MemoryContextEntryFormatter.priorTaskLines`: an
        // older copy decodes a missing ID as a random one, which names no task.
        let priorTasks = (task.relevantPriorTasks ?? []).map { priorTask in
            CarriedMemoryEntry(
                identity: .priorTask(priorTask.taskID),
                section: .priorTasks,
                renderedLine: MemoryContextEntryFormatter.priorTaskLine(
                    title: priorTask.title,
                    summary: WorkerToolMemoryRetrieval.truncatedEntryText(priorTask.summary),
                    similarity: priorTask.similarity,
                    status: nil,
                    date: priorTask.latestDate,
                    taskID: nil
                )
            )
        }
        return memories + priorTasks
    }
}
