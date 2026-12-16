import SwiftUI
import AgentSmithKit

// MARK: - Section vocabulary

/// All sections that could ever render in this window. `orderedSections(for:)` filters and orders
/// them by status.
private enum TaskDetailSectionKind: Hashable {
    case error
    case summary
    case result
    case acceptance
    case steps
    case updates
    case description
    case capabilities
    case watches
    case relatedContext

    var label: String {
        switch self {
        case .error:          return "Error"
        case .summary:        return "Summary"
        case .result:         return "Result"
        case .acceptance:     return "Acceptance"
        case .steps:          return "Steps"
        case .updates:        return "Updates"
        case .description:    return "Description"
        case .capabilities:   return "Capabilities"
        case .watches:        return "Watches"
        case .relatedContext: return "Context"
        }
    }

    var icon: String {
        switch self {
        case .error:          return "exclamationmark.triangle.fill"
        case .summary:        return "text.quote"
        case .result:         return "checkmark.seal.fill"
        case .acceptance:     return "checklist"
        case .steps:          return "list.bullet"
        case .updates:        return "clock.arrow.circlepath"
        case .description:    return "doc.text"
        case .capabilities:   return "wrench.and.screwdriver"
        case .watches:        return "bell.badge"
        case .relatedContext: return "link"
        }
    }
}

private enum TaskDetailSectionMode {
    case hidden
    case preview
    case expanded
}

/// Distinct scroll-anchor identity for a content section. Kept separate from `TaskDetailSectionKind`
/// (which the jump-bar chips already use as their `ForEach` id) so `scrollTo` resolves only to the
/// section in the vertical scroll view, not the same-id chip in the jump bar.
private struct TaskDetailSectionAnchorID: Hashable {
    let kind: TaskDetailSectionKind
}

/// Reports each section's top offset within the scroll coordinate space so the jump bar's current
/// section can be derived on scroll.
private struct TaskDetailSectionOffsetKey: PreferenceKey {
    static let defaultValue: [TaskDetailSectionOffset] = []
    static func reduce(value: inout [TaskDetailSectionOffset], nextValue: () -> [TaskDetailSectionOffset]) {
        value.append(contentsOf: nextValue())
    }
}

private struct TaskDetailSectionOffset: Equatable {
    let kind: TaskDetailSectionKind
    let minY: CGFloat
}

private func orderedSections(for status: AgentTask.Status) -> [TaskDetailSectionKind] {
    // `.acceptance` and `.steps` render nothing when the task has no criteria/steps,
    // so they can be listed unconditionally.
    switch status {
    case .pending, .scheduled:
        return [.description, .capabilities, .acceptance, .steps, .watches, .relatedContext]
    case .starting, .running, .paused, .interrupted, .awaitingReview, .awaitingHelp, .validating:
        return [.updates, .capabilities, .acceptance, .steps, .watches, .description, .relatedContext]
    case .completed:
        return [.summary, .result, .acceptance, .steps, .updates, .watches, .description, .capabilities, .relatedContext]
    case .failed:
        return [.error, .summary, .result, .acceptance, .steps, .updates, .watches, .description, .capabilities, .relatedContext]
    }
}

/// Sections that actually have content to show (or are editable), in canonical order — the set
/// the jump bar offers.
/// Whether the Acceptance section has anything to show or offer: criteria, an editable empty
/// contract, or a sign-off gate that is on. Shared by the jump bar and the section itself so the two
/// can't disagree about whether the section exists.
private func acceptanceSectionIsPresent(_ task: AgentTask) -> Bool {
    !task.acceptanceCriteria.isEmpty || task.status.isValidationContractEditable || task.requiresUserAcceptance
}

private func presentSections(_ task: AgentTask) -> [TaskDetailSectionKind] {
    orderedSections(for: task.status).filter { kind in
        switch kind {
        case .description:    return true
        // Offered whenever the list can change, empty or not: it is where the user adds one live.
        case .capabilities:   return !task.requiredCapabilities.isEmpty || task.requiredCapabilitiesLockReason == nil
        // Always offered: it is where a watch is added.
        case .watches:        return true
        case .error:          return task.status == .failed && !(task.result ?? "").isEmpty
        case .summary:        return !(task.summary ?? "").isEmpty
        case .result:         return !(task.result ?? "").isEmpty
        case .acceptance:     return acceptanceSectionIsPresent(task)
        case .steps:          return !task.steps.isEmpty || task.status.isValidationContractEditable
        case .updates:        return !task.updates.isEmpty
        case .relatedContext: return (task.relevantMemories?.isEmpty == false) || (task.relevantPriorTasks?.isEmpty == false)
        }
    }
}

/// True while the task is in an active validation loop. During that loop the status
/// OSCILLATES between `.validating` (judging) and `.running` (worker reworking a rejection)
/// once per round. If the acceptance section's default expansion keyed on the raw status it
/// would expand and collapse on every round, yanking the scroll position out from under the
/// user — so the sections key on this stable flag instead.
private func validationActive(_ task: AgentTask) -> Bool {
    guard !task.acceptanceCriteria.isEmpty else { return false }
    switch task.status {
    case .validating, .awaitingReview:
        return true
    case .running, .paused, .interrupted:
        // Mid-rework between rejection and resubmission still counts as "in the loop"
        // once at least one validation round has run.
        return (task.validation?.round ?? 0) > 0
    default:
        return false
    }
}

/// Default mode for a section, driven by task status EXCEPT for acceptance, which keys on the
/// stable `validationActive` flag so it doesn't oscillate. The user can override to/from
/// `.preview` and `.expanded` via the header chevron; `.hidden` is not user-toggleable.
private func defaultMode(_ kind: TaskDetailSectionKind, for task: AgentTask) -> TaskDetailSectionMode {
    let status = task.status
    switch (kind, status) {
    case (.error, .failed):                       return .expanded
    case (.error, _):                             return .hidden

    case (.description, .pending), (.description, .scheduled):
        return .expanded
    case (.description, _):                       return .preview

    case (.relatedContext, _):                    return .preview

    case (.capabilities, _):                      return .expanded

    case (.watches, _):                           return .expanded

    // Front-and-center throughout the validation loop; compact otherwise. Keyed on the
    // stable flag, not the raw status, so the validating↔running oscillation doesn't flip it.
    case (.acceptance, _):
        return validationActive(task) ? .expanded : .preview

    case (.steps, _):                             return .preview

    case (.updates, .pending), (.updates, .scheduled):
        return .hidden
    case (.updates, _):                           return .preview

    case (.result, .completed):                   return .expanded
    case (.result, .failed):                      return .expanded
    case (.result, _):                            return .hidden

    case (.summary, .completed), (.summary, .failed):
        return .preview
    case (.summary, _):                           return .hidden
    }
}

// MARK: - Shared formatting

/// Returns the first `lines` newline-separated lines of `text`, joined back. Used to
/// build a preview for sections that wrap MarkdownText — `.lineLimit(N)` does not
/// clip cleanly across MarkdownText's multi-block VStack, so we trim the source instead.
/// If the trimmed prefix opens a fenced code block but doesn't close it, a closing
/// fence is appended so the renderer doesn't bleed code styling into the rest of the
/// section.
private func linePrefix(_ text: String, lines: Int) -> String {
    let prefix = text.components(separatedBy: "\n").prefix(lines).joined(separator: "\n")
    return balancingCodeFences(prefix)
}

/// Appends a closing ``` ``` ``` or `~~~` fence when `text` contains an odd number
/// of fence markers, so a preview cut mid-code-block doesn't leave the markdown
/// renderer in code mode.
private func balancingCodeFences(_ text: String) -> String {
    let backticks = text.components(separatedBy: "```").count - 1
    if backticks % 2 == 1 { return text + "\n```" }
    let tildes = text.components(separatedBy: "~~~").count - 1
    if tildes % 2 == 1 { return text + "\n~~~" }
    return text
}

/// Builds a copy-friendly text rendering of an attachment list for a section's copy button.
/// Each line: `filename (mime, size) — id=<UUID>`.
private func formattedAttachments(_ attachments: [Attachment]) -> String {
    attachments.map { attachment in
        "\(attachment.filename) (\(attachment.mimeType), \(attachment.formattedSize)) — id=\(attachment.id.uuidString)"
    }.joined(separator: "\n")
}

private func verdictSymbol(_ verdict: CriterionVerdictRecord.Verdict?) -> String {
    switch verdict {
    case .accepted: return "checkmark.circle.fill"
    case .rejected: return "xmark.circle.fill"
    case .waived: return "minus.circle.fill"
    case .error: return "exclamationmark.triangle.fill"
    case nil: return "circle"
    }
}

private func verdictColor(_ verdict: CriterionVerdictRecord.Verdict?) -> Color {
    switch verdict {
    case .accepted: return AppColors.verdictAccepted
    case .rejected: return AppColors.verdictRejected
    case .waived: return AppColors.verdictWaived
    case .error: return AppColors.verdictError
    case nil: return AppColors.verdictPending
    }
}

private func criterionQualifiers(_ criterion: AcceptanceCriterion) -> String? {
    var parts: [String] = []
    if criterion.waivable { parts.append("waivable") }
    if criterion.inputEnumeratorPrompt != nil { parts.append("enumerated inputs") }
    if criterion.usesDefaultValidator { parts.append("default validator") }
    return parts.isEmpty ? nil : parts.joined(separator: " · ")
}

// MARK: - The window

/// Standalone window showing full task detail. Sections are reordered and pre-expanded
/// based on the task's `Status` so the most relevant data is at the top:
/// - `pending` / `scheduled`: full description on top.
/// - `running` / `paused` / `interrupted` / `awaitingReview`: latest updates first.
/// - `completed`: summary preview, then the full result with AI Commentary inset.
/// - `failed`: the error first, then optional summary, then result/commentary.
///
/// The window itself owns only the task it is showing and the sheets it presents. Everything
/// below is a real `View` that owns its own state: this used to be one 1,700-line struct holding
/// thirteen `@State` properties, so a copy button flashing its checkmark, a debug transcript
/// opening, or a criterion expanding re-evaluated every section in the window.
struct TaskDetailWindow: View {
    let taskID: UUID
    @Bindable var viewModel: AppViewModel
    /// Used to resolve the owning session for a prior-task link so the new detail
    /// window opens scoped to that task's actual session, not this window's session.
    var sessionManager: SessionManager
    @Environment(\.dismiss) private var dismiss

    /// Drives the "Save as PDF…" element-picker sheet and the field selection it edits.
    @State private var isShowingPDFSheet = false
    @State private var pdfOptions = TaskPDFFieldOptions.full
    @State private var templateRunInputTask: AgentTask?
    @State private var taskEditorPresentation: TaskEditorPresentation?

    /// Local copy of the current task. Sync'd from `viewModel.tasks` via `.onChange` so
    /// the body reads only @State and SwiftUI can short-circuit re-renders when this
    /// specific task didn't change. `AgentTask` is `Equatable`, so the diff is cheap.
    @State private var task: AgentTask?

    /// Pulls the matching task out of `viewModel.tasks` and writes it to local @State.
    /// Called from `.onAppear` and from `.onChange(of: viewModel.tasks)` — body reads
    /// only the @State copy, so unrelated task mutations don't force this window to
    /// re-render.
    private func syncTask() {
        // Resolve across active + global archived/deleted: a detail window can be opened from any
        // bucket, and a task may move buckets while its window is open.
        let next = viewModel.anyTask(id: taskID)
        if next != task {
            task = next
        }
    }

    /// Resolves an attachment's on-disk URL through this window's session-scoped
    /// `PersistenceManager`. Captured by `TaskAttachmentList` rows so they can build a
    /// Reveal-in-Finder action.
    private func attachmentURLResolver(_ attachment: Attachment) -> URL? {
        viewModel.persistenceManager.attachmentURL(id: attachment.id, filename: attachment.filename)
    }

    private func startRunnableTask(_ task: AgentTask) {
        if task.shouldPromptForTemplateRunInputs {
            templateRunInputTask = task
            return
        }
        Task { await viewModel.startTask(task) }
    }

    var body: some View {
        TaskDetailWindowBody(
            task: task,
            viewModel: viewModel,
            sessionManager: sessionManager,
            attachmentURLResolver: attachmentURLResolver,
            onEditTask: { if let task { taskEditorPresentation = .editing(task) } },
            onStartTask: { if let task { startRunnableTask(task) } },
            onSavePDF: { isShowingPDFSheet = true },
            onDone: { dismiss() }
        )
        .environment(\.injectedMemoryStatusLookup, viewModel.shared.injectedMemoryStatusLookup)
        // Order is load-bearing: content, then the change handlers that keep `task` fresh, then
        // the presentations. A `.sheet` ahead of an `.onChange` can stop the handler firing.
        .modifier(TaskDetailTaskSync(viewModel: viewModel, sync: syncTask))
        .modifier(TaskDetailPresentations(
            task: task,
            viewModel: viewModel,
            isShowingPDFSheet: $isShowingPDFSheet,
            pdfOptions: $pdfOptions,
            templateRunInputTask: $templateRunInputTask,
            taskEditorPresentation: $taskEditorPresentation
        ))
    }
}

/// The window's content: the task, or the placeholder for one that no longer resolves.
private struct TaskDetailWindowBody: View {
    let task: AgentTask?
    let viewModel: AppViewModel
    let sessionManager: SessionManager
    let attachmentURLResolver: (Attachment) -> URL?
    let onEditTask: () -> Void
    let onStartTask: () -> Void
    let onSavePDF: () -> Void
    let onDone: () -> Void

    var body: some View {
        if let task {
            TaskDetailContent(
                task: task, viewModel: viewModel, sessionManager: sessionManager,
                attachmentURLResolver: attachmentURLResolver,
                onEditTask: onEditTask, onStartTask: onStartTask,
                onSavePDF: onSavePDF, onDone: onDone
            )
        } else {
            ContentUnavailableView(
                "Task Not Found",
                systemImage: "questionmark.circle",
                description: Text("This task may have been deleted.")
            )
            .frame(minWidth: 600, minHeight: 400)
        }
    }
}

/// Keeps the window's local task copy in step with the stores it can be resolved from.
///
/// The archived and recently-deleted buckets are global, so a task that moves into or within
/// them while this window is open has to re-resolve or the window freezes on a stale copy.
private struct TaskDetailTaskSync: ViewModifier {
    let viewModel: AppViewModel
    let sync: () -> Void

    func body(content: Content) -> some View {
        content
            .onAppear { sync() }
            .onChange(of: viewModel.tasks) { _, _ in
                // Per project rule: @State writes inside `.onChange` must be deferred to the
                // next runloop tick to avoid "Modifying state during view update" warnings.
                DispatchQueue.main.async { sync() }
            }
            .onChange(of: viewModel.archivedTaskList) { _, _ in
                DispatchQueue.main.async { sync() }
            }
            .onChange(of: viewModel.recentlyDeletedTaskList) { _, _ in
                DispatchQueue.main.async { sync() }
            }
            .onChange(of: viewModel.libraryTemplates) { _, _ in
                // A template opened from the Library lives in none of the lists above; without this
                // its window never re-reads an edit (criteria, steps, the sign-off gate).
                DispatchQueue.main.async { sync() }
            }
    }
}

/// Everything this window presents over itself.
private struct TaskDetailPresentations: ViewModifier {
    let task: AgentTask?
    @Bindable var viewModel: AppViewModel
    @Binding var isShowingPDFSheet: Bool
    @Binding var pdfOptions: TaskPDFFieldOptions
    @Binding var templateRunInputTask: AgentTask?
    @Binding var taskEditorPresentation: TaskEditorPresentation?

    func body(content: Content) -> some View {
        content
            .alert(
                "Cannot Complete Action",
                isPresented: $viewModel.hasTaskActionError,
                actions: { Button("OK") { viewModel.taskActionError = nil } },
                message: { Text(viewModel.taskActionError ?? "") }
            )
            .sheet(isPresented: $isShowingPDFSheet) {
                TaskPDFSaveSheet(
                    options: $pdfOptions,
                    onSave: {
                        isShowingPDFSheet = false
                        guard let task else { return }
                        Task { await viewModel.saveTaskPDF(task, options: pdfOptions) }
                    },
                    onCancel: { isShowingPDFSheet = false }
                )
            }
            .sheet(item: $templateRunInputTask) { runTask in
                TemplateRunInputSheet(
                    task: runTask,
                    onRun: { values in
                        templateRunInputTask = nil
                        Task { await viewModel.startTask(runTask, templateInputValues: values) }
                    },
                    onCancel: { templateRunInputTask = nil }
                )
            }
            .sheet(item: $taskEditorPresentation) { presentation in
                TaskEditorSheet(mode: presentation.mode, viewModel: viewModel) {
                    taskEditorPresentation = nil
                }
            }
    }
}

// MARK: - Scrolling content

/// The window's scrolling body: jump bar, header, metadata grid, and the ordered sections.
///
/// Owns the two pieces of state that describe "where am I and what's open" — the current
/// section for the jump bar, and the per-section expand overrides. Both used to sit on the
/// window, where a scroll event invalidated every section in it.
private struct TaskDetailContent: View {
    let task: AgentTask
    let viewModel: AppViewModel
    let sessionManager: SessionManager
    let attachmentURLResolver: (Attachment) -> URL?
    let onEditTask: () -> Void
    let onStartTask: () -> Void
    let onSavePDF: () -> Void
    let onDone: () -> Void

    /// The section whose top is currently nearest the scroll viewport top — highlighted in the jump
    /// bar so the user always knows where they are. Updated from scroll-offset preferences.
    @State private var currentSection: TaskDetailSectionKind = .description

    /// Per-section toggle state. Empty on first render — `currentMode(_:)` falls back to
    /// status-driven defaults until the user interacts. Resets on each window open because @State
    /// is reinitialized when SwiftUI recreates this view per `WindowGroup` instance.
    @State private var modeOverrides: [TaskDetailSectionKind: TaskDetailSectionMode] = [:]

    private func currentMode(_ kind: TaskDetailSectionKind) -> TaskDetailSectionMode {
        if let overridden = modeOverrides[kind] { return overridden }
        return defaultMode(kind, for: task)
    }

    /// Sections whose mode is not `.hidden`.
    ///
    /// Filtered here rather than inside each section so `TaskDetailSectionView` is pure dispatch.
    /// A hidden section also stops emitting a scroll-offset preference, which it should never have
    /// been doing — it could be picked as the jump bar's current section while rendering nothing.
    private var visibleSections: [TaskDetailSectionKind] {
        orderedSections(for: task.status).filter { currentMode($0) != .hidden }
    }

    private func toggleSection(_ kind: TaskDetailSectionKind) {
        let next: TaskDetailSectionMode
        switch currentMode(kind) {
        case .preview, .hidden:  next = .expanded
        case .expanded:          next = .preview
        }
        modeOverrides[kind] = next
    }

    var body: some View {
        let sections = presentSections(task)
        // The ScrollViewReader must enclose BOTH the jump bar and the scroll view, and
        // `.coordinateSpace` must stay an ancestor of the per-section GeometryReaders that read
        // it. Split those apart and the jump-bar highlight silently stops tracking.
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
                TaskDetailJumpBar(sections: sections, currentSection: $currentSection, proxy: proxy)
                Divider()
                ScrollView {
                    TaskDetailScrollBody(
                        task: task, viewModel: viewModel, sessionManager: sessionManager,
                        attachmentURLResolver: attachmentURLResolver,
                        visibleSections: visibleSections, mode: currentMode,
                        onToggle: toggleSection, onEditTask: onEditTask,
                        onStartTask: onStartTask, onSavePDF: onSavePDF, onDone: onDone
                    )
                }
                .coordinateSpace(name: "taskScroll")
                .onPreferenceChange(TaskDetailSectionOffsetKey.self) { offsets in
                    // The last section whose top has crossed above a small band below the viewport
                    // top, so it reads as "current" just before it actually reaches the top.
                    let crossed = offsets.filter { $0.minY <= 80 }.max { $0.minY < $1.minY }
                    let next = crossed?.kind ?? sections.first ?? .description
                    // Guarded: an unconditional write fires on every scroll callback.
                    if next != currentSection { currentSection = next }
                }
            }
        }
        .frame(minWidth: 600, minHeight: 400)
        .navigationTitle(task.title)
        // No usage loader: cost and tokens both come from `CostBoard`'s live rollup via
        // `cachedTaskCost` / `cachedTaskTokens`, so they track a running task rather than
        // needing a fetch on appear and a re-fetch when it finishes.
    }
}

/// Everything inside the scroll view: header, metadata, the ordered sections, and the id footer.
private struct TaskDetailScrollBody: View {
    let task: AgentTask
    let viewModel: AppViewModel
    let sessionManager: SessionManager
    let attachmentURLResolver: (Attachment) -> URL?
    let visibleSections: [TaskDetailSectionKind]
    let mode: (TaskDetailSectionKind) -> TaskDetailSectionMode
    let onToggle: (TaskDetailSectionKind) -> Void
    let onEditTask: () -> Void
    let onStartTask: () -> Void
    let onSavePDF: () -> Void
    let onDone: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            TaskDetailHeaderRow(task: task, onEditTask: onEditTask, onStartTask: onStartTask,
                                onSavePDF: onSavePDF, onDone: onDone)
            TaskDetailMetadataGrid(task: task, viewModel: viewModel)
            Divider()
            ForEach(visibleSections, id: \.self) { kind in
                TaskDetailAnchoredSection(kind: kind, task: task, mode: mode(kind),
                                          viewModel: viewModel, sessionManager: sessionManager,
                                          attachmentURLResolver: attachmentURLResolver,
                                          onToggle: { onToggle(kind) })
            }
            Divider()
            Text("ID: \(task.id.uuidString)")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .textSelection(.enabled)
        }
        .padding(24)
    }
}

/// A section plus the scroll anchor and offset report the jump bar needs from it.
private struct TaskDetailAnchoredSection: View {
    let kind: TaskDetailSectionKind
    let task: AgentTask
    let mode: TaskDetailSectionMode
    let viewModel: AppViewModel
    let sessionManager: SessionManager
    let attachmentURLResolver: (Attachment) -> URL?
    let onToggle: () -> Void

    var body: some View {
        TaskDetailSectionView(
            kind: kind, task: task, mode: mode, viewModel: viewModel,
            sessionManager: sessionManager,
            attachmentURLResolver: attachmentURLResolver, onToggle: onToggle
        )
        .id(TaskDetailSectionAnchorID(kind: kind))
        .background(
            GeometryReader { geo in
                Color.clear.preference(
                    key: TaskDetailSectionOffsetKey.self,
                    value: [TaskDetailSectionOffset(
                        kind: kind, minY: geo.frame(in: .named("taskScroll")).minY
                    )]
                )
            }
        )
    }
}

/// A pinned bar of section chips at the top of the window: always visible, highlights the
/// section currently under the viewport top, and jumps to a section on tap. Addresses "the
/// detail view is long and I can't tell what section I'm in."
private struct TaskDetailJumpBar: View {
    let sections: [TaskDetailSectionKind]
    @Binding var currentSection: TaskDetailSectionKind
    let proxy: ScrollViewProxy

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(sections, id: \.self) { kind in
                    TaskDetailJumpChip(kind: kind, isCurrent: kind == currentSection) {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            proxy.scrollTo(TaskDetailSectionAnchorID(kind: kind), anchor: .top)
                        }
                        currentSection = kind
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        .background(.bar)
    }
}

private struct TaskDetailHeaderRow: View {
    let task: AgentTask
    let onEditTask: () -> Void
    let onStartTask: () -> Void
    let onSavePDF: () -> Void
    let onDone: () -> Void

    var body: some View {
        HStack(alignment: .top) {
            Image(systemName: TaskStatusBadge.icon(for: task.status))
                .font(.title2)
                .foregroundStyle(TaskStatusBadge.color(for: task.status))
            Text(task.title)
                .font(.title.bold())
                .textSelection(.enabled)
            Spacer()
            TaskDetailHeaderActions(
                status: task.status, isDefinitionEditable: task.isDefinitionEditable,
                onEditTask: onEditTask, onStartTask: onStartTask,
                onSavePDF: onSavePDF, onDone: onDone
            )
        }
    }
}

// MARK: - Section dispatch

private struct TaskDetailSectionView: View {
    let kind: TaskDetailSectionKind
    let task: AgentTask
    let mode: TaskDetailSectionMode
    let viewModel: AppViewModel
    let sessionManager: SessionManager
    let attachmentURLResolver: (Attachment) -> URL?
    let onToggle: () -> Void

    var body: some View {
        switch kind {
        case .error:          TaskDetailErrorSection(task: task)
        case .summary:        TaskDetailSummarySection(task: task, mode: mode, onToggle: onToggle)
        case .result:         TaskDetailResultSection(task: task, attachmentURLResolver: attachmentURLResolver)
        case .acceptance:     TaskDetailAcceptanceSection(task: task, mode: mode, viewModel: viewModel, onToggle: onToggle)
        case .steps:          TaskDetailStepsSection(task: task, mode: mode, viewModel: viewModel, onToggle: onToggle)
        case .updates:
            TaskDetailUpdatesSection(task: task, mode: mode, attachmentURLResolver: attachmentURLResolver, onToggle: onToggle)
        case .description:
            TaskDetailDescriptionSection(task: task, mode: mode, viewModel: viewModel,
                                         attachmentURLResolver: attachmentURLResolver, onToggle: onToggle)
        case .capabilities:   TaskDetailCapabilitiesSection(task: task, viewModel: viewModel)
        case .watches:        TaskWatchesSection(task: task, viewModel: viewModel)
        case .relatedContext: TaskDetailRelatedContextSection(task: task, viewModel: viewModel, sessionManager: sessionManager)
        }
    }
}

// MARK: - Sections

private struct TaskDetailErrorSection: View {
    let task: AgentTask

    var body: some View {
        // Failures land in `task.result` today; surface that as the Error body.
        let errorText = task.result ?? ""
        if !errorText.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                TaskDetailSectionTitleRow(
                    title: "Error",
                    titleColor: AppColors.errorSectionAccent,
                    copyText: errorText
                )
                MarkdownText(content: errorText, baseFont: .body)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(AppColors.errorBackground)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            Divider()
        }
    }
}

private struct TaskDetailSummarySection: View {
    let task: AgentTask
    let mode: TaskDetailSectionMode
    let onToggle: () -> Void

    var body: some View {
        if let summary = task.summary, !summary.isEmpty {
            let isExpandable = (linePrefix(summary, lines: 4) != summary)
            VStack(alignment: .leading, spacing: 8) {
                TaskDetailSectionTitleRow(title: "Summary", copyText: summary)
                let body = (mode == .expanded || !isExpandable) ? summary : linePrefix(summary, lines: 4)
                MarkdownText(content: body, baseFont: .body)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(AppColors.summarySectionBackground)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                if isExpandable {
                    DisclosureMoreLessLink(isExpanded: mode == .expanded, action: onToggle)
                }
            }
            Divider()
        }
    }
}

private struct TaskDetailResultSection: View {
    let task: AgentTask
    let attachmentURLResolver: (Attachment) -> URL?

    var body: some View {
        TaskDetailResultProse(task: task)
        // Structured deliverables, when the worker submitted them: the inline text answers and the
        // per-requirement tags. Files appear here by name only — the clickable cards are below.
        if !task.resultItems.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                TaskDetailSectionTitleRow(title: "Deliverables",
                                          copyText: DeliverablesView.plainText(task.resultItems))
                DeliverablesView(items: task.resultItems, urlResolver: attachmentURLResolver)
            }
            Divider()
        }
        // Shown whenever they exist, even when the prose block above was suppressed — a failed
        // task with attachments but no commentary still has files worth reaching.
        if !task.resultAttachments.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                TaskDetailSectionTitleRow(title: "Result Attachments",
                                          copyText: formattedAttachments(task.resultAttachments))
                TaskAttachmentList(attachments: task.resultAttachments,
                                   urlResolver: attachmentURLResolver)
            }
            Divider()
        }
    }
}

private struct TaskDetailAICommentaryInset: View {
    let commentary: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("AI commentary")
                    .font(AppFonts.aiCommentaryTitle)
                    .foregroundStyle(.secondary)
                Spacer()
                TaskDetailCopyButton(text: commentary)
            }
            MarkdownText(content: commentary, baseFont: .aiCommentaryBody)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(AppColors.aiCommentaryBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(AppColors.aiCommentaryBorder, lineWidth: 0.5)
        )
    }
}

// MARK: - Acceptance criteria + validation

/// Editing model for one acceptance criterion. Criterion identity is preserved
/// through edits; the store resets sticky verdicts only when the validation contract changes.
private struct EditableCriterion: Identifiable {
    let id: UUID
    var name: String
    var validationPrompt: String
    var inputEnumeratorPrompt: String
    var waivable: Bool
    let origin: TaskAuthorship

    init(criterion: AcceptanceCriterion) {
        id = criterion.id
        name = criterion.name
        validationPrompt = criterion.validationPrompt
        inputEnumeratorPrompt = criterion.inputEnumeratorPrompt ?? ""
        waivable = criterion.waivable
        origin = criterion.origin
    }

    init() {
        id = UUID()
        name = ""
        validationPrompt = ""
        inputEnumeratorPrompt = ""
        waivable = false
        origin = .user
    }

    /// `nil` only when the row carries no name — a genuinely empty row the user never filled in.
    ///
    /// An empty `validationPrompt` is NOT a reason to drop the row: that is exactly the shape of
    /// the implicit criterion materialized for a criterion-less task, and dropping it meant
    /// opening this editor on such a task and saving WITHOUT CHANGING ANYTHING silently deleted
    /// the criterion — which then wiped the entire verdict ledger via `setAcceptanceCriteria`'s
    /// no-longer-present filter, and reset the round and stall counters. Preserving the empty
    /// prompt round-trips the criterion unchanged and keeps it on the default validator.
    func built() -> AcceptanceCriterion? {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return nil }
        let trimmedValidationPrompt = validationPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedEnumeratorPrompt = inputEnumeratorPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return AcceptanceCriterion(
            id: id,
            name: trimmedName,
            validationPrompt: trimmedValidationPrompt,
            inputEnumeratorPrompt: trimmedEnumeratorPrompt.isEmpty ? nil : trimmedEnumeratorPrompt,
            waivable: waivable,
            origin: origin
        )
    }
}

/// The sign-off gate inside the Acceptance section. Unlike the criteria it is not a draft: a click
/// writes straight to the store (as the per-task tool overrides do) and the control re-reads the
/// task, so a refused write snaps back and its reason appears in the task alert.
private struct TaskDetailUserAcceptanceGate: View {
    let task: AgentTask
    let viewModel: AppViewModel

    var body: some View {
        UserAcceptanceGateToggle(
            requiresUserAcceptance: Binding(
                get: { task.requiresUserAcceptance },
                set: { requested in
                    Task { await viewModel.setTaskRequiresUserAcceptance(id: task.id, requiresUserAcceptance: requested) }
                }
            ),
            lockedReason: UserAcceptanceGateToggle.lockedReason(for: task)
        )
    }
}

/// The acceptance contract and its verdict history.
///
/// Owns the editor's draft rows and the two expansion sets (`expandedValidatorPromptIDs`,
/// `expandedDebugRecordIDs`). Those sets used to live on the window, so opening one verdict's
/// debug transcript re-evaluated every other section in it.
private struct TaskDetailAcceptanceSection: View {
    let task: AgentTask
    let mode: TaskDetailSectionMode
    let viewModel: AppViewModel
    let onToggle: () -> Void

    @State private var isEditing = false
    @State private var editedCriteria: [EditableCriterion] = []
    /// Criteria whose pinned validator definition (system prompt + input template) is open.
    @State private var expandedValidatorPromptIDs: Set<UUID> = []
    /// Verdict records whose debug transcript (rendered input + response log) is open.
    @State private var expandedDebugRecordIDs: Set<UUID> = []

    private func beginEditing() {
        editedCriteria = task.acceptanceCriteria.map(EditableCriterion.init)
        if editedCriteria.isEmpty { editedCriteria = [EditableCriterion()] }
        isEditing = true
    }

    /// Settled, rejected and never-judged counted apart (`CriterionTally`), against the CURRENT
    /// criteria, so "0 of 7 settled" never reads as "all seven failed" when most were never judged.
    private var settledSubtitle: String? {
        guard !task.acceptanceCriteria.isEmpty else { return nil }
        return task.acceptanceTally.summaryText
    }

    private func save(_ criteria: [AcceptanceCriterion]) {
        Task { await viewModel.editTaskAcceptanceContract(id: task.id, criteria: criteria, requiresUserAcceptance: nil) }
        isEditing = false
    }

    var body: some View {
        // Shown when the task has criteria, when the user could author some (an editable empty state
        // offers the pencil), or when its sign-off gate is on.
        if acceptanceSectionIsPresent(task) {
            VStack(alignment: .leading, spacing: 10) {
                TaskDetailEditableSectionHeader(
                    title: "Acceptance", subtitle: settledSubtitle,
                    copyText: task.acceptanceCriteria.isEmpty ? nil : Self.formattedAcceptance(task),
                    canEdit: task.disposition == .active && task.status.isValidationContractEditable && !isEditing,
                    editHelp: "Edit acceptance criteria", onEdit: beginEditing
                )
                TaskDetailUserAcceptanceGate(task: task, viewModel: viewModel)
                if isEditing {
                    TaskDetailAcceptanceEditor(rows: $editedCriteria,
                                               onCancel: { isEditing = false }, onSave: save)
                } else {
                    TaskDetailCriterionList(task: task, mode: mode, onToggle: onToggle,
                                            expandedValidatorPromptIDs: $expandedValidatorPromptIDs,
                                            expandedDebugRecordIDs: $expandedDebugRecordIDs)
                }
            }
            Divider()
        }
    }

    private static func formattedAcceptance(_ task: AgentTask) -> String {
        task.acceptanceCriteria.map { criterion in
            var line = "- \(criterion.name)"
            if let qualifiers = criterionQualifiers(criterion) { line += " (\(qualifiers))" }
            if let latest = task.validation?.latestVerdict(for: criterion.id) {
                line += "\n  \(latest.verdict.displayLabel)"
                if let detail = latest.verdict.detailText { line += ": \(detail)" }
            }
            return line
        }.joined(separator: "\n")
    }
}

/// The header the two editable contract sections share: title, a count subtitle, the section's
/// copy button, and the pencil that opens its editor.
private struct TaskDetailEditableSectionHeader: View {
    let title: String
    let subtitle: String?
    let copyText: String?
    let canEdit: Bool
    let editHelp: String
    let onEdit: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.title3.bold())
            if let subtitle {
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if let copyText {
                TaskDetailCopyButton(text: copyText)
            }
            if canEdit {
                TaskDetailEditPencilButton(help: editHelp, action: onEdit)
            }
        }
    }
}

/// The pencil that opens a section's editor.
private struct TaskDetailEditPencilButton: View {
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action, label: {
            Image(systemName: "pencil")
                .font(.callout)
        })
        .accessibilityLabel(help)
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .help(help)
    }
}

/// The criteria as judged, or the note explaining what happens when there are none.
private struct TaskDetailCriterionList: View {
    let task: AgentTask
    let mode: TaskDetailSectionMode
    let onToggle: () -> Void
    @Binding var expandedValidatorPromptIDs: Set<UUID>
    @Binding var expandedDebugRecordIDs: Set<UUID>

    var body: some View {
        if task.acceptanceCriteria.isEmpty {
            Text("No acceptance criteria — validation will run the default whole-task check.")
                .font(.callout)
                .foregroundStyle(.secondary)
        } else {
            VStack(alignment: .leading, spacing: mode == .expanded ? 12 : 6) {
                ForEach(Array(task.acceptanceCriteria.enumerated()), id: \.element.id) { index, criterion in
                    TaskDetailCriterionRow(
                        criterion: criterion, number: index + 1, task: task,
                        expanded: mode == .expanded,
                        expandedValidatorPromptIDs: $expandedValidatorPromptIDs,
                        expandedDebugRecordIDs: $expandedDebugRecordIDs
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            DisclosureMoreLessLink(isExpanded: mode == .expanded, action: onToggle)
        }
    }
}

/// The worker's plan, or the note inviting the user to seed one.
private struct TaskDetailStepList: View {
    let task: AgentTask
    let mode: TaskDetailSectionMode
    let onToggle: () -> Void

    var body: some View {
        if task.steps.isEmpty {
            Text("No steps yet — the worker plans its own; seed some here if you want to steer it.")
                .font(.callout)
                .foregroundStyle(.secondary)
        } else {
            VStack(alignment: .leading, spacing: 5) {
                ForEach(mode == .expanded ? task.steps : task.steps.filter(\.isActive)) { step in
                    TaskDetailStepRow(step: step)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // Nothing to disclose unless there are tombstoned steps hidden behind the preview.
            if task.steps.contains(where: { !$0.isActive }) || mode == .expanded {
                DisclosureMoreLessLink(isExpanded: mode == .expanded, action: onToggle)
            }
        }
    }
}

private struct TaskDetailAcceptanceEditor: View {
    @Binding var rows: [EditableCriterion]
    let onCancel: () -> Void
    let onSave: ([AcceptanceCriterion]) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach($rows) { $row in
                TaskDetailCriterionEditorRow(row: $row, onDelete: { rows.removeAll { $0.id == row.id } })
            }
            TaskDetailEditorAddButton(title: "Add criterion") { rows.append(EditableCriterion()) }
            TaskDetailEditorFooter(
                note: """
                    Removing all criteria reverts to the default whole-task check. Edited criteria \
                    are re-judged; unchanged ones keep their verdicts.
                    """,
                onCancel: onCancel, saveDisabled: false,
                onSave: { onSave(rows.compactMap { $0.built() }) }
            )
        }
    }
}

private struct TaskDetailCriterionRow: View {
    let criterion: AcceptanceCriterion
    let number: Int
    let task: AgentTask
    let expanded: Bool
    @Binding var expandedValidatorPromptIDs: Set<UUID>
    @Binding var expandedDebugRecordIDs: Set<UUID>

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                // Stable criterion number — matches the number in Brown's briefing, in
                // get_task_details, and in the validator's rejection punch list ("Criterion 5").
                Text("\(number).")
                    .font(.body.monospacedDigit())
                    .foregroundStyle(.secondary)
                TaskDetailCriterionSummary(criterion: criterion, expanded: expanded,
                                           latest: task.validation?.latestVerdict(for: criterion.id))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if expanded {
                TaskDetailCriterionExpandedDetail(criterion: criterion, task: task,
                                                  expandedValidatorPromptIDs: $expandedValidatorPromptIDs,
                                                  expandedDebugRecordIDs: $expandedDebugRecordIDs)
                    .padding(.leading, 24)
            }
        }
    }
}

/// A verdict record's one-line summary, with the control that reveals its transcripts.
private struct TaskDetailVerdictHeaderLine: View {
    let record: CriterionVerdictRecord
    let isDebugOpen: Bool
    let onToggleDebug: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: verdictSymbol(record.verdict))
                .foregroundStyle(verdictColor(record.verdict))
                .font(.caption)
            Text("Round \(record.round) · \(record.verdict.displayLabel) · \(record.validatorName)")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(record.recordedAt, style: .time)
                .font(.caption)
                .foregroundStyle(.tertiary)
            if record.renderedInput != nil || record.responseLog != nil {
                Button(action: onToggleDebug, label: {
                    Text(isDebugOpen ? "hide debug" : "debug")
                        .font(.caption)
                })
                .buttonStyle(.plain)
                .foregroundStyle(AppColors.disclosureToggle)
            }
        }
    }
}

/// A section's attachment list, headed and copyable. Renders nothing when there are none.
private struct TaskDetailAttachmentsBlock: View {
    let attachments: [Attachment]
    let urlResolver: (Attachment) -> URL?

    var body: some View {
        if !attachments.isEmpty {
            TaskDetailSectionTitleRow(title: "Attachments",
                                      copyText: formattedAttachments(attachments))
            TaskAttachmentList(attachments: attachments, urlResolver: urlResolver)
        }
    }
}

/// A criterion's verdict as a labelled chip — icon plus the verdict WORD, always shown.
///
/// Separating it from the criterion's body means the criterion's own in-text "…this criterion
/// FAILS" can never be read as the verdict.
private struct TaskDetailVerdictChip: View {
    let verdict: CriterionVerdictRecord.Verdict?

    var body: some View {
        Label(verdict?.displayLabel ?? "Pending", systemImage: verdictSymbol(verdict))
            .font(.caption.weight(.semibold))
            .foregroundStyle(verdictColor(verdict))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(verdictColor(verdict).opacity(0.15)))
    }
}

/// One jump-bar chip.
private struct TaskDetailJumpChip: View {
    let kind: TaskDetailSectionKind
    let isCurrent: Bool
    let onJump: () -> Void

    var body: some View {
        Button(action: onJump, label: {
            HStack(spacing: 4) {
                Image(systemName: kind.icon)
                    .font(.caption2)
                Text(kind.label)
                    .font(.caption.weight(isCurrent ? .semibold : .regular))
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(Capsule().fill(
                isCurrent ? AppColors.disclosureToggle.opacity(0.18) : Color.secondary.opacity(0.08)
            ))
            .foregroundStyle(isCurrent ? AppColors.disclosureToggle : Color.secondary)
        })
        .buttonStyle(.plain)
    }
}

/// The window's action cluster. Takes the status and editability rather than the task: which
/// buttons are offered depends on nothing else.
private struct TaskDetailHeaderActions: View {
    let status: AgentTask.Status
    /// `AgentTask.isDefinitionEditable`: an archived or deleted task's editor could only fail to save.
    let isDefinitionEditable: Bool
    let onEditTask: () -> Void
    let onStartTask: () -> Void
    let onSavePDF: () -> Void
    let onDone: () -> Void

    var body: some View {
        if isDefinitionEditable {
            Button(action: onEditTask, label: { Label("Edit", systemImage: "pencil") })
                .help("Edit this task")
        }
        if status.isRunnable {
            Button(action: onStartTask, label: {
                Label(runActionTitle(for: status), systemImage: "play.fill")
            })
            .buttonStyle(.borderedProminent)
            .help("Start this task now")
        }
        Button(action: onSavePDF, label: { Label("Save as PDF…", systemImage: "doc.richtext") })
            .help("Save this task as a PDF")
        Button("Done", action: onDone)
            .keyboardShortcut(.cancelAction)
    }
}

/// The disclosure that reveals the validator definition a criterion resolves to.
private struct TaskDetailValidatorPromptDisclosure: View {
    let definition: EvaluatorDefinition
    let isOpen: Bool
    let onToggle: () -> Void

    var body: some View {
        Button(action: onToggle, label: {
            Label(
                isOpen ? "Hide validator prompt (\(definition.name))"
                       : "Validator prompt (\(definition.name))",
                systemImage: "text.alignleft"
            )
            .font(.caption)
        })
        .buttonStyle(.plain)
        .foregroundStyle(AppColors.disclosureToggle)
        if isOpen {
            TaskDetailDebugTextBox(
                title: "Validator definition — base prompt (the criterion & response format are appended at judge time; see a round's debug for the full sent prompt)",
                text: definition.systemPrompt
            )
        }
    }
}

/// One row of the steps editor: status, text, delete, and the note skipped/removed steps owe.
private struct TaskDetailStepEditorRow: View {
    @Binding var row: EditableStep
    let onDelete: () -> Void

    private var requiresNote: Bool {
        row.status == .skipped || row.status == .removed || !row.note.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                TaskDetailStepStatusPicker(status: $row.status)
                TextField("Step", text: $row.text, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                RemoveRowButton(title: "Delete step", action: onDelete)
            }
            if requiresNote {
                TextField("Note — why was this skipped/removed?", text: $row.note)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption)
                    .padding(.leading, 118)
            }
        }
    }
}

private struct TaskDetailStepStatusPicker: View {
    @Binding var status: TaskStep.Status

    var body: some View {
        Picker("", selection: $status) {
            Text("Pending").tag(TaskStep.Status.pending)
            Text("In progress").tag(TaskStep.Status.inProgress)
            Text("Completed").tag(TaskStep.Status.completed)
            Text("Skipped").tag(TaskStep.Status.skipped)
            Text("Removed").tag(TaskStep.Status.removed)
        }
        .labelsHidden()
        .frame(width: 110)
    }
}

/// One row of the acceptance editor.
private struct TaskDetailCriterionEditorRow: View {
    @Binding var row: EditableCriterion
    let onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                TextField("Display name", text: $row.name)
                    .textFieldStyle(.roundedBorder)
                RemoveRowButton(title: "Remove criterion", action: onDelete)
            }
            TextField("Validation prompt — required LLM instructions",
                      text: $row.validationPrompt, axis: .vertical)
                .textFieldStyle(.roundedBorder)
            TextField("Input enumerator prompt (optional; must return an array of strings)",
                      text: $row.inputEnumeratorPrompt, axis: .vertical)
                .textFieldStyle(.roundedBorder)
            HStack(spacing: 12) {
                Toggle("Waivable", isOn: $row.waivable)
                    .toggleStyle(.checkbox)
                    .font(.caption)
                Spacer()
            }
        }
    }
}

private struct TaskDetailEditorAddButton: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action, label: {
            Label(title, systemImage: "plus.circle")
                .font(.callout)
        })
        .buttonStyle(.plain)
        .foregroundStyle(AppColors.disclosureToggle)
    }
}

/// The Cancel/Save pair both contract editors end with, with an optional explanatory note.
private struct TaskDetailEditorFooter: View {
    let note: String?
    let onCancel: () -> Void
    let saveDisabled: Bool
    let onSave: () -> Void

    var body: some View {
        HStack {
            if let note {
                Text(note)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Cancel", action: onCancel)
            Button("Save", action: onSave)
                .buttonStyle(.borderedProminent)
                .disabled(saveDisabled)
        }
    }
}

/// The task's own prose result and the model's commentary on it.
private struct TaskDetailResultProse: View {
    let task: AgentTask

    private var result: String { task.result ?? "" }
    private var commentary: String { task.commentary ?? "" }
    /// A failed task's error section already surfaced `result` — don't print it twice.
    private var showsResult: Bool { !result.isEmpty && task.status != .failed }

    var body: some View {
        if showsResult || !commentary.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                TaskDetailSectionTitleRow(title: "Result",
                                          copyText: result.isEmpty ? commentary : result)
                if !commentary.isEmpty {
                    TaskDetailAICommentaryInset(commentary: commentary)
                }
                if showsResult {
                    MarkdownText(content: result, baseFont: .body)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            Divider()
        }
    }
}

/// A headed group of related-context rows.
private struct TaskDetailContextGroup<Content: View>: View {
    let heading: String
    let spacing: CGFloat
    @ViewBuilder let content: Content

    var body: some View {
        Text(heading)
            .font(.headline)
            .foregroundStyle(.secondary)
        VStack(alignment: .leading, spacing: spacing) {
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A criterion's verdict chip, its text, and whatever the judge said about it.
private struct TaskDetailCriterionSummary: View {
    let criterion: AcceptanceCriterion
    let expanded: Bool
    let latest: CriterionVerdictRecord?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            TaskDetailVerdictChip(verdict: latest?.verdict)
            Text(criterion.name)
                .font(.body)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            if let qualifiers = criterionQualifiers(criterion) {
                Text(qualifiers)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let latest, let detail = latest.verdict.detailText {
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(verdictColor(latest.verdict))
                    .lineLimit(expanded ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
    }
}

/// Expanded per-criterion detail: the pinned validator prompt and the full verdict
/// history with per-record debug transcripts — the assessment-debugging surface.
private struct TaskDetailCriterionExpandedDetail: View {
    let criterion: AcceptanceCriterion
    let task: AgentTask
    @Binding var expandedValidatorPromptIDs: Set<UUID>
    @Binding var expandedDebugRecordIDs: Set<UUID>

    private var isValidatorPromptOpen: Bool { expandedValidatorPromptIDs.contains(criterion.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // A default-validated criterion has no authored prompt (it's empty); its stance is
            // the shipped default, shown by the "Validator prompt" disclosure below.
            if !criterion.usesDefaultValidator {
                TaskDetailDebugTextBox(title: "Validation prompt", text: criterion.validationPrompt)
            }
            if let inputEnumeratorPrompt = criterion.inputEnumeratorPrompt {
                TaskDetailDebugTextBox(title: "Input enumerator prompt", text: inputEnumeratorPrompt)
            }
            if let pinned = Self.resolvedValidator(for: criterion) {
                TaskDetailValidatorPromptDisclosure(
                    definition: pinned, isOpen: isValidatorPromptOpen,
                    onToggle: toggleValidatorPrompt
                )
            }
            ForEach(verdictRecords.reversed()) { record in
                TaskDetailVerdictRecordRow(
                    record: record,
                    inputKind: VerdictInputKind(usesInputEnumerator: criterion.effectiveInputEnumeratorPrompt != nil),
                    expandedDebugRecordIDs: $expandedDebugRecordIDs)
            }
        }
    }

    private var verdictRecords: [CriterionVerdictRecord] {
        (task.validation?.verdictRecords ?? []).filter { $0.criterionID == criterion.id }
    }

    private func toggleValidatorPrompt() {
        if isValidatorPromptOpen {
            expandedValidatorPromptIDs.remove(criterion.id)
        } else {
            expandedValidatorPromptIDs.insert(criterion.id)
        }
    }

    /// The validator definition a criterion resolves to, for display. Mirrors the coordinator's
    /// `resolveValidator`: the shipped default when the criterion has no authored prompt, else a
    /// task-scoped custom one built from that prompt. Re-derived (not stored) — validators are
    /// deterministic from the criterion.
    private static func resolvedValidator(for criterion: AcceptanceCriterion) -> EvaluatorDefinition? {
        guard !criterion.usesDefaultValidator else { return EvaluatorDefaults.defaultDefinition }
        let name = "criterion-\(criterion.id.uuidString.lowercased())-validator"
        switch EvaluatorDefaults.makeCustomDefinition(
            name: name,
            description: "Task-scoped acceptance validator",
            kind: .validator,
            authoredPrompt: criterion.validationPrompt
        ) {
        case .success(let definition): return definition
        case .failure: return nil
        }
    }
}

private struct TaskDetailVerdictRecordRow: View {
    let record: CriterionVerdictRecord
    let inputKind: VerdictInputKind
    @Binding var expandedDebugRecordIDs: Set<UUID>

    private var isDebugOpen: Bool { expandedDebugRecordIDs.contains(record.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            TaskDetailVerdictHeaderLine(record: record, isDebugOpen: isDebugOpen,
                                        onToggleDebug: toggleDebug)
            if let detail = record.verdict.detailText {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .padding(.leading, 18)
            }
            if isDebugOpen {
                VerdictTranscripts(record: record, inputKind: inputKind,
                                   copyControl: { TaskDetailCopyButton(text: $0) })
                    .padding(.leading, 18)
            }
        }
    }

    private func toggleDebug() {
        if isDebugOpen {
            expandedDebugRecordIDs.remove(record.id)
        } else {
            expandedDebugRecordIDs.insert(record.id)
        }
    }
}

private struct TaskDetailDebugTextBox: View {
    let title: String
    let text: String

    var body: some View {
        TranscriptTextBox(title: title, text: text, accessory: TaskDetailCopyButton(text: text))
    }
}

// MARK: - Worker steps

/// Editing model for one step. The user holds full authority over the plan, so
/// rows can be deleted outright (no tombstone requirement, unlike the worker).
private struct EditableStep: Identifiable {
    let id: UUID
    var text: String
    var status: TaskStep.Status
    var note: String
    let origin: TaskAuthorship

    init(step: TaskStep) {
        id = step.id
        text = step.text
        status = step.status
        note = step.note ?? ""
        origin = step.origin
    }

    init() {
        id = UUID()
        text = ""
        status = .pending
        note = ""
        origin = .user
    }

    func built() -> TaskStep? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let trimmedNote = note.trimmingCharacters(in: .whitespacesAndNewlines)
        return TaskStep(
            id: id,
            text: trimmed,
            status: status,
            note: trimmedNote.isEmpty ? nil : trimmedNote,
            origin: origin
        )
    }
}

private struct TaskDetailStepsSection: View {
    let task: AgentTask
    let mode: TaskDetailSectionMode
    let viewModel: AppViewModel
    let onToggle: () -> Void

    @State private var isEditing = false
    @State private var editedSteps: [EditableStep] = []

    private func beginEditing() {
        editedSteps = task.steps.map(EditableStep.init)
        if editedSteps.isEmpty { editedSteps = [EditableStep()] }
        isEditing = true
    }

    private var completedSubtitle: String? {
        guard !task.steps.isEmpty else { return nil }
        let completed = task.steps.filter { $0.status == .completed }.count
        return "\(completed) of \(task.steps.filter(\.isActive).count) completed"
    }

    private func save(_ steps: [TaskStep]) {
        Task { await viewModel.setTaskSteps(id: task.id, steps: steps) }
        isEditing = false
    }

    var body: some View {
        if !task.steps.isEmpty || task.status.isValidationContractEditable {
            VStack(alignment: .leading, spacing: 8) {
                TaskDetailEditableSectionHeader(
                    title: "Steps",
                    subtitle: completedSubtitle,
                    copyText: task.steps.isEmpty ? nil : Self.formattedSteps(task.steps),
                    canEdit: task.disposition == .active && task.status.isValidationContractEditable && !isEditing,
                    editHelp: "Edit steps",
                    onEdit: beginEditing
                )
                if isEditing {
                    TaskDetailStepsEditor(rows: $editedSteps,
                                          onCancel: { isEditing = false },
                                          onSave: save)
                } else {
                    TaskDetailStepList(task: task, mode: mode, onToggle: onToggle)
                }
            }
            Divider()
        }
    }

    private static func formattedSteps(_ steps: [TaskStep]) -> String {
        steps.map { step in
            var line = "- [\(step.status.rawValue)] \(step.text)"
            if let note = step.note, !note.isEmpty { line += " — \(note)" }
            return line
        }.joined(separator: "\n")
    }
}

private struct TaskDetailStepsEditor: View {
    @Binding var rows: [EditableStep]
    let onCancel: () -> Void
    let onSave: ([TaskStep]) -> Void

    /// Skipped/removed steps must say why — validators read the notes, and the rule
    /// applies to the user's editor the same as the worker's tool.
    private var missingRequiredNotes: Bool {
        rows.contains { row in
            (row.status == .skipped || row.status == .removed)
                && !row.text.trimmingCharacters(in: .whitespaces).isEmpty
                && row.note.trimmingCharacters(in: .whitespaces).isEmpty
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach($rows) { $row in
                TaskDetailStepEditorRow(row: $row, onDelete: { rows.removeAll { $0.id == row.id } })
            }
            TaskDetailEditorAddButton(title: "Add step") { rows.append(EditableStep()) }
            if missingRequiredNotes {
                Text("Skipped and removed steps need a note — validators read it.")
                    .font(.caption)
                    .foregroundStyle(AppColors.verdictError)
            }
            TaskDetailEditorFooter(
                note: nil, onCancel: onCancel, saveDisabled: missingRequiredNotes,
                onSave: { onSave(rows.compactMap { $0.built() }) }
            )
        }
    }
}

private struct TaskDetailStepRow: View {
    let step: TaskStep

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: Self.symbol(step.status))
                .foregroundStyle(Self.color(step.status))
                .font(.callout)
            VStack(alignment: .leading, spacing: 1) {
                Text(step.text)
                    .font(.body)
                    .strikethrough(step.status == .removed)
                    .foregroundStyle(step.status == .removed ? .secondary : .primary)
                    .textSelection(.enabled)
                if let note = step.note, !note.isEmpty {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
        }
    }

    private static func symbol(_ status: TaskStep.Status) -> String {
        switch status {
        case .pending: return "circle"
        case .inProgress: return "circle.lefthalf.filled"
        case .completed: return "checkmark.circle.fill"
        case .skipped: return "arrow.uturn.right.circle"
        case .removed: return "trash.circle"
        }
    }

    private static func color(_ status: TaskStep.Status) -> Color {
        switch status {
        case .pending: return .secondary
        case .inProgress: return AppColors.stepInProgress
        case .completed: return AppColors.stepCompleted
        case .skipped: return AppColors.stepSkipped
        case .removed: return AppColors.stepRemoved
        }
    }
}

// MARK: - Updates, description, related context

private struct TaskDetailUpdatesSection: View {
    let task: AgentTask
    let mode: TaskDetailSectionMode
    let attachmentURLResolver: (Attachment) -> URL?
    let onToggle: () -> Void

    var body: some View {
        if !task.updates.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                TaskDetailSectionTitleRow(
                    title: "Updates",
                    subtitle: isPreviewing ? "showing \(Self.previewCount) of \(task.updates.count)" : nil,
                    copyText: Self.formattedUpdates(task.updates)
                )
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(visible, id: \.offset) { _, update in
                        TaskUpdateRow(update: update, attachmentURLResolver: attachmentURLResolver)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if isExpandable {
                    DisclosureMoreLessLink(isExpanded: mode == .expanded, action: onToggle)
                }
            }
            Divider()
        }
    }

    private static let previewCount = 5

    /// Newest first. Enumerated BEFORE reversing, so `offset` is the append index rather than the
    /// display position — `task.updates` is append-only, which makes that index a permanently
    /// stable identity. Keying on display position handed row 0 to a different update on every
    /// append, rebuilding every visible row's content at once.
    private var newestFirst: [(offset: Int, element: AgentTask.TaskUpdate)] {
        Array(task.updates.enumerated().reversed())
    }

    /// No `(more)`/`(less)` link when everything already fits — toggling would change nothing.
    private var isExpandable: Bool { task.updates.count > Self.previewCount }
    private var isPreviewing: Bool { isExpandable && mode != .expanded }
    private var visible: [(offset: Int, element: AgentTask.TaskUpdate)] {
        isPreviewing ? Array(newestFirst.prefix(Self.previewCount)) : newestFirst
    }

    private static func formattedUpdates(_ updates: [AgentTask.TaskUpdate]) -> String {
        updates.map { update in
            var line = "[\(update.date.formatted(date: .omitted, time: .standard))] \(update.message)"
            if !update.attachments.isEmpty {
                let names = update.attachments.map { $0.filename }.joined(separator: ", ")
                line += " (attachments: \(names))"
            }
            return line
        }.joined(separator: "\n")
    }
}

/// The task's required capabilities. Edited from the task editor (`TaskEditorSheet`); shown here so
/// what the worker was scoped against — and what was learned and added while it ran — is visible.
private struct TaskDetailCapabilitiesSection: View {
    let task: AgentTask
    let viewModel: AppViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TaskDetailSectionTitleRow(title: "Required Capabilities", copyText: task.renderedRequiredCapabilitiesForPeople())
            ForEach(task.requiredCapabilities) { TaskDetailCapabilityRow(capability: $0) }
            TaskDetailCapabilitiesFooter(task: task, viewModel: viewModel)
        }
        Divider()
    }
}

/// The add field while the list can change; otherwise why it can't (`requiredCapabilitiesLockReason`).
private struct TaskDetailCapabilitiesFooter: View {
    let task: AgentTask
    let viewModel: AppViewModel

    var body: some View {
        if let lockReason = task.requiredCapabilitiesLockReason {
            Text(lockReason.editorCaption)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            TaskDetailAddCapabilityField(taskID: task.id, viewModel: viewModel)
        }
    }
}

private struct TaskDetailCapabilityRow: View {
    let capability: RequiredCapability

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "wrench.and.screwdriver")
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(capability.text)
                    .textSelection(.enabled)
                if capability.origin == .addedLater {
                    RequiredCapabilityProvenanceLabel(addedBy: capability.addedBy, addedAt: capability.addedAt, reason: capability.reason)
                }
            }
        }
    }
}

/// Adds a required capability to an unfinished task — including a running one, whose worker's tools
/// are then re-scoped before its next turn.
private enum TaskDetailAddCapabilityFeedback: Equatable {
    case alreadyListed(existingText: String)
    case refused(String)
}

private struct TaskDetailAddCapabilityField: View {
    let taskID: UUID
    let viewModel: AppViewModel
    @State private var text = ""
    @State private var isAdding = false
    @State private var feedback: TaskDetailAddCapabilityFeedback?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                TextField("Add a capability, e.g. Read the user's calendar", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(add)
                Button("Add", action: add)
                    .disabled(isAdding || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            TaskDetailAddCapabilityFeedbackLine(feedback: feedback)
        }
    }

    private func add() {
        let capability = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !capability.isEmpty, !isAdding else { return }
        isAdding = true
        Task {
            let outcome = await viewModel.addTaskRequiredCapability(id: taskID, text: capability)
            isAdding = false
            // Clear only what was submitted: the field stays editable during the await.
            let fieldStillHoldsSubmission = text.trimmingCharacters(in: .whitespacesAndNewlines) == capability
            switch outcome {
            case .added:
                if fieldStillHoldsSubmission { text = "" }
                feedback = nil
            case .alreadyListed(let existing):
                if fieldStillHoldsSubmission { text = "" }
                feedback = .alreadyListed(existingText: existing.text)
            case .refused(let problem):
                feedback = .refused(problem)
            }
        }
    }
}

private struct TaskDetailAddCapabilityFeedbackLine: View {
    let feedback: TaskDetailAddCapabilityFeedback?

    var body: some View {
        switch feedback {
        case .alreadyListed(let existingText)?:
            Text("Already listed: “\(existingText)”")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .refused(let problem)?:
            InlineProblemText(message: problem)
        case nil:
            EmptyView()
        }
    }
}

private struct TaskDetailDescriptionSection: View {
    let task: AgentTask
    let mode: TaskDetailSectionMode
    let viewModel: AppViewModel
    let attachmentURLResolver: (Attachment) -> URL?
    let onToggle: () -> Void

    @State private var isEditing = false
    @State private var editedDescription = ""

    /// Whether the task's description can be edited. Mirrors `AgentTask.Status.isDescriptionEditable`
    /// so completed/failed/scheduled tasks accept late corrections; only `running` and
    /// `awaitingReview` are read-only.
    /// An archived or recently-deleted task is outside the store's writable sets, so an edit would
    /// only be refused ("Task not found").
    private var isEditable: Bool { task.isDefinitionEditable }

    /// The composition every agent sees — `## Template inputs` above the prose.
    ///
    /// The EDITOR still seeds from the raw `description`: the block is derived from the stored
    /// input values, not authored text, so it must never round-trip through an edit.
    private var displayedDescription: String { task.renderedDescriptionWithTemplateInputs() }

    private var isExpandable: Bool {
        linePrefix(displayedDescription, lines: 3) != displayedDescription
    }

    private func beginEditing() {
        editedDescription = task.description
        isEditing = true
    }

    private func save() {
        Task {
            await viewModel.updateTaskDescription(
                id: task.id,
                description: editedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        isEditing = false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TaskDetailDescriptionHeader(editedAt: task.lastEditedAt, copyText: displayedDescription,
                                        canEdit: isEditable && !isEditing, onEdit: beginEditing)
            if isEditing {
                TaskDetailDescriptionEditor(text: $editedDescription, isEditable: isEditable,
                                            onCancel: { isEditing = false }, onSave: save)
            } else {
                TaskDetailDescriptionBody(description: displayedDescription,
                                          isPreview: mode != .expanded && isExpandable)
            }
            if mode == .expanded {
                TaskDetailAttachmentsBlock(attachments: task.descriptionAttachments,
                                           urlResolver: attachmentURLResolver)
            }
            if isExpandable && !isEditing {
                DisclosureMoreLessLink(isExpanded: mode == .expanded, action: onToggle)
            }
        }
        Divider()
    }
}

private struct TaskDetailDescriptionHeader: View {
    let editedAt: Date?
    let copyText: String
    let canEdit: Bool
    let onEdit: () -> Void

    var body: some View {
        HStack {
            Text("Description")
                .font(.title3.bold())
            if let editedAt {
                EditedBadge(editedAt: editedAt)
            }
            Spacer()
            TaskDetailCopyButton(text: copyText)
            if canEdit {
                TaskDetailEditPencilButton(help: "Edit description", action: onEdit)
            }
        }
    }
}

private struct TaskDetailDescriptionEditor: View {
    @Binding var text: String
    let isEditable: Bool
    let onCancel: () -> Void
    let onSave: () -> Void

    private var isEmpty: Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        TextEditor(text: $text)
            .font(.body)
            .frame(minHeight: 80, maxHeight: 200)
            .scrollContentBackground(.hidden)
            .padding(8)
            .background(Color(nsColor: .controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 6))
        HStack {
            Spacer()
            Button("Cancel", action: onCancel)
            Button("Save", action: onSave)
                .buttonStyle(.borderedProminent)
                .disabled(!isEditable || isEmpty)
        }
    }
}

private struct TaskDetailDescriptionBody: View {
    let description: String
    let isPreview: Bool

    var body: some View {
        MarkdownText(content: isPreview ? linePrefix(description, lines: 3) : description,
                     baseFont: .body)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct TaskDetailRelatedContextSection: View {
    let task: AgentTask
    let viewModel: AppViewModel
    let sessionManager: SessionManager

    @Environment(\.openWindow) private var openWindow

    /// Identity-keyed expansion state for related-context rows. Survives memory-array
    /// re-orderings and avoids the `id: \.offset` aliasing bug where per-index state
    /// would silently bind to a different memory if the array ever changed shape.
    @State private var expandedMemoryContents: Set<String> = []
    @State private var expandedPriorTaskIDs: Set<UUID> = []

    var body: some View {
        if Self.hasRelevantContext(task) {
            VStack(alignment: .leading, spacing: 8) {
                TaskDetailSectionTitleRow(title: "Related context",
                                          copyText: Self.formattedContext(task))
                if let memories = task.relevantMemories, !memories.isEmpty {
                    TaskDetailContextGroup(heading: "Memories", spacing: 4) {
                        // `id: \.content` pins expansion state to the memory itself, so a
                        // re-ordered array cannot move a disclosure onto a different entry.
                        ForEach(memories, id: \.content) { memory in
                            TaskRelevantMemoryRow(memory: memory,
                                                  isExpanded: memoryExpansionBinding(content: memory.content))
                        }
                    }
                }
                if let priorTasks = task.relevantPriorTasks, !priorTasks.isEmpty {
                    TaskDetailContextGroup(heading: "Prior Tasks", spacing: 6) {
                        ForEach(priorTasks, id: \.taskID) { prior in
                            TaskRelevantPriorTaskRow(priorTask: prior,
                                                     isExpanded: priorTaskExpansionBinding(taskID: prior.taskID),
                                                     onOpenTask: openPriorTask)
                        }
                    }
                }
            }
            Divider()
        }
    }

    /// Resolves the session that owns `priorTaskID` (typically a different tab), then
    /// opens its detail window. Falls back to this window's session if no loaded session
    /// has the task — in which case the new window will show the standard "Task Not
    /// Found" placeholder, same as opening any deleted task.
    private func openPriorTask(_ priorTaskID: UUID) {
        let resolved = sessionManager.resolveSessionID(forTaskID: priorTaskID) ?? viewModel.session.id
        AgentSmithApp.showOrOpenTaskDetail(
            target: TaskDetailTarget(sessionID: resolved, taskID: priorTaskID),
            openWindow: openWindow
        )
    }

    private func memoryExpansionBinding(content: String) -> Binding<Bool> {
        Binding(
            get: { expandedMemoryContents.contains(content) },
            set: { newValue in
                if newValue { expandedMemoryContents.insert(content) }
                else { expandedMemoryContents.remove(content) }
            }
        )
    }

    private func priorTaskExpansionBinding(taskID: UUID) -> Binding<Bool> {
        Binding(
            get: { expandedPriorTaskIDs.contains(taskID) },
            set: { newValue in
                if newValue { expandedPriorTaskIDs.insert(taskID) }
                else { expandedPriorTaskIDs.remove(taskID) }
            }
        )
    }

    /// Whether the task has any relevant memories or prior task summaries attached.
    private static func hasRelevantContext(_ task: AgentTask) -> Bool {
        let hasMemories = task.relevantMemories.map { !$0.isEmpty } ?? false
        let hasPriorTasks = task.relevantPriorTasks.map { !$0.isEmpty } ?? false
        return hasMemories || hasPriorTasks
    }

    private static func formattedContext(_ task: AgentTask) -> String {
        var parts: [String] = []
        if let memories = task.relevantMemories, !memories.isEmpty {
            parts.append("Memories:")
            for memory in memories {
                parts.append("  \(String(format: "%.0f%%", memory.similarity * 100)) — \(memory.content)")
            }
        }
        if let priorTasks = task.relevantPriorTasks, !priorTasks.isEmpty {
            if !parts.isEmpty { parts.append("") }
            parts.append("Prior Tasks:")
            for prior in priorTasks {
                parts.append("  \(prior.title) (\(String(format: "%.0f%%", prior.similarity * 100)))")
                parts.append("  \(prior.summary)")
            }
        }
        return parts.joined(separator: "\n")
    }
}

// MARK: - Metadata grid

/// The window's fact table.
///
/// Its own `View` because it holds every live read in the window — scheduled wakes, cached
/// tokens, cached cost, workspace references — each of which republishes on a timer or a
/// coalesced tick while a task runs. In the window's body those reads made the whole detail
/// view, every section included, a dependent of all of them.
private struct TaskDetailMetadataGrid: View {
    let task: AgentTask
    let viewModel: AppViewModel

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
            TaskDetailIdentityRows(task: task)
            TaskDetailTimingRows(task: task, viewModel: viewModel)
            TaskDetailSpendRows(task: task, viewModel: viewModel)
            TaskDetailScopeRows(task: task, viewModel: viewModel)
            TaskDetailCoordinationRows(task: task, viewModel: viewModel)
        }
        .font(.callout)
    }
}

/// One label/value row of the metadata grid.
///
/// A child view emitting a `GridRow` still participates in the parent `Grid` — column widths and
/// `gridColumnAlignment` resolve across it — verified by rendering both shapes and diffing the
/// bitmaps. `ModelStatsPopover` already relied on that.
private struct TaskDetailMetadataRow<Value: View>: View {
    let label: String
    var alignment: VerticalAlignment?
    @ViewBuilder let value: Value

    var body: some View {
        GridRow(alignment: alignment) {
            TaskDetailMetadataLabel(text: label)
            value
        }
    }
}

/// What the task IS: where it sits in its lifecycle and what it was cloned from.
private struct TaskDetailIdentityRows: View {
    let task: AgentTask

    var body: some View {
        TaskDetailMetadataRow(label: "Status") {
            Text(task.status.displayName)
                .foregroundStyle(TaskStatusBadge.color(for: task.status))
                .fontWeight(.medium)
        }
        if let outcome = task.outcome {
            TaskDetailMetadataRow(label: "Result", alignment: .firstTextBaseline) {
                HStack(spacing: 8) {
                    TaskOutcomeChip(outcome: outcome)
                    Text(outcome.detailText).foregroundStyle(.secondary)
                }
            }
        }
        TaskDetailMetadataRow(label: "Template") { TaskDetailTemplateLine(task: task) }
        TaskDetailPreconditionRows(preconditions: task.preconditions)
        if let parentTaskID = task.parentTaskID {
            TaskDetailMetadataRow(label: "Parent") {
                TaskDetailCopyablePath(text: parentTaskID.uuidString, compact: true)
            }
        }
    }
}

/// What must be true for the task to run (#18), one line each. A block names its precondition in the
/// Result row above.
private struct TaskDetailPreconditionRows: View {
    let preconditions: [TaskPrecondition]

    var body: some View {
        if !preconditions.isEmpty {
            TaskDetailMetadataRow(label: "Preconditions", alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(preconditions, id: \.id) { precondition in
                        Text(precondition.kind.summary)
                            .textSelection(.enabled)
                            .help(precondition.kind.isCheckedAtStart ? "Checked before every start" : "Checked by the worker")
                    }
                }
            }
        }
    }
}

/// Coordination: the task whose worker created this one, and the child tasks this one created.
private struct TaskDetailCoordinationRows: View {
    let task: AgentTask
    let viewModel: AppViewModel

    var body: some View {
        if let coordinatorID = task.coordinatorTaskID {
            TaskDetailCoordinatorRow(coordinatorID: coordinatorID, viewModel: viewModel)
        }
        TaskDetailChildTaskRows(coordinatorTaskID: task.id, viewModel: viewModel)
    }
}

private struct TaskDetailCoordinatorRow: View {
    let coordinatorID: UUID
    let viewModel: AppViewModel

    var body: some View {
        TaskDetailMetadataRow(label: "Created by", alignment: .firstTextBaseline) {
            if let coordinator = viewModel.anyTask(id: coordinatorID) {
                TaskDetailLinkedTaskButton(taskID: coordinator.id, title: coordinator.title, sessionID: viewModel.session.id)
            } else {
                Text(coordinatorID.uuidString).textSelection(.enabled)
            }
        }
    }
}

/// Its own view so its inputs are the coordinator id and the task lists, not the task: a running
/// coordinator's own updates no longer re-filter every bucket.
private struct TaskDetailChildTaskRows: View {
    let coordinatorTaskID: UUID
    let viewModel: AppViewModel

    var body: some View {
        let children = viewModel.coordinatedChildTasks(of: coordinatorTaskID)
        if !children.isEmpty {
            TaskDetailMetadataRow(label: "Child tasks", alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(children, id: \.id) { child in
                        TaskDetailChildTaskLine(child: child, sessionID: viewModel.session.id)
                    }
                }
            }
        }
    }
}

private struct TaskDetailChildTaskLine: View {
    let child: AgentTask
    let sessionID: UUID

    var body: some View {
        HStack(spacing: 6) {
            TaskDetailLinkedTaskButton(taskID: child.id, title: child.title, sessionID: sessionID)
            Text(child.status.displayName)
                .foregroundStyle(TaskStatusBadge.color(for: child.status))
            Text(child.disposition.childLineSuffix)
                .foregroundStyle(.secondary)
        }
    }
}

private extension AgentTask.TaskDisposition {
    /// Where a child lives, when not in the active list.
    var childLineSuffix: String {
        switch self {
        case .active: return ""
        case .archived: return "— Archived"
        case .recentlyDeleted: return "— Deleted"
        }
    }
}

/// A task title that opens, or brings forward, that task's detail window.
private struct TaskDetailLinkedTaskButton: View {
    let taskID: UUID
    let title: String
    let sessionID: UUID
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button(title) {
            AgentSmithApp.showOrOpenTaskDetail(
                target: TaskDetailTarget(sessionID: sessionID, taskID: taskID),
                openWindow: openWindow
            )
        }
        .buttonStyle(.link)
        .help("Open this task's details")
    }
}

/// When the task happened, and when it is due to happen again.
///
/// Owns the `scheduledWakes` read: it republishes whenever any wake in any open session is scheduled
/// or fires, and keeping it here means that invalidates two rows rather than the whole grid.
private struct TaskDetailTimingRows: View {
    let task: AgentTask
    let viewModel: AppViewModel

    var body: some View {
        TaskDetailMetadataRow(label: "Created") {
            Text(task.createdAt.formatted(date: .abbreviated, time: .standard))
        }
        if let startedAt = task.startedAt {
            TaskDetailMetadataRow(label: "Started") {
                Text(startedAt.formatted(date: .abbreviated, time: .standard))
            }
        }
        if let completedAt = task.completedAt {
            TaskDetailMetadataRow(label: task.status == .failed ? "Failed" : "Completed") {
                Text(completedAt.formatted(date: .abbreviated, time: .standard))
            }
        }
        if let elapsed = task.elapsedDisplayString {
            TaskDetailMetadataRow(label: "Elapsed") { Text(elapsed) }
        }
        if let scheduled = task.scheduledRunAt {
            TaskDetailMetadataRow(label: "Scheduled") { TaskDetailScheduledLine(date: scheduled) }
        }
        TaskDetailNextRunRows(task: task, viewModel: viewModel)
    }
}

/// When the task is due to run next.
///
/// Separate because `scheduledWakes` republishes whenever ANY wake in any open session is scheduled or
/// fires, and the rows above it are immutable history that should not redraw for that.
private struct TaskDetailNextRunRows: View {
    let task: AgentTask
    let viewModel: AppViewModel

    var body: some View {
        let wakes = viewModel.scheduledWakes(for: task.id)
        if !wakes.isEmpty {
            TaskDetailMetadataRow(label: wakes.count == 1 ? "Next Run" : "Next Runs", alignment: .top) {
                TaskDetailScheduledWakesLine(wakes: wakes)
            }
        }
    }
}

/// What the task cost.
///
/// Owns both `CostBoard` reads. They republish on a coalesced tick for as long as ANY task is
/// running, so in the grid's own body they made every row a dependent of live spend.
private struct TaskDetailSpendRows: View {
    let task: AgentTask
    let viewModel: AppViewModel

    var body: some View {
        if let tokens = viewModel.cachedTaskTokens(task.id), tokens.total > 0 {
            TaskDetailMetadataRow(label: "Tokens") {
                Text(tokens.formattedLine()).monospacedDigit()
            }
        }
        if let cost = viewModel.cachedTaskCost(task.id), cost > 0 {
            TaskDetailMetadataRow(label: "Cost") {
                TaskDetailCostValue(task: task, cost: cost)
            }
        }
    }
}

private struct TaskDetailCostValue: View {
    let task: AgentTask
    let cost: Double

    var body: some View {
        HStack(spacing: 6) {
            Text(String(format: "$%.2f", cost))
                .monospacedDigit()
                .foregroundStyle(.orange)
            if let ratePerHour = task.costPerHourString(cost: cost) {
                Text("(\(ratePerHour))")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// What the task is allowed to touch: its tool override and its working directories.
private struct TaskDetailScopeRows: View {
    let task: AgentTask
    let viewModel: AppViewModel

    /// The editor is offered while the contract can still matter — before or between runs, and
    /// always for a template.
    private var showsToolOverride: Bool {
        task.approvedTools != nil || task.status.isRunnable || task.status == .running
            || task.status == .scheduled || task.isTemplate
    }

    var body: some View {
        if showsToolOverride {
            TaskDetailMetadataRow(label: "Tools", alignment: .top) {
                TaskToolOverrideEditor(task: task, viewModel: viewModel)
            }
        }
        let workspaceRows = viewModel.workspaceReferences(for: task)
        if !workspaceRows.isEmpty {
            TaskDetailMetadataRow(label: "Folders", alignment: .top) {
                TaskDetailWorkspaceLines(rows: workspaceRows)
            }
        }
    }
}

private struct TaskDetailTemplateLine: View {
    let task: AgentTask

    var body: some View {
        HStack(spacing: 8) {
            if task.isTemplate {
                Label("Template", systemImage: "doc.on.doc")
                    .foregroundStyle(AppColors.scheduledFutureAccent)
            } else if task.parentTaskID != nil {
                Label("Template instance", systemImage: "arrow.triangle.branch")
                    .foregroundStyle(.secondary)
            } else {
                Text("No")
                    .foregroundStyle(.secondary)
            }
            if task.isTemplate && task.shouldPromptForTemplateRunInputs {
                Text("\(task.templateInputDefinitions.count) input\(task.templateInputDefinitions.count == 1 ? "" : "s")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct TaskDetailScheduledWakesLine: View {
    let wakes: [ScheduledWake]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(wakes, id: \.id) { wake in
                HStack(spacing: 6) {
                    Image(systemName: wake.recurrence == nil ? "clock" : "arrow.triangle.2.circlepath")
                        .foregroundStyle(TaskStatusBadge.color(for: .scheduled))
                    TaskDetailScheduledLine(date: wake.wakeAt)
                    if let recurrence = wake.recurrence {
                        Text(recurrence.displayDescription)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

private struct TaskDetailWorkspaceLines: View {
    let rows: [(label: String, path: String)]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            // Labels are disjoint by construction — `Folder`/`Scratch`/`Evidence` against the
            // `Parent `-prefixed trio (AppViewModel.workspaceReferences) — so they are a stable id.
            // Paths are NOT: a task whose parentTaskID equalled its own id would emit six
            // byte-identical paths, and a duplicate ForEach id is worse than the aliasing.
            ForEach(rows, id: \.label) { row in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(row.label)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 64, alignment: .leading)
                    TaskDetailCopyablePath(text: row.path, compact: false)
                }
            }
        }
    }
}

private struct TaskDetailCopyablePath: View {
    let text: String
    let compact: Bool

    var body: some View {
        HStack(spacing: 4) {
            Text(text)
                .font(compact ? .caption.monospaced() : .caption2.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            TaskDetailCopyButton(text: text)
        }
    }
}

private struct TaskDetailScheduledLine: View {
    let date: Date

    private var isPastDue: Bool { date < Date() }

    /// Today reads in the primary colour so it does not compete with the genuinely future ones.
    private var dateColor: Color {
        if isPastDue { return AppColors.scheduledPastDueAccent }
        return Calendar.current.isDateInToday(date) ? .primary : AppColors.scheduledFutureAccent
    }

    private var timeColor: Color {
        isPastDue ? AppColors.scheduledPastDueAccent : AppColors.scheduledFutureAccent
    }

    var body: some View {
        HStack(spacing: 4) {
            Text(date.formatted(.dateTime.year().month(.abbreviated).day()))
                .foregroundStyle(dateColor)
            Text("at").foregroundStyle(.secondary)
            Text(date.formatted(date: .omitted, time: .standard))
                .foregroundStyle(timeColor)
            if isPastDue {
                Text("(past due)")
                    .foregroundStyle(AppColors.scheduledPastDueAccent)
                    .fontWeight(.medium)
            }
        }
    }
}

private struct TaskDetailMetadataLabel: View {
    let text: String

    var body: some View {
        Text(text)
            .foregroundStyle(.secondary)
            .gridColumnAlignment(.trailing)
    }
}

// MARK: - Shared chrome

/// Section header with the title on the leading edge plus the section's copy button on the
/// trailing edge. The header is not click-to-toggle — the `(more)`/`(less)` disclosure link in
/// the section body handles expansion. Also serves the nested sub-section headings
/// (Deliverables, Result Attachments, Description Attachments), which differed only in
/// carrying no subtitle or accent color.
private struct TaskDetailSectionTitleRow: View {
    let title: String
    var subtitle: String?
    var titleColor: Color?
    var copyText: String?

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.title3.bold())
                .foregroundStyle(titleColor ?? .primary)
            if let subtitle {
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if let copyText, !copyText.isEmpty {
                TaskDetailCopyButton(text: copyText)
            }
        }
    }
}

/// Copy-to-clipboard button that flashes a checkmark for a moment after a copy.
///
/// The "recently copied" flag is this button's OWN state. It used to be a single
/// `recentlyCopiedSection: String?` on the window, keyed by a hand-built section id, which meant
/// every copy — and the timed reset 1.5s later — re-evaluated the entire detail view, and every
/// call site had to invent an id unique enough not to collide (one of them concatenated a
/// 24-character prefix of the copied text). Per-button state needs no id at all.
private struct TaskDetailCopyButton: View {
    let text: String

    @State private var isCopied = false
    /// Identifies which press a pending reset belongs to. Without it a second press inside the
    /// flash window is cleared early by the FIRST press's still-pending timer, so the copy the
    /// user just made is the one that goes unconfirmed.
    @State private var copyPressCount = 0

    var body: some View {
        Button(action: {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            copyPressCount += 1
            let press = copyPressCount
            withAnimation { isCopied = true }
            Task {
                // Only `Task.sleep` throws here, and only on cancellation. Nothing cancels this
                // task, and clearing would still be the right outcome if anything ever did — so
                // both paths fall through to the guard rather than leaving the checkmark stuck on.
                try? await Task.sleep(for: .seconds(1.5))
                guard copyPressCount == press else { return }
                withAnimation { isCopied = false }
            }
        }, label: {
            Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                .font(.callout)
                .foregroundStyle(isCopied ? .green : .secondary)
        })
        .accessibilityLabel("Copy to clipboard")
        .buttonStyle(.plain)
        .help("Copy to clipboard")
    }
}

/// Small "edited" pill shown next to the Description heading when the task's
/// `lastEditedAt` is non-nil. Hover tooltip shows the absolute edit time.
private struct EditedBadge: View {
    let editedAt: Date

    private static let tooltipFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .medium
        return formatter
    }()

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "pencil")
                .font(.caption2)
            Text("edited")
                .font(.caption.weight(.medium))
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(AppColors.subtleRowBackgroundLift)
        .clipShape(Capsule())
        .help("Edited \(Self.tooltipFormatter.string(from: editedAt))")
    }
}
