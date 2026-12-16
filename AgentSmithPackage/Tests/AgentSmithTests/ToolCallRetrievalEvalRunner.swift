import Testing
import Foundation
@testable import AgentSmithKit
import SemanticSearch

// Gated on a compile flag, like `RetrievalEvalRunner`: `swift test` can't compile the MLX Metal shaders
// this needs, so a normal `swift test` never compiles this file. Run:
//
//   TEST_RUNNER_TOOL_CALL_EVAL_DIR=<dir> xcodebuild test -scheme AgentSmithPackage -destination 'platform=macOS' \
//       -only-testing:AgentSmithTests/ToolCallRetrievalEvalRunner \
//       OTHER_SWIFT_FLAGS='$(inherited) -DTOOL_CALL_RETRIEVAL_EVAL'
//
// `<dir>` holds `tool_calls.json` (recent worker tool calls exported from channel logs) and `memories.json`
// (a copy of the production memory store). Both stay outside the repo: they hold user data.
#if TOOL_CALL_RETRIEVAL_EVAL

/// Measures what per-tool-call memory retrieval for workers would attach (plan
/// `docs/plans/MemoryRetrievalVisibilityAndTaskNotices.md`, Phase 6), using the REAL
/// `MemoryStore.searchAll` path and the query shape `SecurityEvaluator` uses for `.securityToolReview`.
///
/// Over-fetches ungated candidates once per query and writes them with their cosine and RRF scores, so the
/// production gate (cosine ≥ `memoryInjectionCosineGate`, then top 3 by RRF) and stricter gates can all be
/// applied afterwards from one MLX run.
@Suite("Tool Call Retrieval Eval", .serialized)
struct ToolCallRetrievalEvalRunner {

    /// How many ungated candidates to keep per query: enough to re-apply any gate and still take the top 3.
    private static let candidatesPerQuery = 25

    struct ToolCall: Decodable {
        let requestID: String
        let taskID: String?
        let tool: String
        let params: String
        let taskTitle: String
        let taskDescription: String
        let failed: Bool
        let output: String
    }

    struct Candidate: Encodable {
        let memoryID: String
        let similarity: Double
        let rrfScore: Double
        let contentLength: Int
    }

    struct QueryResult: Encodable {
        let requestID: String
        let variant: String
        let queryLength: Int
        let embedMilliseconds: Int
        let candidates: [Candidate]
    }

    @Test
    func toolCallRetrieval() async throws {
        guard let directory = ProcessInfo.processInfo.environment["TOOL_CALL_EVAL_DIR"], !directory.isEmpty else {
            Issue.record("Set TEST_RUNNER_TOOL_CALL_EVAL_DIR to the directory holding tool_calls.json and memories.json.")
            return
        }
        let dataDirectory = URL(filePath: directory)
        let calls = try JSONDecoder().decode([ToolCall].self, from: Data(contentsOf: dataDirectory.appending(path: "tool_calls.json")))
        let memories = try JSONDecoder().decode([MemoryEntry].self, from: Data(contentsOf: dataDirectory.appending(path: "memories.json")))

        let engine = SemanticSearchEngine()
        for try await _ in engine.prepare() { /* drain progress */ }
        let store = MemoryStore(engine: engine)
        await store.restore(memories: memories, taskSummaries: [])

        // Results are appended one JSON object per line as they are produced, so an interrupted run
        // (the window server died mid-run once) keeps its work; a rerun skips calls already done.
        let resultsURL = dataDirectory.appending(path: "results.jsonl")
        var completedRequestIDs: Set<String> = []
        if let existing = try? String(contentsOf: resultsURL, encoding: .utf8) {
            for line in existing.split(separator: "\n") {
                if let object = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                   object["variant"] as? String == "security", let id = object["requestID"] as? String {
                    completedRequestIDs.insert(id)
                }
            }
        } else {
            FileManager.default.createFile(atPath: resultsURL.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: resultsURL)
        defer { try? handle.close() }
        try handle.seekToEnd()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]

        var written = 0
        for call in calls where !completedRequestIDs.contains(call.requestID) {
            var batch: [QueryResult] = []
            // The `call_only` and `error` rows are written before the `security` row, which marks the call done.
            let callOnlyQuery = "\(call.tool) \(call.params)"
            batch.append(try await search(callOnlyQuery, variant: "call_only", requestID: call.requestID, store: store))
            if call.failed {
                let errorQuery = "\(call.tool) \(call.output.prefix(2000))"
                batch.append(try await search(errorQuery, variant: "error", requestID: call.requestID, store: store))
            }
            // The exact `.securityToolReview` query (SecurityEvaluator.evaluate).
            let securityQuery = "\(call.tool) \(call.params) \(call.taskTitle) \(call.taskDescription)"
            batch.append(try await search(securityQuery, variant: "security", requestID: call.requestID, store: store))
            for result in batch {
                try handle.write(contentsOf: encoder.encode(result) + Data("\n".utf8))
            }
            written += 1
        }
        print("ToolCallRetrievalEval: \(written) calls processed this run, \(completedRequestIDs.count) already done")
    }

    private func search(_ query: String, variant: String, requestID: String, store: MemoryStore) async throws -> QueryResult {
        let start = Date()
        let found = try await store.searchAll(
            query: query,
            memoryLimit: Self.candidatesPerQuery,
            taskLimit: 0,
            memoryInstruction: MemoryStore.memoryRetrievalInstruction,
            origin: .other("tool call retrieval eval")
        )
        let milliseconds = Int(Date().timeIntervalSince(start) * 1000)
        return QueryResult(
            requestID: requestID,
            variant: variant,
            queryLength: query.count,
            embedMilliseconds: milliseconds,
            candidates: found.memories.map {
                Candidate(memoryID: $0.memory.id.uuidString, similarity: $0.similarity, rrfScore: $0.rrfScore, contentLength: $0.memory.content.count)
            }
        )
    }
}
#endif
