import XCTest
@testable import Project_Planner

/// A new project or small work the server did not take is not saved: the form gets the reason instead of closing, and
/// the job does not stand on this phone until the next answer of the server takes it away.
@MainActor
final class NewJobNotSavedTests: XCTestCase {
    private func job(smallWorks: Bool = false) -> Project {
        Project(
            jobNumber: "TEST-1", siteName: "TEST-site", siteAddress: "TEST-address", client: Client(name: "TEST-client"),
            startDate: Date(timeIntervalSince1970: 0), endDate: Date(timeIntervalSince1970: 0),
            jobType: smallWorks ? .smallWorks : .catA, manager: .na
        )
    }

    func testARefusedNewProjectIsTakenBackAndSaysWhy() async throws {
        let store = ProjectStore()
        store.workWriteTestSeam = { _, _ in "Not saved: TEST-reason" }
        let new = job()
        do {
            try await store.addProject(new)
            XCTFail("a project the server refused was taken as saved")
        } catch let error as RecordEditRefusedError {
            XCTAssertEqual(error.message, "Not saved: TEST-reason")
        }
        XCTAssertFalse(store.projects.contains { $0.id == new.id })
    }

    func testAStoredNewProjectStays() async throws {
        let store = ProjectStore()
        store.workWriteTestSeam = { _, _ in nil }
        let new = job()
        try await store.addProject(new)
        XCTAssertTrue(store.projects.contains { $0.id == new.id })
    }

    /// Create pressed again on the same open form: the same id, so one job.
    func testCreateAgainAfterARefusalMakesOneJob() async throws {
        let store = ProjectStore()
        var sent: [UUID] = []
        store.workWriteTestSeam = { work, _ in
            sent.append(work.id)
            return sent.count == 1 ? "Not saved: TEST-reason" : nil
        }
        let new = job()
        do {
            try await store.addProject(new)
            XCTFail("a project the server refused was taken as saved")
        } catch is RecordEditRefusedError {}
        try await store.addProject(new)
        try await store.addProject(new)
        XCTAssertEqual(sent, [new.id, new.id, new.id])
        XCTAssertEqual(store.projects.filter { $0.id == new.id }.count, 1)
    }

    func testBothFormsKeepOneIdWhileTheyAreOpen() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Project Planner/Views")
        for form in ["CreateProjectView.swift", "CreateSmallWorksView.swift"] {
            let text = try String(contentsOf: root.appendingPathComponent(form), encoding: .utf8)
            XCTAssertTrue(text.contains("@State private var newJobId = UUID()"), form)
            XCTAssertTrue(text.contains("id: newJobId,"), form)
        }
    }

    /// The company did not load (here: there is none at all): nothing was sent.
    func testANewJobWithoutTheCompanyIsNotTakenAsSaved() async throws {
        let store = ProjectStore()
        for smallWorks in [false, true] {
            let new = job(smallWorks: smallWorks)
            do {
                if smallWorks { try await store.addSmallWorks(new) } else { try await store.addProject(new) }
                XCTFail("smallWorks=\(smallWorks): taken as saved")
            } catch let error as RecordEditRefusedError {
                XCTAssertEqual(error.message, ProjectStore.companyNotLoadedMessage)
            }
            XCTAssertFalse(store.projects.contains { $0.id == new.id })
        }
    }
}
