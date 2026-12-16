import SwiftUI
import AgentSmithKit

extension EnvironmentValues {
    /// The live status of recorded memory snapshots (`SharedAppState.injectedMemoryStatusLookup`).
    /// Set by each window that shows verdicts — the main window's inspector, the agent inspector
    /// window, and Task Detail — because verdict rows sit many views deep. Nil means the corpus has
    /// not loaded (or the window did not supply it); rows then say the status is unknown.
    @Entry var injectedMemoryStatusLookup: InjectedMemoryStatusLookup? = nil
}

/// The memories and prior-task summaries that were in an evaluation prompt, each with the preview
/// recorded at injection time, its ID, and whether it is still stored unchanged. Shows nothing when
/// nothing was retrieved, or when the record predates provenance tracking (`context == nil`).
struct RetrievedMemoryContextList: View {
    let title: String
    let context: RetrievedMemoryProvenance?

    var body: some View {
        if let context, !context.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(AppFonts.inspectorLabel.bold())
                    .foregroundStyle(.secondary)
                ForEach(context.memories, id: \.id) { snapshot in
                    InjectedMemorySnapshotRow(kind: .memory, snapshot: snapshot)
                }
                ForEach(context.priorTasks, id: \.id) { snapshot in
                    InjectedMemorySnapshotRow(kind: .priorTask, snapshot: snapshot)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Which corpus a snapshot came from; decides the label and which status table it is checked against.
private enum InjectedEntryKind {
    case memory
    case priorTask

    var label: String {
        switch self {
        case .memory: return "Memory"
        case .priorTask: return "Prior task"
        }
    }
}

/// One recorded entry: kind, live status, the preview as the judge read it, and its ID.
private struct InjectedMemorySnapshotRow: View {
    let kind: InjectedEntryKind
    let snapshot: InjectedMemorySnapshot
    @Environment(\.injectedMemoryStatusLookup) private var statusLookup

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            InjectedMemorySnapshotHeader(kind: kind, snapshotID: snapshot.id, status: status)
            Text(snapshot.preview)
                .font(AppFonts.inspectorBody)
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(4)
        .background(AppColors.secondaryBackground)
        .clipShape(RoundedRectangle(cornerRadius: 3))
        .accessibilityElement(children: .combine)
    }

    private var status: InjectedMemoryStatus? {
        guard let statusLookup else { return nil }
        switch kind {
        case .memory: return statusLookup.status(ofMemory: snapshot)
        case .priorTask: return statusLookup.status(ofPriorTask: snapshot)
        }
    }
}

/// The entry's kind, live status and ID on one line.
private struct InjectedMemorySnapshotHeader: View {
    let kind: InjectedEntryKind
    let snapshotID: UUID
    let status: InjectedMemoryStatus?

    var body: some View {
        HStack(spacing: 6) {
            Text(kind.label)
                .font(AppFonts.microMonoBadge)
                .foregroundStyle(.secondary)
            InjectedMemoryStatusBadge(status: status)
            Spacer()
            Text(snapshotID.uuidString)
                .font(AppFonts.microMonoCode)
                .foregroundStyle(.tertiary)
                .textSelection(.enabled)
        }
    }
}

/// Current / changed / deleted since the verdict, or unknown before the corpus loads.
private struct InjectedMemoryStatusBadge: View {
    let status: InjectedMemoryStatus?

    var body: some View {
        Text(label)
            .font(AppFonts.microMonoBadge)
            .foregroundStyle(color)
            .help(helpText)
    }

    private var label: String {
        switch status {
        case .current?: return "unchanged"
        case .changed?: return "edited since"
        case .deleted?: return "deleted since"
        case nil: return "status unknown"
        }
    }

    private var color: Color {
        switch status {
        case .current?: return AppColors.injectedMemoryCurrent
        case .changed?: return AppColors.injectedMemoryChanged
        case .deleted?: return AppColors.injectedMemoryDeleted
        case nil: return AppColors.injectedMemoryStatusUnknown
        }
    }

    private var helpText: String {
        switch status {
        case .current?: return "Still stored with the text shown here."
        case .changed?: return "Edited after this prompt was sent; the preview is the text the prompt carried."
        case .deleted?: return "Deleted after this prompt was sent; the preview is the text the prompt carried."
        case nil: return "The memory store has not loaded, so whether this entry changed is not known yet."
        }
    }
}
