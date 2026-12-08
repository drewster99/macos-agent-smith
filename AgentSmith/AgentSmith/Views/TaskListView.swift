import SwiftUI
import AppKit
import AgentSmithKit
import os

nonisolated private let stopLogger = Logger(subsystem: "com.agentsmith", category: "Stop")

/// Writes the task's UUID string to the system pasteboard so the user can paste it into
/// a tool call, log search, or external note. Used by every task-row context menu.
private func copyTaskIDToPasteboard(_ id: UUID) {
    let pb = NSPasteboard.general
    pb.clearContents()
    pb.setString(id.uuidString, forType: .string)
}

/// Sidebar task list with active tasks, an optional archived section, and a recently-deleted section.
struct TaskListView: View {
    @Bindable var viewModel: AppViewModel

    /// Which bucket the browser sheet is showing (all-this-session / archived / deleted), or nil when
    /// closed. Replaces the old inline-expand toggles — buckets now open their own selection pane.
    @State private var browserScope: TaskBrowserScope?

    /// Deleted TEMPLATES get their own bucket ("like archived and deleted") so they aren't lost
    /// among deleted tasks and can be undeleted back to the Library. Both are `.recentlyDeleted` in
    /// the global inactive store; `isTemplate` is what separates them.
    private var deletedTaskCount: Int {
        viewModel.recentlyDeletedTaskList.count { !$0.isTemplate }
    }
    private var deletedTemplateCount: Int {
        viewModel.recentlyDeletedTaskList.count { $0.isTemplate }
    }

    /// Nothing in any bucket — the one state that replaces the whole sidebar with a placeholder.
    /// Takes the active slice rather than reading it, so the body computes it only once.
    private func isEmpty(activeTasks: [AgentTask]) -> Bool {
        activeTasks.isEmpty && viewModel.libraryTemplates.isEmpty
            && viewModel.archivedTaskList.isEmpty && viewModel.recentlyDeletedTaskList.isEmpty
    }

    var body: some View {
        // `recentActiveTasks` filters the active list twice, sorts it, then filters again through a
        // per-template dictionary. It is not cached across property accesses, so it is computed ONCE
        // here and handed down — reading it in both the empty check and the Recent section ran the
        // whole thing twice per render.
        let activeTasks = viewModel.recentActiveTasks
        Group {
            if isEmpty(activeTasks: activeTasks) {
                ContentUnavailableView(
                    "No Tasks",
                    systemImage: "checklist",
                    description: Text("Tasks will appear here when Smith creates them.")
                )
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    TaskListRecentSection(activeTasks: activeTasks, viewModel: viewModel)
                    LibrarySectionView(viewModel: viewModel)
                    TaskBucketButtons(activeCount: viewModel.activeTaskList.count,
                                      archivedCount: viewModel.archivedTaskList.count,
                                      deletedTaskCount: deletedTaskCount,
                                      deletedTemplateCount: deletedTemplateCount,
                                      onSelect: { browserScope = $0 })
                }
            }
        }
        .alert(
            "Cannot Complete Action",
            isPresented: $viewModel.hasTaskActionError,
            actions: { Button("OK") { viewModel.taskActionError = nil } },
            message: { Text(viewModel.taskActionError ?? "") }
        )
        .sheet(item: $browserScope) { scope in
            TaskBucketBrowserSheet(scope: scope, viewModel: viewModel) { browserScope = nil }
        }
    }

}

/// Footer buttons that open a browser pane for a bucket, replacing the old in-place expansion.
/// "All" reaches every active task in this session (useful once the sidebar caps its live list).
private struct TaskBucketButtons: View {
    let activeCount: Int
    let archivedCount: Int
    let deletedTaskCount: Int
    let deletedTemplateCount: Int
    let onSelect: (TaskBrowserScope) -> Void

    var body: some View {
        if activeCount > 0 || archivedCount > 0 || deletedTaskCount > 0 || deletedTemplateCount > 0 {
            HStack(spacing: 16) {
                if activeCount > 0 {
                    TaskBucketButton(title: "All", systemImage: "square.stack.3d.up",
                                     action: { onSelect(.allSession) })
                }
                if archivedCount > 0 {
                    TaskBucketButton(title: "Archived (\(archivedCount))", systemImage: "archivebox",
                                     action: { onSelect(.archived) })
                }
                if deletedTaskCount > 0 {
                    TaskBucketButton(title: "Deleted (\(deletedTaskCount))", systemImage: "trash",
                                     action: { onSelect(.deleted) })
                }
                if deletedTemplateCount > 0 {
                    TaskBucketButton(title: "Deleted Templates (\(deletedTemplateCount))",
                                     systemImage: "trash.square",
                                     action: { onSelect(.deletedTemplates) })
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }
}

private struct TaskBucketButton: View {
    let title: String
    let systemImage: String
    let action: () -> Void

    var body: some View {
        Button(action: action, label: {
            Label(title, systemImage: systemImage)
                .font(.caption)
                .foregroundStyle(.secondary)
        })
        .buttonStyle(.plain)
    }
}

/// The Recent list: a capped, recency-ordered slice of active tasks, grouped into template families.
///
/// Named, like the Library below it. An unlabelled list above a labelled one read as "all tasks"
/// with a Library appended, which is not what this is.
private struct TaskListRecentSection: View {
    /// Supplied by the parent, which already computed it for the empty check.
    let activeTasks: [AgentTask]
    let viewModel: AppViewModel

    var body: some View {
        if !activeTasks.isEmpty {
            Text("Recent")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .padding(.bottom, 4)
        }
        ForEach(taskFamilies(for: activeTasks)) { family in
            TaskFamilyRows(family: family, style: .active, viewModel: viewModel)
        }
    }
}

/// Which task bucket a `TaskBucketBrowserSheet` shows.
enum TaskBrowserScope: String, Identifiable {
    case allSession, archived, deleted, deletedTemplates
    var id: String { rawValue }
    var title: String {
        switch self {
        case .allSession: return "All Tasks — this session"
        case .archived: return "Archived"
        case .deleted: return "Recently Deleted"
        case .deletedTemplates: return "Deleted Templates"
        }
    }
    var rowStyle: TaskRowStyle {
        switch self {
        case .allSession: return .active
        case .archived: return .archived
        case .deleted, .deletedTemplates: return .recentlyDeleted
        }
    }
    func tasks(from viewModel: AppViewModel) -> [AgentTask] {
        switch self {
        case .allSession: return viewModel.activeTaskList
        case .archived: return viewModel.archivedTaskList
        // Deleted TASKS and deleted TEMPLATES are both `.recentlyDeleted` in the global store; split by
        // `isTemplate` so each bucket shows only its kind. A deleted template undeletes to the Library.
        case .deleted: return viewModel.recentlyDeletedTaskList.filter { !$0.isTemplate }
        case .deletedTemplates: return viewModel.recentlyDeletedTaskList.filter { $0.isTemplate }
        }
    }
}

/// The bucket browser: a sheet listing a scope's tasks (grouped into template families, same as the
/// sidebar). Replaces the old inline archived/deleted expansion.
private struct TaskBucketBrowserSheet: View {
    let scope: TaskBrowserScope
    let viewModel: AppViewModel
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(scope.title).font(.headline)
                Spacer()
                Button("Done", action: onClose).keyboardShortcut(.defaultAction)
            }
            .padding()
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(taskFamilies(for: scope.tasks(from: viewModel))) { family in
                        TaskFamilyRows(family: family, style: scope.rowStyle, viewModel: viewModel)
                    }
                }
            }
        }
        .frame(minWidth: 460, idealWidth: 560, minHeight: 420, idealHeight: 640)
    }
}

/// Groups tasks into template families (parent + its cloned instances). File-scoped so both the sidebar
/// list and the bucket browser build the same grouping.
private func taskFamilies(for tasks: [AgentTask]) -> [TaskFamily] {
    // `uniquingKeysWith`, NOT `uniqueKeysWithValues`: the latter TRAPS on a duplicate id. The library
    // family list feeds this `templates + childTasks(of:)`, and `childTasks` concatenates the active and
    // archived lists with no dedup — during an archive/soft-delete move a run is briefly in BOTH (the
    // inactive mirror updates before the source is removed), so a re-render mid-move would hand this a
    // duplicate id and crash the app. This is display grouping; first-wins is fine.
    let tasksByID = Dictionary(tasks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    var childrenByParentID: [UUID: [AgentTask]] = [:]
    var parents: [AgentTask] = []
    // Dedup the EMITTED lists too, not just the lookup dict: `tasks` itself can hold the same id twice
    // (childTasks concatenates active + archived, briefly overlapping during a move), so appending
    // straight from the raw array would hand a `ForEach` two rows with the same Identifiable id —
    // SwiftUI "undefined results". First-wins, preserving display order.
    var seen = Set<UUID>()

    for task in tasks where seen.insert(task.id).inserted {
        if let parentTaskID = task.parentTaskID, tasksByID[parentTaskID] != nil {
            childrenByParentID[parentTaskID, default: []].append(task)
        } else {
            parents.append(task)
        }
    }

    return parents.map { parent in
        TaskFamily(parent: parent, children: childrenByParentID[parent.id] ?? [])
    }
}

private struct TaskFamily: Identifiable {
    let parent: AgentTask
    let children: [AgentTask]

    var id: UUID { parent.id }
}

private struct TaskFamilyRows: View {
    let family: TaskFamily
    let style: TaskRowStyle
    let viewModel: AppViewModel

    /// Collapse is per-family LOCAL state, not a set owned by the list: toggling one family's run
    /// history re-renders only that family, never the whole sidebar (and never re-groups the other
    /// buckets). Finished-run history starts expanded. Persists across live task updates because the
    /// family view keeps a stable identity (`family.id`).
    @State private var isCollapsed = false

    /// STANDARD for every sidebar row. A template run used to render compact, which made a
    /// completed run look like a footnote of the template that spawned it — and once the Library
    /// stopped expanding, Recent became the only place runs appear, so a run there IS the task you
    /// care about. Lineage is carried by the template glyph on the row, not by shrinking it.
    private static let density: TaskRowDensity = .standard

    var body: some View {
        // Partition ONCE per body pass, as LOCALS. `filter` is not cached across property
        // accesses, so computed properties here re-filter on every read — five passes over a
        // template's run list per render instead of two, and a template can have hundreds.
        let runs = TaskFamilyRuns(children: family.children)
        VStack(alignment: .leading, spacing: 0) {
            TaskListRow(
                task: family.parent,
                style: style,
                density: Self.density,
                disclosure: runs.disclosure(isCollapsed: isCollapsed) { isCollapsed.toggle() },
                viewModel: viewModel
            )
            if !family.children.isEmpty {
                TaskFamilyChildRows(runs: runs, isCollapsed: isCollapsed,
                                    style: style, viewModel: viewModel)
            }
        }
    }

}

/// A family's runs, split once into the two groups the sidebar treats differently.
///
/// A value rather than two computed properties on the view: `filter` is not cached across property
/// accesses, so properties would re-run the partition on every read.
private struct TaskFamilyRuns {
    /// Pending, starting, running, validating, paused, interrupted, scheduled, awaiting review.
    /// Pinned above the history and NEVER hidden by collapsing — a run you can no longer see is
    /// exactly the one you would have wanted to notice.
    let live: [AgentTask]
    /// `.completed` / `.failed` — the history the disclosure toggles.
    let finished: [AgentTask]

    init(children: [AgentTask]) {
        live = children.filter { !$0.status.isTerminal }
        finished = children.filter(\.status.isTerminal)
    }

    /// Nil when there is no history to hide — a chevron that toggles nothing is worse than none.
    func disclosure(isCollapsed: Bool, toggle: @escaping () -> Void) -> TaskRunListDisclosure? {
        guard !finished.isEmpty else { return nil }
        return TaskRunListDisclosure(isCollapsed: isCollapsed,
                                     hiddenRunCount: finished.count,
                                     toggle: toggle)
    }
}

/// A family's runs, indented under their parent.
private struct TaskFamilyChildRows: View {
    let runs: TaskFamilyRuns
    let isCollapsed: Bool
    let style: TaskRowStyle
    let viewModel: AppViewModel

    var body: some View {
        // Live runs first and unconditionally; history below, only when expanded.
        ForEach(runs.live) { child in
            TaskFamilyChildRow(task: child, style: style, viewModel: viewModel)
        }
        if !isCollapsed {
            ForEach(runs.finished) { child in
                TaskFamilyChildRow(task: child, style: style, viewModel: viewModel)
            }
        }
        // The child block carries no internal rules, so this is what closes it off from the next
        // top-level task.
        if !runs.live.isEmpty || !isCollapsed {
            Divider()
        }
    }
}

/// Child runs are indented and tinted as a block. There's deliberately no connector rail:
/// drawn per row it broke into dashes at every row's vertical padding, and the indent plus
/// the shared background already say "these belong to the task above".
///
/// The indent is handed to the row rather than applied here as padding: padding outside
/// `TaskListRow` sits outside the row's own Button and `.contextMenu`, which made the
/// indent strip a dead zone that swallowed both left- and right-clicks even though it
/// looks like part of the row.
private struct TaskFamilyChildRow: View {
    let task: AgentTask
    let style: TaskRowStyle
    let viewModel: AppViewModel

    var body: some View {
        TaskListRow(task: task, style: style, density: .compact, indent: 16, viewModel: viewModel)
            .frame(maxWidth: .infinity)
            .background(AppColors.subtleRowBackground.opacity(0.35))
    }
}


/// Verb for the "run this task now" affordance — "Resume" reads better for a task that
/// already started once (`paused` / `interrupted`); "Run" for one that never has.
func runActionTitle(for status: AgentTask.Status) -> String {
    switch status {
    case .paused, .interrupted: return "Resume"
    default: return "Run"
    }
}

// MARK: - Timestamp helpers

private func taskTimestamp(_ date: Date) -> String {
    let calendar = Calendar.current
    if calendar.isDateInToday(date) {
        return date.formatted(date: .omitted, time: .shortened)
    } else if calendar.isDateInYesterday(date) {
        return "Yesterday"
    } else {
        return date.formatted(.dateTime.month(.abbreviated).day())
    }
}

/// Timestamp for a compact row. Unlike `taskTimestamp` this ALWAYS carries the time of day:
/// compact rows are template runs, and a column of identical "Yesterday" labels can't tell
/// the 7:42 PM run from the 11:37 PM one — which is the whole reason the timestamp is on
/// the row.
private func compactTaskTimestamp(_ date: Date) -> String {
    let time = date.formatted(date: .omitted, time: .shortened)
    if Calendar.current.isDateInToday(date) {
        return time
    }
    // Assembled rather than asking one format for both parts, so the day and time sit side
    // by side without the locale's connective ("Jul 22 at 10:41 PM") eating row width.
    return "\(date.formatted(.dateTime.month(.abbreviated).day())) \(time)"
}

/// Future-fire-time label for a scheduled task. Today → bare time ("9:00 PM");
/// tomorrow → "Tomorrow 9:00 AM"; within a week → weekday + time; further out →
/// month/day + time. Shared by the task list rows and the channel log's New Task
/// banner so the formatting stays consistent.
func formatScheduledTime(_ date: Date) -> String {
    let calendar = Calendar.current
    let time = date.formatted(date: .omitted, time: .shortened)
    if calendar.isDateInToday(date) {
        return time
    }
    if calendar.isDateInTomorrow(date) {
        return "Tomorrow \(time)"
    }
    let now = Date()
    if let weekFromNow = calendar.date(byAdding: .day, value: 7, to: now), date < weekFromNow {
        let weekday = date.formatted(.dateTime.weekday(.abbreviated))
        return "\(weekday) \(time)"
    }
    let day = date.formatted(.dateTime.month(.abbreviated).day())
    return "\(day) \(time)"
}

// MARK: - Unified task row

/// Visual variant for `TaskRow`. Drives icon opacity, foreground styling, line limits,
/// and whether the row shows running controls or a strikethrough title.
enum TaskRowStyle {
    case active
    case archived
    case recentlyDeleted
}

/// How much room a row is allowed to occupy. `.standard` is the full card — title,
/// description, and a metadata strip. `.compact` is the single-line variant used for a
/// template's child runs: every run inherits the parent's description verbatim, so
/// repeating it costs four lines of sidebar per run and says nothing. Compact keeps only
/// what actually varies between runs — cost, elapsed, grade, and time — and folds the
/// graded outcome into the leading icon.
enum TaskRowDensity {
    case standard
    case compact
}

/// Expand/collapse control for the run list beneath a parent task row, surfaced on the
/// parent's summary line. `nil` when there is nothing to toggle — the row heads no runs, or
/// every run it heads is still in flight, and those never collapse.
struct TaskRunListDisclosure {
    let isCollapsed: Bool
    /// How many finished runs collapsing would hide. Drives the control's tooltip.
    let hiddenRunCount: Int
    let toggle: () -> Void
}

/// Wraps a `TaskRow` in the click-to-open Button + the role-appropriate context menu.
/// Kept separate from `TaskRow` so the row body itself is purely presentational and
/// can be Equatable-shortcut on its inputs.
struct TaskRowButton: View {
    let task: AgentTask
    let style: TaskRowStyle
    let density: TaskRowDensity
    var disclosure: TaskRunListDisclosure?
    var indent: CGFloat = 0
    let viewModel: AppViewModel

    @Environment(\.openWindow) private var openWindow
    @State private var templateRunInputTask: AgentTask?
    @State private var taskEditorTask: AgentTask?
    @State private var sendBackTask: AgentTask?
    @State private var helpAnswerTask: AgentTask?
    @State private var stopConfirmTask: AgentTask?

    var body: some View {
        Button(action: {
            viewModel.selectedTaskID = task.id
        }, label: {
            TaskRow(
                task: task,
                style: style,
                density: density,
                disclosure: disclosure,
                indent: indent,
                viewModel: viewModel,
                onStartRunnableTask: startRunnableTask, onAnswerHelp: { helpAnswerTask = $0 }
            )
            .contentShape(Rectangle())
        })
        .buttonStyle(.plain)
        .background(task.id == viewModel.selectedTaskID ? AppColors.selectedTaskBackground : Color.clear)
        // The row Button SELECTS (drives the top transcript pane); a double-click opens the detail
        // window. Nested buttons (cost chip, play/pause) consume their own clicks first, and
        // "Open Details" is also on the context menu.
        .simultaneousGesture(TapGesture(count: 2).onEnded { openTaskDetail() })
        .contextMenu { contextMenu(task: task, style: style, viewModel: viewModel) }
        .modifier(TaskRowSheets(viewModel: viewModel, templateRunInputTask: $templateRunInputTask, taskEditorTask: $taskEditorTask,
                                sendBackTask: $sendBackTask, helpAnswerTask: $helpAnswerTask, stopConfirmTask: $stopConfirmTask))
    }

    /// Opens the standalone Task Detail window for this row's task (single-click now selects instead).
    private func openTaskDetail() {
        AgentSmithApp.showOrOpenTaskDetail(
            target: TaskDetailTarget(sessionID: viewModel.session.id, taskID: task.id),
            openWindow: openWindow
        )
    }

    @ViewBuilder
    private func contextMenu(task: AgentTask, style: TaskRowStyle, viewModel: AppViewModel) -> some View {
        Button(action: { openTaskDetail() }, label: {
            Label("Open Details", systemImage: "info.circle")
        })
        Button(action: { copyTaskIDToPasteboard(task.id) }, label: {
            Label("Copy Task ID", systemImage: "doc.on.doc")
        })
        if task.isDefinitionEditable {
            Button(action: { taskEditorTask = task }, label: {
                Label("Edit", systemImage: "pencil")
            })
        }
        Divider()
        if task.isTemplate && style == .active {
            // The Library menu (Run / Move-to-Group / Remove) applies ONLY to a LIVE library template.
            // A template that has been archived or soft-deleted still carries `isTemplate`, but it lives
            // in the inactive store — it must get the Unarchive/Undelete/Delete menu below, or its restore
            // is unreachable and the Library actions silently no-op against a template that isn't there.
            templateMenu(task: task, viewModel: viewModel)
        } else {
            switch style {
            case .active:
                activeMenu(task: task, viewModel: viewModel)
            case .archived:
                Button(action: { Task { await viewModel.unarchiveTask(id: task.id) } }, label: {
                    Label("Unarchive", systemImage: "arrow.uturn.backward")
                })
                Divider()
                Button(role: .destructive, action: { Task { await viewModel.deleteTask(id: task.id) } }, label: {
                    Label("Delete", systemImage: "trash")
                })
            case .recentlyDeleted:
                Button(action: { Task { await viewModel.undeleteTask(id: task.id) } }, label: {
                    Label("Undelete", systemImage: "arrow.uturn.backward")
                })
                Divider()
                Button(role: .destructive, action: { Task { await viewModel.permanentlyDeleteTask(id: task.id) } }, label: {
                    Label("Delete Permanently", systemImage: "trash.fill")
                })
            }
        }
    }

    /// Context-menu items for a Library template: run it (clones an instance), move it between groups,
    /// or remove it from the Library entirely.
    @ViewBuilder
    private func templateMenu(task: AgentTask, viewModel: AppViewModel) -> some View {
        Button(action: { startRunnableTask(task) }, label: {
            Label("Run", systemImage: "play")
        })
        Menu(content: {
            ForEach(viewModel.libraryGroups) { group in
                Button(group.name) {
                    Task { await viewModel.moveLibraryTemplate(task.id, toGroup: group.id) }
                }
            }
        }, label: {
            Label("Move to Group", systemImage: "folder")
        })
        Divider()
        // Recoverable: soft-delete routes the template to the global inactive store (Deleted Templates),
        // where it can be undeleted back to the Library — NOT a bare permanent removal, so a mis-click is
        // survivable like every other delete in the app. `deleteTask` dual-dispatches to the library copy.
        Button(role: .destructive, action: { Task { await viewModel.deleteTask(id: task.id) } }, label: {
            Label("Remove from Library", systemImage: "trash")
        })
    }

    @ViewBuilder
    private func activeMenu(task: AgentTask, viewModel: AppViewModel) -> some View {
        switch task.status {
        case .completed:
            Button(action: { Task { await viewModel.runTaskAgain(task) } }, label: {
                Label("Run Again", systemImage: "arrow.clockwise")
            })
            Button(action: { Task { await viewModel.exportTaskPDFAndOpen(task, options: .full) } }, label: {
                Label("PDF", systemImage: "doc.richtext")
            })
            Button(action: { Task { await viewModel.archiveTask(id: task.id) } }, label: {
                Label("Archive", systemImage: "archivebox")
            })
            Divider()
            Button(role: .destructive, action: { Task { await viewModel.deleteTask(id: task.id) } }, label: {
                Label("Delete", systemImage: "trash")
            })

        case .failed:
            Button(action: { Task { await viewModel.retryTask(task) } }, label: {
                Label("Retry", systemImage: "arrow.clockwise")
            })
            Button(action: { Task { await viewModel.archiveTask(id: task.id) } }, label: {
                Label("Archive", systemImage: "archivebox")
            })
            Divider()
            Button(role: .destructive, action: { Task { await viewModel.deleteTask(id: task.id) } }, label: {
                Label("Delete", systemImage: "trash")
            })

        case .starting, .running, .validating:
            Button(action: {
                let slug = task.id.uuidString.prefix(8)
                stopLogger.notice("UI.taskCard contextMenu Pause clicked task=\(slug, privacy: .public)")
                Task {
                    stopLogger.notice("UI.taskCard contextMenu Pause Task body running task=\(slug, privacy: .public)")
                    await viewModel.pauseTask(id: task.id)
                    stopLogger.notice("UI.taskCard contextMenu Pause Task body returned task=\(slug, privacy: .public)")
                }
            }, label: {
                Label("Pause", systemImage: "pause.fill")
            })
            Button(action: {
                let slug = task.id.uuidString.prefix(8)
                stopLogger.notice("UI.taskCard contextMenu Stop clicked task=\(slug, privacy: .public)")
                Task {
                    stopLogger.notice("UI.taskCard contextMenu Stop Task body running task=\(slug, privacy: .public)")
                    await viewModel.stopTask(id: task.id)
                    stopLogger.notice("UI.taskCard contextMenu Stop Task body returned task=\(slug, privacy: .public)")
                }
            }, label: {
                Label("Stop", systemImage: "stop.fill")
            })
            Divider()
            Button(action: { Task { await viewModel.archiveTask(id: task.id) } }, label: {
                Label("Archive", systemImage: "archivebox")
            })
            Button(role: .destructive, action: { Task { await viewModel.deleteTask(id: task.id) } }, label: {
                Label("Delete", systemImage: "trash")
            })

        case .awaitingReview:
            escalationMenu(task: task, viewModel: viewModel)
        case .awaitingHelp:
            // A help park — after a relaunch, with no worker alive — used to offer NOTHING here,
            // leaving the row a dead end. Answer routes through Smith (`provide_help` is the only
            // resume path); Stop is an explicit, confirmed user action.
            Button(action: { helpAnswerTask = task }, label: {
                Label("Answer Help Request…", systemImage: "lifepreserver")
            })
            Divider()
            Button(role: .destructive, action: { stopConfirmTask = task }, label: {
                Label("Stop Task…", systemImage: "stop.fill")
            })

        case .pending, .paused, .interrupted:
            Button(action: { startRunnableTask(task) }, label: {
                Label(runActionTitle(for: task.status), systemImage: "play.fill")
            })
            Divider()
            Button(action: { Task { await viewModel.archiveTask(id: task.id) } }, label: {
                Label("Archive", systemImage: "archivebox")
            })
            Divider()
            Button(role: .destructive, action: { Task { await viewModel.deleteTask(id: task.id) } }, label: {
                Label("Delete", systemImage: "trash")
            })

        case .scheduled:
            Button(action: { Task { await viewModel.archiveTask(id: task.id) } }, label: {
                Label("Archive", systemImage: "archivebox")
            })
            Divider()
            Button(role: .destructive, action: { Task { await viewModel.deleteTask(id: task.id) } }, label: {
                Label("Delete", systemImage: "trash")
            })
        }
    }

    /// Actions for a task parked in `.awaitingReview` by a validation escalation — the user's
    /// resolutions now that Smith no longer reviews. A missing-validator config park
    /// (`validationBlockedReason` set) auto-releases when a Validator model is assigned, so it offers
    /// nothing here.
    @ViewBuilder
    private func escalationMenu(task: AgentTask, viewModel: AppViewModel) -> some View {
        // The same predicate the store re-checks inside every resolution's CAS.
        if task.admitsEscalationResolution(by: .user) {
            // Same four resolutions either way — only the Accept label changes. For a validator-error
            // park ("As-Is") the user is overriding a verdict the machine never reached; for a
            // `requiresUserAcceptance` park the machine already judged every criterion fine and this
            // is simply the sign-off the user asked for.
            let isUserAcceptancePark = task.isParkedForUserAcceptance
            Button(action: { Task { await viewModel.revalidateEscalatedTask(id: task.id) } }, label: {
                Label("Re-validate", systemImage: "arrow.clockwise")
            })
            Button(action: { sendBackTask = task }, label: {
                Label("Send Back to Brown…", systemImage: "arrowshape.turn.up.left")
            })
            Divider()
            Button(action: { Task { await viewModel.acceptEscalatedTask(id: task.id) } }, label: {
                Label(isUserAcceptancePark ? "Accept" : "Accept As-Is", systemImage: "checkmark.circle")
            })
            Button(role: .destructive, action: { Task { await viewModel.failEscalatedTask(id: task.id) } }, label: {
                Label("Fail", systemImage: "xmark.circle")
            })
        }
    }

    private func startRunnableTask(_ task: AgentTask) {
        if task.shouldPromptForTemplateRunInputs {
            templateRunInputTask = task
            return
        }
        Task { await viewModel.startTask(task) }
    }
}

/// The three sheets a task row can raise from its context menu, plus the help-request actions.
private struct TaskRowSheets: ViewModifier {
    let viewModel: AppViewModel
    @Binding var templateRunInputTask: AgentTask?
    @Binding var taskEditorTask: AgentTask?
    @Binding var sendBackTask: AgentTask?
    @Binding var helpAnswerTask: AgentTask?
    @Binding var stopConfirmTask: AgentTask?

    func body(content: Content) -> some View {
        content
            .modifier(TaskRowHelpActions(viewModel: viewModel, helpAnswerTask: $helpAnswerTask, stopConfirmTask: $stopConfirmTask))
            .sheet(item: $templateRunInputTask) { task in
                TemplateRunInputSheet(
                    task: task,
                    onRun: { values in
                        templateRunInputTask = nil
                        Task { await viewModel.startTask(task, templateInputValues: values) }
                    },
                    onCancel: { templateRunInputTask = nil }
                )
            }
            .sheet(item: $taskEditorTask) { task in
                TaskEditorSheet(mode: .edit(task), viewModel: viewModel) {
                    taskEditorTask = nil
                }
            }
            .sheet(item: $sendBackTask) { task in
                SendBackToBrownSheet(
                    task: task,
                    onSend: { feedback in
                        sendBackTask = nil
                        Task { await viewModel.sendEscalatedTaskBackToBrown(id: task.id, feedback: feedback) }
                    },
                    onCancel: { sendBackTask = nil }
                )
            }
    }
}

/// Roll-up of every run a parent task has spawned, for the parent's summary line.
/// `nil` when the task has no runs — an ordinary task shows no summary.
/// Shared with the Run History pane so the header's totals and the sidebar's roll-up are the SAME
/// arithmetic. Two implementations of "how did this template's runs go" is two answers.
struct TaskFamilySummary {
    let runCount: Int
    let buckets: [Bucket]
    let totalCost: Double
    let totalElapsed: TimeInterval

    /// One "10 Success" group. Runs are bucketed by the same verdict the row itself shows —
    /// graded result where there is one, lifecycle status otherwise — so the summary and the
    /// rows beneath it can never disagree about how a run turned out.
    struct Bucket: Identifiable {
        let label: String
        let count: Int
        let color: Color

        var id: String { label }
    }

    /// `runs` is the parent's already-fetched run list (see `TaskRow.childRuns`), threaded in so
    /// one `childTasks(of:)` scan per row render feeds both the cost loader and this roll-up
    /// rather than each re-deriving it.
    init?(runs: [AgentTask], viewModel: AppViewModel) {
        guard !runs.isEmpty else { return nil }

        var countsByLabel: [String: Int] = [:]
        var colorsByLabel: [String: Color] = [:]
        var cost: Double = 0
        var elapsed: TimeInterval = 0

        for run in runs {
            let label: String
            let color: Color
            if let outcome = run.outcome {
                label = outcome.label
                color = TaskOutcomeBadge.color(for: outcome)
            } else {
                label = run.status.displayName
                color = TaskStatusBadge.color(for: run.status)
            }
            countsByLabel[label, default: 0] += 1
            colorsByLabel[label] = color

            cost += viewModel.cachedTaskCost(run.id) ?? 0
            // Only finished runs contribute time — an in-flight run's elapsed would be frozen
            // at the last redraw rather than ticking, quietly understating the total.
            if run.completedAt != nil, let seconds = run.elapsedSeconds {
                elapsed += seconds
            }
        }

        runCount = runs.count
        totalCost = cost
        totalElapsed = elapsed
        buckets = countsByLabel
            .map { Bucket(label: $0.key, count: $0.value, color: colorsByLabel[$0.key] ?? .secondary) }
            // Count first, then label, so the order is stable across redraws rather than
            // inheriting the dictionary's.
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.label < $1.label }
    }
}

/// Total attachments referenced anywhere on a task — description, every update, and the result.
/// Used by the sidebar pip to indicate "this task carries files."
private func taskAttachmentCount(_ task: AgentTask) -> Int {
    task.descriptionAttachments.count
        + task.updates.reduce(0) { $0 + $1.attachments.count }
        + task.resultAttachments.count
}

/// Single row layout shared by all three buckets. The `style` argument drives the small
/// presentational deltas (icon opacity, line limits, strikethrough, etc.) so we don't
/// duplicate the layout three times. With `AgentTask: Equatable`, SwiftUI's per-input
/// diff at the ForEach boundary skips unchanged rows when only one task in the array
/// mutates.
///
/// This is the sidebar's hot path — every visible row re-evaluates when any task in the list
/// mutates — so the three layouts and their pieces are real `View` structs rather than
/// `@ViewBuilder` branches of one body. As one body they shared a single view identity, so the
/// running layout's builder re-ran whenever a compact row's timestamp moved, and every leaf's
/// observable reads were registered against the whole row. Split, each piece invalidates alone.
private struct TaskRow: View {
    let task: AgentTask
    let style: TaskRowStyle
    let density: TaskRowDensity
    let disclosure: TaskRunListDisclosure?
    let indent: CGFloat
    let viewModel: AppViewModel
    let onStartRunnableTask: (AgentTask) -> Void
    /// Opens the answer sheet for a task parked on a help request.
    let onAnswerHelp: (AgentTask) -> Void

    var body: some View {
        Group {
            if style == .active && task.status.isInProgress {
                TaskRowRunningLayout(task: task, style: style, density: density, viewModel: viewModel,
                                     onAnswerHelp: onAnswerHelp)
            } else {
                switch density {
                case .standard:
                    TaskRowStandardLayout(
                        task: task,
                        style: style,
                        density: density,
                        disclosure: disclosure,
                        viewModel: viewModel,
                        onStartRunnableTask: onStartRunnableTask
                    )
                case .compact:
                    TaskRowCompactLayout(
                        task: task,
                        style: style,
                        density: density,
                        indent: indent,
                        viewModel: viewModel,
                        onStartRunnableTask: onStartRunnableTask
                    )
                }
            }
        }
        .contentShape(Rectangle())
    }
}

// MARK: - Row layouts

/// Two-line layout for an IN-FLIGHT task: line 1 is icon + center-truncated title + the full,
/// live-ticking elapsed; line 2 is cost + a strip of step-status glyphs (the row's to-do list at a
/// glance). Pause/Stop live in the context menu — this row's job is progress, not controls.
private struct TaskRowRunningLayout: View {
    let task: AgentTask
    let style: TaskRowStyle
    let density: TaskRowDensity
    let viewModel: AppViewModel
    let onAnswerHelp: (AgentTask) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                TaskRowLeadingBadge(task: task, style: style, density: density, viewModel: viewModel)
                TaskRowTitleText(title: task.title, style: style, density: density)
                    .frame(maxWidth: .infinity, alignment: .leading)
                // A run now renders exactly like a standalone task, so this is the only thing left
                // saying it came from a template. Glyph rather than text: it must not compete with
                // the title for the width the row just stopped hoarding.
                if task.parentTaskID != nil {
                    Image(systemName: "doc.on.doc")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .help("A run of a template")
                }
                // Only a task something is working on gets a ticking clock. A parked task (paused,
                // awaiting review, awaiting help) counted up from `startedAt` forever — through a
                // quit and relaunch — reading as "busy for 139 hours" when nothing was running.
                if task.status.showsLiveElapsed {
                    TaskRunningElapsed(start: task.startedAt ?? task.createdAt)
                        .fixedSize()
                } else if task.status == .awaitingHelp {
                    TaskNeedsHelpButton(onAnswer: { onAnswerHelp(task) })
                        .fixedSize()
                } else {
                    Text(task.status.displayName)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            HStack(spacing: 6) {
                TaskCostChip(taskID: task.id, density: density, viewModel: viewModel)
                TaskAcceptanceProgressChip(task: task, density: density)
                TaskRowRunningLayoutScheduledRuns(task: task, viewModel: viewModel)
                Spacer(minLength: 4)
                TaskStepGlyphStrip(steps: task.steps)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }
}

private struct TaskRowStandardLayout: View {
    let task: AgentTask
    let style: TaskRowStyle
    let density: TaskRowDensity
    let disclosure: TaskRunListDisclosure?
    let viewModel: AppViewModel
    let onStartRunnableTask: (AgentTask) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            TaskRowLeadingBadge(task: task, style: style, density: density, viewModel: viewModel)

            VStack(alignment: .leading, spacing: 3) {
                TaskRowTitleRow(
                    task: task,
                    style: style,
                    density: density,
                    viewModel: viewModel,
                    onStartRunnableTask: onStartRunnableTask
                )

                // Description line dropped — the truncated preview was essentially never useful; the
                // full description lives in Task Detail. Active/archived rows keep the metadata strip +
                // family summary (which carries the run-list expand/collapse control); a recently-
                // deleted row is just its struck-through title.
                if style != .recentlyDeleted {
                    TaskRowMetadataLine(task: task, style: style, density: density, viewModel: viewModel)
                    TaskFamilySummaryLine(
                        taskID: task.id,
                        isRun: task.parentTaskID != nil,
                        style: style,
                        disclosure: disclosure,
                        viewModel: viewModel
                    )
                }
            }

            if style == .recentlyDeleted {
                Spacer()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

/// One line: icon, title, then the run-specific numbers right-aligned. The trailing
/// group is `fixedSize` + higher layout priority so the title — the only part that can
/// be truncated without losing information the row exists to convey — absorbs the
/// squeeze in a narrow sidebar.
private struct TaskRowCompactLayout: View {
    let task: AgentTask
    let style: TaskRowStyle
    let density: TaskRowDensity
    let indent: CGFloat
    let viewModel: AppViewModel
    let onStartRunnableTask: (AgentTask) -> Void

    var body: some View {
        HStack(spacing: 6) {
            TaskRowLeadingBadge(task: task, style: style, density: density, viewModel: viewModel)

            TaskRowTitleText(title: task.title, style: style, density: density)
                .frame(maxWidth: .infinity, alignment: .leading)

            TaskRowCompactMetadata(
                task: task,
                style: style,
                density: density,
                viewModel: viewModel,
                onStartRunnableTask: onStartRunnableTask
            )
            // layoutPriority WITHOUT fixedSize: the metadata still claims its space before the
            // title (so the title truncates first, which is what you want), but it can now give
            // way under real pressure instead of refusing outright.
            //
            // `.fixedSize()` here was the horizontal-overflow bug. The chips' own minimums —
            // cost 40 + elapsed 54 + time 88 + 18 of spacing = 200pt — plus the status icon,
            // the title's ellipsis and the row spacing put this row's floor at ~250pt, which is
            // the sidebar column's ENTIRE minimum. fixedSize made that floor absolute, so the
            // row drew outside its column and was clipped at the window edge: the task list
            // chopped down its left side, with no window width that fixed it.
            .layoutPriority(1)
        }
        .padding(.leading, 10 + indent)
        .padding(.trailing, 10)
        .padding(.vertical, 3)
        .opacity(finishedRunOpacity)
    }

    /// Finished runs step back so the ones still in flight read first in a stack of them.
    /// Active bucket only — `.archived` and `.recentlyDeleted` already dim wholesale via
    /// `style`, and a second reduction stacked on top makes them unreadable.
    private var finishedRunOpacity: Double {
        style == .active && task.status.isTerminal ? 0.6 : 1
    }
}

// MARK: - Row pieces

/// Cost, elapsed, and time — the fields that differ between two runs of the same template,
/// each in a right-aligned column of fixed minimum width so the numbers line up down a
/// stack of runs and can be compared by eye. `minWidth` rather than a hard width: an
/// unusually long value (a multi-hour run, a "Next: …" schedule pill) pushes its
/// neighbours left on that one row instead of being clipped.
///
/// Anything variable-width — the attachment pip, the running controls — sits ahead of the
/// columns, where it can't knock them out of alignment.
private struct TaskRowCompactMetadata: View {
    let task: AgentTask
    let style: TaskRowStyle
    let density: TaskRowDensity
    let viewModel: AppViewModel
    let onStartRunnableTask: (AgentTask) -> Void

    var body: some View {
        let attachments = taskAttachmentCount(task)
        HStack(spacing: 6) {
            if attachments > 0 {
                TaskAttachmentPip(count: attachments)
            }

            if style == .active && (task.status == .running || task.status == .validating) {
                TaskRunningInlineControls(taskID: task.id, viewModel: viewModel)
            } else if style == .active && task.status.isRunnable {
                TaskRunInlineControl(
                    help: runActionTitle(for: task.status),
                    action: { onStartRunnableTask(task) }
                )
            }

            // minWidth is kept: it is what lines these three up as columns across rows. Without
            // `.fixedSize()` above them their 182pt total is the row's floor rather than an
            // absolute, which lands the row just inside the 250pt column instead of outside it.
            // Each frame stays OUTSIDE its chip so an empty chip still reserves its column.
            TaskCostChip(taskID: task.id, density: density, viewModel: viewModel)
                .frame(minWidth: 40, alignment: .trailing)
            TaskElapsedText(completedAt: task.completedAt, elapsedDisplay: task.elapsedDisplayString)
                .frame(minWidth: 54, alignment: .trailing)
            TaskCompactTimeLabel(task: task, style: style, density: density, viewModel: viewModel)
                .frame(minWidth: 88, alignment: .trailing)
        }
    }
}

private struct TaskCompactTimeLabel: View {
    let task: AgentTask
    let style: TaskRowStyle
    let density: TaskRowDensity
    let viewModel: AppViewModel

    var body: some View {
        switch style {
        case .active:
            ScheduledRunsIndicator(task: task, density: density, viewModel: viewModel)
        case .archived, .recentlyDeleted:
            // START of the run (when it began), not last-modified — matches the spending
            // dashboard's Started column. Falls back to creation for a task that never ran.
            Text(compactTaskTimestamp(task.startedAt ?? task.createdAt))
                .font(.caption2)
                .foregroundStyle(.quaternary)
        }
    }
}

/// Metadata strip rendered below the title: cost (left, orange) and the style-specific
/// status / timestamp (right). Visible on `.active` and `.archived` rows; `.recentlyDeleted`
/// rows skip this entirely.
private struct TaskRowMetadataLine: View {
    let task: AgentTask
    let style: TaskRowStyle
    let density: TaskRowDensity
    let viewModel: AppViewModel

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            TaskCostChip(taskID: task.id, density: density, viewModel: viewModel)
            TaskAcceptanceProgressChip(task: task, density: density)
            // Applied here rather than inside the chip: the HStack has to see the negative
            // priority to know this is what gives way first.
            TaskElapsedText(completedAt: task.completedAt, elapsedDisplay: task.elapsedDisplayString)
                .lineLimit(1)
                .layoutPriority(-1)

            Spacer(minLength: 0)

            TaskRowMetadataTrailing(task: task, style: style, density: density, viewModel: viewModel)
        }
    }
}

/// The metadata line's trailing slot: an active row's scheduled runs, an archived row's start time.
private struct TaskRowMetadataTrailing: View {
    let task: AgentTask
    let style: TaskRowStyle
    let density: TaskRowDensity
    let viewModel: AppViewModel

    var body: some View {
        switch style {
        case .active:
            if task.status != .running {
                ScheduledRunsIndicator(task: task, density: density, viewModel: viewModel)
            }
        case .archived:
            Text(taskTimestamp(task.startedAt ?? task.createdAt))
                .font(.caption2)
                .foregroundStyle(.quaternary)
                .fixedSize()
        case .recentlyDeleted:
            EmptyView()
        }
    }
}

/// The row's single verdict slot: a task's RESULT when it has one, its lifecycle STATUS
/// otherwise. The two never appear together — a graded result only exists for a task that
/// already reached a judged endpoint, so pairing it with a status icon states the same
/// fact twice and costs a row the width to say something new. Same chip the task detail
/// window uses for its Result line, so the two surfaces read identically.
private struct TaskRowLeadingBadge: View {
    let task: AgentTask
    let style: TaskRowStyle
    let density: TaskRowDensity
    let viewModel: AppViewModel

    var body: some View {
        // A template never runs, so its status is permanently `.pending` and the icon was a hollow
        // circle on every row — a lifecycle glyph for something with no lifecycle. The "Template"
        // chip on the trailing edge already says what the row is.
        if task.isTemplate {
            EmptyView()
        } else if let outcome = task.outcome {
            TaskOutcomeChip(outcome: outcome)
                .opacity(style == .active ? 1 : 0.55)
                .layoutPriority(1)
                .padding(.top, density == .standard ? 1 : 0)
        } else {
            TaskRowStatusIcon(
                taskID: task.id,
                status: task.status,
                style: style,
                density: density,
                viewModel: viewModel
            )
        }
    }
}

private struct TaskRowTitleRow: View {
    let task: AgentTask
    let style: TaskRowStyle
    let density: TaskRowDensity
    let viewModel: AppViewModel
    let onStartRunnableTask: (AgentTask) -> Void

    var body: some View {
        let attachments = taskAttachmentCount(task)
        HStack(spacing: 6) {
            TaskRowTitleText(title: task.title, style: style, density: density)
                .frame(maxWidth: .infinity, alignment: .leading)

            if task.isTemplate {
                TaskTemplatePip()
            }

            if attachments > 0 {
                TaskAttachmentPip(count: attachments)
            }

            if style == .active && (task.status == .running || task.status == .validating) {
                TaskRunningInlineControls(taskID: task.id, viewModel: viewModel)
            } else if style == .active && task.status.isRunnable {
                TaskRunInlineControl(
                    help: runActionTitle(for: task.status),
                    action: { onStartRunnableTask(task) }
                )
            }
        }
    }
}

/// The row's title.
///
/// Runs of the same template share a long common prefix ("Monitor iMessages for commands
/// from …"), so tail truncation clips away the only part that ever differs. Middle
/// truncation keeps both ends and drops the boilerplate in between — everywhere, since the
/// distinguishing text of a task title is at both ends.
private struct TaskRowTitleText: View {
    let title: String
    let style: TaskRowStyle
    let density: TaskRowDensity

    var body: some View {
        let isCompact = density == .compact
        let font = isCompact ? AppFonts.taskTitleCompact : AppFonts.taskTitle
        switch style {
        case .active:
            Text(title)
                .font(font)
                .lineLimit(isCompact ? 1 : 2)
                .truncationMode(.middle)
        case .archived:
            Text(title)
                .font(font)
                .lineLimit(isCompact ? 1 : 2)
                .truncationMode(.middle)
                .foregroundStyle(.secondary)
        case .recentlyDeleted:
            Text(title)
                .font(font)
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(.tertiary)
                .strikethrough(true, color: .secondary)
        }
    }
}

/// Final elapsed runtime, shown just right of cost. Tertiary so cost (orange) stays the
/// primary left-edge signal while elapsed rides along as glanceable context. Only for
/// FINISHED tasks (`completedAt` set) — a still-running task's elapsed would be frozen at
/// last redraw rather than ticking, so we don't pretend the row is a live stopwatch.
///
/// Renders nothing at all for an unfinished task, so the two call sites can decide for
/// themselves whether the empty case still reserves width: the compact row's column frame
/// sits outside this view, the standard row's does not.
private struct TaskElapsedText: View {
    let completedAt: Date?
    let elapsedDisplay: String?

    var body: some View {
        if completedAt != nil, let elapsedDisplay {
            Text(elapsedDisplay)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.tertiary)
        }
    }
}

/// A compact strip of the ACTIVE steps' status glyphs; overflow past a cap collapses to "+N".
///
/// Takes the whole step list rather than a pre-filtered one so the filter is gated by the step
/// list's own diff — a value computed in the parent would re-run on every row render instead.
private struct TaskStepGlyphStrip: View {
    let steps: [TaskStep]

    private static let cap = 8

    var body: some View {
        let activeSteps = steps.filter(\.isActive)
        HStack(spacing: 2) {
            ForEach(Array(activeSteps.prefix(Self.cap)), id: \.id) { step in
                Image(systemName: Self.symbol(step.status))
                    .foregroundStyle(Self.color(step.status))
                    .imageScale(.small)
            }
            if activeSteps.count > Self.cap {
                Text("+\(activeSteps.count - Self.cap)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .fixedSize()
    }

    /// Step-status glyph, mirroring `TaskOverlayBar` so the sidebar and overlay read the same.
    private static func symbol(_ status: TaskStep.Status) -> String {
        switch status {
        case .pending: return "circle"
        case .inProgress: return "circle.lefthalf.filled"
        case .completed: return "checkmark.circle.fill"
        case .skipped: return "arrow.uturn.right.circle"
        case .removed: return "trash.circle"
        }
    }

    /// Step-status color, mirroring `TaskOverlayBar` so the sidebar and overlay read the same.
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

/// Start/resume control for a runnable task, inline on the row.
private struct TaskRunInlineControl: View {
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action, label: {
            Image(systemName: "play.fill")
                .imageScale(.small)
                .foregroundStyle(.secondary)
        })
        .accessibilityLabel(help)
        .buttonStyle(.plain)
        .help(help)
    }
}

/// Pause/Stop for a task that is running or validating.
///
/// Takes the task ID rather than the task: the controls are identical for every in-flight task,
/// so nothing here should re-evaluate when the task's title, steps or updates move.
private struct TaskRunningInlineControls: View {
    let taskID: UUID
    let viewModel: AppViewModel

    var body: some View {
        HStack(spacing: 6) {
            TaskRunControlButton(taskID: taskID, control: .pause) {
                await viewModel.pauseTask(id: taskID)
            }
            TaskRunControlButton(taskID: taskID, control: .stop) {
                await viewModel.stopTask(id: taskID)
            }
        }
    }
}

/// Which inline run control a `TaskRunControlButton` is.
private enum TaskRunControl {
    case pause, stop

    /// Names the control in the tooltip, the accessibility label and the log line.
    var title: String {
        switch self {
        case .pause: return "Pause"
        case .stop: return "Stop"
        }
    }

    var symbol: String {
        switch self {
        case .pause: return "pause.fill"
        case .stop: return "stop.fill"
        }
    }

    /// Stable for UI tests: independent of the wording of `title`.
    var identifierSuffix: String {
        switch self {
        case .pause: return "pause"
        case .stop: return "stop"
        }
    }
}

/// One inline run control — Pause or Stop.
///
/// The two were the same fourteen lines twice, including three log lines each that bracket the
/// await. Those brackets are the point: they are how a stop that never returned was diagnosed, so
/// they stay, stated once.
private struct TaskRunControlButton: View {
    let taskID: UUID
    let control: TaskRunControl
    let perform: () async -> Void

    var body: some View {
        Button(action: {
            let slug = taskID.uuidString.prefix(8)
            let action = control.title
            stopLogger.notice("UI.taskCard inline \(action, privacy: .public) clicked task=\(slug, privacy: .public)")
            Task {
                stopLogger.notice("UI.taskCard inline \(action, privacy: .public) Task body running task=\(slug, privacy: .public)")
                await perform()
                stopLogger.notice("UI.taskCard inline \(action, privacy: .public) Task body returned task=\(slug, privacy: .public)")
            }
        }, label: {
            Image(systemName: control.symbol)
                .imageScale(.small)
                .foregroundStyle(.secondary)
        })
        .accessibilityLabel(control.title)
        .accessibilityIdentifier("taskRow.\(taskID.uuidString).\(control.identifierSuffix)")
        .buttonStyle(.plain)
        .help(control.title)
    }
}

/// Marks a row as a template rather than something that has run or will run on its own.
private struct TaskTemplatePip: View {
    var body: some View {
        HStack(spacing: 2) {
            Image(systemName: "doc.on.doc")
                .imageScale(.small)
            Text("Template")
                .font(.caption2)
        }
        .foregroundStyle(.tertiary)
        .help("Template — starting it clones a fresh instance to run")
    }
}

/// "This task carries files", with the count.
private struct TaskAttachmentPip: View {
    let count: Int

    var body: some View {
        HStack(spacing: 2) {
            Image(systemName: "paperclip")
                .imageScale(.small)
            Text("\(count)")
                .font(.caption2.monospacedDigit())
        }
        .foregroundStyle(.secondary)
        .help("\(count) attachment\(count == 1 ? "" : "s")")
    }
}

// MARK: - Row leaves that own their own observable reads

/// Cost chip for one task.
///
/// A separate `View` because the read of `viewModel.cachedTaskCost` reaches `SharedAppState`'s
/// `taskUsage` map, which is republished on a coalesced tick while any task is running. `@Observable`
/// tracks per stored property, not per key, so performing that read inside `TaskRow.body` registered
/// the WHOLE row as a dependent of the WHOLE dictionary — every visible row re-ran its entire body
/// (and `childRuns`, a scan of the active + archived lists) whenever any task's cost moved. Here it
/// invalidates one `Text`.
///
/// It must own the read. Handing it a `cost: Double` computed by the parent leaves the dependency in
/// the parent and undoes the entire point.
private struct TaskCostChip: View {
    let taskID: UUID
    let density: TaskRowDensity
    let viewModel: AppViewModel

    @Environment(\.openWindow) private var openWindow

    var body: some View {
        // The conditional stays, and stays HERE. It is what lets a task with no spend contribute
        // zero width; rendering a hidden "$0.00" would reserve width in `runningLayout` and
        // `metadataLine`, which do not wrap this in a `minWidth` frame the way `compactMetadata`
        // does. Hoisting it to the parent would put the `taskUsage` read back in the row.
        if let cost = viewModel.cachedTaskCost(taskID), cost > 0 {
            // A nested plain button: clicking the money opens the standalone Task Cost window,
            // while clicking anywhere else on the row still opens Task Detail (the outer button).
            Button(action: {
                AgentSmithApp.showOrOpenTaskCostDetail(taskID: taskID, openWindow: openWindow)
            }, label: {
                Text(String(format: "$%.2f", cost))
                    .font(density == .compact ? .caption2.monospacedDigit() : .caption.monospacedDigit())
                    .foregroundStyle(.orange)
                    .fixedSize()
            })
            .buttonStyle(.plain)
            .help("Show cost breakdown")
        }
    }
}

/// "3/5": how many of the task's acceptance criteria are settled (accepted or waived), so a row
/// says how close the task is without opening it. Counted by `CriterionTally` against the CURRENT
/// criteria — the same answer Task Detail and the top bar give — so it can't read "4/3". Absent for
/// a task with no criteria and for a template (it is never judged). On compact rows too, in the
/// smaller font, and it gives way first when the row runs out of room.
private struct TaskAcceptanceProgressChip: View {
    let task: AgentTask
    let density: TaskRowDensity

    var body: some View {
        if !task.acceptanceCriteria.isEmpty, !task.isTemplate {
            let tally = task.acceptanceTally
            HStack(spacing: 2) {
                Image(systemName: "checklist")
                    .imageScale(.small)
                Text("\(tally.settled)/\(tally.total)")
                    .monospacedDigit()
            }
            .font(density == .compact ? .caption2 : .caption)
            .foregroundStyle(.secondary)
            .fixedSize()
            .help("Acceptance: \(tally.summaryText)")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Acceptance: \(tally.summaryText)")
        }
    }
}

/// The row's lifecycle glyph, or a clock when the task has wakes queued.
///
/// Extracted so the read of `viewModel.pendingWakesByTaskID` — which changes whenever ANY wake in
/// any open session is scheduled or fires — invalidates an 18pt image rather than every row in the
/// sidebar. `status` is passed by value rather than the whole task, so the glyph is inert to title,
/// description, step and update churn on its own task.
///
/// This also collapses five declarations into one: `statusIcon`, `statusIconName`, `iconForeground`,
/// `standardStatusIconTopPadding` and `hasScheduledWakes`. The first three each re-derived the same
/// four-way status guard independently; `showsScheduledClock` is now the single source.
private struct TaskRowStatusIcon: View {
    let taskID: UUID
    let status: AgentTask.Status
    let style: TaskRowStyle
    let density: TaskRowDensity
    let viewModel: AppViewModel

    var body: some View {
        Group {
            // A running task's glyph spins on a Core Animation layer, never a SwiftUI symbol effect:
            // a repeating `.symbolEffect` is a per-frame SwiftUI update that re-lays out the whole
            // window (see `LayerSpinningSymbol`). Every other state is a plain, still image.
            if isSpinning {
                LayerSpinningSymbol(
                    systemName: iconName,
                    pointSize: density == .compact ? NSFont.preferredFont(forTextStyle: .caption1).pointSize
                                                   : NSFont.preferredFont(forTextStyle: .body).pointSize,
                    color: NSColor(TaskStatusBadge.color(for: status)),
                    isSpinning: true,
                    accessibilityLabel: status.displayName
                )
            } else {
                Image(systemName: iconName)
                    .foregroundStyle(foreground)
                    .font(density == .compact ? .caption : nil)
                    .imageScale(.medium)
            }
        }
        .frame(width: density == .compact ? 13 : 18)
        .padding(.top, topPadding)
        // With the status word gone from the row, hover is where the exact lifecycle
        // state (paused vs interrupted vs scheduled — all circle-ish glyphs) still lives.
        .help(status.displayName)
    }

    /// Only an active row for a task that is running right now spins.
    private var isSpinning: Bool {
        style == .active && status == .running
    }

    /// A queued wake outranks the lifecycle glyph, but only for a task that is not itself mid-run —
    /// a running task's own state is the more urgent fact.
    private var showsScheduledClock: Bool {
        guard style == .active, !status.isWorkingNow else {
            return false
        }
        return !(viewModel.pendingWakesByTaskID[taskID] ?? []).isEmpty
    }

    private var iconName: String {
        showsScheduledClock ? "clock" : TaskStatusBadge.icon(for: status)
    }

    private var foreground: AnyShapeStyle {
        switch style {
        case .active:
            if showsScheduledClock { return AnyShapeStyle(TaskStatusBadge.color(for: .scheduled)) }
            return AnyShapeStyle(TaskStatusBadge.color(for: status))
        case .archived:
            return AnyShapeStyle(TaskStatusBadge.color(for: status).opacity(0.5))
        case .recentlyDeleted:
            return AnyShapeStyle(AppColors.dimSecondary35)
        }
    }

    private var topPadding: CGFloat {
        guard density == .standard else { return 0 }
        return style == .recentlyDeleted ? 0 : 2
    }
}

/// Roll-up of every run this task has spawned — count, how they turned out, total spend, total
/// time — and the run-list disclosure control the count doubles as. A recurring template's own row
/// otherwise says nothing about the thing the user actually wants to know, which is how the
/// schedule has been going; its individual runs are scattered across the active and archived
/// buckets.
///
/// The most important of these extractions, and the least obvious. `TaskFamilySummary.init` calls
/// `viewModel.cachedTaskCost` once PER RUN — the file's own comment names a template with 177 runs
/// — so building it inside `TaskRow.body` performed 177 reads of `taskUsage` there. Extracting only
/// the cost chip would have left every one of them behind, making that change a no-op on exactly
/// the rows that cost the most.
private struct TaskFamilySummaryLine: View {
    let taskID: UUID
    /// Whether this row is itself a run. A run has a `parentTaskID` and never spawns anything, so
    /// it can answer "what runs do I have?" without scanning at all.
    let isRun: Bool
    let style: TaskRowStyle
    let disclosure: TaskRunListDisclosure?
    let viewModel: AppViewModel

    /// Runs spawned by this task, across active and archived.
    ///
    /// Fetched HERE rather than threaded down from the row. `childTasks(of:)` scans the active +
    /// archived lists (546 tasks on this machine) and reads the observable task lists to do it, so
    /// resolving it in `TaskRow.body` made every row in the sidebar a dependent of both lists —
    /// one task changing re-scanned them once per visible row. This is the only consumer.
    private var runs: [AgentTask] {
        isRun ? [] : viewModel.childTasks(of: taskID)
    }

    var body: some View {
        if let summary = TaskFamilySummary(runs: runs, viewModel: viewModel) {
            HStack(spacing: 8) {
                TaskRunListToggle(runCount: summary.runCount, disclosure: disclosure)

                ForEach(summary.buckets) { bucket in
                    Text("\(bucket.count) \(bucket.label)")
                        .foregroundStyle(bucket.color)
                }

                Spacer(minLength: 4)

                if summary.totalCost > 0 {
                    Text(String(format: "$%.2f", summary.totalCost))
                        .foregroundStyle(.orange)
                }
                if summary.totalElapsed > 0 {
                    Text(durationDisplayString(summary.totalElapsed))
                        .foregroundStyle(.tertiary)
                }
            }
            .font(.caption2.monospacedDigit())
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .opacity(style == .active ? 1 : 0.6)
        }
    }
}

/// The run count doubles as the expand/collapse control for the run list below. Plain text
/// when there's no history to hide — a chevron that toggles nothing is worse than none.
private struct TaskRunListToggle: View {
    let runCount: Int
    let disclosure: TaskRunListDisclosure?

    var body: some View {
        let label = "\(runCount) run\(runCount == 1 ? "" : "s")"
        if let disclosure {
            Button(action: disclosure.toggle, label: {
                HStack(spacing: 3) {
                    Image(systemName: disclosure.isCollapsed ? "chevron.right" : "chevron.down")
                        .font(.caption2.weight(.semibold))
                    Text(label)
                }
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            })
            .buttonStyle(.plain)
            .help(
                disclosure.isCollapsed
                    ? "Show \(disclosure.hiddenRunCount) finished run\(disclosure.hiddenRunCount == 1 ? "" : "s")"
                    : "Hide finished runs"
            )
        } else {
            Text(label)
                .foregroundStyle(.secondary)
        }
    }
}

/// Live-ticking elapsed for an in-flight task.
///
/// Its own `View` so the once-a-second `TimelineView` tick invalidates a single `Text` rather than
/// the row that contains it. Takes the start date by value — it reads nothing observable at all.
private struct TaskRunningElapsed: View {
    let start: Date

    var body: some View {
        TimelineView(SharedTimelineSchedules.everySecond) { context in
            Text(durationDisplayString(max(0, context.date.timeIntervalSince(start))))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }
}

// MARK: - Scheduled-runs indicator

/// Compact pill on a task row showing the next pending wake's fire time. Falls back to the
/// task's `updatedAt` timestamp when the task has no pending wakes (so completed tasks still
/// show *something*). When pending wakes exist, the pill is a button that pops over a list
/// of every upcoming run for the task — useful when a recurring schedule has many pending
/// occurrences queued.
private struct ScheduledRunsIndicator: View {
    let task: AgentTask
    let density: TaskRowDensity
    let viewModel: AppViewModel

    var body: some View {
        let pendingWakes = viewModel.pendingWakesByTaskID[task.id] ?? []

        if let nextWake = pendingWakes.first?.wake {
            ScheduledRunsButton(task: task, nextWake: nextWake, wakes: pendingWakes, viewModel: viewModel)
        } else if task.isTemplate {
            // Nothing. A template never ran, so this fell back to its CREATION date — a number that
            // looked like "last run" and wasn't. It is stated properly, and labelled, in the Run
            // History header.
            EmptyView()
        } else {
            Text(density == .compact ? compactTaskTimestamp(task.startedAt ?? task.createdAt) : taskTimestamp(task.startedAt ?? task.createdAt))
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }
}

extension AgentTask.Status {
    /// A worker is on the task right now. Its own state is then the more urgent fact than a queued
    /// run, so the row shows neither the scheduled clock nor the "Next:" chip.
    fileprivate var isWorkingNow: Bool {
        self == .starting || self == .running || self == .validating
    }
}

/// The "Next: <time>" chip, opening the list of every pending run for the task.
private struct ScheduledRunsButton: View {
    let task: AgentTask
    let nextWake: ScheduledWake
    let wakes: [OwnedScheduledWake]
    let viewModel: AppViewModel

    @State private var showingPopover = false

    var body: some View {
        Button(action: { showingPopover.toggle() }, label: {
            ScheduledRunsChip(nextWake: nextWake, additionalCount: wakes.count - 1)
        })
        .buttonStyle(.plain)
        .help(wakes.count == 1 ? "Show scheduled run" : "Show \(wakes.count) scheduled runs")
        // The popover anchors to its attachment point, so the flag and the popover must stay
        // together on the button they belong to.
        .popover(isPresented: $showingPopover, arrowEdge: .bottom) {
            ScheduledRunsPopover(task: task, wakes: wakes, viewModel: viewModel)
        }
    }
}

/// The scheduled-runs chip on a row in the running layout. That layout also carries the paused,
/// awaiting-help and awaiting-review rows (`Status.isInProgress`), any of which can have a run
/// queued; a task that is working right now shows none, as the standard row's status line doesn't.
private struct TaskRowRunningLayoutScheduledRuns: View {
    let task: AgentTask
    let viewModel: AppViewModel

    var body: some View {
        let wakes = viewModel.pendingWakesByTaskID[task.id] ?? []
        if let nextWake = wakes.first?.wake, !task.status.isWorkingNow {
            ScheduledRunsButton(task: task, nextWake: nextWake, wakes: wakes, viewModel: viewModel)
        }
    }
}

/// Popover content listing every pending wake for a task. Each row shows the absolute
/// fire time, a relative "in N min/h" countdown, the recurrence pattern (if any), and a
/// cancel button — clicking cancel removes the wake via `AppViewModel.cancelTimer(id:)`,
/// which also refreshes `activeTimers` so the popover (and parent row) update in place.
/// "Next: <time>", with a count pill when more runs are queued behind it.
private struct ScheduledRunsChip: View {
    let nextWake: ScheduledWake
    let additionalCount: Int

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: nextWake.recurrence == nil ? "clock" : "arrow.triangle.2.circlepath")
                .imageScale(.small)
            Text("Next: \(formatScheduledTime(nextWake.wakeAt))")
            if additionalCount > 0 {
                Text("+\(additionalCount)")
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(TaskStatusBadge.color(for: .scheduled).opacity(0.25)))
            }
        }
        .font(.caption2)
        .foregroundStyle(TaskStatusBadge.color(for: .scheduled))
        .fixedSize()
    }
}

private struct ScheduledRunsPopover: View {
    let task: AgentTask
    let wakes: [OwnedScheduledWake]
    let viewModel: AppViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Scheduled runs")
                    .font(.headline)
                Spacer()
                Text("\(wakes.count)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 6)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(wakes, id: \.id) { owned in
                        ScheduledRunsPopoverItem(wake: owned.wake, isCancellable: owned.sessionID == viewModel.session.id, onCancel: {
                            Task { await viewModel.cancelTimer(id: owned.wake.id) }
                        })
                    }
                }
            }
            .frame(minWidth: 320, maxWidth: 400, minHeight: 80, maxHeight: 360)
        }
    }
}

struct ScheduledRunsPopoverRow: View {
    let wake: ScheduledWake
    /// False for a wake another session's scheduler owns: only that session can cancel it.
    let isCancellable: Bool
    let onCancel: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: wake.recurrence == nil ? "clock" : "arrow.triangle.2.circlepath")
                .foregroundStyle(.secondary)
                .imageScale(.small)
                .frame(width: 16)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 2) {
                Text(formatScheduledTime(wake.wakeAt))
                    .font(.callout)
                HStack(spacing: 8) {
                    // TimelineView keeps the relative countdown ("in 2 min") fresh while
                    // the popover is open, so it doesn't go stale at the moment it was
                    // first shown. 30s cadence is precise enough for minute/hour buckets.
                    TimelineView(.periodic(from: .now, by: 30)) { context in
                        Text(Self.relativeCountdown(to: wake.wakeAt, now: context.date))
                    }
                    if let recurrence = wake.recurrence {
                        Text("·")
                        Text(recurrence.displayDescription)
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                if !isCancellable {
                    Text("Scheduled in another session")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            Button(role: .destructive, action: onCancel, label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            })
            .buttonStyle(.plain)
            .disabled(!isCancellable)
            .help(isCancellable ? "Cancel this scheduled run" : "Scheduled in another session — cancel it from that session's window")
            .accessibilityLabel("Cancel scheduled run")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private static func relativeCountdown(to date: Date, now: Date) -> String {
        let interval = date.timeIntervalSince(now)
        if interval < 60 { return "in <1 min" }
        if interval < 3600 { return "in \(Int(interval / 60)) min" }
        if interval < 86400 { return String(format: "in %.1f h", interval / 3600) }
        return String(format: "in %.1f d", interval / 86400)
    }
}

/// Feedback form for sending an escalated task back to Brown with specific changes. Brown respawns
/// from its saved context and the feedback becomes its "changes required" brief.
private struct SendBackToBrownSheet: View {
    let task: AgentTask
    let onSend: (String) -> Void
    let onCancel: () -> Void

    @State private var feedback: String = ""

    private var trimmed: String { feedback.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Send “\(task.title)” back to Brown")
                .font(.headline)
            Text("Describe exactly what needs to change. Brown respawns with the task context plus your feedback.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $feedback)
                .font(.body)
                .frame(minHeight: 140)
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.secondary.opacity(0.3)))
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { onCancel() }
                    .keyboardShortcut(.cancelAction)
                Button("Send Back") { onSend(trimmed) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(trimmed.isEmpty)
            }
        }
        .padding(20)
        .frame(minWidth: 420, idealWidth: 480)
    }
}

// MARK: - Help request

/// Stands in for the elapsed clock on a row parked on a help request: says WHY nothing is moving
/// and is itself the way forward (opens the answer sheet). Before this, such a row — especially one
/// restored after a relaunch — showed only a question-mark badge and a clock still counting up.
private struct TaskNeedsHelpButton: View {
    let onAnswer: () -> Void

    var body: some View {
        Button(action: onAnswer, label: {
            HStack(spacing: 3) {
                Image(systemName: "lifepreserver")
                    .imageScale(.small)
                Text("Needs help · Answer…")
                    .font(.caption2.bold())
            }
            .foregroundStyle(.orange)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(.orange.opacity(0.15)))
        })
        .buttonStyle(.plain)
        .help("This task is paused on a question from Brown. Click to read it and answer, or stop the task.")
        .accessibilityLabel("Answer help request")
    }
}

/// Shows a parked task's help request and lets the user answer it (relayed to Smith, who resumes the
/// task with `provide_help`) or stop the task (confirmed separately). Never changes the task's status
/// itself.
private struct HelpRequestAnswerSheet: View {
    let task: AgentTask
    let viewModel: AppViewModel
    @Binding var helpAnswerTask: AgentTask?
    @Binding var stopConfirmTask: AgentTask?

    @State private var answer = ""
    @State private var deliveryError: String?
    @State private var isSending = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("“\(task.title)” needs help", systemImage: "lifepreserver.fill")
                .font(.headline)
                .foregroundStyle(.orange)
            HelpRequestBlockerText(helpRequest: task.helpRequest)
            HelpAnswerEditor(answer: $answer, deliveryError: deliveryError)
            HelpRequestAnswerButtons(task: task, canSend: !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                                     helpAnswerTask: $helpAnswerTask, stopConfirmTask: $stopConfirmTask, send: send)
        }
        .disabled(isSending)
        .interactiveDismissDisabled(isSending)
        .padding(20)
        .frame(minWidth: 460, idealWidth: 540)
    }

    private func send() {
        guard !isSending else { return }
        isSending = true
        let draft = answer
        Task {
            deliveryError = await viewModel.answerHelpRequest(task, answer: draft)
            isSending = false
            if deliveryError == nil { helpAnswerTask = nil }
        }
    }
}

private struct HelpAnswerEditor: View {
    @Binding var answer: String
    let deliveryError: String?

    var body: some View {
        Text("Agent Smith will relay your answer to Brown.")
            .font(.caption)
            .foregroundStyle(.secondary)
        TextEditor(text: $answer)
            .font(.body)
            .frame(minHeight: 110)
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.secondary.opacity(0.3)))
        if let deliveryError {
            Text(deliveryError).foregroundStyle(.red).textSelection(.enabled)
        }
    }
}

/// The worker's blocker, verbatim and selectable.
private struct HelpRequestBlockerText: View {
    let helpRequest: String?

    var body: some View {
        Text("Brown stopped and asked:")
            .font(.caption)
            .foregroundStyle(.secondary)
        ScrollView {
            Text(helpRequest ?? "(No help request text was recorded for this task.)")
                .font(.callout)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
        }
        .frame(minHeight: 80, maxHeight: 220)
        .background(RoundedRectangle(cornerRadius: 6).fill(.orange.opacity(0.06)))
    }
}

/// Stop… / Cancel / Send Answer for the help sheet.
private struct HelpRequestAnswerButtons: View {
    let task: AgentTask
    let canSend: Bool
    @Binding var helpAnswerTask: AgentTask?
    @Binding var stopConfirmTask: AgentTask?

    let send: () -> Void

    var body: some View {
        HStack {
            Button("Stop Task…", role: .destructive) {
                helpAnswerTask = nil
                stopConfirmTask = task
            }
            Spacer()
            Button("Cancel", role: .cancel) { helpAnswerTask = nil }
                .keyboardShortcut(.cancelAction)
            Button("Send Answer", action: send)
                .keyboardShortcut(.defaultAction)
                .disabled(!canSend)
        }
    }
}

/// The answer sheet and the Stop confirmation for a task parked on a help request.
private struct TaskRowHelpActions: ViewModifier {
    let viewModel: AppViewModel
    @Binding var helpAnswerTask: AgentTask?
    @Binding var stopConfirmTask: AgentTask?

    func body(content: Content) -> some View {
        content
            .sheet(item: $helpAnswerTask) { task in
                HelpRequestAnswerSheet(task: task, viewModel: viewModel,
                                       helpAnswerTask: $helpAnswerTask, stopConfirmTask: $stopConfirmTask)
            }
            .modifier(StopTaskConfirmation(viewModel: viewModel, stopConfirmTask: $stopConfirmTask))
    }
}

/// Stopping a task parked on a help request is an explicit, confirmed choice — never a side effect.
private struct StopTaskConfirmation: ViewModifier {
    let viewModel: AppViewModel
    @Binding var stopConfirmTask: AgentTask?

    func body(content: Content) -> some View {
        content.confirmationDialog(
            "Stop “\(stopConfirmTask?.title ?? "")”?",
            isPresented: Binding(get: { stopConfirmTask != nil }, set: { if !$0 { stopConfirmTask = nil } }),
            titleVisibility: .visible,
            presenting: stopConfirmTask,
            actions: { task in
                Button("Stop Task", role: .destructive) {
                    stopConfirmTask = nil
                    Task { await viewModel.stopHelpRequest(task) }
                }
                Button("Cancel", role: .cancel) { stopConfirmTask = nil }
            },
            message: { _ in
                Text("The help request is withdrawn and the task becomes Interrupted. Nothing is deleted — you can Resume it later from the task list.")
            }
        )
    }
}

// MARK: - Library section

/// The sidebar's Library section: the GLOBAL templates, grouped by `TemplateGroup` (Default first).
/// Each template renders as a family row so its run history stays reachable; group management (new /
/// rename / delete) is on the header and group context menus, and per-template moves live on the row's
/// own context menu. Hidden entirely when there are no templates.
struct LibrarySectionView: View {
    let viewModel: AppViewModel
    @State private var showNewGroupPrompt = false
    @State private var newGroupName = ""

    private var orderedGroups: [TemplateGroup] {
        let groups = viewModel.libraryGroups
        return groups.filter { $0.id == .default }
            + groups.filter { $0.id != .default }.sorted { $0.name < $1.name }
    }

    var body: some View {
        Group {
            // Shown when there are templates OR the user has created a group beyond the seeded Default,
            // so a freshly-made empty group is still visible (and can receive a moved template).
            if !viewModel.libraryTemplates.isEmpty || viewModel.libraryGroups.count > 1 {
                VStack(alignment: .leading, spacing: 0) {
                    LibrarySectionHeader(onNewGroup: { showNewGroupPrompt = true })
                    ForEach(orderedGroups) { group in
                        LibraryGroupView(group: group, viewModel: viewModel)
                    }
                }
            }
        }
        .alert("New Group", isPresented: $showNewGroupPrompt) {
            TextField("Group name", text: $newGroupName)
            Button("Create") { commitNewGroup() }
            Button("Cancel", role: .cancel) { newGroupName = "" }
        }
    }

    private func commitNewGroup() {
        let name = newGroupName.trimmingCharacters(in: .whitespaces)
        newGroupName = ""
        guard !name.isEmpty else { return }
        Task { await viewModel.createLibraryGroup(name: name) }
    }
}

private struct LibrarySectionHeader: View {
    let onNewGroup: () -> Void
    var body: some View {
        HStack {
            Text("Library")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            Spacer()
            Button(action: onNewGroup) {
                Image(systemName: "folder.badge.plus")
            }
            .accessibilityLabel("New group")
            .buttonStyle(.borderless)
            .help("New group")
        }
        .padding(.horizontal, 10)
        .padding(.top, 12)
        .padding(.bottom, 2)
    }
}

/// One Library group: its header (name + count + rename/delete menu) over the family rows of the
/// templates it holds. Templates keep their stored order within the group.
private struct LibraryGroupView: View {
    let group: TemplateGroup
    let viewModel: AppViewModel
    @State private var showRenamePrompt = false
    @State private var renameDraft = ""

    private var families: [TaskFamily] {
        let templates = group.templateIDs.compactMap { id in
            viewModel.libraryTemplates.first { $0.id == id }
        }
        // Templates ONLY. Their runs live in the Run History pane now, so expanding them here showed
        // the same list twice and made the Library scroll for a template with 177 runs. It also cost
        // a `childTasks` scan of the whole archived store per template on every render.
        return taskFamilies(for: templates)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            LibraryGroupHeader(
                group: group,
                canModify: group.id != .default,
                onRename: { renameDraft = group.name; showRenamePrompt = true },
                onDelete: { Task { await viewModel.deleteLibraryGroup(id: group.id) } }
            )
            ForEach(families) { family in
                TaskFamilyRows(family: family, style: .active, viewModel: viewModel)
            }
        }
        .alert("Rename Group", isPresented: $showRenamePrompt) {
            TextField("Group name", text: $renameDraft)
            Button("Rename") { commitRename() }
            Button("Cancel", role: .cancel) { }
        }
    }

    private func commitRename() {
        let name = renameDraft.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        Task { await viewModel.renameLibraryGroup(id: group.id, to: name) }
    }
}

private struct LibraryGroupHeader: View {
    let group: TemplateGroup
    let canModify: Bool
    let onRename: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "folder")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(group.name)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            Text("(\(group.templateIDs.count))")
                .font(.caption2)
                .foregroundStyle(.tertiary)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 3)
        .contextMenu {
            Button("Rename Group\u{2026}", action: onRename).disabled(!canModify)
            Button("Delete Group", role: .destructive, action: onDelete).disabled(!canModify)
        }
    }
}
