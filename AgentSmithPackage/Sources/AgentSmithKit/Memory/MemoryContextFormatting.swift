import Foundation

/// The delimiter pairs that wrap retrieved memory text inside a prompt.
///
/// Every block of retrieved memories that reaches a model is stored text written or edited by the user
/// or by agents — mostly by Brown, the same agent whose tool calls the Security Agent judges. Without a
/// labeled boundary, a memory phrased as an instruction reads as one. Each pair, plus the framing note
/// its block opens with, is what draws that line. This is a PROMPT-INJECTION BOUNDARY, not bookkeeping:
/// keep the markers whatever the retrieval cadence or layout, and never render entry text into a block
/// without `MemoryContextEntryFormatter`, which neutralizes every marker listed here so stored text
/// cannot close a block early or open a fake one.
public enum MemoryContextBoundary: String, CaseIterable, Sendable {
    /// Smith's per-user-message block (`CarriedMemoryFraming.smithAutoContext`).
    ///
    /// The block is a carried memory block (`CarriedMemories`): in each request's COPY of Smith's
    /// history it is appended AFTER the text of the user turn that retrieved it, separated by a blank
    /// line, inside that USER turn; neither the saved history nor the transcript's `ChannelMessage`
    /// holds it. Grafting retrieved text into a user turn unmarked would present it to Smith as
    /// something the person said.
    ///
    /// Contents are uncapped — each hit carries its FULL memory content and ALL its tags. Only the number
    /// of hits is bounded, by the search's `memoryLimit`, so the block's context cost scales with how long
    /// the matched memories are, a separate budget from the retrieval latency. Retrieval runs on EVERY user
    /// message — each message is its own question and deserves its own memories; it stays affordable
    /// because a user-message retrieval searches memories only (one query embedding rather than two).
    case autoMemory = "AUTO_MEMORY_CONTEXT"

    /// The block in the one-shot evaluation prompts — security tool review, security tool scoping and the
    /// acceptance validator (`SemanticSearchResults.formattedForInjection()`). Those prompts judge an
    /// agent's work, so text that agent once stored must never steer the verdict.
    case retrievedMemory = "RETRIEVED_MEMORY_CONTEXT"

    /// The line that opens the block.
    public var opening: String { "[\(rawValue)]" }

    /// The line that closes the block.
    public var closing: String { "[/\(rawValue)]" }

    /// What a boundary marker found INSIDE entry text is replaced with. Visible on purpose, so a reader
    /// of the prompt or the request log can see that something was removed, and shaped so it matches no
    /// marker itself.
    static let neutralizedMarkerText = "[boundary marker removed]"
}

/// The ONE renderer of retrieved memories and prior-task summaries as prompt lines, shared by every memory
/// block: the one-shot evaluation block, Smith's `[AUTO_MEMORY_CONTEXT]` block and Smith's cold-start
/// resume instruction. Each block keeps its own framing note and markers; the entries come from here so
/// every free-text field (content, tags, titles, summaries) is neutralized the same way.
enum MemoryContextEntryFormatter {

    /// Renders one stored memory. `content` and `tags` are free text and are neutralized.
    static func memoryLine(content: String, tags: [String], similarity: Double) -> String {
        let safeTags = tags.map(neutralizingBoundaryMarkers(in:))
        let tagText = safeTags.isEmpty ? "" : " [tags: \(safeTags.joined(separator: ", "))]"
        return "- (similarity: \(formattedSimilarity(similarity))) \(neutralizingBoundaryMarkers(in: content))\(tagText)"
    }

    /// Renders one prior-task summary. `title` and `summary` are free text and are neutralized. The
    /// optional details are shown only when the source carries them: a `RelevantPriorTask` copied onto a
    /// task has no status, and an older one may have no date.
    static func priorTaskLine(
        title: String,
        summary: String,
        similarity: Double,
        status: AgentTask.Status?,
        date: Date?,
        taskID: UUID?
    ) -> String {
        var details = ["similarity: \(formattedSimilarity(similarity))"]
        if let status { details.append("status: \(status.rawValue)") }
        if let date { details.append("date: \(date.formatted(entryDateStyle))") }
        if let taskID { details.append("task_id: \(taskID.uuidString)") }
        return "- (\(details.joined(separator: ", "))) \(neutralizingBoundaryMarkers(in: title)): \(neutralizingBoundaryMarkers(in: summary))"
    }

    /// Lines for live search hits.
    static func memoryLines(_ results: [MemorySearchResult]) -> [String] {
        results.map { memoryLine(content: $0.memory.content, tags: $0.memory.tags, similarity: $0.similarity) }
    }

    /// Lines for live prior-task hits. The date is the summary's generation time (just after the task
    /// ended), and the task ID lets the reader fetch details with `get_task_details`.
    static func priorTaskLines(_ results: [TaskSummarySearchResult]) -> [String] {
        results.map {
            priorTaskLine(
                title: $0.summary.title,
                summary: $0.summary.summary,
                similarity: $0.similarity,
                status: $0.summary.status,
                date: $0.summary.createdAt,
                taskID: $0.summary.id
            )
        }
    }

    /// Lines for memories copied onto a task at creation (`AgentTask.relevantMemories`).
    static func memoryLines(_ memories: [RelevantMemory]) -> [String] {
        memories.map { memoryLine(content: $0.content, tags: $0.tags, similarity: $0.similarity) }
    }

    /// Lines for prior tasks copied onto a task at creation (`AgentTask.relevantPriorTasks`). The task ID
    /// is left out: `RelevantPriorTask` decodes a missing ID as a fresh random one, so for older tasks it
    /// names nothing, and showing it would invite a lookup of a task that never existed.
    static func priorTaskLines(_ priorTasks: [RelevantPriorTask]) -> [String] {
        priorTasks.map {
            priorTaskLine(
                title: $0.title,
                summary: $0.summary,
                similarity: $0.similarity,
                status: nil,
                date: $0.latestDate,
                taskID: nil
            )
        }
    }

    /// Replaces every `MemoryContextBoundary` marker in `text` — opening or closing — with
    /// `MemoryContextBoundary.neutralizedMarkerText`.
    ///
    /// Matches loosely on purpose, because a model reads loosely: any letter case, whitespace inside the
    /// brackets, `_`, `-` or spaces between the words, invisible format characters (zero-width space,
    /// joiners) anywhere in the marker, and fullwidth brackets. Everything else in the text is untouched.
    static func neutralizingBoundaryMarkers(in text: String) -> String {
        boundaryMarkerPattern.stringByReplacingMatches(
            in: text,
            range: NSRange(text.startIndex..., in: text),
            withTemplate: NSRegularExpression.escapedTemplate(for: MemoryContextBoundary.neutralizedMarkerText)
        )
    }

    /// One pattern covering every `MemoryContextBoundary` case, built from the cases themselves so a new
    /// boundary is neutralized without touching this code.
    private static let boundaryMarkerPattern: NSRegularExpression = {
        let filler = #"[\s\p{Cf}]*"#
        let wordSeparator = #"[\s_\-\p{Cf}]*"#
        let names = MemoryContextBoundary.allCases.map { boundary in
            boundary.rawValue.split(separator: "_").map { word in
                word.map { NSRegularExpression.escapedPattern(for: String($0)) + #"\p{Cf}*"# }.joined()
            }.joined(separator: wordSeparator)
        }
        let pattern = "[\\[［]\(filler)/?\(filler)(?:\(names.joined(separator: "|")))\(filler)[\\]］]"
        do {
            return try NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        } catch {
            // Built only from the constants above, so this is a code bug every test run would hit.
            preconditionFailure("Memory boundary marker pattern failed to compile: \(error)")
        }
    }()

    private static func formattedSimilarity(_ similarity: Double) -> String {
        String(format: "%.2f", similarity)
    }

    /// `yyyy-MM-dd HH:mm` in the local time zone — the user's clock, which is what the agents talk to
    /// the user in.
    private static let entryDateStyle = Date.VerbatimFormatStyle(
        format: "\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits)",
        timeZone: .current,
        calendar: Calendar(identifier: .gregorian)
    )
}
