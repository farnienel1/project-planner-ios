import FirebaseFirestore
import XCTest
@testable import Project_Planner

/// RULEBOOK 1.176.0: what is exported is the timesheet as it stands (§8), the Weekly report is not made while something it
/// needs could not be loaded (§7, §4.1 `bankHolidayServiceAnswer`), and it uses this company's pay only and names the people
/// it could not read (§7, §8).
@MainActor
final class Rulebook1176Tests: XCTestCase {
    private struct NoSignal: Error {}

    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("Project Planner/\(path)"), encoding: .utf8)
    }

    private func day(_ key: String) throws -> Date {
        try XCTUnwrap(OrganizationRulebookContext.date(fromDayKey: key))
    }

    // MARK: §8 Export

    private let at: [String: Any] = ["seconds": 1_793_577_600, "nanoseconds": 0]

    private func storedSheet(expenses: [[String: Any]] = [], exported: Bool = false) -> [String: Any] {
        var sheet: [String: Any] = [
            "userId": "sam", "operativeSignedAt": at, "managerSignedAt": at,
            "priceWorkEntries": [[String: Any]](), "expenseEntries": expenses,
        ]
        if exported { sheet["exportedAt"] = at }
        return sheet
    }

    private func signedCopy(expenses: [[String: Any]] = []) -> [String: Any] {
        [
            "approvedAt": at, "approvedByUserId": "mia", "approvedByName": "Mia Test",
            "lines": [[String: Any]](), "priceWork": [[String: Any]](), "expenses": expenses,
        ]
    }

    /// What the stamp does with the sheet it reads, given a signed copy made from `madeFrom` (nil: none made yet).
    private func step(_ stored: [String: Any], madeFrom: [String: Any]?, copy: [String: Any]? = nil, next: Bool = false) -> String {
        let made = madeFrom.map {
            (stored: RulebookJSONBox(object: $0), signedCopy: RulebookJSONBox(object: copy ?? signedCopy()))
        }
        switch TimesheetExportStampStep.next(stored: stored, nextVersionExists: next, made: made, sheetDocId: "timesheet_sam_2026-11-02") {
        case nil: return "no answer"
        case .answer(let decision)?: return decision
        case .makeCopy?: return "make a copy"
        case .stamp?: return "stamped"
        }
    }

    /// Sam's mileage is added to the sheet after Export prepared its copy. Before, the older copy was stamped, so the
    /// mileage was on the timesheet and never in the export.
    func testACopyMadeFromAnOlderSheetIsMadeAgain() {
        let mileage: [String: Any] = ["id": "X1", "title": "TEST-Mileage", "amount": 12, "date": at]
        let before = storedSheet()
        let now = storedSheet(expenses: [mileage])
        XCTAssertEqual(step(now, madeFrom: nil), "make a copy", "the first turn only reads")
        XCTAssertEqual(step(now, madeFrom: before), "make a copy")
        XCTAssertEqual(step(now, madeFrom: now), "stamped")
        XCTAssertEqual(step(before, madeFrom: before), "stamped")
    }

    func testASheetThatMayNotBeExportedIsLeftAsItIs() {
        XCTAssertEqual(step(storedSheet(exported: true), madeFrom: nil), "already-exported")
        XCTAssertEqual(step(storedSheet(), madeFrom: nil, next: true), "superseded")
        let late: [String: Any] = ["id": "X1", "title": "Fuel", "amount": 12, "decision": "approved", "lateExtra": true, "date": at]
        XCTAssertEqual(
            step(storedSheet(), madeFrom: storedSheet(), copy: signedCopy(expenses: [late])), "late-extras-waiting",
            "1.142.0: an extra no longer on the sheet is never paid"
        )
    }

    func testAnExportedOrUnsignedSheetIsNotReady() throws {
        let person = AppUser(id: "sam", email: "sam@site.test", organizationId: "TEST-ORG", role: .operative, permissions: UserPermissions(operativeMode: true))
        let week = WeekRange(start: try day("2026-11-02"), end: try day("2026-11-08"), title: "TEST-Week")
        let inputs = SignedTimesheetChanges.Inputs(
            bookings: [], managerBookings: [], operatives: [], projects: [], smallWorks: [], organization: nil, users: [person], liveLoaded: true
        )
        func ready(_ draft: TimesheetDraft) -> TimesheetExportReadySheet {
            TimesheetExportReadySheet.of(draft, person: person, week: week, viewer: person, inputs: inputs, history: .empty, payLoaded: true)
        }
        var draft = TimesheetDraft()
        guard case .unsigned = ready(draft) else { return XCTFail("not signed by the person") }
        draft.operativeSignedAt = try day("2026-11-07")
        draft.exportedAt = try day("2026-11-08")
        guard case .exported = ready(draft) else { return XCTFail("exported by a colleague meanwhile") }
    }

    /// The PDF, the email and the phone's own copy are made from the sheet that was stamped, never the one prepared before.
    func testTheStampedSheetIsWhatIsSentAndKept() throws {
        let screen = try source("Views/InvoicingView.swift")
        XCTAssertTrue(screen.contains("stamped.append((operative: row.operative, draft: sheet, week: row.week))"))
        XCTAssertTrue(screen.contains("TimesheetDraftStore.save(sheet, userId: row.sheetUserId"))
        XCTAssertFalse(screen.contains("TimesheetDraftStore.save(row.draft"))
        XCTAssertFalse(screen.contains("draft: row.draft, week: row.week"))
    }

    // MARK: §4.1 Bank holidays

    func testACountryWithNoListHasNoneAndAnyOtherRefusalIsAFailure() {
        let answers: [Int: BankHolidayServiceAnswer] = [200: .list, 204: .noList, 404: .noList, 429: .failed, 500: .failed]
        for (status, answer) in answers {
            XCTAssertEqual(CanonicalBusinessEngine.bankHolidayServiceAnswer(httpStatus: status), answer, "\(status)")
        }
    }

    func testTheReportAsksForTheYearsOfItsOwnPeriod() {
        XCTAssertEqual(ReportReads.years(startDayKey: "2026-12-21", endDayKey: "2027-01-03"), [2026, 2027])
        XCTAssertEqual(ReportReads.years(startDayKey: "2024-02-05", endDayKey: "2024-02-11"), [2024])
    }

    /// A saved year with no days in it is known; before, it counted as not loaded. Nothing here asks the service.
    func testASavedEmptyYearIsKnownAndTheReportsOwnYearIsShown() async throws {
        let region = BankHolidayRegion(id: "TEST-REPORT", title: "TEST", countryCode: "XX", countyCodes: nil)
        let service = BankHolidayService.shared
        let shownBefore = OrganizationBankHolidays.dayKeys
        let support = try XCTUnwrap(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
        let folder = support.appendingPathComponent("BankHolidayCache", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let holiday: [String: Any] = ["dayKey": "2031-04-14", "date": try day("2031-04-14").timeIntervalSinceReferenceDate, "name": "TEST-Monday"]
        let years: [String: Any] = ["2030": [[String: Any]](), "2031": [holiday]]
        let saved: [String: Any] = [
            "regionId": region.id, "schemaVersion": 5, "years": years, "updatedAt": Date().timeIntervalSinceReferenceDate,
        ]
        let file = folder.appendingPathComponent("\(region.id)-bank-holiday-cache-v4.json")
        try JSONSerialization.data(withJSONObject: saved).write(to: file)
        defer {
            service.invalidateCache(for: region.id)
            OrganizationBankHolidays.update(shownBefore)
        }
        let empty = await service.loadYearsForReport([2030], region: region)
        XCTAssertTrue(empty, "none that year is an answer")
        XCTAssertEqual(OrganizationBankHolidays.dayKeys, [])
        let both = await service.loadYearsForReport([2031], region: region)
        XCTAssertTrue(both)
        XCTAssertEqual(OrganizationBankHolidays.dayKeys, ["2031-04-14"], "the days the report leaves out are of its own year")
    }

    // MARK: §7 Nothing is made from a list that did not load

    /// A list that loads on the `loadsOn`-th read (never when nil).
    private final class FakeList {
        var reads = 0
        let loadsOn: Int?
        init(loadsOn: Int?) { self.loadsOn = loadsOn }
        var isLoaded: Bool { loadsOn.map { reads >= $0 } ?? false }
    }

    private func failed(_ list: FakeList) async -> Bool {
        await ReportReads.failed(
            ReportReads.CompanyList(isLoaded: { list.isLoaded }, isLoading: { false }, load: { list.reads += 1 }),
            waitSeconds: 0.1
        )
    }

    func testAListIsReadAgainOnceBeforeTheReportStops() async {
        let loaded = FakeList(loadsOn: 0)
        let second = FakeList(loadsOn: 1)
        let never = FakeList(loadsOn: nil)
        let results = [await failed(loaded), await failed(second), await failed(never)]
        XCTAssertEqual(results, [false, false, true])
        XCTAssertEqual([loaded.reads, second.reads, never.reads], [0, 1, 1])
    }

    func testEverythingMissingIsNamedInOneMessage() {
        XCTAssertEqual(
            ReportReads.check(bookingsFailed: true, leaveFailed: true, bankHolidaysFailed: true, payFailedNames: ["TEST Jo"])?.message,
            "Could not load bookings and jobs, annual leave, bank holidays and pay details for TEST Jo, so this report cannot be built yet. Try again."
        )
        XCTAssertEqual(ReportReads.check(leaveFailed: true)?.ready, false)
    }

    /// The report asks every list it is made from, and works out warnings and pay only after them.
    func testTheReportAsksForEveryListFirst() throws {
        let screen = try source("Views/WeeklyReportView.swift")
        let lists = try XCTUnwrap(AddUserSavedDataGuardTests.declaration(startingAt: "private func readReportLists() async", in: screen))
        for list in ["periodBookings(", "jobs(", "subcontractors(", "leave(", "loadYearsForReport("] {
            XCTAssertTrue(lists.contains(list), list)
        }
        let make = try XCTUnwrap(AddUserSavedDataGuardTests.declaration(startingAt: "private func generateReports() {", in: screen))
        let asked = try XCTUnwrap(make.range(of: "await readReportLists()"))
        let people = try XCTUnwrap(make.range(of: "try await ReportPeople.unread("))
        let warnings = try XCTUnwrap(make.range(of: "await refreshReportWarnings()"))
        XCTAssertLessThan(asked.lowerBound, people.lowerBound)
        XCTAssertLessThan(people.lowerBound, warnings.lowerBound)
        XCTAssertTrue(make.contains("message = unreadNotice"), "shown where the page's messages are")
        XCTAssertTrue(screen.contains("note: unreadNotice"), "and under the Warnings Summary")
    }

    // MARK: §8 This company's pay only

    private func sam(account company: String?) -> AppUser {
        var user = AppUser(
            id: "TEST-sam", email: "sam@site.test", organizationId: "TEST-A", role: .operative,
            firstName: "Sam", surname: "Lee", passwordSet: true,
            permissions: UserPermissions(operativeMode: true), dayRate: 300, employmentType: .paye
        )
        user.storedOrganizationId = company
        return user
    }

    /// Sam's account is TEST-B's, at £300 a day and PAYE there. Before, TEST-A's report priced him from it.
    func testAnotherCompanysRateIsNeverUsed() throws {
        let home = sam(account: "test-a")
        let visitor = sam(account: "TEST-B")
        let noProfile = try XCTUnwrap(ReportPeople.withOwnPay([home, visitor], organizationId: "TEST-A", payProfiles: [:]))
        XCTAssertEqual(noProfile[0], home, "their own company's person is unchanged")
        XCTAssertNil(noProfile[1].dayRate)
        XCTAssertEqual(noProfile[1].employmentType, .selfEmployed)
        XCTAssertEqual(noProfile[1].id, visitor.id)

        let profile: [String: Any] = ["payBasis": "day", "dayRate": 210, "employmentType": "paye", "updatedAt": Timestamp(seconds: 1_700_000_000, nanoseconds: 0)]
        let here = try XCTUnwrap(ReportPeople.withOwnPay([visitor], organizationId: "TEST-A", payProfiles: ["TEST-sam": profile]))
        XCTAssertEqual(here[0].dayRate, 210)
        XCTAssertEqual(here[0].employmentType, .paye)
        XCTAssertEqual(here[0].storedOrganizationId, "TEST-B", "only the pay changes")

        var renamed = visitor
        renamed.formerUserIds = ["TEST-old"]
        let former = try XCTUnwrap(ReportPeople.withOwnPay([renamed], organizationId: "TEST-A", payProfiles: ["TEST-old": profile]))
        XCTAssertEqual(former[0].dayRate, 210, "the profile of an id they had before")
    }

    // MARK: §7 The people who could not be read

    private let refusedRead = NSError(domain: "FIRFirestoreErrorDomain", code: 7)

    private func unread(
        roster: @escaping () -> [AppUser],
        members: [String: Any],
        read: @escaping (String) async throws -> [String: Any]?,
        reload: @escaping () async -> Void = {}
    ) async throws -> [UnreadReportPerson] {
        try await ReportPeople.unread(
            organizationId: "TEST-A",
            signedInUserId: "TEST-sam",
            reads: ReportPeople.Reads(
                roster: roster,
                organization: { ["members": members, "creatorUserId": "TEST-sam"] },
                userDocument: read,
                reloadRoster: reload
            )
        )
    }

    func testOnlyAPersonWhoCouldNotBeReadIsMissing() async throws {
        let home = sam(account: "TEST-A")
        var asked: [String] = []
        let refusal = refusedRead
        let people = try await unread(
            roster: { [home] },
            members: ["TEST-sam": "admin", "TEST-jo": "operative", "TEST-al": "operative", "TEST-gone": "operative"],
            read: { id in
                asked.append(id)
                if id == "TEST-jo" { throw refusal }
                if id == "TEST-al" { throw NoSignal() }
                return nil
            }
        )
        XCTAssertEqual(asked.sorted(), ["TEST-al", "TEST-gone", "TEST-jo"], "somebody on the roster is not read again")
        XCTAssertEqual(people.map(\.id).sorted(), ["TEST-al", "TEST-jo"], "an account that is not there is nobody")
        XCTAssertEqual(people.filter(\.refused).map(\.id), ["TEST-jo"], "a timeout is not a refusal")
    }

    /// Jo's account timed out when the roster loaded. It can be read now, so the roster is read again and Jo is in the report.
    func testSomebodyTheRosterMissedIsTakenIn() async throws {
        let home = sam(account: "TEST-A")
        var jo = sam(account: "TEST-A")
        jo.id = "TEST-jo"
        jo.email = "jo@site.test"
        let joined = jo
        var roster = [home]
        let people = try await unread(
            roster: { roster },
            members: ["TEST-sam": "admin", "TEST-jo": "operative"],
            read: { _ in ["organizationId": "TEST-A"] },
            reload: { roster.append(joined) }
        )
        XCTAssertEqual(people.count, 0)
        XCTAssertEqual(roster.count, 2)
    }

    func testWithoutTheCompanyNobodyIsToldMissing() async {
        do {
            _ = try await ReportPeople.unread(
                organizationId: "TEST-A",
                signedInUserId: "TEST-sam",
                reads: ReportPeople.Reads(roster: { [] }, organization: { throw NoSignal() }, userDocument: { _ in nil }, reloadRoster: {})
            )
            XCTFail("a company that could not be read counted as nobody missing")
        } catch {}
    }

    /// Jo has a booking in the period. No connection: the report stops and names Jo. Refused: it is made, and says so.
    func testAPersonNotReadIsNamedOrNoted() async throws {
        let id = UUID()
        let booking = Booking(operativeId: id, projectId: UUID(), date: try day("2026-12-15"), timeSlot: .fullDay, bookedBy: "TEST-Admin")
        func input(refused: Bool, bookings: [Booking]) -> [String: Any] {
            ReportPeople.unreadJSON(ReportPeople.UnreadSources(
                unread: [UnreadReportPerson(id: id.uuidString, refused: refused, timesheets: [])],
                users: [sam(account: "TEST-A")], operatives: [], formerPeople: [],
                memberNames: [id.uuidString.lowercased(): ["userId": id.uuidString, "firstName": "Jo", "surname": "TEST"]],
                bookings: bookings, managerBookings: [], leave: [], startDayKey: "2026-12-14", endDayKey: "2026-12-20"
            ))
        }
        XCTAssertEqual(CanonicalBusinessEngine.weeklyReportUnreadNames(input(refused: false, bookings: [booking])), ["Jo TEST"])
        XCTAssertNil(CanonicalBusinessEngine.weeklyReportUnreadNotice(input(refused: false, bookings: [booking])))

        XCTAssertEqual(CanonicalBusinessEngine.weeklyReportUnreadNames(input(refused: true, bookings: [booking])), [])
        XCTAssertEqual(
            CanonicalBusinessEngine.weeklyReportUnreadNotice(input(refused: true, bookings: [booking])),
            "Jo TEST's details could not be read, so their pay is not in this report. Their hours are listed as \"Unknown\"."
        )
        // Nothing of theirs in the period: neither stops the report nor is noted.
        XCTAssertEqual(CanonicalBusinessEngine.weeklyReportUnreadNames(input(refused: false, bookings: [])), [])
        XCTAssertNil(CanonicalBusinessEngine.weeklyReportUnreadNotice(input(refused: true, bookings: [])))
    }

    func testTimesheetsThatCouldNotBeReadAreToldFromNone() async {
        let refusal = refusedRead
        let people = await ReportPeople.withTimesheets([
            UnreadReportPerson(id: "none", refused: true),
            UnreadReportPerson(id: "refused", refused: true),
            UnreadReportPerson(id: "offline", refused: true),
        ]) { id in
            if id == "refused" { throw refusal }
            if id == "offline" { throw NoSignal() }
            return []
        }
        XCTAssertEqual(people.map { $0.timesheets?.count }, [0, nil, nil])
        XCTAssertEqual(people.map(\.timesheetsRefused), [false, true, false])
    }
}
