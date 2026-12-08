import Testing
import Foundation
@testable import AgentSmithKit

/// Regression: a task parked on a help request, persisted, and restored after an app relaunch showed
/// only a question-mark badge, no controls, and an elapsed clock still counting up from `startedAt`.
/// The UI now keys its clock on `showsLiveElapsed` and its Stop control on `userStoppable`; these
/// pin the model facts that UI relies on, for the restored-after-relaunch case specifically.
@Suite("Restored awaiting-help task")
struct RestoredAwaitingHelpTests {

    /// Builds a help-parked task the way a real run does, then restores it into a FRESH store — the
    /// relaunch path (`TaskStore.restore`, which drops the dead worker's assignee ID).
    private static func restoredHelpPark() async throws -> (TaskStore, UUID) {
        let original = TaskStore()
        let task = await original.addTask(title: "Harden Screen Sharing", description: "...")
        #expect(await original.driveStatus(id: task.id, to: .running))
        #expect(await original.requestHelp(id: task.id, request: "Need Drew to be idle for 10 minutes."))
        await original.assignAgent(taskID: task.id, agentID: UUID())
        let persisted = try #require(await original.task(id: task.id))

        let relaunched = TaskStore()
        await relaunched.restore([persisted])
        return (relaunched, task.id)
    }

    @Test("restore keeps the help park intact — nothing silently changes its state")
    func restoreDoesNotMutateHelpPark() async throws {
        let (store, id) = try await Self.restoredHelpPark()
        let restored = try #require(await store.task(id: id))
        #expect(restored.status == .awaitingHelp)
        #expect(restored.helpRequest == "Need Drew to be idle for 10 minutes.")
        #expect(restored.assigneeIDs.isEmpty, "the previous process's worker is gone after a relaunch")
        #expect(restored.startedAt != nil)
    }

    @Test("a parked task's row must not show a ticking elapsed clock; live work still does")
    func liveElapsedOnlyForLiveWork() {
        for status in [AgentTask.Status.starting, .running, .validating] {
            #expect(status.showsLiveElapsed, "\(status) is live work and keeps its ticking clock")
        }
        for status in [AgentTask.Status.awaitingHelp, .paused, .awaitingReview] {
            #expect(status.isInProgress, "\(status) still uses the in-flight row layout")
            #expect(status.showsLiveElapsed == false, "\(status) is parked — its clock must not tick")
        }
    }

    @Test("Stop is offered for running, validating and awaiting-help tasks — and nothing else new")
    func userStoppableSet() {
        #expect(AgentTask.Status.userStoppable == [.running, .validating, .awaitingHelp])
        #expect(TaskTransitionCause.userStopped.permits(from: .awaitingHelp, to: .interrupted))
        #expect(TaskTransitionCause.userStopped.permits(from: .running, to: .interrupted))
        #expect(TaskTransitionCause.userStopped.permits(from: .validating, to: .interrupted))
        #expect(TaskTransitionCause.userStopped.permits(from: .paused, to: .interrupted) == false)
        #expect(TaskTransitionCause.userStopped.permits(from: .awaitingReview, to: .interrupted) == false)
    }

    @Test("the user's explicit Stop on a restored help park interrupts it and withdraws the request")
    func explicitStopRecoversRestoredHelpPark() async throws {
        let (store, id) = try await Self.restoredHelpPark()
        // Exactly the call AppViewModel.stopTask makes.
        let stopped = await store.updateStatus(
            id: id, to: .interrupted, ifCurrentlyIn: AgentTask.Status.userStoppable, cause: .userStopped)
        #expect(stopped)
        let after = try #require(await store.task(id: id))
        #expect(after.status == .interrupted)
        #expect(after.status.isRunnable, "the user can Resume it later from the task list")
        #expect(after.helpRequest == nil, "a stopped task is no longer awaiting an answer")
    }

    @Test("answering via provide_help still resumes a restored help park (Smith's path is unchanged)")
    func helpProvidedStillPermitted() async throws {
        let (store, id) = try await Self.restoredHelpPark()
        #expect(TaskTransitionCause.helpProvided.permits(from: .awaitingHelp, to: .running))
        await store.clearHelpRequest(id: id)
        #expect(await store.updateStatus(id: id, status: .running, cause: .helpProvided))
        #expect(await store.task(id: id)?.status == .running)
    }
}
