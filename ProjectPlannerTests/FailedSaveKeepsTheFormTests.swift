import XCTest
@testable import Project_Planner

/// Owner, 26 Dec, point 1: a new task, a new client or a completed task that was not saved keeps its form open with the
/// reason, is on no list of this phone, and nobody is told. The stores here have no server, so every save fails.
@MainActor
final class FailedSaveKeepsTheFormTests: XCTestCase {
    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("Project Planner/\(path)"), encoding: .utf8)
    }

    func testANewTaskThatWasNotSavedIsSaidAndLeavesTheList() async {
        let store = ProjectTaskStore()
        let new = ProjectTask(projectId: UUID(), title: "TEST-Fit board", createdBy: "TEST-Ann")
        do {
            try await store.addTask(new)
            XCTFail("a task that was not saved is said")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Couldn't save the task. Try again.")
        }
        XCTAssertTrue(store.tasks.isEmpty)
    }

    /// The form tells the people on the task only after the save, which now throws when it failed.
    func testTheNewTaskFormTellsNobodyBeforeTheSave() throws {
        let screen = try source("Views/ProjectDetailView.swift")
        let save = try XCTUnwrap(screen.range(of: "try await taskStore.addTask(task)"))
        let notice = try XCTUnwrap(screen.range(of: "notificationService.notifyTaskCreated("))
        XCTAssertLessThan(save.lowerBound, notice.lowerBound)
    }

    func testANewClientThatWasNotSavedIsSaidAndLeavesTheList() async {
        let store = ProjectStore()
        store.clients = []
        let refusal = await store.addClient(Client(name: "TEST-Acme"))
        XCTAssertEqual(refusal, "Not saved: your company has not loaded yet. Please try again.")
        XCTAssertTrue(store.clients.isEmpty)
    }

    /// The form that opened New Client gets the client after a good save only, and a second press makes no second client.
    func testTheNewClientFormHandsOverTheClientOnlyOnceItIsSaved() throws {
        let screen = try source("Views/CreateClientView.swift")
        let create = String(try XCTUnwrap(AddUserSavedDataGuardTests.declaration(startingAt: "private func createClient() {", in: screen)))
        let refused = String(try XCTUnwrap(AddUserSavedDataGuardTests.declaration(startingAt: "if let refusal {", in: create)))
        XCTAssertTrue(refused.contains("saveRefusal = refusal"))
        XCTAssertFalse(refused.contains("onCreated"))
        XCTAssertEqual(create.components(separatedBy: "onCreated?(newClient)").count, 2)
        XCTAssertTrue(create.contains("id: newClientId,"))
    }

    /// The list a task was opened from keeps it until it is saved as completed, or the complete step would go with it.
    func testTheListKeepsATaskWhoseCompletionWasNotSaved() async {
        let store = ProjectTaskStore()
        let org = "TEST-ORG-\(UUID().uuidString)"
        defer {
            for key in UserDefaults.standard.dictionaryRepresentation().keys where key.contains(org) {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        let task = ProjectTask(projectId: UUID(), title: "TEST-Fit board", createdBy: "TEST-Ann")
        store.applyLoadedTasks([task], keepsLocal: true, organizationId: org)
        let revision = store.revision
        var completed = task
        completed.status = .completed
        let saved = await store.updateTaskReportingError(completed, opened: task, listWaits: true)
        XCTAssertFalse(saved)
        XCTAssertNotNil(store.lastWriteError)
        XCTAssertEqual(store.tasks, [task])
        XCTAssertEqual(store.revision, revision, "never shown as completed, not even for a moment")
    }

    /// After the refusal the step shows the task as it is now: the line somebody added is there to tick, and this
    /// person's own ticks and notes stay.
    func testTheCompleteStepTakesTheTaskAsItIsNow() throws {
        let first = ProjectTaskItem(id: UUID(), title: "TEST-Isolate", description: nil)
        let added = ProjectTaskItem(id: UUID(), title: "TEST-Label the board", description: nil)
        var opened = ProjectTask(projectId: UUID(), title: "TEST-Fit board", createdBy: "TEST-Ann")
        opened.items = [first]
        var now = opened
        now.items = [first, added]
        now.completionImages = ["https://example.com/theirs.jpg"]
        var form = opened
        form.completedItemIds = [first.id]
        form.completionNotes = "TEST-All tested"

        let merged = try XCTUnwrap(FirebaseBackend.projectTask(form, openedAs: opened, over: now))
        XCTAssertEqual(merged.items.map(\.id), [first.id, added.id])
        XCTAssertEqual(merged.completedItemIds, [first.id])
        XCTAssertEqual(merged.completionNotes, "TEST-All tested")
        XCTAssertEqual(merged.completionImages, ["https://example.com/theirs.jpg"])
        XCTAssertFalse(TaskRulebook.completeStep(items: merged.items, completedItemIds: merged.completedItemIds).completeEnabled)
        XCTAssertTrue(TaskRulebook.completeStep(items: merged.items, completedItemIds: [first.id, added.id]).completeEnabled)
    }

    func testTheCompleteStepClosesOnlyAfterAGoodSaveAndSendsNoPhotoTwice() throws {
        let screen = try source("Views/ProjectDetailView.swift")
        let step = try XCTUnwrap(screen.range(of: "struct TaskCompletionPopupView: View {"))
        let save = String(try XCTUnwrap(AddUserSavedDataGuardTests.declaration(startingAt: "private func save(complete: Bool) {", in: String(screen[step.lowerBound...]))))
        let refused = String(try XCTUnwrap(AddUserSavedDataGuardTests.declaration(startingAt: "if let refusal {", in: save)))
        XCTAssertTrue(refused.contains("validationMessage = refusal"))
        XCTAssertTrue(refused.contains("takeTaskAsItIsNow()"))
        XCTAssertFalse(refused.contains("isPresented = false"))
        XCTAssertTrue(save.contains("if uploadedImages[captured.id] == nil {"))
        XCTAssertTrue(save.contains("if uploadedFiles[file] == nil {"))
    }
}
