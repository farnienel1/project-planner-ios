import XCTest
@testable import Project_Planner

/// RULEBOOK §1 `editOfMissingDocumentIsRefused` for tasks: an edit (Complete, Start, Reopen, Save progress, Edit) of a
/// task the server held and somebody then deleted never brings it back. A new task whose first save failed is not such a
/// task: it stays on this phone, also after the app is reopened or the company switched, until a save creates it.
@MainActor
final class TaskDeletedElsewhereTests: XCTestCase {
    private var org = ""

    override func setUp() async throws {
        org = "TEST-ORG-\(UUID().uuidString)"
    }

    override func tearDown() async throws {
        for key in UserDefaults.standard.dictionaryRepresentation().keys where key.contains(org) {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    private func task(_ title: String = "TEST-Fit board") -> ProjectTask {
        ProjectTask(projectId: UUID(), title: title, createdBy: "TEST-Ann")
    }

    /// What saving `task` does when the server has no such document.
    private func saveWhenMissing(_ task: ProjectTask, _ store: ProjectTaskStore) -> RecordWriteAction {
        RecordWritePlan.action(mode: store.saveMode(for: task.id, organizationId: org), documentExists: false)
    }

    /// What `addTask` leaves on the phone when the app closes before the first save is answered.
    private func firstSaveFails(_ task: ProjectTask) {
        OfflineTaskLocalStore.shared.addUnconfirmedNewTask(task, organizationId: org)
        OfflineTaskLocalStore.shared.upsert(task, organizationId: org)
    }

    func testAConfirmedTaskDeletedElsewhereIsRefused() {
        let store = ProjectTaskStore()
        let held = task()
        store.applyLoadedTasks([held], keepsLocal: true, organizationId: org)
        XCTAssertEqual(saveWhenMissing(held, store), .refuseDeletedElsewhere)
        // The same after the app is reopened, before the server has answered.
        XCTAssertEqual(saveWhenMissing(held, ProjectTaskStore()), .refuseDeletedElsewhere)
        // The live list hears of the deletion: it leaves this phone and is not kept as a new task.
        store.applyLiveTasks([], rowCount: 0, fromCache: false, organizationId: org)
        XCTAssertTrue(store.tasks.isEmpty)
        XCTAssertEqual(saveWhenMissing(held, store), .refuseDeletedElsewhere)
    }

    func testANewTaskWhoseFirstSaveFailedIsCreatedAfterReopening() {
        let other = task("TEST-Other")
        ProjectTaskStore().applyLoadedTasks([other], keepsLocal: true, organizationId: org)
        let new = task()
        firstSaveFails(new)

        let reopened = ProjectTaskStore()
        reopened.applyLoadedTasks([other], keepsLocal: true, organizationId: org)
        XCTAssertEqual(Set(reopened.tasks.map(\.id)), [other.id, new.id])
        XCTAssertEqual(saveWhenMissing(new, reopened), .create)
        XCTAssertEqual(saveWhenMissing(other, reopened), .refuseDeletedElsewhere)
    }

    func testANewTaskWhoseFirstSaveFailedIsCreatedAfterACompanySwitch() {
        let store = ProjectTaskStore()
        store.applyLoadedTasks([], keepsLocal: true, organizationId: org)
        let new = task()
        firstSaveFails(new)
        store.discardInMemoryForOrganizationSwitch()
        let otherCompany = org + "-B"
        store.applyLoadedTasks([task("TEST-B")], keepsLocal: false, organizationId: otherCompany)
        XCTAssertFalse(store.tasks.contains { $0.id == new.id }, "never shown in another company")
        store.discardInMemoryForOrganizationSwitch()
        store.applyLoadedTasks([], keepsLocal: false, organizationId: org)
        XCTAssertEqual(store.tasks.map(\.id), [new.id])
        XCTAssertEqual(saveWhenMissing(new, store), .create)
    }

    /// Other tasks changing on the server never drops it; the server's own copy of it ends the wait.
    func testANewTaskSurvivesServerSnapshotsUntilTheServerHoldsIt() {
        let store = ProjectTaskStore()
        let new = task()
        firstSaveFails(new)
        let other = task("TEST-Other")
        store.applyLiveTasks([other], rowCount: 1, fromCache: false, organizationId: org)
        store.applyLiveTasks([], rowCount: 0, fromCache: false, organizationId: org)
        XCTAssertEqual(store.tasks.map(\.id), [new.id])
        XCTAssertEqual(saveWhenMissing(new, store), .create)

        store.applyLiveTasks([new], rowCount: 1, fromCache: false, organizationId: org)
        XCTAssertEqual(store.tasks.map(\.id), [new.id])
        XCTAssertEqual(saveWhenMissing(new, store), .refuseDeletedElsewhere)
        store.applyLiveTasks([], rowCount: 0, fromCache: false, organizationId: org)
        XCTAssertTrue(store.tasks.isEmpty)
    }

    /// A list an older build kept may hold a task that was never saved: it is created, as before, until it is known.
    func testAListKeptByAnOlderBuildIsNotRefused() {
        let old = task(), held = task("TEST-Held")
        OfflineTaskLocalStore.shared.save([old, held], organizationId: org)
        XCTAssertEqual(saveWhenMissing(old, ProjectTaskStore()), .create)
        let store = ProjectTaskStore()
        store.applyLiveTasks([held], rowCount: 1, fromCache: true, organizationId: org)
        XCTAssertEqual(saveWhenMissing(old, store), .create)
        store.applyLiveTasks([held], rowCount: 1, fromCache: false, organizationId: org)
        XCTAssertEqual(saveWhenMissing(held, store), .refuseDeletedElsewhere)
    }

    /// Another account on this phone is not shown it, though the kept list still holds it: only its maker may create it.
    func testAnotherAccountsNewTaskIsNotShown() {
        var theirs = task()
        theirs.createdByUserId = "TEST-SOMEONE-ELSE"
        firstSaveFails(theirs)
        let store = ProjectTaskStore()
        store.applyLiveTasks(OfflineTaskLocalStore.shared.load(organizationId: org), rowCount: 1, fromCache: true, organizationId: org)
        XCTAssertTrue(store.tasks.isEmpty)
        store.applyLoadedTasks([], keepsLocal: true, organizationId: org)
        store.applyLiveTasks([], rowCount: 0, fromCache: false, organizationId: org)
        XCTAssertTrue(store.tasks.isEmpty)
        XCTAssertEqual(OfflineTaskLocalStore.shared.unconfirmedNewTasks(organizationId: org).map(\.id), [theirs.id])
        // Once the server holds it, everyone sees it.
        store.applyLoadedTasks([theirs], keepsLocal: true, organizationId: org)
        XCTAssertEqual(store.tasks.map(\.id), [theirs.id])
    }

    /// Deleted before the server has answered (offline it may not answer at all): a refresh or a restart never finds it.
    func testADeletedNewTaskIsForgottenBeforeTheServerAnswers() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: root.appendingPathComponent("Project Planner/Core/ProjectTaskStore.swift"), encoding: .utf8)
        let from = try XCTUnwrap(text.range(of: "func deleteTaskReportingError("))
        let forget = try XCTUnwrap(text.range(of: "forgetUnconfirmedNewTasks([task.id]", range: from.upperBound..<text.endIndex))
        let send = try XCTUnwrap(text.range(of: "try await firebaseBackend.deleteProjectTask(", range: from.upperBound..<text.endIndex))
        XCTAssertLessThan(forget.lowerBound, send.lowerBound)

        let new = task()
        firstSaveFails(new)
        OfflineTaskLocalStore.shared.forgetUnconfirmedNewTasks([new.id], organizationId: org)
        OfflineTaskLocalStore.shared.remove(taskId: new.id, organizationId: org)
        let store = ProjectTaskStore()
        store.applyLoadedTasks([], keepsLocal: true, organizationId: org)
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
