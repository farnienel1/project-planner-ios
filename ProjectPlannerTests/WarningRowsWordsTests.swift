import XCTest
@testable import Project_Planner

/// Warnings read from the rulebook's rows (RULEBOOK 1.148.0 and 1.159.0): a booking during annual leave names its job
/// (owner 23 Dec, A-Q1), and an erased person has no double-booking card (owner 23 Dec, P598).
@MainActor
final class WarningRowsWordsTests: XCTestCase {
    nonisolated override func setUp() {
        super.setUp()
        JobAccessContext.updateViewer(nil)
    }

    private let dayKey = "2026-11-24" // a Tuesday
    private var day: Date { CanonicalBusinessEngine.date(fromDayKey: dayKey)! }

    private func job(_ number: String, _ site: String) -> Project {
        Project(
            jobNumber: number,
            siteName: site,
            siteAddress: "1 Test Street",
            client: Client(name: "TEST-Client"),
            startDate: day,
            endDate: day,
            jobType: .catA,
            manager: .na
        )
    }

    private func person(_ id: String, _ first: String, _ surname: String, email: String, manager: Bool = false) -> AppUser {
        AppUser(
            id: id,
            email: email,
            organizationId: "org-test",
            role: manager ? .manager : .operative,
            firstName: first,
            surname: surname,
            isActive: true,
            passwordSet: true,
            permissions: UserPermissions(adminAccess: false, manager: manager)
        )
    }

    private func labour(_ operativeId: UUID, _ projectId: UUID, _ start: String, _ end: String) -> Booking {
        Booking(
            operativeId: operativeId, projectId: projectId, date: day, timeSlot: .customHours, bookedBy: "TEST",
            workStartTime: start, workEndTime: end
        )
    }

    private func scan(
        users: [AppUser],
        operatives: [Operative] = [],
        projects: [Project],
        bookings: [Booking] = [],
        managerBookings: [ManagerSiteBooking] = [],
        leave: [HolidayBooking] = []
    ) -> [Warning] {
        WarningsComputation.generate(WarningsComputation.makeSnapshot(from: WarningsComputationInput(
            operatives: operatives,
            bookings: bookings,
            projects: projects,
            users: users,
            managerSiteBookings: managerBookings,
            holidayBookings: leave,
            payrollTimePolicy: .default,
            warningDetection: .default,
            coverageStart: day,
            coverageEnd: day,
            materialOrderCutOffEnabled: false,
            materialCutOffOnSaturday: false,
            materialCutOffOnSunday: false,
            projectsWithTomorrowBookings: [],
            materialItemsForTomorrow: []
        )))
    }

    private func fullDayLeave(_ userId: String) -> [HolidayBooking] {
        FirebaseBackend.holidayBookings(fromDocuments: [(id: "leave-\(userId)", data: [
            "userId": userId, "startDate": dayKey, "endDate": dayKey, "status": "approved", "timeSlot": "FULL DAY",
        ])], organizationId: "org-test")
    }

    // MARK: - A booking during annual leave (`leaveCoverageRowsForDays`)

    func testABookingDuringLeaveNamesItsJobThenItsTime() throws {
        let station = job("C123", "Station Rd")
        let ann = Operative(firstName: "Ann", lastName: "Able", email: "ann@site.test", startDate: day)
        let rows = scan(
            users: [person("TEST-ANN", "Ann", "Able", email: "ann@site.test")],
            operatives: [ann],
            projects: [station],
            bookings: [labour(ann.id, station.id, "07:30", "16:00")],
            leave: fullDayLeave("TEST-ANN")
        ).filter { $0.type == .annualLeave }
        XCTAssertEqual(rows.count, 1)
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(
            row.message,
            "Ann Able is booked C123 Station Rd 07:30–16:00 on Tuesday 24 November while on full-day annual leave."
        )
        // The row's key (what a dismissal is saved under) is the same as before.
        XCTAssertEqual(row.resolutionKey, "leave-clash-\(dayKey)-TEST-ANN-leave-TEST-ANN")
    }

    func testAManagersOfficeBookingDuringLeaveReadsOffice() throws {
        let office = ManagerSiteBooking(
            userId: "TEST-MO", date: day, timeSlot: .customHours, locationType: .office, locationId: nil,
            workStartTime: "07:30", workEndTime: "16:00"
        )
        let rows = scan(
            users: [person("TEST-MO", "Mo", "Manager", email: "mo@site.test", manager: true)],
            projects: [],
            managerBookings: [office],
            leave: fullDayLeave("TEST-MO")
        ).filter { $0.type == .annualLeave }
        XCTAssertEqual(
            rows.map(\.message),
            ["Mo Manager is booked Office 07:30–16:00 on Tuesday 24 November while on full-day annual leave."]
        )
    }

    /// RULEBOOK 1.102.0 §5: somebody who cannot be booked (invite pending, or made inactive) has no leave row; the same
    /// booking and leave of somebody who can be booked has one.
    func testSomebodyWhoCannotBeBookedHasNoLeaveRow() {
        let station = job("C123", "Station Rd")
        let ann = Operative(firstName: "Ann", lastName: "Able", email: "ann@site.test", startDate: day)
        func leaveRows(_ change: (inout AppUser) -> Void) -> Int {
            var account = person("TEST-ANN", "Ann", "Able", email: "ann@site.test")
            change(&account)
            return scan(
                users: [account],
                operatives: [ann],
                projects: [station],
                bookings: [labour(ann.id, station.id, "07:30", "16:00")],
                leave: fullDayLeave("TEST-ANN")
            ).filter { $0.type == .annualLeave }.count
        }
        XCTAssertEqual(leaveRows { _ in }, 1)
        XCTAssertEqual(leaveRows { $0.passwordSet = false }, 0, "invite pending")
        XCTAssertEqual(leaveRows { $0.isActive = false }, 0, "inactive")
    }

    // MARK: - Erased people (`isAnonymisedDeletedProfile`, as `operativeClashRows` / `managerClashRows`)

    func testAnErasedPersonsDoubleBookingIsNoWarningAndEverybodyElsesStays() {
        let station = job("C123", "Station Rd")
        let mill = job("C456", "Mill")
        let erased = Operative(firstName: "Deleted", lastName: "user", email: "", startDate: day)
        let ann = Operative(firstName: "Ann", lastName: "Able", email: "ann@site.test", startDate: day)
        let bookings = [erased, ann].flatMap { person in
            [labour(person.id, station.id, "07:30", "12:00"), labour(person.id, mill.id, "10:00", "14:00")]
        }
        let rows = scan(users: [], operatives: [erased, ann], projects: [station, mill], bookings: bookings)
        XCTAssertEqual(
            rows.filter { $0.type == .operativeBookingClash }.compactMap { $0.operativeClash?.operativeName },
            ["Ann Able"]
        )
    }

    func testAnErasedManagersDoubleBookingIsNoWarningAndEverybodyElsesStays() {
        let station = job("C123", "Station Rd")
        let mill = job("C456", "Mill")
        let users = [
            person("TEST-GONE", "Deleted", "user", email: "", manager: true),
            person("TEST-MO", "Mo", "Manager", email: "mo@site.test", manager: true),
        ]
        let bookings = users.flatMap { user in
            [(station, "07:30", "12:00"), (mill, "10:00", "14:00")].map { place in
                ManagerSiteBooking(
                    userId: user.id, date: day, timeSlot: .customHours, locationType: .project, locationId: place.0.id,
                    workStartTime: place.1, workEndTime: place.2
                )
            }
        }
        let rows = scan(users: users, projects: [station, mill], managerBookings: bookings)
        XCTAssertEqual(
            rows.filter { $0.type == .managerLocationClash }.compactMap { $0.managerClash?.personName },
            ["Mo Manager"]
        )
    }

    func testAnErasedNameIsReadTheWayTheRulebookReadsIt() {
        XCTAssertTrue(CanonicalBusinessEngine.isErasedPersonName("Deleted user"))
        XCTAssertFalse(CanonicalBusinessEngine.isErasedPersonName("Ann Able"))
        XCTAssertFalse(CanonicalBusinessEngine.isErasedPersonName(unknownLabourPersonName))
        XCTAssertFalse(CanonicalBusinessEngine.isErasedPersonName(""))
    }
}
