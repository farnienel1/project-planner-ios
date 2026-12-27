import XCTest
@testable import Project_Planner

/// Owner list point 169: "New task" on the Tasks page. The jobs offered are the rulebook's (`newTaskJobs`); expected
/// values were checked in node against the packed script.
@MainActor
final class Point169NewTaskOnTasksPageTests: XCTestCase {
    private func job(_ number: String, _ site: String, kind: JobKind, isLive: Bool = true) -> Project {
        Project(
            jobNumber: number, siteName: site, addressLine1: "", townCity: "", postcode: "",
            client: Client(name: "TEST-Client"), startDate: Date(), endDate: Date(), jobType: .catA,
            manager: .na, isLive: isLive, sourceCollection: kind
        )
    }

    func testEveryLiveJobIsOfferedTheProjectsFirst() throws {
        let small = job("S9", "TEST-Mill Lane", kind: .smallWorks)
        let live = job("C1", "TEST-Station Rd", kind: .projects)
        let ended = job("C2", "TEST-Old Yard", kind: .projects, isLive: false)
        let offered = TaskViewingRulebook.newTaskJobs([small, ended, live])
        XCTAssertEqual(offered.map(\.label), ["Project · C1 TEST-Station Rd", "Small works · S9 TEST-Mill Lane"])
        XCTAssertEqual(offered.map(\.job.id), [live.id, small.id], "the task is saved on the job that was picked")
        XCTAssertEqual(Set(offered.map(\.id)).count, 2)
    }

    func testAJobIsAskedForOnlyFromTheTasksPage() throws {
        XCTAssertEqual(TaskRulebook.jobMissingMessage, "Choose a project or small works.")
        XCTAssertEqual(TaskRulebook.copy("form", "locationLabel", fallback: ""), "Project or small works")

        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        func source(_ path: String) throws -> String {
            try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
        }
        let form = try source("Project Planner/Views/ProjectDetailView.swift")
        XCTAssertTrue(form.contains("private var taskJob: Project? { project ?? chosenJob?.job }"))
        XCTAssertTrue(form.contains("titleAndPeopleReady && taskJob != nil && !isSaving"), "never saved with no job")
        let page = try source("Project Planner/Views/TasksDetailView.swift")
        XCTAssertTrue(page.contains("if access.canCreate {"))
        XCTAssertTrue(page.contains("Button(\"New task\") { showingNewTask = true }"))
    }
}
