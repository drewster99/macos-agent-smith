import Foundation
import Testing
import SemanticSearch
@testable import AgentSmithKit

/// Smith hears about tasks the user created from the New Task sheet, and about tasks that failed
/// because their worker ended itself (plan `MemoryRetrievalVisibilityAndTaskNotices.md`, Phase 4).
@Suite("Smith notices: user-created tasks and self-terminated workers")
struct SmithTaskNoticeTests {

    // MARK: - User-created task notice

    private func makeRuntime(autoAdvance: Bool) throws -> OrchestrationRuntime {
        let tmpRoot = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("agent-smith-smith-task-notice-tests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
        let configuration = ModelConfiguration(name: "test", providerID: "test", modelID: "test-model")
        return OrchestrationRuntime(
            providers: [
                .smith: MockLLMProvider(responses: [LLMResponse(text: "Standing by.")]),
                .securityAgent: MockLLMProvider(responses: [LLMResponse(text: "SAFE")]),
                .brown: StillThinkingLLMProvider()
            ],
            configurations: [.smith: configuration, .securityAgent: configuration, .brown: configuration],
            providerAPITypes: [:],
            agentTuning: [:],
            semanticSearchEngine: SemanticSearchEngine(),
            usageStore: UsageStore(persistence: PersistenceManager(testingRoot: tmpRoot)),
            autoAdvanceEnabled: autoAdvance,
            autoRunInterruptedTasks: false,
            memoryStore: nil
        )
    }

    /// A runtime with Smith running and auto-run set as given.
    private func startedRuntime(autoAdvance: Bool) async throws -> (OrchestrationRuntime, TaskStore) {
        let runtime = try makeRuntime(autoAdvance: autoAdvance)
        await runtime.setOrchestrationSettings(OrchestrationSettings.builtIn.applying(
            OrchestrationSettingsOverride(autoRunNextTask: autoAdvance, scopeToolSetOnTaskStart: false)))
        let store = await runtime.taskStore
        await store.setSessionID(UUID())
        await runtime.start()
        return (runtime, store)
    }

    private func createdNotices(_ runtime: OrchestrationRuntime, taskID: UUID) async -> [ChannelMessage] {
        await runtime.channel.allMessages().filter { $0.kind == .userTaskAction && $0.taskID == taskID }
    }

    @Test("a created task posts exactly one .created notice, addressed to Smith, describing the stored task")
    func createdTaskNotifiesSmith() async throws {
        let (runtime, store) = try await startedRuntime(autoAdvance: false)
        let task = await store.addTask(title: "Write the report", description: "d")
        let smithID = try #require(await runtime.agentIDForRole(.smith))

        #expect(await runtime.notifySmithOfUserCreatedTask(taskID: task.id))

        let notices = await createdNotices(runtime, taskID: task.id)
        #expect(notices.count == 1)
        let notice = try #require(notices.first)
        #expect(notice.userTaskAction == .created)
        #expect(notice.recipientID == smithID)
        #expect(notice.recipient == .agent(.smith))
        #expect(notice.sender == .system, "app-composed text is never put in the user's name")
        #expect(notice.content.contains("\"Write the report\""))
        #expect(notice.content.contains(task.id.uuidString))
        #expect(notice.content.contains("Do not create a duplicate"))
        #expect(OrchestrationRuntime.smithAcceptsMessage(notice))
        #expect(AgentActor.autoContextTriggerMessage(in: [notice]) == nil, "an app notice is not a user message")
        await runtime.stopAll()
    }

    @Test("no notice is posted when no Smith is running")
    func noSmithNoNotice() async throws {
        let runtime = try makeRuntime(autoAdvance: true)
        let store = await runtime.taskStore
        let task = await store.addTask(title: "t", description: "d")

        #expect(await runtime.notifySmithOfUserCreatedTask(taskID: task.id) == false)
        #expect(await createdNotices(runtime, taskID: task.id).isEmpty)
    }

    @Test("a template created from the sheet gets no notice")
    func templateGetsNoNotice() async throws {
        let (runtime, store) = try await startedRuntime(autoAdvance: true)
        // No library is wired, so the template stays in this session's store and the notice's own
        // template rule is what decides.
        let template = await store.addTask(title: "Weekly audit", description: "d", isTemplate: true)
        #expect(await store.task(id: template.id) != nil)

        #expect(await runtime.notifySmithOfUserCreatedTask(taskID: template.id) == false)
        #expect(await createdNotices(runtime, taskID: template.id).isEmpty)
        #expect(OrchestrationRuntime.userCreatedTaskNotice(for: template, autoRunEnabled: true) == nil)
        await runtime.stopAll()
    }

    @Test("a task gone from the active list by the time of the notice gets none")
    func departedTaskGetsNoNotice() async throws {
        let (runtime, store) = try await startedRuntime(autoAdvance: false)
        let task = await store.addTask(title: "t", description: "d")
        #expect(await store.softDelete(id: task.id))

        #expect(await runtime.notifySmithOfUserCreatedTask(taskID: task.id) == false)
        #expect(await createdNotices(runtime, taskID: task.id).isEmpty)
        await runtime.stopAll()
    }

    @Test("a pending task is never promised an immediate start; auto-run off says nothing starts it")
    func pendingWording() throws {
        let task = AgentTask(title: "t", description: "d", status: .pending)
        let on = try #require(OrchestrationRuntime.userCreatedTaskNotice(for: task, autoRunEnabled: true))
        #expect(on.contains("creating it did not start it"))
        #expect(on.contains("Auto-run is on"))
        #expect(on.contains("worker slot frees"))
        let off = try #require(OrchestrationRuntime.userCreatedTaskNotice(for: task, autoRunEnabled: false))
        #expect(off.contains("Auto-run is off, so nothing starts it on its own"))
        #expect(!off.contains("starts on its own the next time"))
    }

    @Test("a task auto-run already picked up is described by its stored status, not as pending")
    func startedTaskWording() throws {
        let task = AgentTask(title: "t", description: "d", status: .running)
        let text = try #require(OrchestrationRuntime.userCreatedTaskNotice(for: task, autoRunEnabled: true))
        #expect(text.contains("Its status is now Running."))
        #expect(!text.contains("pending"))
    }

    @Test("the notice reads the store, so a status change after creation is what Smith is told")
    func noticeFollowsStoredStatus() async throws {
        let (runtime, store) = try await startedRuntime(autoAdvance: true)
        let task = await store.addTask(title: "t", description: "d")
        #expect(await store.driveStatus(id: task.id, to: .paused))

        #expect(await runtime.notifySmithOfUserCreatedTask(taskID: task.id))
        let notice = try #require(await createdNotices(runtime, taskID: task.id).first)
        #expect(notice.content.contains("Its status is now Paused."))
        await runtime.stopAll()
    }

    @Test("a .created notice offers no inline transcript control")
    func createdIsNotResumable() {
        // The transcript's control is chosen in the app target; the package-side contract is that
        // the notice carries the typed action and is admitted to the conversation pane.
        let notice = ChannelMessage(
            sender: .system,
            recipientID: UUID(),
            recipient: .agent(.smith),
            content: "created",
            metadata: ["messageKind": .kind(.userTaskAction), "userTaskAction": .userTaskAction(.created)],
            taskID: UUID()
        )
        #expect(notice.userTaskAction == .created)
        #expect(TranscriptFilter(taskScope: .orchestration).matches(notice))
    }

    // MARK: - Worker ended itself

    private func selfTerminated(_ task: AgentTask) -> TaskStatusTransition {
        TaskStatusTransition(taskID: task.id, statusRevision: 2, from: .running, to: .failed, at: Date(), cause: .workerSelfTerminated)
    }

    @Test("the self-termination transition is running → failed only")
    func selfTerminationIsAFailure() {
        let cause = TaskTransitionCause.workerSelfTerminated
        #expect(cause.permits(from: .running, to: .failed))
        #expect(!cause.permits(from: .running, to: .interrupted))
        #expect(!cause.permits(from: .running, to: .paused))
    }

    @Test("Smith is told a top-level task FAILED because its worker ended itself")
    func smithNoteForSelfTermination() throws {
        let task = AgentTask(title: "Ship it", description: "d", status: .failed)
        let note = try #require(SmithTaskBriefing.note(for: selfTerminated(task), task: task))
        #expect(note.hasPrefix("[System: Task \"Ship it\" (ID: \(task.id.uuidString)) FAILED"))
        #expect(note.contains("worker ended itself"))
        #expect(note.contains("Tell the user briefly"))
        #expect(note.contains("last updates"))
        #expect(note.contains("`run_task` resets a failed task"))
    }

    @Test("a top-level task whose worker ended itself records Smith's note in the failing write")
    func storeRecordsSmithNote() async throws {
        let store = TaskStore()
        let task = await store.addTask(title: "Top", description: "d")
        #expect(await store.driveStatus(id: task.id, to: .running))
        #expect(await store.updateStatus(id: task.id, ifCurrentlyEquals: .running, to: .failed, cause: .workerSelfTerminated))

        let records = try #require(await store.task(id: task.id)?.pendingEffects)
            .filter { $0.transition.cause == .workerSelfTerminated }
        #expect(records.count == 1)
        guard case .smithBriefing(let note)? = records.first?.effect else {
            Issue.record("expected Smith's briefing")
            return
        }
        #expect(note.contains("worker ended itself"))
    }

    @Test("for a coordinated child, the coordinator's note replaces Smith's")
    func coordinatorNoteReplacesSmith() async throws {
        #expect(CoordinatorTaskBriefing.replacesSmithBriefing(.workerSelfTerminated))

        let store = TaskStore()
        let coordinator = await store.addTask(title: "Coordinator", description: "d")
        #expect(await store.driveStatus(id: coordinator.id, to: .running))
        let creation = await store.addChildTask(
            coordinatorTaskID: coordinator.id, limit: 10, title: "Child", description: "d",
            descriptionAttachments: [], acceptanceCriteria: [], steps: [], requiredCapabilities: [],
            relevantContext: .none
        )
        guard case .created(let child) = creation else {
            Issue.record("child not created")
            return
        }
        #expect(await store.driveStatus(id: child.id, to: .running))
        #expect(await store.updateStatus(id: child.id, ifCurrentlyEquals: .running, to: .failed, cause: .workerSelfTerminated))

        let effects = try #require(await store.task(id: child.id)?.pendingEffects)
            .filter { $0.transition.cause == .workerSelfTerminated }
            .map(\.effect)
        #expect(!effects.contains { if case .smithBriefing = $0 { return true } else { return false } },
                "Smith must not be told twice")
        let coordinatorNote = effects.compactMap { effect -> String? in
            if case .coordinatorBriefing(let id, let note) = effect, id == coordinator.id { return note }
            return nil
        }
        #expect(coordinatorNote.count == 1)
        #expect(coordinatorNote.first?.contains("FAILED — its worker ended itself") == true)
    }

    @Test("the coordinator's failure note names self-termination only when that was the cause")
    func coordinatorFailureWording() throws {
        let child = AgentTask(title: "Child", description: "d", status: .failed, coordinatorTaskID: UUID())
        let selfEnded = try #require(CoordinatorTaskBriefing.note(for: selfTerminated(child), task: child))
        #expect(selfEnded.contains("FAILED — its worker ended itself"))
        let userFailed = TaskStatusTransition(taskID: child.id, statusRevision: 2, from: .running, to: .failed, at: Date(), cause: .userFailed)
        let other = try #require(CoordinatorTaskBriefing.note(for: userFailed, task: child))
        #expect(other.contains("FAILED."))
        #expect(!other.contains("ended itself"))
    }
}
