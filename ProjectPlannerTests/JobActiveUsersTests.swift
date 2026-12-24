import XCTest
@testable import Project_Planner

/// RULEBOOK 1.160.0 §21 (owner 23 Dec): a job's Active users — one row per person, everyone booked listed, the same
/// number as the job's tile — and who may open the list.
@MainActor
final class JobActiveUsersTests: XCTestCase {
    private let job = UUID()

    private func user(_ id: String, _ first: String, _ last: String, manager: Bool = false) -> AppUser {
        AppUser(
            id: id, email: "\(id.lowercased())@site.test", organizationId: "TEST-org",
            role: manager ? .manager : .operative, firstName: first, surname: last,
            permissions: manager ? UserPermissions(manager: true) : UserPermissions(operativeMode: true)
        )
    }

    func testOnePersonIsOneRowAndTheListAgreesWithTheTile() throws {
        let day = try XCTUnwrap(CanonicalBusinessEngine.date(fromDayKey: "2026-11-18"))
        let max = user("TEST-MAX", "Max", "Mann", manager: true)
        let unknown = UUID()
        let bookings = [
            LogicFixtures.booking(on: day, operativeId: Booking.internalOperativeId(for: max.id), projectId: job),
            LogicFixtures.booking(on: day, operativeId: unknown, projectId: job),
            LogicFixtures.booking(on: day, status: .cancelled, operativeId: UUID(), projectId: job),
            LogicFixtures.booking(on: day, operativeId: UUID(), projectId: UUID()),
        ]
        let schedule = [ManagerSiteBooking(userId: max.id, date: day, timeSlot: .fullDay, locationType: .project, locationId: job)]
        let firm = SubcontractorBooking(subcontractorId: UUID(), projectId: job, date: day, timeSlot: .fullDay, bookedBy: "unit-test")
        let people = JobActiveUsersPeople(users: [max], operatives: [], managers: [], formerPeople: [])
        let input = JobActiveUsersInput.make(
            jobId: job, bookings: bookings, managerSiteBookings: schedule, subcontractorBookings: [firm],
            people: people, subcontractors: []
        )
        let rows = try XCTUnwrap(CanonicalBusinessEngine.jobActiveUsers(input))
        XCTAssertEqual(rows.count, 3)

        let maxRow = try XCTUnwrap(rows.first { $0.name == "Max Mann" })
        XCTAssertEqual(maxRow.kind, .staff)
        XCTAssertEqual(maxRow.bookingCount, 2)
        // Both bookings are on one day, so the row reads "1 day".
        XCTAssertEqual(maxRow.days, 1)
        XCTAssertEqual(Set(maxRow.dayRows.map(\.bookingId)), Set([bookings[0].id.uuidString, schedule[0].id.uuidString]))
        XCTAssertFalse(maxRow.unresolved)
        // A person nobody knows, and a firm that is gone, are listed too.
        XCTAssertEqual(rows.filter(\.unresolved).count, 2)
        XCTAssertTrue(rows.contains { $0.name.hasPrefix("Unknown person") })
        XCTAssertTrue(rows.contains { $0.name == "Subcontractor" })

        let badges = try XCTUnwrap(CanonicalBusinessEngine.jobTileBadges([
            "jobId": job.uuidString, "bookings": try XCTUnwrap(input["bookings"]),
            "managerSiteBookings": try XCTUnwrap(input["managerSiteBookings"]),
            "subcontractorBookings": try XCTUnwrap(input["subcontractorBookings"]),
            "tasks": [[String: Any]](), "people": people.foldRows, "formerPeople": people.formerPeople,
        ]))
        XCTAssertEqual(badges.activeUsers, rows.count)
    }

    func testADeletedPersonReadsFormer() throws {
        let day = try XCTUnwrap(CanonicalBusinessEngine.date(fromDayKey: "2026-11-18"))
        let former = try XCTUnwrap(CanonicalBusinessEngine.parseFormerPersonDocument(
            docId: "TEST-JANE", data: ["displayName": "Jane Smith", "personIds": ["TEST-JANE", "TEST-JANE-2"]]
        ))
        let rows = CanonicalBusinessEngine.jobActiveUsers(JobActiveUsersInput.make(
            jobId: job,
            bookings: ["TEST-JANE", "TEST-JANE-2"].map {
                LogicFixtures.booking(on: day, operativeId: Booking.internalOperativeId(for: $0), projectId: job)
            },
            managerSiteBookings: [], subcontractorBookings: [],
            people: JobActiveUsersPeople(users: [], operatives: [], managers: [], formerPeople: [former]),
            subcontractors: []
        ))
        XCTAssertEqual(rows?.map(\.name), ["Former: Jane Smith"])
    }

    func testAnyManagerOfTheJobMayOpenIt() {
        func mayOpen(_ user: AppUser, _ job: [String: Any]) -> Bool {
            CanonicalBusinessEngine.canViewJobActiveUsers(
                viewer: RulebookRosterLists.levelRow(user), job: job, managers: [], roster: []
            )
        }
        let max = user("TEST-MAX", "Max", "Mann", manager: true)
        // Put on the job by their account only: refused before 1.160.0.
        XCTAssertTrue(mayOpen(max, ["managerUserIds": ["TEST-MAX"]]))
        XCTAssertFalse(mayOpen(max, ["managerUserIds": ["TEST-OTHER"]]))
        XCTAssertFalse(mayOpen(user("TEST-OP", "Olly", "Oper"), ["managerUserIds": ["TEST-OP"]]))
    }
}
