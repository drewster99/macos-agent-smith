import CryptoKit
import Foundation
import Synchronization
import SwiftLLMKit

/// One stored memory or prior-task summary as it stood when it was rendered into an evaluation
/// prompt.
///
/// Memories and summaries can be edited or deleted under the same ID after a verdict was reached, so
/// the ID alone cannot say what the judge actually read. The snapshot keeps a short preview of the
/// text and a hash of the full text at injection time; comparing that hash with the live entry
/// (`InjectedMemoryStatusLookup`) tells a reader whether the entry is unchanged, edited, or gone.
/// The preview is capped so a verdict record never carries a second copy of the whole corpus.
public struct InjectedMemorySnapshot: Codable, Sendable, Hashable, Identifiable {
    /// The `MemoryEntry.id`, or for a prior task the `TaskSummaryEntry.id` (which is its task's ID).
    public let id: UUID
    /// The start of the text the prompt carried, at most `previewCharacterLimit` characters plus an
    /// ellipsis when cut.
    public let preview: String
    /// SHA-256 of the full text at injection time (`contentHash(of:)`), hex-encoded.
    public let contentHash: String

    /// Long enough to recognize an entry, short enough that a record per verdict stays small.
    public static let previewCharacterLimit = 200

    public init(id: UUID, preview: String, contentHash: String) {
        self.id = id
        self.preview = preview
        self.contentHash = contentHash
    }

    /// Snapshot of a stored memory.
    public init(memory: MemoryEntry) {
        self.init(
            id: memory.id,
            preview: Self.cappedPreview(memory.content),
            contentHash: Self.contentHash(of: memory)
        )
    }

    /// Snapshot of a prior-task summary.
    public init(taskSummary: TaskSummaryEntry) {
        self.init(
            id: taskSummary.id,
            preview: Self.cappedPreview("\(taskSummary.title): \(taskSummary.summary)"),
            contentHash: Self.contentHash(of: taskSummary)
        )
    }

    /// The hash a memory's snapshot is compared against. Covers content AND tags, because both are
    /// rendered into the prompt; the unit separator keeps `["a b"]` and `["a", "b"]` distinct.
    public static func contentHash(of memory: MemoryEntry) -> String {
        hexDigest(([memory.content] + memory.tags).joined(separator: "\u{1F}"))
    }

    /// The hash a prior-task snapshot is compared against: the title and summary the prompt carried.
    public static func contentHash(of taskSummary: TaskSummaryEntry) -> String {
        hexDigest([taskSummary.title, taskSummary.summary].joined(separator: "\u{1F}"))
    }

    static func cappedPreview(_ text: String) -> String {
        guard text.count > previewCharacterLimit else { return text }
        return String(text.prefix(previewCharacterLimit)) + "…"
    }

    private static func hexDigest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// Which stored memories and prior-task summaries were rendered into one evaluation prompt — a
/// security tool review, a tool-scoping pass, or a validator run — or, for a criterion verdict, into
/// the runs that produced it.
///
/// Immutable and returned WITH the result it describes (`SecurityDisposition.retrievedContext`,
/// `ToolScopingResult.retrievedContext`, `CriterionVerdictRecord.retrievedContext`). Reviews run in
/// parallel and interleave at every await, so nothing may reconstruct provenance afterwards by
/// looking up "the latest record".
public struct RetrievedMemoryProvenance: Codable, Sendable, Hashable {
    /// Stored memories, in the order the prompt listed them.
    public let memories: [InjectedMemorySnapshot]
    /// Prior-task summaries, in the order the prompt listed them.
    public let priorTasks: [InjectedMemorySnapshot]

    /// Nothing was retrieved — the retrieval point is off, nothing matched, or no prompt was built.
    public static let nothingRetrieved = RetrievedMemoryProvenance(memories: [], priorTasks: [])

    public init(memories: [InjectedMemorySnapshot], priorTasks: [InjectedMemorySnapshot]) {
        self.memories = memories
        self.priorTasks = priorTasks
    }

    /// Provenance of a retrieval whose results are rendered with `formattedForInjection()`. Built
    /// from the same value the block is rendered from, so the two cannot disagree.
    public init(_ results: SemanticSearchResults) {
        self.init(
            memories: results.memories.map { InjectedMemorySnapshot(memory: $0.memory) },
            priorTasks: results.taskSummaries.map { InjectedMemorySnapshot(taskSummary: $0.summary) }
        )
    }

    public var isEmpty: Bool { memories.isEmpty && priorTasks.isEmpty }
    public var memoryIDs: [UUID] { memories.map(\.id) }
    public var taskSummaryIDs: [UUID] { priorTasks.map(\.id) }

    /// The ordered, de-duplicated union of several runs' provenance: entries keep the order of their
    /// first appearance, and an entry seen in several runs keeps its FIRST snapshot (the earliest
    /// text a judge read). Used for a criterion verdict assembled from several validator runs.
    public static func union(_ runs: [RetrievedMemoryProvenance]) -> RetrievedMemoryProvenance {
        RetrievedMemoryProvenance(
            memories: firstOccurrences(runs.flatMap(\.memories)),
            priorTasks: firstOccurrences(runs.flatMap(\.priorTasks))
        )
    }

    private static func firstOccurrences(_ snapshots: [InjectedMemorySnapshot]) -> [InjectedMemorySnapshot] {
        var seen = Set<UUID>()
        return snapshots.filter { seen.insert($0.id).inserted }
    }
}

// MARK: - Channel metadata

extension RetrievedMemoryProvenance {
    /// Why a channel row's provenance metadata could not be read. Thrown rather than read as "no
    /// memories": a row whose record is unreadable must not claim nothing reached the verdict.
    public enum MetadataDecodingError: Error, Equatable, CustomStringConvertible {
        case notADictionary
        case missingList(String)
        case malformedEntry(list: String, index: Int)

        public var description: String {
            switch self {
            case .notADictionary: return "retrieved-memory metadata is not a dictionary"
            case .missingList(let list): return "retrieved-memory metadata has no \"\(list)\" list"
            case .malformedEntry(let list, let index): return "retrieved-memory metadata entry \(index) of \"\(list)\" is malformed"
            }
        }
    }

    private enum MetadataField {
        static let memories = "memories"
        static let priorTasks = "priorTasks"
        static let id = "id"
        static let preview = "preview"
        static let contentHash = "contentHash"
    }

    /// The value stored under `ChannelMessage.retrievedMemoryContextMetadataKey`.
    public var metadataValue: AnyCodable {
        func encode(_ snapshots: [InjectedMemorySnapshot]) -> AnyCodable {
            .array(snapshots.map { snapshot in
                .dictionary([
                    MetadataField.id: .string(snapshot.id.uuidString),
                    MetadataField.preview: .string(snapshot.preview),
                    MetadataField.contentHash: .string(snapshot.contentHash)
                ])
            })
        }
        return .dictionary([
            MetadataField.memories: encode(memories),
            MetadataField.priorTasks: encode(priorTasks)
        ])
    }

    /// Reads a value written by `metadataValue`.
    public init(metadataValue: AnyCodable) throws {
        guard case .dictionary(let fields) = metadataValue else { throw MetadataDecodingError.notADictionary }
        func decode(_ list: String) throws -> [InjectedMemorySnapshot] {
            guard case .array(let entries)? = fields[list] else { throw MetadataDecodingError.missingList(list) }
            return try entries.enumerated().map { index, entry in
                guard case .dictionary(let entryFields) = entry,
                      case .string(let rawID)? = entryFields[MetadataField.id],
                      let id = UUID(uuidString: rawID),
                      case .string(let preview)? = entryFields[MetadataField.preview],
                      case .string(let contentHash)? = entryFields[MetadataField.contentHash] else {
                    throw MetadataDecodingError.malformedEntry(list: list, index: index)
                }
                return InjectedMemorySnapshot(id: id, preview: preview, contentHash: contentHash)
            }
        }
        self.init(memories: try decode(MetadataField.memories), priorTasks: try decode(MetadataField.priorTasks))
    }
}

extension ChannelMessage {
    /// Metadata key carrying the memories and prior tasks that were in the prompt behind a security
    /// review, ABORT, or tool-scoping row — and, on a worker's tool-output row, the memories that call
    /// retrieved for its result (`WorkerToolMemoryRetrieval`). Rows are the durable record
    /// (`channel_log.jsonl`); `EvaluationRecord` lives in memory only. Written only when something was
    /// retrieved.
    public static let retrievedMemoryContextMetadataKey = "retrievedMemoryContext"

    /// The provenance stamped on this row, or nil when the row carries none. Throws when the stamp is
    /// present but unreadable — never reads a damaged stamp as "nothing was retrieved".
    public func retrievedMemoryContext() throws -> RetrievedMemoryProvenance? {
        guard let stored = metadata?[Self.retrievedMemoryContextMetadataKey] else { return nil }
        return try RetrievedMemoryProvenance(metadataValue: stored)
    }

    /// Adds the provenance stamp to a row's metadata when anything was retrieved. The single writer of
    /// the key, so every poster stamps it the same way.
    static func stampingRetrievedMemoryContext(
        _ provenance: RetrievedMemoryProvenance,
        into metadata: inout [String: AnyCodable]
    ) {
        guard !provenance.isEmpty else { return }
        metadata[retrievedMemoryContextMetadataKey] = provenance.metadataValue
    }
}

// MARK: - Live status

/// How an injected entry compares with the corpus now.
public enum InjectedMemoryStatus: Sendable, Equatable {
    /// Still stored with the text the prompt carried.
    case current
    /// Still stored under the same ID, but edited since.
    case changed
    /// No longer stored.
    case deleted
}

/// Answers `InjectedMemoryStatus` for recorded snapshots against one snapshot of the corpus. Built
/// once per corpus refresh (the app rebuilds it when its memory lists change), so a view asks a
/// dictionary instead of hashing the corpus on every render.
public struct InjectedMemoryStatusLookup: Sendable, Equatable {
    private let memoryHashes: [UUID: String]
    private let taskSummaryHashes: [UUID: String]

    public init(memories: [MemoryEntry], taskSummaries: [TaskSummaryEntry]) {
        memoryHashes = Dictionary(
            memories.map { ($0.id, InjectedMemorySnapshot.contentHash(of: $0)) },
            uniquingKeysWith: { first, _ in first }
        )
        taskSummaryHashes = Dictionary(
            taskSummaries.map { ($0.id, InjectedMemorySnapshot.contentHash(of: $0)) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    public func status(ofMemory snapshot: InjectedMemorySnapshot) -> InjectedMemoryStatus {
        Self.status(of: snapshot, currentHash: memoryHashes[snapshot.id])
    }

    public func status(ofPriorTask snapshot: InjectedMemorySnapshot) -> InjectedMemoryStatus {
        Self.status(of: snapshot, currentHash: taskSummaryHashes[snapshot.id])
    }

    private static func status(of snapshot: InjectedMemorySnapshot, currentHash: String?) -> InjectedMemoryStatus {
        guard let currentHash else { return .deleted }
        return currentHash == snapshot.contentHash ? .current : .changed
    }
}

// MARK: - Retrieval and injection accounting for evaluation prompts

/// The memory corpus as a one-shot evaluation prompt uses it: retrieval, and the injection
/// accounting for what retrieval returned. Wired as one value so a caller cannot retrieve memories
/// into a prompt without also being able to count them.
public struct EvaluationMemoryAccess: Sendable {
    /// The resolved retrieval point (Orchestration settings decide what each source searches).
    public let retrieve: @Sendable (RetrievalSource, String) async -> SemanticSearchResults
    /// `MemoryStore.recordInjections`, for memories a model actually received.
    public let recordInjections: @Sendable ([UUID]) async -> Void

    public init(
        retrieve: @escaping @Sendable (RetrievalSource, String) async -> SemanticSearchResults,
        recordInjections: @escaping @Sendable ([UUID]) async -> Void
    ) {
        self.retrieve = retrieve
        self.recordInjections = recordInjections
    }

    /// Retrieves nothing, so there is never anything to count. For evaluators built without a memory
    /// corpus (tests, and callers that never wire one).
    public static let disabled = EvaluationMemoryAccess(
        retrieve: { _, _ in SemanticSearchResults(memories: [], taskSummaries: []) },
        recordInjections: { _ in }
    )
}

/// Applies the injection-accounting rule for ONE logical evaluation prompt: its memories are counted
/// on the FIRST successful provider response, and never again for that prompt.
///
/// A provider response is the only evidence a model received the request — a call that failed before
/// any response injected nothing anyone can show, and a request whose response was lost is therefore
/// not counted (a known undercount). Retries, evidence tool rounds, parse retries and model-change
/// restarts of the same prompt are the same logical prompt, so they do not recount. When a retry
/// re-retrieves (the validator's retry-once re-runs retrieval), only IDs not yet counted for this
/// prompt are added. Calling `recordDelivery` on every response is therefore safe and intended.
final class MemoryInjectionAccounting: Sendable {
    private let counted = Mutex(Set<UUID>())
    private let recordInjections: @Sendable ([UUID]) async -> Void

    init(recordInjections: @escaping @Sendable ([UUID]) async -> Void) {
        self.recordInjections = recordInjections
    }

    /// Records a successful provider response to a prompt that carried `provenance`.
    func recordDelivery(of provenance: RetrievedMemoryProvenance) async {
        let memoryIDs = provenance.memoryIDs
        guard !memoryIDs.isEmpty else { return }
        // Claimed under the lock, recorded outside it: concurrent responses cannot both claim an ID.
        let newlyDelivered = counted.withLock { counted in
            memoryIDs.filter { counted.insert($0).inserted }
        }
        guard !newlyDelivered.isEmpty else { return }
        await recordInjections(newlyDelivered)
    }
}
