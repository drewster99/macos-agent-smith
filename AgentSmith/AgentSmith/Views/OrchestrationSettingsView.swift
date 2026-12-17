import SwiftUI
import AgentSmithKit

/// The Orchestration override editor — shared by the app-wide Settings tab and the per-session
/// sheet. Each row is a tri-state (Inherit / Force-on / Force-off) over a sparse override, reusing
/// the same `OverrideTriStateRow` the per-model override sheets use, with the resolved effective
/// value shown on the trailing edge. The only thing that differs between the two contexts is WHERE
/// the override is read/written and what it resolves against — captured by `OrchestrationOverrideTarget`.

/// Which override the editor is bound to. Reading `override`/`resolved` from a view body registers
/// the underlying `@Observable` dependency, so edits re-render live in both contexts.
enum OrchestrationOverrideTarget {
    /// The app-wide override, resolved against the shipped/downloaded defaults.
    case appWide(SharedAppState)
    /// One session's override, resolved against the app-wide effective default.
    case session(AppViewModel)

    var override: OrchestrationSettingsOverride {
        switch self {
        case .appWide(let shared): return shared.orchestrationAppOverride
        case .session(let vm): return vm.orchestrationOverride ?? OrchestrationSettingsOverride()
        }
    }

    /// The value this layer actually resolves to (baseline + this override), shown as "Resolved".
    var resolved: OrchestrationSettings {
        switch self {
        case .appWide(let shared): return shared.effectiveOrchestrationDefault
        case .session(let vm): return vm.resolvedOrchestrationSettings
        }
    }

    var isEmpty: Bool {
        switch self {
        case .appWide(let shared): return shared.orchestrationAppOverride.isEmpty
        case .session(let vm): return vm.orchestrationOverride?.isEmpty ?? true
        }
    }

    func write(_ keyPath: WritableKeyPath<OrchestrationSettingsOverride, Bool?>, _ value: TriStateOverride) {
        set(keyPath, to: value.asOptional)
    }

    /// Sets one override field (`nil` = inherit) in whichever layer this target edits.
    func set<Value>(_ keyPath: WritableKeyPath<OrchestrationSettingsOverride, Value?>, to value: Value?) {
        switch self {
        case .appWide(let shared):
            var o = shared.orchestrationAppOverride
            o[keyPath: keyPath] = value
            shared.setOrchestrationAppOverride(o)
        case .session(let vm):
            var o = vm.orchestrationOverride ?? OrchestrationSettingsOverride()
            o[keyPath: keyPath] = value
            vm.orchestrationOverride = o.isEmpty ? nil : o   // empty normalizes back to "inherit"
        }
    }

    func reset() {
        switch self {
        case .appWide(let shared): shared.resetOrchestrationAppOverride()
        case .session(let vm): vm.orchestrationOverride = nil
        }
    }
}

// MARK: - App-wide Settings tab

struct OrchestrationSettingsView: View {
    @Bindable var shared: SharedAppState

    var body: some View {
        let target = OrchestrationOverrideTarget.appWide(shared)
        return VStack(alignment: .leading, spacing: 16) {
            OrchestrationOverrideHeader(
                title: "Orchestration",
                explanation: "App-wide defaults for how the agents coordinate. Each setting inherits the shipped default unless you force it on or off. A session can override any of these from the Session menu.",
                target: target)
            Divider()
            OrchestrationOverrideForm(target: target)
        }
    }
}

// MARK: - The shared form

struct OrchestrationOverrideForm: View {
    let target: OrchestrationOverrideTarget

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            TaskAutoRunSettingsSection(target: target)
            Divider()
            SummarizerSettingsSection(target: target)
            Divider()
            RetrievalSettingsSection(target: target)
            Divider()
            ValidatorSettingsSection(target: target)
            Divider()
            SecuritySettingsSection(target: target)
            Divider()
            CoordinatorTaskSettingsSection(target: target)
        }
    }
}

// MARK: - Header

struct OrchestrationOverrideHeader: View {
    let title: String
    let explanation: String
    let target: OrchestrationOverrideTarget

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(AppFonts.sectionHeader)
                Spacer()
                Button("Reset to defaults") { target.reset() }
                    .disabled(target.isEmpty)
            }
            Text(explanation)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Reusable Bool override row

/// One tri-state override row over a single Bool field, with the resolved effective value shown.
struct BoolOverrideRow: View {
    let target: OrchestrationOverrideTarget
    let title: String
    let description: String
    let overrideKeyPath: WritableKeyPath<OrchestrationSettingsOverride, Bool?>
    let resolvedKeyPath: KeyPath<OrchestrationSettings, Bool>

    var body: some View {
        OverrideTriStateRow(
            title: title,
            resolved: target.resolved[keyPath: resolvedKeyPath],
            description: description,
            selection: Binding(
                get: { TriStateOverride(target.override[keyPath: overrideKeyPath]) },
                set: { target.write(overrideKeyPath, $0) }
            )
        )
    }
}

// MARK: - Task auto-run

struct TaskAutoRunSettingsSection: View {
    let target: OrchestrationOverrideTarget

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Task Auto-run").font(AppFonts.sectionHeader)
            BoolOverrideRow(target: target,
                title: "Auto-run next task",
                description: "After a task completes, automatically start the next pending task. Off leaves the next task for you to start.",
                overrideKeyPath: \.autoRunNextTask,
                resolvedKeyPath: \.autoRunNextTask)
            BoolOverrideRow(target: target,
                title: "Auto-run interrupted tasks",
                description: "On launch, automatically resume tasks that were interrupted. Off leaves them stopped until you run them.",
                overrideKeyPath: \.autoRunInterruptedTasks,
                resolvedKeyPath: \.autoRunInterruptedTasks)
        }
    }
}

// MARK: - Summarizer

struct SummarizerSettingsSection: View {
    let target: OrchestrationOverrideTarget

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Summarizer").font(AppFonts.sectionHeader)
            BoolOverrideRow(target: target,
                title: "Summarize completed tasks",
                description: "Write a summary of each finished task (feeds prior-task search). Off completes tasks without summarizing.",
                overrideKeyPath: \.summarizeCompletedTasks,
                resolvedKeyPath: \.summarizeCompletedTasks)
            BoolOverrideRow(target: target,
                title: "Summarize for context compaction",
                description: "Use the summarizer to compact Smith's context at task boundaries. Off falls back to the deterministic sliding-window prune.",
                overrideKeyPath: \.summarizeForContextCompaction,
                resolvedKeyPath: \.summarizeForContextCompaction)
        }
    }
}

// MARK: - Memory & task search (grid)

struct RetrievalSettingsSection: View {
    let target: OrchestrationOverrideTarget

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Memory & Task Search").font(AppFonts.sectionHeader)
            Text("Which retrieval runs at each point. Memory injects relevant saved memories; Prior tasks injects summaries of similar past work. Each cell inherits the baseline unless forced.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Grid(alignment: .leading, horizontalSpacing: 40, verticalSpacing: 10) {
                GridRow {
                    Color.clear.frame(width: 1, height: 1).gridColumnAlignment(.leading)
                    Text("Memory").font(.caption.bold()).frame(width: 190)
                    Text("Prior tasks").font(.caption.bold()).frame(width: 190)
                }
                RetrievalGridRow(target: target, title: "New task",
                    memoryKeyPath: \.retrieval.newTask.memory, taskKeyPath: \.retrieval.newTask.task,
                    memoryResolvedKeyPath: \.retrieval.newTask.memory, taskResolvedKeyPath: \.retrieval.newTask.task)
                RetrievalGridRow(target: target, title: "User message",
                    memoryKeyPath: \.retrieval.userMessage.memory, taskKeyPath: \.retrieval.userMessage.task,
                    memoryResolvedKeyPath: \.retrieval.userMessage.memory, taskResolvedKeyPath: \.retrieval.userMessage.task)
                RetrievalGridRow(target: target, title: "Before validator review",
                    memoryKeyPath: \.retrieval.beforeValidatorReview.memory, taskKeyPath: \.retrieval.beforeValidatorReview.task,
                    memoryResolvedKeyPath: \.retrieval.beforeValidatorReview.memory, taskResolvedKeyPath: \.retrieval.beforeValidatorReview.task)
                RetrievalGridRow(target: target, title: "Before security scoping",
                    memoryKeyPath: \.retrieval.beforeSecurityScoping.memory, taskKeyPath: \.retrieval.beforeSecurityScoping.task,
                    memoryResolvedKeyPath: \.retrieval.beforeSecurityScoping.memory, taskResolvedKeyPath: \.retrieval.beforeSecurityScoping.task)
                RetrievalGridRow(target: target, title: "Before security tool review",
                    memoryKeyPath: \.retrieval.beforeSecurityToolReview.memory, taskKeyPath: \.retrieval.beforeSecurityToolReview.task,
                    memoryResolvedKeyPath: \.retrieval.beforeSecurityToolReview.memory, taskResolvedKeyPath: \.retrieval.beforeSecurityToolReview.task)
                RetrievalGridRow(target: target, title: "Worker tool result",
                    memoryKeyPath: \.retrieval.beforeWorkerToolResult.memory, taskKeyPath: \.retrieval.beforeWorkerToolResult.task,
                    memoryResolvedKeyPath: \.retrieval.beforeWorkerToolResult.memory, taskResolvedKeyPath: \.retrieval.beforeWorkerToolResult.task)
            }
        }
    }
}

struct RetrievalGridRow: View {
    let target: OrchestrationOverrideTarget
    let title: String
    let memoryKeyPath: WritableKeyPath<OrchestrationSettingsOverride, Bool?>
    let taskKeyPath: WritableKeyPath<OrchestrationSettingsOverride, Bool?>
    let memoryResolvedKeyPath: KeyPath<OrchestrationSettings, Bool>
    let taskResolvedKeyPath: KeyPath<OrchestrationSettings, Bool>

    var body: some View {
        GridRow {
            Text(title)
                .gridColumnAlignment(.leading)
                .gridCellAnchor(.topLeading)
            RetrievalGridCell(
                selection: Binding(
                    get: { TriStateOverride(target.override[keyPath: memoryKeyPath]) },
                    set: { target.write(memoryKeyPath, $0) }),
                resolved: target.resolved[keyPath: memoryResolvedKeyPath])
            RetrievalGridCell(
                selection: Binding(
                    get: { TriStateOverride(target.override[keyPath: taskKeyPath]) },
                    set: { target.write(taskKeyPath, $0) }),
                resolved: target.resolved[keyPath: taskResolvedKeyPath])
        }
    }
}

/// One retrieval-matrix cell: the tri-state picker above its resolved effective value, so the grid
/// carries the same "Resolved: ON/off" reference the single-switch rows show on their trailing edge.
struct RetrievalGridCell: View {
    @Binding var selection: TriStateOverride
    let resolved: Bool

    var body: some View {
        VStack(spacing: 4) {
            TriStatePicker(selection: $selection)
            ResolvedValueLabel(resolved: resolved)
        }
        .frame(width: 190)
    }
}

/// A compact segmented Inherit / On / Off picker — the grid-cell control for the retrieval matrix.
struct TriStatePicker: View {
    @Binding var selection: TriStateOverride

    var body: some View {
        Picker("", selection: $selection) {
            ForEach(TriStateOverride.allCases) { option in
                Text(option.label).tag(option)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
    }
}

// MARK: - Validator

struct ValidatorSettingsSection: View {
    let target: OrchestrationOverrideTarget

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Validator").font(AppFonts.sectionHeader)
            BoolOverrideRow(target: target,
                title: "Enable task-completion validators",
                description: "Judge each task's acceptance criteria on completion. Off completes tasks without validation, marked as not validated.",
                overrideKeyPath: \.enableTaskCompletionValidators,
                resolvedKeyPath: \.enableTaskCompletionValidators)
        }
    }
}

// MARK: - Security

struct SecuritySettingsSection: View {
    let target: OrchestrationOverrideTarget

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Security Agent").font(AppFonts.sectionHeader)
            BoolOverrideRow(target: target,
                title: "Scope tool set on task start",
                description: "Let the Security Agent restrict a task's tools up front. Off gives the worker the full set (still recorded as the task's approved tools).",
                overrideKeyPath: \.scopeToolSetOnTaskStart,
                resolvedKeyPath: \.scopeToolSetOnTaskStart)
            Text("Review tool calls made by").font(.subheadline.bold())
            BoolOverrideRow(target: target,
                title: "Agent Smith",
                description: "Review Smith's tool calls (including its open-world / egress tools). Off auto-approves them, still recorded as review-disabled.",
                overrideKeyPath: \.reviewSmithToolCalls,
                resolvedKeyPath: \.reviewSmithToolCalls)
            BoolOverrideRow(target: target,
                title: "Agent Brown",
                description: "Review the worker's tool calls (bash, file, process). Off auto-approves them, still recorded as review-disabled.",
                overrideKeyPath: \.reviewBrownToolCalls,
                resolvedKeyPath: \.reviewBrownToolCalls)
            BoolOverrideRow(target: target,
                title: "Validators",
                description: "Review validator evidence reads (read-only). Off auto-approves them, still recorded as review-disabled.",
                overrideKeyPath: \.reviewValidatorToolCalls,
                resolvedKeyPath: \.reviewValidatorToolCalls)
        }
    }
}

// MARK: - Coordinator tasks

struct CoordinatorTaskSettingsSection: View {
    let target: OrchestrationOverrideTarget

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Coordinator Tasks").font(AppFonts.sectionHeader)
            CoordinatorDigestIntervalRow(target: target)
        }
    }
}

/// What a layer says about the coordinator digest interval: inherit it, turn it off, or set minutes.
/// The row's segmented control; the minutes themselves are the stepper's.
enum CoordinatorDigestOverrideChoice: String, CaseIterable, Identifiable {
    case inherit, off, every

    var id: String { rawValue }

    var label: String {
        switch self {
        case .inherit: return "Default"
        case .off: return "Off"
        case .every: return "Every…"
        }
    }

    init(_ override: CoordinatorDigestInterval?) {
        switch override {
        case nil: self = .inherit
        case .off?: self = .off
        case .minutes?: self = .every
        }
    }
}

/// The coordinator digest row: title and resolved value, description, then Default / Off / Every…
/// with a minutes stepper that edits the forced interval.
struct CoordinatorDigestIntervalRow: View {
    let target: OrchestrationOverrideTarget

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text("Child-task digest").font(.headline)
                Spacer()
                CoordinatorDigestResolvedLabel(resolved: target.resolved.coordinatorDigestInterval)
            }
            Text("While a task's worker waits on the child tasks it created, send it a summary of their activity after this long with no word from them, and say if one looks stuck. Off wakes it only for its children's results and updates.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            CoordinatorDigestIntervalControls(target: target)
        }
    }
}

/// "Resolved: 15 min" / "Resolved: off", styled like `ResolvedValueLabel`.
struct CoordinatorDigestResolvedLabel: View {
    let resolved: CoordinatorDigestInterval

    var body: some View {
        switch resolved {
        case .off:
            Text("Resolved: off").font(.caption.monospaced()).foregroundStyle(.secondary)
        case .minutes(let minutes):
            Text("Resolved: \(minutes) min").font(.caption.monospaced()).foregroundStyle(.green)
        }
    }
}

/// The segmented choice plus the minutes stepper, which is live only when the layer forces minutes.
struct CoordinatorDigestIntervalControls: View {
    let target: OrchestrationOverrideTarget

    var body: some View {
        let override = target.override.coordinatorDigestInterval
        let forcedMinutes: Int? = if case .minutes(let minutes)? = override { minutes } else { nil }
        HStack(spacing: 12) {
            Picker("", selection: Binding(
                get: { CoordinatorDigestOverrideChoice(override) },
                set: { target.set(\.coordinatorDigestInterval, to: interval(for: $0)) }
            )) {
                ForEach(CoordinatorDigestOverrideChoice.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Stepper(value: Binding(
                get: { forcedMinutes ?? startingMinutes },
                set: { target.set(\.coordinatorDigestInterval, to: .minutes($0)) }
            ), in: CoordinatorDigestInterval.allowedMinutes) {
                Text("\(forcedMinutes ?? startingMinutes) min").monospacedDigit().frame(width: 64, alignment: .trailing)
            }
            .disabled(forcedMinutes == nil)
        }
    }

    /// The minutes "Every…" starts from: what this layer resolves to now, or the shipped default
    /// when that is off.
    private var startingMinutes: Int {
        if case .minutes(let minutes) = target.resolved.coordinatorDigestInterval { return minutes }
        return CoordinatorDigestInterval.defaultMinutes
    }

    private func interval(for choice: CoordinatorDigestOverrideChoice) -> CoordinatorDigestInterval? {
        switch choice {
        case .inherit: return nil
        case .off: return .off
        case .every: return .minutes(startingMinutes)
        }
    }
}
