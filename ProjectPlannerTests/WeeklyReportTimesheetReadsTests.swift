import XCTest
import FirebaseFirestore
@testable import Project_Planner

/// RULEBOOK 1.150.0 §7: whose timesheets the Weekly report reads (`weeklyReportTimesheetReads`), what they add to it
/// (`weeklyReportTimesheetInputs`), and what the report says when something could not be read (`reportReadsCheck`).
@MainActor
final class WeeklyReportTimesheetReadsTests: XCTestCase {
    private struct NoSignal: Error {}

    /// Releasing a main-actor store at the end of a test hits a Swift runtime crash in this host.
    private static var retained: [AnyObject] = []

    private func day(_ key: String) throws -> Date {
        try XCTUnwrap(OrganizationRulebookContext.date(fromDayKey: key))
    }

    private var weeklyRuns: OrganizationInvoicingSettings {
        var settings = OrganizationInvoicingSettings.default
        settings.paymentRunMode = .recurringTimeframe
        settings.recurringRunStartDay = .monday
        settings.recurringRunEndDay = .sunday
        return settings
    }

    private func person(_ id: String, _ firstName: String, dayRate: Double, payeFrom: Date? = nil) -> AppUser {
        AppUser(
            id: id, email: "\(id)@site.test", organizationId: "org-test", role: .operative,
            firstName: firstName, surname: "Lee", passwordSet: true,
            permissions: UserPermissions(operativeMode: true), dayRate: dayRate,
            employmentType: payeFrom == nil ? .selfEmployed : .paye,
            employmentTypeTransitionFrom: payeFrom == nil ? nil : .selfEmployed,
            employmentTypeEffectiveAt: payeFrom
        )
    }

    /// Kit's signed-off run of 16–22 Nov: £240, £300 (agreed by the line manager) and £240, and £35 parking.
    private func kitsSignedSheet() throws -> StoredReportDocument {
        let start = try day("2026-11-16")
        let parking = Timestamp(date: try day("2026-11-17"))
        func line(_ bookingId: String, _ key: String, _ amount: Double) throws -> [String: Any] {
            [
                "id": "op-\(bookingId)", "bookingId": bookingId, "date": Timestamp(date: try day(key)),
                "projectName": "Station Rd", "jobNumber": "J-1", "locationKind": "project", "details": "FULL DAY",
                "days": 1, "paidHours": 8, "amount": amount, "isOvertime": false, "decision": "approved",
            ]
        }
        return StoredReportDocument(
            id: "timesheet_kit_\(Int(start.timeIntervalSince1970))",
            data: [
                "userId": "kit",
                "weekStart": Timestamp(date: start),
                "weekEnd": Timestamp(date: try day("2026-11-22")),
                "operativeSignedAt": Timestamp(date: try day("2026-11-19")),
                "operativeSignedByName": "Kit Lee",
                "managerSignedAt": Timestamp(date: try day("2026-11-20")),
                "managerSignedByName": "Pat Hall",
                "managerSignedByUserId": "mgr",
                "expenseEntries": [
                    ["id": "e1", "title": "Parking", "details": "", "jobNumber": "J-1", "date": parking, "amount": 35] as [String: Any],
                ],
                "weeklyReportOverride": [
                    "approvedAt": Timestamp(date: try day("2026-11-20")),
                    "approvedByName": "Pat Hall",
                    "approvedByUserId": "mgr",
                    "selfSigned": false,
                    "lines": [try line("k1", "2026-11-16", 240), try line("k2", "2026-11-17", 300), try line("k3", "2026-11-18", 240)],
                    "priceWork": [[String: Any]](),
                    "expenses": [
                        ["id": "e1", "title": "Parking", "details": "", "jobNumber": "J-1", "date": parking, "amount": 35, "decision": "approved"] as [String: Any],
                    ],
                ] as [String: Any],
            ]
        )
    }

    private func sources(users: [AppUser], sheets: [StoredReportDocument]) throws -> WeeklyReportTimesheetFeed.Sources {
        WeeklyReportTimesheetFeed.Sources(
            users: users, operatives: [], storedSheets: sheets, bookings: [], managerBookings: [], jobs: [],
            history: .empty,
            policyState: ["current": try XCTUnwrap(CanonicalBusinessEngine.memoisedPayrollPolicyJSON(.default))],
            invoicing: weeklyRuns, startDayKey: "2026-11-16", endDayKey: "2026-11-22",
            bookingsCoverFromDayKey: nil, now: try day("2026-11-25")
        )
    }

    /// Kit went PAYE on Thursday 19 Nov: the self-employed Monday to Wednesday he signed for are still read and paid at
    /// the signed amounts (£780, and £35 parking). Before, everybody who is PAYE today was left out.
    func testSomebodyWhoMovedToPayeKeepsTheirSignedDays() throws {
        let kit = person("kit", "Kit", dayRate: 240, payeFrom: try day("2026-11-19"))
        let al = person("al", "Al", dayRate: 200)
        let sam = person("sam", "Sam", dayRate: 200, payeFrom: try day("2026-01-05"))

        let reads = try XCTUnwrap(WeeklyReportTimesheetFeed.reads(
            users: [kit, al, sam], startDayKey: "2026-11-16", endDayKey: "2026-11-22", invoicing: weeklyRuns
        ))
        XCTAssertEqual(reads.map(\.name), ["Kit Lee", "Al Lee"], "Sam was PAYE the whole week: no timesheet")
        XCTAssertEqual(reads.map(\.userIds), [["kit"], ["al"]])

        let feed = WeeklyReportTimesheetFeed.make(try sources(users: [kit, al, sam], sheets: [try kitsSignedSheet()]))
        XCTAssertNil(feed.calculationFailedMessage)
        XCTAssertEqual(feed.weeks.count, 1)
        XCTAssertEqual(feed.weeks.first?["personName"] as? String, "Kit Lee")
        let signed = try XCTUnwrap(feed.weeks.first?["override"] as? [String: Any])
        let lines = try XCTUnwrap(signed["lines"] as? [[String: Any]])
        XCTAssertEqual(lines.compactMap { ($0["amount"] as? NSNumber)?.doubleValue }, [240, 300, 240])

        let expenses = try XCTUnwrap(feed.moneyLines("expenses", startDayKey: "2026-11-16", endDayKey: "2026-11-22"))
        XCTAssertEqual(expenses.count, 1)
        XCTAssertEqual(expenses.first?.personName, "Kit Lee")
        XCTAssertEqual(expenses.first?.title, "Parking")
        XCTAssertEqual(expenses.first?.amount, 35)
        XCTAssertEqual(expenses.first?.date, try day("2026-11-17"))
        XCTAssertEqual(feed.moneyLines("priceWork", startDayKey: "2026-11-16", endDayKey: "2026-11-22")?.count, 0)
    }

    /// RULEBOOK 1.191.0 §7: the report's check line is told who belongs to another company, as the timesheet is, so their
    /// signed sheet is not priced again at today's rate (the figures: `weeklyReportTimesheetInputs` 1.191.0 in the
    /// contract samples). Nothing is said of anybody else.
    func testAPersonOfAnotherCompanyIsNamedAsOne() throws {
        func atOrg(_ user: AppUser, home: String?) -> AppUser {
            user.withCompanyPay(
                organizationId: "org-test", homeOrganizationId: home, profileId: nil, profile: ["payBasis": "day", "dayRate": 180]
            )
        }
        let users = [
            atOrg(person("kit", "Kit", dayRate: 250), home: "org-other"),
            atOrg(person("al", "Al", dayRate: 200), home: "org-test"),
            atOrg(person("old", "Old", dayRate: 200), home: nil),
        ]
        let input = try XCTUnwrap(WeeklyReportTimesheetFeed.inputJSON(sources(users: users, sheets: [])))
        let rows = try XCTUnwrap(input["users"] as? [[String: Any]])
        XCTAssertEqual(rows.map { $0["id"] as? String }, ["kit", "al", "old"])
        XCTAssertEqual(rows.map { $0["otherCompanyPerson"] as? Bool }, [true, nil, nil])
        XCTAssertEqual((rows[0]["dayRate"] as? NSNumber)?.doubleValue, 180, "the rate here, never their own company's")
    }

    /// Only stored documents count: with none, a person has their pay run with no timesheet and no approved week.
    func testAPersonWithNoStoredTimesheetHasNoApprovedWeek() throws {
        let feed = WeeklyReportTimesheetFeed.make(try sources(users: [person("al", "Al", dayRate: 200)], sheets: []))
        XCTAssertNil(feed.calculationFailedMessage)
        XCTAssertEqual(feed.weeks.count, 0)
        XCTAssertEqual(feed.sheets.count, 1)
        XCTAssertEqual(feed.sheets.first?["personId"] as? String, "al")
        XCTAssertTrue(feed.sheets.first?["sheet"] is NSNull)
    }

    /// RULEBOOK 1.46.0: a timesheet the rulebook could not work out stops the report; no week is guessed.
    func testATimesheetTheRulebookCannotWorkOutStopsTheReport() throws {
        let unreadable = StoredReportDocument(id: "timesheet_al_1", data: ["userId": "al", "weekStart": 1e20])
        let feed = WeeklyReportTimesheetFeed.make(try sources(users: [person("al", "Al", dayRate: 200)], sheets: [unreadable]))
        XCTAssertEqual(feed.calculationFailedMessage, TimesheetPayrollSummary.calculationFailedMessage)
        XCTAssertEqual(feed.weeks.count, 0)
    }

    /// A read that failed is told from one that found nothing, and names the person.
    func testAFailedReadNamesThePersonAndStopsTheReport() async throws {
        let people = [
            ReportReads.Person(name: "Jo Smith", userIds: ["jo", "jo-old"]),
            ReportReads.Person(name: "Al Lee", userIds: ["al"]),
        ]
        var asked: [String] = []
        let read = await ReportReads.timesheets(of: people) { userId in
            asked.append(userId)
            if userId == "jo-old" { throw NoSignal() }
            return userId == "jo" ? [StoredReportDocument(id: "timesheet_jo_1", data: [:])] : []
        }
        XCTAssertEqual(asked, ["jo", "jo-old", "al"])
        XCTAssertEqual(read.documents.map(\.id), ["timesheet_jo_1"])
        XCTAssertEqual(read.failedNames, ["Jo Smith"])

        let stopped = try XCTUnwrap(ReportReads.check(timesheetsFailedNames: read.failedNames))
        XCTAssertFalse(stopped.ready)
        XCTAssertEqual(stopped.message, "Could not load timesheets for Jo Smith, so this report cannot be built yet. Try again.")
        XCTAssertEqual(ReportReads.check(), ReportReads.Check(ready: true, message: nil))
    }

    /// With private pay on and the signed-in person not on the roster no history is asked for: that is a failed read, never
    /// an empty history (£200 a day until 14 December and £250 after was priced at £250 all month).
    func testTheRateHistoryIsNotReadWithoutTheSignedInPerson() async {
        SecuritySwitchContext.update(config: ["privatePay": true])
        defer { SecuritySwitchContext.reset() }
        let backend = FirebaseBackend()
        Self.retained.append(backend)
        XCTAssertNil(backend.payViewerRow)
        do {
            _ = try await backend.loadOperativeDayRateHistory(organizationId: "TEST-ORG-HISTORY", complete: true)
            XCTFail("an empty history counted as the whole of it")
        } catch {}
    }

    /// Owner 23 Dec, D-Q1: the Weekly report and the Payrun Snapshot say everything that could not be read, in one message.
    func testEveryFailedReadIsInTheMessage() {
        XCTAssertEqual(
            ReportReads.check(timesheetsFailedNames: ["Jo Smith"], payRateHistoryFailed: true, clashApprovalsFailed: true),
            ReportReads.Check(ready: false, message: "Could not load pay-rate history, approved clashes and timesheets for Jo Smith, so this report cannot be built yet. Try again.")
        )
        XCTAssertEqual(
            ReportReads.check(bookingsFailed: true),
            ReportReads.Check(ready: false, message: "Could not load bookings and jobs, so this report cannot be built yet. Try again.")
        )
        XCTAssertEqual(
            ReportReads.check(timesheetsFailedNames: ["Jo Smith"], payrunRecordsFailed: true),
            ReportReads.Check(ready: false, message: "Could not load overtime, price work and expense records and timesheets for Jo Smith, so this report cannot be built yet. Try again.")
        )
    }

    /// A signed timesheet is read as changed only when its whole pay run is on the phone.
    func testBookingsAreHeldFromTheFirstWholeDay() throws {
        let midday = try day("2026-11-16").addingTimeInterval(12 * 3600)
        func from(_ coverages: [BookingServerCoverage?]) -> String? {
            WeeklyReportTimesheetFeed.bookingsCoverFromDayKey(organizationId: "org", coverages: coverages)
        }
        let all = BookingServerCoverage(organizationId: "org", fromDate: nil)
        XCTAssertEqual(from([all, all]), "")
        XCTAssertEqual(from([all, BookingServerCoverage(organizationId: "org", fromDate: try day("2026-11-16"))]), "2026-11-16")
        XCTAssertEqual(from([all, BookingServerCoverage(organizationId: "org", fromDate: midday)]), "2026-11-17")
        XCTAssertNil(from([all, nil]))
        XCTAssertNil(from([all, BookingServerCoverage(organizationId: "other", fromDate: nil)]))
    }
}
