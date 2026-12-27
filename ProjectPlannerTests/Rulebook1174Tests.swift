import FirebaseFirestore
import XCTest
@testable import Project_Planner

/// RULEBOOK 1.174.0: a person of another company is not changed from here (`homeCompanyEditRefusal`, §11), and two people
/// may edit one task (`taskEditFields`, §34). Wholesalers and sub contractors: `WholesalerSaveTests`,
/// `SubcontractorFirmSaveTests`. The rules are the packed script's; these lock what Swift passes and writes.
@MainActor
final class Rulebook1174Tests: XCTestCase {
    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("Project Planner/\(path)"), encoding: .utf8)
    }

    // MARK: §11 Somebody whose account is another company's

    private func refusal(
        home: String?, _ fields: [String], firstName: String = "Sam", privatePay: Bool = true, isSelf: Bool = false
    ) -> String? {
        CanonicalBusinessEngine.homeCompanyEditRefusal(
            organizationId: "TEST-B", homeOrganizationId: home, changedFields: fields, firstName: firstName,
            privatePay: privatePay, isSelf: isSelf
        )
    }

    func testAnotherCompanysPersonIsChangedInTheirOwnCompany() {
        XCTAssertEqual(refusal(home: "TEST-A", ["materials"]), "Change this in Sam's own company.")
        XCTAssertEqual(refusal(home: "TEST-A", ["employmentStartDate"], firstName: ""), "Change this in this person's own company.")
        XCTAssertNil(refusal(home: "test-b", ["materials"]), "their own company is open")
        XCTAssertNil(refusal(home: nil, ["materials"]), "no company on their account")
        XCTAssertNil(refusal(home: "TEST-A", []), "nothing was changed")
    }

    /// RULEBOOK 1.179.0: the script needs the open company's `privatePay`. Without it, pay was refused also where it is on.
    func testPrivatePayAndOwnProfileReachTheRule() throws {
        XCTAssertNil(refusal(home: "TEST-A", ["dayRate"], privatePay: true), "pay is this company's own")
        XCTAssertEqual(refusal(home: "TEST-A", ["dayRate"], privatePay: false), "Change this in Sam's own company.")
        XCTAssertEqual(refusal(home: "TEST-A", ["mobileNumber"]), "Change this in Sam's own company.")
        XCTAssertNil(refusal(home: "TEST-A", ["mobileNumber"], isSelf: true), "their own number, in any company")
        let store = try source("Core/UserStore.swift")
        XCTAssertTrue(store.contains("privatePay: SecuritySwitchContext.privatePay,\n                     isSelf: user.id == currentUser?.id"))
    }

    func testOnlyTheTogglesThatChangedAreAskedAbout() {
        let stored = UserPermissions(operativeMode: true)
        var next = stored
        XCTAssertEqual(UserPermissionsDraftMerge.changedFields(from: stored, to: next), [])
        next.materials = true
        next.siteAudit = false
        XCTAssertEqual(UserPermissionsDraftMerge.changedFields(from: stored, to: next), ["materials", "siteAudit"])
    }

    /// Every save of an account field asks before it writes; before, another company's admin changed the account itself.
    func testEverySaveAsksBeforeItWrites() throws {
        let store = try source("Core/UserStore.swift")
        for marker in [
            "func updateUserPermissions(",
            "func updateUserAnnualLeaveEntitlement(",
            "func updateUserEmploymentStartDate(userId: String,",
            "func updateUserAnnualLeaveEnabled(userId: String,",
            "func updateUserStaffTrade(for user: AppUser,",
        ] {
            let save = try XCTUnwrap(AddUserSavedDataGuardTests.declaration(startingAt: marker, in: store), marker)
            let asked = try XCTUnwrap(save.range(of: "otherCompanyEditRefusal("), marker)
            let firstWrite = save.range(of: "try await firebaseBackend")?.lowerBound ?? save.endIndex
            XCTAssertLessThan(asked.lowerBound, firstWrite, marker)
        }
        let editor = try source("Views/ManageUsersView.swift")
        let save = try XCTUnwrap(AddUserSavedDataGuardTests.declaration(startingAt: "private func runPersistUserEdits(", in: editor))
        let asked = try XCTUnwrap(save.range(of: "userStore.otherCompanyEditRefusal("))
        let firstSave = try XCTUnwrap(save.range(of: "await userStore.updateUserPermissions("))
        XCTAssertLessThan(asked.lowerBound, firstSave.lowerBound, "a refused save writes nothing")
        XCTAssertTrue(save.contains("saveErrorMessage = refusal"))
    }

    // MARK: §34 Two people with one task

    private let made = Timestamp(seconds: 1_700_000_000, nanoseconds: 0)
    private let taskId = "5F0C3B0A-0000-4000-8000-000000000001"
    private let itemId = "5F0C3B0A-0000-4000-8000-0000000000A1"

    private var document: [String: Any] {
        [
            "id": taskId, "projectId": "5F0C3B0A-0000-4000-8000-0000000000B1", "title": "TEST-Fit board",
            "createdBy": "TEST-Ann", "status": "In Progress", "priority": "Normal",
            "completionImages": ["https://example.test/before.jpg"],
            "items": [["id": itemId, "title": "TEST-Board"] as [String: Any]],
            "createdAt": made, "updatedAt": made, "organizationId": "TEST-ORG",
        ]
    }

    private func task(_ data: [String: Any]) throws -> ProjectTask {
        try XCTUnwrap(FirebaseBackend.projectTask(documentId: taskId, data: data))
    }

    /// The task as stored after `mine`, opened as `opened`, is saved over `stored`.
    private func saving(_ mine: ProjectTask, opened: ProjectTask, over stored: [String: Any]) throws -> (task: ProjectTask, fields: [String: Any]) {
        let before = try XCTUnwrap(FirebaseBackend.projectTaskFields(opened, organizationId: "TEST-ORG"))
        let next = try XCTUnwrap(FirebaseBackend.projectTaskFields(mine, organizationId: "TEST-ORG"))
        let edit = try XCTUnwrap(CanonicalBusinessEngine.taskEditFields(stored: stored, opened: before, next: next))
        XCTAssertNil(edit.message, "only a replaced PDF has something to say")
        let task = try XCTUnwrap(FirebaseBackend.projectTask(documentId: taskId, stored: stored, edit: edit.fields))
        return (task, edit.fields)
    }

    /// Bob opens Complete; Ann adds a photo and renames the task; Bob completes it with his own photo. Before, Bob's save
    /// put back the title and the photos as his screen had opened them.
    func testBothPeoplesPhotosAndTheNewTitleAreKept() throws {
        let opened = try task(document)
        var stored = document
        stored["title"] = "TEST-Fit new board"
        stored["completionImages"] = ["https://example.test/before.jpg", "https://example.test/ann.jpg"]
        var mine = try XCTUnwrap(TaskRulebook.applyingStatus(.completed, to: opened, by: "TEST-Bob"))
        mine.completionImages.append("https://example.test/bob.jpg")
        let saved = try saving(mine, opened: opened, over: stored)
        XCTAssertNil(saved.fields["title"], "not changed by Bob, so not written")
        XCTAssertEqual(saved.task.title, "TEST-Fit new board")
        XCTAssertEqual(saved.task.completionImages, [
            "https://example.test/before.jpg", "https://example.test/ann.jpg", "https://example.test/bob.jpg",
        ])
        XCTAssertEqual(saved.task.status, .completed)
        XCTAssertEqual(saved.task.completedBy, "TEST-Bob")
    }

    /// RULEBOOK 1.190.0 §34: Ann adds a checklist line while Bob has Complete open. His completing is refused and says why.
    func testALineAddedMeanwhileIsNeverPassedOver() throws {
        let opened = try task(document)
        var stored = document
        stored["items"] = [
            ["id": itemId, "title": "TEST-Board"], ["id": "0B1C2D3E-0000-4000-8000-0000000000AA", "title": "TEST-Labels"],
        ] as [[String: Any]]
        var mine = try XCTUnwrap(TaskRulebook.applyingStatus(.completed, to: opened, by: "TEST-Bob"))
        mine.completedItemIds = mine.items.map(\.id)
        let before = try XCTUnwrap(FirebaseBackend.projectTaskFields(opened, organizationId: "TEST-ORG"))
        let next = try XCTUnwrap(FirebaseBackend.projectTaskFields(mine, organizationId: "TEST-ORG"))
        let refusal = try XCTUnwrap(CanonicalBusinessEngine.taskEditFields(stored: stored, opened: before, next: next)?.refusal)
        XCTAssertEqual(refusal, "The checklist changed while you had this task open. Tick what is left, then complete it.")
        XCTAssertEqual(ProjectTaskStore.writeErrorText(RecordEditRefusedError(message: refusal), deleting: false), refusal)
        XCTAssertNil(try XCTUnwrap(CanonicalBusinessEngine.taskEditFields(stored: document, opened: before, next: next)).refusal)
    }

    /// Ann completed it while Bob's Edit was open: his new title is saved and it stays completed by Ann.
    func testATaskCompletedMeanwhileStaysCompleted() throws {
        let opened = try task(document)
        var stored = document
        stored["status"] = "Completed"
        stored["completedBy"] = "TEST-Ann"
        stored["completedAt"] = made
        var mine = opened
        mine.title = "TEST-Fit two boards"
        let saved = try saving(mine, opened: opened, over: stored)
        XCTAssertEqual(saved.task.title, "TEST-Fit two boards")
        XCTAssertEqual(saved.task.status, .completed)
        XCTAssertEqual(saved.task.completedBy, "TEST-Ann")
        XCTAssertEqual(saved.task.completedAt, made.dateValue())
    }

    /// Nothing changed: nothing is written, and the screen shows the task as it is stored now.
    func testASaveWithNoChangeWritesNothing() throws {
        let opened = try task(document)
        var stored = document
        stored["title"] = "TEST-Fit new board"
        let saved = try saving(opened, opened: opened, over: stored)
        XCTAssertTrue(saved.fields.isEmpty)
        XCTAssertEqual(saved.task.title, "TEST-Fit new board")
        XCTAssertEqual(saved.task.updatedAt, made.dateValue())
    }

    /// The copy the screen opened with is kept while a colleague saves the task: the live copy would make their photo read
    /// as one this person took off.
    func testTheScreensKeepTheTaskAsTheyOpenedIt() throws {
        let project = try source("Views/ProjectDetailView.swift")
        XCTAssertTrue(project.contains("@State private var task: ProjectTask\n"), "Edit Task")
        XCTAssertTrue(project.contains("@State private var displayTask: ProjectTask\n"), "Complete")
        XCTAssertTrue(project.contains("updateTaskReportingError(updatedTask, opened: task)"))
        XCTAssertTrue(project.contains("updateTaskReportingError(updatedTask, opened: displayTask, listWaits: true)"))
        let detail = try source("Views/TasksDetailView.swift")
        XCTAssertFalse(detail.contains("applyingStatus(.completed, to: resolvedTask"), "Complete starts from the task its step opened")
        let backend = try source("FirebaseBackend.swift")
        XCTAssertTrue(backend.contains("CanonicalBusinessEngine.taskEditFields(stored: stored, opened: openedData, next: data)"))
    }

    /// The same for wholesalers: each way of saving one passes the wholesaler as it was opened or read.
    func testEveryWholesalerSavePassesWhatWasOpened() throws {
        for path in ["Views/WholesalersRevampViews.swift", "Views/WholesalersView.swift", "Views/EditWholesalerView.swift", "Views/MaterialsWhatsAppSheet.swift"] {
            let saves = try source(path).components(separatedBy: "firebaseBackend.saveWholesaler(").dropFirst()
            XCTAssertEqual(saves.count, 1, path)
            for save in saves { XCTAssertTrue(save.prefix(while: { $0 != ")" }).contains("opened: "), path) }
        }
    }
}
