import XCTest
@testable import Project_Planner

/// Owner, 8 Dec ("for warnings just improve how fast it loads, without breaking anything"; checklist 1.208). Times each
/// stage between opening Warnings and rows on screen on a larger TEST organisation (300 people, 40 jobs, about 2,900
/// bookings over two working weeks) so the causes are ranked by measurement.
@MainActor
final class WarningsLoadSpeedTests: XCTestCase {
    nonisolated override func setUp() {
        super.setUp()
        JobAccessContext.updateViewer(nil)
    }

    struct Fixture {
        let input: WarningsComputationInput
        let bookingCount: Int
    }

    static func makeFixture(people: Int = 300, jobs: Int = 40, weekdays: Int = 10) -> Fixture {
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
                passwordSet: index % 17 != 0,
                permissions: UserPermissions(adminAccess: index < 4)
            )
        }
        let slots: [TimeSlot] = [.fullDay, .fullDay, .fullDay, .morning, .afternoon]
        var bookings: [Booking] = []
        for (dayIndex, day) in days.enumerated() {
            for (personIndex, operative) in operatives.enumerated() {
                // Most people booked, a few left unbooked, a few double-booked (clashes).
                if (personIndex + dayIndex) % 9 == 0 { continue }
                let job = projects[(personIndex + dayIndex) % jobs]
                let slot = slots[(personIndex * 7 + dayIndex) % slots.count]
                bookings.append(Booking(operativeId: operative.id, projectId: job.id, date: day, timeSlot: slot, bookedBy: "TEST"))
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

    /// Main-actor snapshot and detached rule work on the large fixture.
    func testLargeOrganisationBuildTimings() {
        let fixture = Self.makeFixture()
        _ = WarningsComputation.makeSnapshot(from: Self.makeFixture(people: 2, jobs: 1, weekdays: 1).input) // warm the script
        let clock = ContinuousClock()
        var snapshot: WarningsComputationSnapshot!
        let snapshotTime = clock.measure { snapshot = WarningsComputation.makeSnapshot(from: fixture.input) }
        var warnings: [Warning] = []
        let generateTime = clock.measure { warnings = WarningsComputation.generate(snapshot) }
        print("WARNINGS_LOAD_PERF bookings=\(fixture.bookingCount) people=300 makeSnapshot(main)=\(snapshotTime) generate=\(generateTime) rows=\(warnings.count)")
        print("WARNINGS_LOAD_PERF stages \(WarningsStageClock.summary)")
        XCTAssertFalse(warnings.isEmpty)
    }

    /// The rows are byte-for-byte the rows the scan built before 8 Dec (roster re-encoded per person), and faster.
    func testHeldRosterGivesTheSameRowsFaster() throws {
        let fixture = Self.makeFixture()
        _ = WarningsComputation.makeSnapshot(from: Self.makeFixture(people: 2, jobs: 1, weekdays: 1).input) // warm the script
        let snapshot = WarningsComputation.makeSnapshot(from: fixture.input)
        let clock = ContinuousClock()
        defer { WarningsBookingPeople.holdsInputForTesting = true }
        WarningsBookingPeople.holdsInputForTesting = false
        var before: [Warning] = []
        let beforeTime = clock.measure { before = WarningsComputation.generate(snapshot) }
        let beforeStages = WarningsStageClock.summary
        WarningsBookingPeople.holdsInputForTesting = true
        var now: [Warning] = []
        let nowTime = clock.measure { now = WarningsComputation.generate(snapshot) }
        print("WARNINGS_LOAD_PERF generate before=\(beforeTime) [\(beforeStages)] now=\(nowTime) [\(WarningsStageClock.summary)] rows=\(now.count)")
        XCTAssertFalse(now.isEmpty)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        XCTAssertEqual(try encoder.encode(now), try encoder.encode(before), "the same rows, in the same order")
        XCTAssertEqual(now.map(\.resolutionKey), before.map(\.resolutionKey))
        // Timings are logged, not asserted (review of #353: a loaded CI host must not fail the build).
    }

    /// The same rows with former ids, same-email aliases and bookings stored under an account's former id or under a
    /// login id (review of #353): every way `resolveBookingPerson` can find a person.
    func testHeldRosterGivesTheSameRowsWithFormerIdsAndAliases() throws {
        let fixture = Self.makeFixture(people: 60, jobs: 6, weekdays: 5)
        let base = fixture.input
        var users = base.users
        let operatives = base.operatives
        // Accounts 10–19 were once the operative rows 10–19 (former ids); 20–29 share an email with a second login.
        for index in 10..<20 { users[index].formerUserIds = [operatives[index].id.uuidString.lowercased()] }
        for index in 20..<30 {
            users[index].sameEmailUserIds = ["TEST-ALIAS-\(index)"]
            var alias = users[index]
            alias = AppUser(
                id: "TEST-ALIAS-\(index)",
                email: alias.email,
                organizationId: "org-test",
                role: .operative,
                firstName: alias.firstName,
                surname: alias.surname,
                isActive: true,
                passwordSet: true,
                permissions: UserPermissions(adminAccess: false)
            )
            alias.sameEmailUserIds = [users[index].id]
            users.append(alias)
        }
        // Double bookings on people found through a former id or an alias, so clash rows depend on the lookup.
        let monday = CanonicalBusinessEngine.date(fromDayKey: "2026-12-07")!
        var bookings = base.bookings
        for index in 10..<30 {
            bookings.append(Booking(operativeId: operatives[index].id, projectId: base.projects[index % base.projects.count].id, date: monday, timeSlot: .morning, bookedBy: "TEST"))
            bookings.append(Booking(operativeId: operatives[index].id, projectId: base.projects[(index + 1) % base.projects.count].id, date: monday, timeSlot: .fullDay, bookedBy: "TEST"))
        }
        let input = WarningsComputationInput(
            operatives: operatives,
            bookings: bookings,
            projects: base.projects,
            users: users,
            managerSiteBookings: [],
            holidayBookings: [],
            payrollTimePolicy: .default,
            warningDetection: .default,
            coverageStart: base.coverageStart,
            coverageEnd: base.coverageEnd,
            materialOrderCutOffEnabled: false,
            materialCutOffOnSaturday: false,
            materialCutOffOnSunday: false,
            projectsWithTomorrowBookings: [],
            materialItemsForTomorrow: []
        )
        let snapshot = WarningsComputation.makeSnapshot(from: input)
        defer { WarningsBookingPeople.holdsInputForTesting = true }
        WarningsBookingPeople.holdsInputForTesting = false
        let before = WarningsComputation.generate(snapshot)
        WarningsBookingPeople.holdsInputForTesting = true
        let now = WarningsComputation.generate(snapshot)
        XCTAssertTrue(now.contains { $0.type == .operativeBookingClash })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        XCTAssertEqual(try encoder.encode(now), try encoder.encode(before), "the same rows, in the same order")

        WarningsBookingPeople.holdsInputForTesting = false
        let direct = WarningsBookingPeople(users: snapshot.users, operatives: snapshot.operatives)
        WarningsBookingPeople.holdsInputForTesting = true
        let held = WarningsBookingPeople(users: snapshot.users, operatives: snapshot.operatives)
        for operative in snapshot.operatives {
            XCTAssertEqual(held.key(for: operative.id), direct.key(for: operative.id))
            XCTAssertEqual(held.person(for: operative.id), direct.person(for: operative.id))
        }
    }

    /// Every person the scan can ask about gets the same answer with the roster held once.
    func testHeldRosterAnswersEveryPersonAlike() {
        let fixture = Self.makeFixture(people: 40, jobs: 4, weekdays: 2)
        let snapshot = WarningsComputation.makeSnapshot(from: fixture.input)
        defer { WarningsBookingPeople.holdsInputForTesting = true }
        WarningsBookingPeople.holdsInputForTesting = false
        let direct = WarningsBookingPeople(users: snapshot.users, operatives: snapshot.operatives)
        WarningsBookingPeople.holdsInputForTesting = true
        let held = WarningsBookingPeople(users: snapshot.users, operatives: snapshot.operatives)
        let ids = snapshot.operatives.map(\.id) + [UUID()] // and one nobody knows
        for id in ids {
            XCTAssertEqual(held.key(for: id), direct.key(for: id))
            XCTAssertEqual(held.person(for: id), direct.person(for: id))
        }
    }

    // MARK: - Server reads before the scan (simulated round trips; the real Firestore time is not measured here)

    /// One simulated server round trip.
    private static func roundTrip(_ nanoseconds: UInt64) async {
        try? await Task.sleep(nanoseconds: nanoseconds)
    }

    /// The scan's reads as they were before 8 Dec: the organisation read, then every job at once, each job resolving
    /// the organisation (a server read) before its lines and again before its records, one after the other.
    private static func readsAsBefore(
        projectIds: [UUID],
        rtt: UInt64,
        lines: @escaping @MainActor @Sendable (UUID) async -> [String]?,
        records: @escaping @MainActor @Sendable (UUID) async -> [String]?
    ) async -> (lines: [String], records: [String], loadedProjectIds: Set<UUID>) {
        await roundTrip(rtt) // refreshWarningDetectionFromServer
        return await WarningsLoadSpeedTests.loadOneJobAfterAnotherStep(projectIds: projectIds, rtt: rtt, lines: lines, records: records)
    }

    /// Before: per job, resolve → lines, then resolve → records (jobs in parallel, steps in turn).
    private static func loadOneJobAfterAnotherStep(
        projectIds: [UUID],
        rtt: UInt64,
        lines: @escaping @MainActor @Sendable (UUID) async -> [String]?,
        records: @escaping @MainActor @Sendable (UUID) async -> [String]?
    ) async -> (lines: [String], records: [String], loadedProjectIds: Set<UUID>) {
        await WarningsMaterialCutOffLoadBefore.load(
            projectIds: projectIds,
            lines: { id in await roundTrip(rtt); return await lines(id) },
            records: { id in await roundTrip(rtt); return await records(id) }
        )
    }

    /// Now: the organisation read, then (once the scan's checks pass, review of #353) the organisation resolved once
    /// and every job's lines and records at once (`WarningsMaterialCutOffLoad.load`).
    private static func readsAsNow(
        projectIds: [UUID],
        rtt: UInt64,
        lines: @escaping @MainActor @Sendable (UUID) async -> [String]?,
        records: @escaping @MainActor @Sendable (UUID) async -> [String]?
    ) async -> (lines: [String], records: [String], loadedProjectIds: Set<UUID>) {
        await roundTrip(rtt) // refreshWarningDetectionFromServer
        await roundTrip(rtt) // resolveOrganizationIdForMaterials, once
        return await WarningsMaterialCutOffLoad.load(projectIds: projectIds, lines: lines, records: records)
    }

    func testServerReadsBeforeTheScanTakeFewerRoundTripsWithTheSameAnswer() async {
        let ids = (0..<8).map { _ in UUID() }
        let rtt: UInt64 = 200_000_000
        let lineFails: Set<UUID> = [ids[3]]
        let lines: @MainActor @Sendable (UUID) async -> [String]? = { id in
            await WarningsLoadSpeedTests.roundTrip(rtt)
            let index = ids.firstIndex(of: id) ?? 0
            return lineFails.contains(id) ? nil : ["line-\(index)"]
        }
        let records: @MainActor @Sendable (UUID) async -> [String]? = { id in
            await WarningsLoadSpeedTests.roundTrip(rtt)
            let index = ids.firstIndex(of: id) ?? 0
            return ["sent-\(index)"]
        }
        let clock = ContinuousClock()
        var before: (lines: [String], records: [String], loadedProjectIds: Set<UUID>)!
        let beforeTime = await clock.measure {
            before = await Self.readsAsBefore(projectIds: ids, rtt: rtt, lines: lines, records: records)
        }
        var now: (lines: [String], records: [String], loadedProjectIds: Set<UUID>)!
        let nowTime = await clock.measure {
            now = await Self.readsAsNow(projectIds: ids, rtt: rtt, lines: lines, records: records)
        }
        print("WARNINGS_LOAD_PERF serverReads rtt=200ms jobs=8 before=\(beforeTime) now=\(nowTime)")
        XCTAssertEqual(now.lines, before.lines)
        XCTAssertEqual(now.records, before.records)
        XCTAssertEqual(now.loadedProjectIds, before.loadedProjectIds)
        // Before: 5 round trips in turn (organisation, resolve, lines, resolve, records). Now: 3 (organisation,
        // resolve, lines and records together). Only the lower bound is asserted (a sleep never ends early); the
        // timings are logged (review of #353: no wall-clock upper bounds on CI).
        XCTAssertGreaterThanOrEqual(beforeTime, .milliseconds(1_000))
        XCTAssertGreaterThanOrEqual(nowTime, .milliseconds(600))
    }

    // MARK: - The first-open pause

    func testThePauseEndsWhenTheInputsLoad() async {
        let start = Date()
        let clock = ContinuousClock()
        var ended = false
        let elapsed = await clock.measure {
            ended = await WarningsFirstOpenPolicy.pauseUntilInputsLoad(
                pause: 2_000_000_000,
                inputsLoadedAtStart: false,
                inputsLoaded: { Date().timeIntervalSince(start) > 0.25 }
            )
        }
        print("WARNINGS_LOAD_PERF pause inputsLoadAt=250ms pause=2s waited=\(elapsed)")
        XCTAssertTrue(ended, "the scan starts once the inputs have loaded, not after the whole 2 s pause")
    }

    func testThePauseIsKeptWhenTheInputsWereAlreadyLoaded() async {
        let clock = ContinuousClock()
        var ended = true
        let elapsed = await clock.measure {
            ended = await WarningsFirstOpenPolicy.pauseUntilInputsLoad(
                pause: 400_000_000,
                inputsLoadedAtStart: true,
                inputsLoaded: { true }
            )
        }
        XCTAssertFalse(ended)
        XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(390), "a scan waiting on the server is not retried sooner")
    }

    /// Review of #353: a booking read that fails ends with `isLoading` false. It must not count as loaded, or the pause
    /// ends at once and the failing read is asked again every few hundred milliseconds. Models the first-open loop:
    /// each pass reloads the failed store (it fails again after 50 ms) and then pauses.
    func testAFailingStoreKeepsTheOldPauseSpacing() async {
        let store = FailingStoreModel()
        var pause = WarningsFirstOpenPolicy.firstPauseNanoseconds
        var reloadTimes: [Date] = []
        let start = Date()
        for _ in 0..<3 {
            if WarningsFirstOpenPolicy.shouldReload(lastLoadFailed: store.lastLoadFailed, isLoading: store.isLoading) {
                reloadTimes.append(Date())
                store.reloadAndFail(after: 50_000_000)
            }
            let loaded = {
                WarningsFirstOpenPolicy.inputsCountAsLoaded(
                    storeInputsReady: !store.isLoading,
                    bookingsLoadFailed: store.lastLoadFailed,
                    managerBookingsLoadFailed: false
                )
            }
            let ended = await WarningsFirstOpenPolicy.pauseUntilInputsLoad(
                pause: pause,
                inputsLoadedAtStart: loaded(),
                inputsLoaded: loaded
            )
            XCTAssertFalse(ended, "a failed read never ends the pause early")
            pause = WarningsFirstOpenPolicy.nextPause(after: pause)
        }
        XCTAssertEqual(reloadTimes.count, 3)
        // Old spacing: 300 ms, then 600 ms between the reloads (lower bounds only: a sleep never ends early).
        XCTAssertGreaterThanOrEqual(reloadTimes[1].timeIntervalSince(reloadTimes[0]), 0.29)
        XCTAssertGreaterThanOrEqual(reloadTimes[2].timeIntervalSince(reloadTimes[1]), 0.59)
        print("WARNINGS_LOAD_PERF failingStore reloads at \(reloadTimes.map { Int($0.timeIntervalSince(start) * 1000) }) ms")
    }

    func testAStoreCountsAsLoadedOnlyWithoutAFailedRead() {
        XCTAssertTrue(WarningsFirstOpenPolicy.inputsCountAsLoaded(storeInputsReady: true, bookingsLoadFailed: false, managerBookingsLoadFailed: false))
        XCTAssertFalse(WarningsFirstOpenPolicy.inputsCountAsLoaded(storeInputsReady: true, bookingsLoadFailed: true, managerBookingsLoadFailed: false))
        XCTAssertFalse(WarningsFirstOpenPolicy.inputsCountAsLoaded(storeInputsReady: true, bookingsLoadFailed: false, managerBookingsLoadFailed: true))
        XCTAssertFalse(WarningsFirstOpenPolicy.inputsCountAsLoaded(storeInputsReady: false, bookingsLoadFailed: false, managerBookingsLoadFailed: false))
    }

    func testThePauseRunsItsFullLengthWhileInputsStillLoad() async {
        let clock = ContinuousClock()
        var ended = true
        let elapsed = await clock.measure {
            ended = await WarningsFirstOpenPolicy.pauseUntilInputsLoad(
                pause: 300_000_000,
                inputsLoadedAtStart: false,
                inputsLoaded: { false }
            )
        }
        XCTAssertFalse(ended)
        XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(290))
    }
}

/// The material read as it was before 8 Dec, kept here only to compare against: each job's send records were read
/// only after its lines had been read.
@MainActor
enum WarningsMaterialCutOffLoadBefore {
    @MainActor
    private final class JobResult {
        var lines: [String]?
        var records: [String]?
    }

    static func load(
        projectIds: [UUID],
        lines: @escaping @MainActor @Sendable (UUID) async -> [String]?,
        records: @escaping @MainActor @Sendable (UUID) async -> [String]?
    ) async -> (lines: [String], records: [String], loadedProjectIds: Set<UUID>) {
        let results = projectIds.map { _ in JobResult() }
        await withTaskGroup(of: Void.self) { group in
            for (projectId, result) in zip(projectIds, results) {
                group.addTask { @MainActor in
                    guard let loaded = await lines(projectId) else { return }
                    result.lines = loaded
                    result.records = await records(projectId)
                }
            }
            await group.waitForAll()
        }
        var outLines: [String] = []
        var outRecords: [String] = []
        var loaded = Set<UUID>()
        for (projectId, result) in zip(projectIds, results) {
            guard let jobLines = result.lines else { continue }
            outLines.append(contentsOf: jobLines)
            loaded.insert(projectId)
            if let sent = result.records { outRecords.append(contentsOf: sent) }
        }
        return (outLines, outRecords, loaded)
    }
}

/// A booking store whose read always fails: loading while the read is out, then not loading with `lastLoadFailed`.
@MainActor
private final class FailingStoreModel {
    private(set) var isLoading = false
    private(set) var lastLoadFailed = true

    func reloadAndFail(after nanoseconds: UInt64) {
        isLoading = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: nanoseconds)
            self.isLoading = false
            self.lastLoadFailed = true
        }
    }
}
