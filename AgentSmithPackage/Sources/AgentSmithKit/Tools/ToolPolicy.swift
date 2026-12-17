import Foundation

/// Global, user-set availability policy for a tool, overriding the security agent's automatic
/// scoping verdict. `default` defers to scoping; `always` offers the tool to every task unless that
/// task turns it off; `never` withholds it from every task, absolutely.
///
/// Resolution order, applied by `effectiveApprovedTools` (later steps win):
///   1. automatic verdict (Security Agent scoping, or "all candidates" when pre-flight scoping is off)
///   2. effective policy `.always` adds
///   3. per-task user override (`true` adds, `false` strips)
///   4. effective policy `.never` strips — LAST, so nothing below the forced lifecycle tools can
///      bring a `.never` tool back. A per-task "On" used to beat it, so "Never" meant "unless some
///      task says otherwise" (user decision 2026-10-05: "it needs to work like Never sounds").
///   ·  forced lifecycle tools (`task_update`, …) are always available, above all of the above.
///
/// Restrictions win in both directions: a per-task Off beats a global Always, and a global Never
/// beats a per-task On.
public enum ToolPolicy: String, Codable, Sendable, Hashable, CaseIterable {
    /// Defer to the automatic scoping verdict.
    case `default`
    /// Offer this tool regardless of the scoping verdict; a per-task Off still withholds it.
    case always
    /// Never offer this tool, regardless of the scoping verdict or any per-task override.
    case never

    /// Built-in safety defaults for tools that should not be enabled by automatic scoping alone.
    /// A user global policy entry for the same tool replaces the built-in default.
    public static let builtInDefaults: [String: ToolPolicy] = [
        ReportInboundUserMessageTool.toolName: .never
    ]

    /// Worker tools approved whatever the scoping verdict says — added to the base before the
    /// policy and the task's overrides, so a global Never or a per-task Off still removes them.
    /// `save_memory` used to be FORCED available instead, which beat a Never set in Settings.
    ///
    /// `read_tool_output` is here because the runtime itself tells a worker to call it whenever a
    /// result is too large (`ToolResultCap`); scoping judges what a task's description calls for and
    /// cannot foresee that.
    /// A blocker can arise on any task, so help is available unless the user opts out.
    /// `search_memory` because the worker's memory blocks are cut short and name it as the way to the
    /// full text, and Brown's prompt tells it to search (user decision 2026-12-11). Availability only:
    /// its calls are still reviewed by the Security Agent (user decision 2026-12-16, Antigravity #12).
    public static let workerToolsApprovedByDefault: Set<String> = [
        "save_memory", "search_memory", ReadToolOutputTool.toolName, RequestHelpTool.toolName
    ]

    /// The policy in force for `tool`: the user's global entry if there is one, else the built-in
    /// default, else `.default`. The one definition every reader (engine and UI) uses.
    public static func effective(for tool: String, globalPolicies: [String: ToolPolicy]) -> ToolPolicy {
        globalPolicies[tool] ?? builtInDefault(for: tool)
    }

    /// The policy `tool` has when the user has not chosen one: its `builtInDefaults` entry, else `.default`.
    public static func builtInDefault(for tool: String) -> ToolPolicy {
        builtInDefaults[tool] ?? .default
    }

    /// Records the user's Settings choice for `tool`. An entry is kept only when the choice differs
    /// from the tool's built-in default: "Default" on a tool whose built-in default is Never must be
    /// stored explicitly, because removing the entry put the built-in Never straight back and the
    /// picker snapped to Never. Choosing the built-in default removes the entry, so a later change
    /// to a built-in default still reaches users who never overrode it.
    public static func recordUserChoice(_ choice: ToolPolicy, for tool: String, in policies: inout [String: ToolPolicy]) {
        if choice == builtInDefault(for: tool) {
            policies.removeValue(forKey: tool)
        } else {
            policies[tool] = choice
        }
    }

    /// Whether `tool` can never be offered (resolves to Never). The one definition the final strip
    /// and scoping's candidate list share.
    public static func isWithheld(_ tool: String, globalPolicies: [String: ToolPolicy]) -> Bool {
        effective(for: tool, globalPolicies: globalPolicies) == .never
    }

    /// What the Security Agent scopes: the candidates minus withheld tools. A withheld tool shown to
    /// scoping can be picked to cover a need and then stripped, leaving the need uncovered while an
    /// offerable alternative went unpicked.
    public static func scopingCandidates(_ tools: [any AgentTool], globalPolicies: [String: ToolPolicy]) -> [any AgentTool] {
        tools.filter { !isWithheld($0.name, globalPolicies: globalPolicies) }
    }

    /// Tools offered whenever their principal is offered. Scoping judges tools one by one and can
    /// approve `create_child_task` without `wait_for_child_tasks`, which would leave a coordinator
    /// unable to wait for the children it created.
    public static let companionTools: [String: Set<String>] = [
        "create_child_task": ["wait_for_child_tasks"]
    ]

    /// The tools a worker is offered: `base` (the automatic verdict) with the global policy and the
    /// task's own overrides applied in the order documented on this type, then each offered
    /// principal's companions (`companionTools`). The result holds only `candidates`,
    /// so nothing — base, policy, override or companion — can add a tool the worker does not have.
    public static func effectiveApprovedTools(
        base: Set<String>,
        candidates: Set<String>,
        globalPolicies: [String: ToolPolicy],
        taskOverrides: [String: Bool]
    ) -> Set<String> {
        var result = base
        for name in candidates where effective(for: name, globalPolicies: globalPolicies) == .always {
            result.insert(name)
        }
        for (name, enabled) in taskOverrides where candidates.contains(name) {
            if enabled { result.insert(name) } else { result.remove(name) }
        }
        for name in candidates where isWithheld(name, globalPolicies: globalPolicies) {
            result.remove(name)
        }
        // After the Never strip, so a withheld principal brings nothing; a companion's own per-task
        // Off or Never still withholds it.
        for (principal, companions) in companionTools where result.contains(principal) {
            for companion in companions
            where candidates.contains(companion) && taskOverrides[companion] != false
                && !isWithheld(companion, globalPolicies: globalPolicies) {
                result.insert(companion)
            }
        }
        // Held to the candidates only at the END: a default-approved tool this worker is not a
        // candidate for (`workerToolsApprovedByDefault`) must not be reported as offered, but a
        // principal that is in the base and not a candidate still has to bring its companion — the
        // task tool editor asks about one tool at a time.
        return result.intersection(candidates)
    }
}
