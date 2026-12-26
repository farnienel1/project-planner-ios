import XCTest
@testable import Project_Planner

/// RULEBOOK §17, §21: the job documents an operative reads are the jobs of their bookings, tasks and deadlines and of
/// job-linked manager site bookings (`JobAccessContext.jobDocumentIds`), with `enforcedReads` on or off, as on the website
/// (point 68). Checked in node against the packed `operativeJobIds` and `jobQueryPlan` with the same inputs.
@MainActor
final class OperativeJobReadsTests: XCTestCase {
    private let uid = "AAAAAAAA-0000-4000-8000-000000000001"
    private let bookedJob = "11111111-1111-4111-8111-111111111111"
    private let taskJob = "22222222-2222-4222-8222-222222222222"
    private let deadlineJob = "33333333-3333-4333-8333-333333333333"
    private let otherJob = "44444444-4444-4444-8444-444444444444"
    private let siteJob = "55555555-5555-4555-8555-555555555555"
    private var savedViewer: JobAccessViewer?

    override func setUp() {
        super.setUp()
        savedViewer = JobAccessContext.readViewer
        JobAccessContext.resetForOrganizationSwitch()
    }

    override func tearDown() {
        JobAccessContext.resetForOrganizationSwitch()
        JobAccessContext.updateViewer(savedViewer)
        super.tearDown()
    }

    private func viewer(manager: Bool = false, operative: Bool = false) -> JobAccessViewer {
        JobAccessViewer(
            role: CanonicalBusinessEngine.CanonicalStaffAccountRole(isSuperAdmin: false, isAdmin: false, isManager: manager, isOperativeMode: operative),
            projectsToggle: false, smallWorksToggle: false, uid: uid, ids: [uid], email: "op@test.invalid"
        )
    }

    private func id(_ value: String) throws -> UUID { try XCTUnwrap(UUID(uuidString: value)) }

    /// A booked job, a task of the operative's, a colleague's task, a deadline and a manager site booking on a job.
    private func loadEverything() throws {
        JobAccessContext.updateOperativeJobIds([bookedJob])
        JobAccessContext.updateOperativeJobIds(tasks: [
            ProjectTask(projectId: try id(taskJob), title: "TEST-mine", createdBy: "TEST", assignedOperativeIds: [try id(uid)]),
            ProjectTask(projectId: try id(otherJob), title: "TEST-colleague", createdBy: "TEST", assignedOperativeIds: [UUID()]),
        ])
        JobAccessContext.updateOperativeJobIds(deadlineJobIds: [deadlineJob])
        JobAccessContext.updateOperativeJobIds(managerBookings: [
            ManagerSiteBooking(userId: uid, date: Date(), timeSlot: .fullDay, locationType: .project, locationId: try id(siteJob)),
            ManagerSiteBooking(userId: uid, date: Date(), timeSlot: .fullDay, locationType: .office),
        ])
    }

    private func plannedIds(_ viewer: JobAccessViewer, enforced: Bool) throws -> [String] {
        let plan = try XCTUnwrap(CanonicalBusinessEngine.jobQueryPlan(
            viewer, documentIds: JobAccessContext.jobDocumentIds(enforced: enforced), enforced: enforced
        ))
        let queries = try XCTUnwrap(plan["queries"] as? [[String: Any]])
        XCTAssertEqual(queries.map { $0["kind"] as? String }, ["documents", "documents"])
        return try XCTUnwrap(queries.first?["ids"] as? [String])
    }

    /// Point 68: a job with only a task or a deadline of theirs is read with the switch off too.
    func testWithTheSwitchOffAnOperativeReadsTheSameJobs() throws {
        JobAccessContext.updateViewer(viewer(operative: true))
        try loadEverything()
        XCTAssertEqual(
            try plannedIds(viewer(operative: true), enforced: false),
            [bookedJob, taskJob, deadlineJob, siteJob], "never the colleague's task"
        )
        JobAccessContext.updateOperativeJobIds(managerBookings: [])
        JobAccessContext.updateOperativeJobIds(deadlineJobIds: [])
        JobAccessContext.updateOperativeJobIds(tasks: [])
        XCTAssertEqual(try plannedIds(viewer(operative: true), enforced: false), [bookedJob])
    }

    /// The job is asked for as soon as the task arrives: nothing else about the operative has to change.
    func testATaskAsksForItsJobAtOnce() throws {
        JobAccessContext.updateViewer(viewer(operative: true))
        let settled = expectation(description: "earlier requests")
        DispatchQueue.main.async { settled.fulfill() }
        wait(for: [settled], timeout: 5)
        let asked = expectation(forNotification: .jobReadPlanDidChange, object: nil)
        asked.assertForOverFulfill = false
        JobAccessContext.updateOperativeJobIds(tasks: [
            ProjectTask(projectId: try id(taskJob), title: "TEST-mine", createdBy: "TEST", assignedOperativeIds: [try id(uid)]),
        ])
        wait(for: [asked], timeout: 5)
        XCTAssertEqual(JobAccessContext.jobDocumentIds(enforced: false), [taskJob])
    }

    /// The timesheet names the job of such a day, so the job is read as soon as the day has come, also when the operative
    /// has no labour booking on it.
    func testADayAsAManagerAsksForItsJobAtOnce() throws {
        JobAccessContext.updateViewer(viewer(operative: true))
        // What the lines above asked for arrives first, so only the day itself is counted.
        let settled = expectation(description: "earlier requests")
        DispatchQueue.main.async { settled.fulfill() }
        wait(for: [settled], timeout: 5)
        let asked = expectation(forNotification: .jobReadPlanDidChange, object: nil)
        asked.assertForOverFulfill = false
        JobAccessContext.updateOperativeJobIds(managerBookings: [
            ManagerSiteBooking(userId: uid, date: Date(), timeSlot: .fullDay, locationType: .smallWork, locationId: try id(siteJob)),
        ])
        wait(for: [asked], timeout: 5)
        XCTAssertEqual(JobAccessContext.jobDocumentIds(enforced: false), [siteJob])
    }

    func testWithTheSwitchOnTheyAlsoReadTheJobsOfTheirTasksDeadlinesAndSiteBookings() throws {
        JobAccessContext.updateViewer(viewer(operative: true))
        try loadEverything()
        XCTAssertEqual(
            try plannedIds(viewer(operative: true), enforced: true),
            [bookedJob, taskJob, deadlineJob, siteJob], "never the colleague's task"
        )
    }

    func testTheProfileArrivingLastStillNamesThoseJobs() throws {
        JobAccessContext.updateViewer(nil)
        try loadEverything()
        XCTAssertEqual(JobAccessContext.jobDocumentIds(enforced: true), [bookedJob], "nobody is the viewer yet")
        JobAccessContext.updateViewer(viewer(operative: true))
        JobAccessContext.refreshOperativeJobIds()
        XCTAssertEqual(JobAccessContext.jobDocumentIds(enforced: true), [bookedJob, taskJob, deadlineJob, siteJob])
    }

    func testAManagerStillReadsWholeCollectionsAndASwitchForgetsTheOldCompanysJobs() throws {
        JobAccessContext.updateViewer(viewer(manager: true))
        try loadEverything()
        for enforced in [false, true] {
            let plan = try XCTUnwrap(CanonicalBusinessEngine.jobQueryPlan(
                viewer(manager: true), documentIds: JobAccessContext.jobDocumentIds(enforced: enforced), enforced: enforced
            ))
            XCTAssertEqual((plan["queries"] as? [[String: Any]])?.map { $0["kind"] as? String }, ["all", "all"])
        }

        JobAccessContext.updateViewer(viewer(operative: true))
        JobAccessContext.resetForOrganizationSwitch()
        JobAccessContext.refreshOperativeJobIds()
        XCTAssertEqual(JobAccessContext.jobDocumentIds(enforced: true), [])
        XCTAssertEqual(JobAccessContext.jobDocumentIds(enforced: false), [])
    }

    /// A job an operative last worked on before this week left their Projects list: the list knew only the bookings of the
    /// launch window. It asks for all their own bookings when it opens, and only for somebody who reads just their own.
    func testAnOperativesListsReadAllTheirOwnBookings() throws {
        XCTAssertTrue(WorksListOwnHistory.isNeeded(for: viewer(operative: true)))
        XCTAssertFalse(WorksListOwnHistory.isNeeded(for: viewer(manager: true)))
        XCTAssertFalse(WorksListOwnHistory.isNeeded(for: nil), "the profile is not known yet: never everybody's archive")
        let plan = try XCTUnwrap(CanonicalBusinessEngine.bookingQueryPlan(viewer(operative: true), visibleJobIds: [], ownBookingIds: [uid]))
        let queries = try XCTUnwrap(plan["queries"] as? [[String: Any]])
        XCTAssertEqual(queries.compactMap { $0["kind"] as? String }, ["own"], "one query for the person's own bookings")

        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        for name in ["ProjectsView", "SmallWorksView"] {
            let source = try String(contentsOf: root.appendingPathComponent("Project Planner/Views/\(name).swift"), encoding: .utf8)
            XCTAssertTrue(source.contains("await WorksListOwnHistory.load(firebaseBackend: firebaseBackend,"), name)
        }
    }
}
