import XCTest
@testable import Project_Planner

/// Owner report 7 Dec ("weak signal warning on warnings and warnings not loading on iPhone very well"): times the
/// warnings build on a realistic TEST organisation (48 people, 12 jobs, about 500 bookings over two working weeks)
/// so the cost on the main actor (`makeSnapshot`) and off it (`generateWithLegacyKeys`) is measured, not guessed.
@MainActor
final class WarningsScanPerformanceTests: XCTestCase {
    nonisolated override func setUp() {
        super.setUp()
        JobAccessContext.updateViewer(nil)
    }

    private struct Fixture {
        let input: WarningsComputationInput
        let bookingCount: Int
    }

    private func makeFixture(people: Int = 48, jobs: Int = 12, weekdays: Int = 10) -> Fixture {
        let cal = CanonicalBusinessEngine.businessCalendar
        let monday = CanonicalBusinessEngine.date(fromDayKey: "2026-12-07")!
        var days: [Date] = []
        var cursor = monday
        while days.count < weekdays {
            let weekday = cal.component(.weekday, from: cursor)
            if weekday != 1 && weekday != 7 { days.append(cursor) }
            cursor = cal.date(byAdding: .day, value: 1, to: cursor)!
        }
        let projects: [Project] = (0..<jobs).map { index in
            Project(
                jobNumber: "TEST-J\(index)",
                siteName: "TEST-Site \(index)",
                siteAddress: "\(index) Test Street",
                client: Client(name: "TEST-Client"),
                startDate: monday,
                endDate: days.last!,
                jobType: .catA,
                manager: .na
            )
        }
        let operatives: [Operative] = (0..<people).map { index in
            Operative(firstName: "TEST-Op\(index)", lastName: "Person", email: "op\(index)@site.test", startDate: monday)
        }
        let users: [AppUser] = (0..<people).map { index in
            AppUser(
                id: "TEST-USER-\(index)",
                email: "op\(index)@site.test",
                organizationId: "org-test",
                role: index < 4 ? .admin : .operative,
                firstName: "TEST-Op\(index)",
                surname: "Person",
                isActive: true,
                passwordSet: true,
                permissions: UserPermissions(adminAccess: index < 4)
            )
        }
        var bookings: [Booking] = []
        for (dayIndex, day) in days.enumerated() {
            for (personIndex, operative) in operatives.enumerated() {
                // Most people booked, a few left unbooked, a few double-booked (clashes).
                if (personIndex + dayIndex) % 9 == 0 { continue }
                let job = projects[(personIndex + dayIndex) % jobs]
                bookings.append(Booking(operativeId: operative.id, projectId: job.id, date: day, timeSlot: .fullDay, bookedBy: "TEST"))
                if (personIndex + dayIndex) % 13 == 0 {
                    let other = projects[(personIndex + dayIndex + 1) % jobs]
                    bookings.append(Booking(operativeId: operative.id, projectId: other.id, date: day, timeSlot: .fullDay, bookedBy: "TEST"))
                }
            }
        }
        let input = WarningsComputationInput(
            operatives: operatives,
            bookings: bookings,
            projects: projects,
            users: users,
            managerSiteBookings: [],
            holidayBookings: [],
            payrollTimePolicy: .default,
            warningDetection: .default,
            coverageStart: days.first!,
            coverageEnd: days.last!,
            materialOrderCutOffEnabled: false,
            materialCutOffOnSaturday: false,
            materialCutOffOnSunday: false,
            projectsWithTomorrowBookings: [],
            materialItemsForTomorrow: []
        )
        return Fixture(input: input, bookingCount: bookings.count)
    }

    /// Prints the split so the report carries real numbers; asserts only that the scan produces rows.
    func testWarningsBuildTimings() {
        let fixture = makeFixture()
        _ = WarningsComputation.makeSnapshot(from: makeFixture(people: 2, jobs: 1, weekdays: 1).input) // warm the script
        let clock = ContinuousClock()
        var snapshot: WarningsComputationSnapshot!
        let snapshotTime = clock.measure { snapshot = WarningsComputation.makeSnapshot(from: fixture.input) }
        var warnings: [Warning] = []
        let generateTime = clock.measure { warnings = WarningsComputation.generate(snapshot) }
        print("WARNINGS_PERF bookings=\(fixture.bookingCount) people=48 makeSnapshot(main)=\(snapshotTime) generate=\(generateTime) rows=\(warnings.count)")
        XCTAssertFalse(warnings.isEmpty)
    }

    /// A replaced scan stops at its next rule instead of running to the end holding the one script context.
    func testACancelledScanStopsEarly() async {
        let fixture = makeFixture()
        let snapshot = WarningsComputation.makeSnapshot(from: fixture.input)
        let clock = ContinuousClock()
        var fullRows = 0
        let full = await clock.measure {
            fullRows = await Task.detached { WarningsComputation.generateWithLegacyKeys(snapshot).warnings.count }.value
        }
        let job = Task.detached { WarningsComputation.generateWithLegacyKeys(snapshot).warnings.count }
        job.cancel()
        var cancelledRows = 0
        let cancelled = await clock.measure { cancelledRows = await job.value }
        print("WARNINGS_PERF full=\(full) rows=\(fullRows) cancelled=\(cancelled) rows=\(cancelledRows)")
        XCTAssertGreaterThan(fullRows, 0)
        XCTAssertEqual(cancelledRows, 0, "a scan cancelled before it starts publishes nothing")
        XCTAssertLessThan(cancelled, full)
    }

    /// While a scan runs off the main thread, how long one rulebook call on the main thread waits for the script.
    func testMainThreadWaitWhileAScanRuns() async {
        let fixture = makeFixture()
        let snapshot = WarningsComputation.makeSnapshot(from: fixture.input)
        let clock = ContinuousClock()
        let done = DoneFlag()
        let job = Task.detached { () -> Int in
            let count = WarningsComputation.generateWithLegacyKeys(snapshot).warnings.count
            done.set()
            return count
        }
        var worst: Duration = .zero
        var calls = 0
        while !done.value, calls < 5_000 {
            let wait = clock.measure { _ = CanonicalBusinessEngine.bookingOccupiesDay("confirmed") }
            worst = max(worst, wait)
            calls += 1
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        _ = await job.value
        print("WARNINGS_PERF mainThreadWorstWait=\(worst) calls=\(calls)")
        // Measured 127 ms on a heavily loaded simulator host (review of #344: assert a bound). A main thread held for
        // a whole scan would be several times this.
        XCTAssertLessThan(worst, .seconds(1), "a rulebook call on the main thread waited too long for the scan")
    }
}

private final class DoneFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func set() { lock.lock(); done = true; lock.unlock() }
    var value: Bool { lock.lock(); defer { lock.unlock() }; return done }
}
