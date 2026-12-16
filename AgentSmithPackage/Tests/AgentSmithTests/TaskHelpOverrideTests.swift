import Testing
@testable import AgentSmithKit

struct TaskHelpOverrideTests {
    /// Protects default access even when scoping omits help.
    /// Fails if the scoping verdict wins over the user's task choice.
    @Test(arguments: [false, true])
    func helpFollowsTaskChoiceRegardlessOfScoping(scopedIn: Bool) {
        let name = RequestHelpTool().name
        var base = ToolPolicy.workerToolsApprovedByDefault
        if scopedIn { base.insert(name) }
        func offered(_ overrides: [String: Bool]) -> Bool {
            ToolPolicy.effectiveApprovedTools(
                base: base, candidates: [name], globalPolicies: [:], taskOverrides: overrides
            ).contains(name)
        }
        #expect(offered([:]))
        #expect(!offered([name: false]))
        #expect(offered([name: true]))
    }

    /// Protects running tasks from stale calls without losing previously accepted questions.
    /// Fails if parking ignores the latest override or disabling help affects another task.
    @Test func disablingHelpOnlyBlocksNewRequestsOnThatTask() async throws {
        let store = TaskStore()
        let first = await store.addTask(title: "First", description: "Review")
        let second = await store.addTask(title: "Second", description: "Review")
        for task in [first, second] {
            await store.driveStatus(id: task.id, to: .running)
        }
        let name = RequestHelpTool().name
        await store.setUserToolOverride(id: first.id, tool: name, enabled: false)
        #expect(await store.requestHelp(id: first.id, request: "Stale") == false)
        let running = try #require(await store.task(id: first.id))
        #expect(running.status == .running)
        #expect(running.helpRequest == nil)
        #expect(await store.requestHelp(id: second.id, request: "Pending"))
        await store.setUserToolOverride(id: second.id, tool: name, enabled: false)
        let parked = try #require(await store.task(id: second.id))
        #expect(parked.status == .awaitingHelp)
        #expect(parked.helpRequest == "Pending")
        await store.setUserToolOverride(id: first.id, tool: name, enabled: nil)
        #expect(await store.requestHelp(id: first.id, request: "Restored"))
    }
}
