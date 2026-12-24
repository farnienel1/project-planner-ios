import XCTest
@testable import Project_Planner

/// RULEBOOK §1 `editOfMissingDocumentIsRefused` for tasks: an edit (Complete, Start, Reopen, Save progress, Edit) of a
/// task deleted on another device never brings it back; a new task is still created.
@MainActor
final class TaskDeletedElsewhereTests: XCTestCase {
    private func task(_ title: String = "TEST-Fit board") -> ProjectTask {
        ProjectTask(projectId: UUID(), title: title, createdBy: "TEST-Ann")
    }

    func testAnEditOfATaskIsNeverACreate() {
        let store = ProjectTaskStore()
        XCTAssertEqual(store.saveMode(for: UUID()), .update)
        XCTAssertEqual(RecordWritePlan.action(mode: store.saveMode(for: UUID()), documentExists: false), .refuseDeletedElsewhere)
    }

    /// No organisation here, so the first save fails: the task is still new, and saving it again creates it.
    func testANewTaskThatHasNotReachedTheServerIsStillCreated() async throws {
        let store = ProjectTaskStore()
        let new = task()
        try await store.addTask(new)
        XCTAssertEqual(store.saveMode(for: new.id), .create)
        XCTAssertEqual(RecordWritePlan.action(mode: store.saveMode(for: new.id), documentExists: false), .create)
        store.discardInMemoryForOrganizationSwitch()
        XCTAssertEqual(store.saveMode(for: new.id), .update)
    }

    func testAnEditOfATaskTheListAlreadyDroppedSaysSo() async {
        let store = ProjectTaskStore()
        let saved = await store.updateTaskReportingError(task())
        XCTAssertFalse(saved)
        XCTAssertEqual(store.lastWriteError, RecordDeletedElsewhereError.message)
        XCTAssertTrue(store.tasks.isEmpty)
    }

    func testTheRefusalIsShownInItsOwnWords() {
        let refused = RecordDeletedElsewhereError(collection: "tasks", documentId: "TEST")
        XCTAssertEqual(ProjectTaskStore.writeErrorText(refused, deleting: false), "This was deleted on another device.")
        // Deleted between the read and the write: Firestore answers not-found.
        let notFound = NSError(domain: "FIRFirestoreErrorDomain", code: 5)
        XCTAssertEqual(ProjectTaskStore.writeErrorText(notFound, deleting: false), "This was deleted on another device.")
        // Every other refusal reads as before.
        let offline = NSError(domain: "FIRFirestoreErrorDomain", code: 14)
        XCTAssertEqual(
            ProjectTaskStore.writeErrorText(offline, deleting: false),
            TaskRulebook.copy("errors", "saveFailed", fallback: "The task wasn't saved. Check your connection and try again.")
        )
        XCTAssertEqual(
            ProjectTaskStore.writeErrorText(notFound, deleting: true),
            "Couldn't delete the task. Check your connection and try again."
        )
    }

    /// The save itself: the missing document is refused before anything is written.
    func testTheSaveRefusesAMissingDocument() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let backend = try String(contentsOf: root.appendingPathComponent("Project Planner/FirebaseBackend.swift"), encoding: .utf8)
        let from = try XCTUnwrap(backend.range(of: "func saveProjectTask("))
        let to = try XCTUnwrap(backend.range(of: "func deleteProjectTask(", range: from.upperBound..<backend.endIndex))
        let save = String(backend[from.lowerBound..<to.lowerBound])
        XCTAssertTrue(save.contains("RecordWritePlan.action(mode: mode, documentExists: stored != nil)"))
        XCTAssertTrue(save.contains("throw RecordDeletedElsewhereError("))
    }
}
