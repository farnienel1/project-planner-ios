import XCTest
@testable import Project_Planner

/// Build 29 (owner decision 8 Dec 2026): the iPhone takes its bank holidays and the "nobody is unbooked on a bank
/// holiday" rule from the rulebook, as web does.
/// - RULEBOOK 1.121.0 / 1.121.5 §4.1 `bankHolidaysForRegion` / `bankHolidayDayKeysForRegion` (`BankHolidayService`
///   no longer filters Nager rows itself): bare `GB` / `UK` = every nation, `GB-ENG-WLS` the default.
/// - RULEBOOK 1.120.0 §5 `bankHolidayDayKeys` on `unbookedLabourRows`, `unbookedLabourRowsOnDay`, `unbookedScanDays` and
///   `leaveCoverageRows` (Warnings, Home, Book labour, Daily Overview).
/// Checked against `CrossPlatformContract.json` (`bankHolidayRegions`, `ruleCalls`), mirrored from web.
@MainActor
final class BankHolidayRulebookTests: XCTestCase {
    /// Other tests leave a signed-in viewer on the shared `JobAccessContext` (e.g. `AdminTimesheetsInboxTests` through
    /// `UserStore.currentUser`), which scopes `unbookedLabourRowsOnDay` to that viewer's team. These check the unscoped
    /// rules, so start with no viewer (an admin-wide scope), as `HolidayDocumentReaderTests` does, and leave none.
    nonisolated override func setUp() {
        super.setUp()
        JobAccessContext.updateViewer(nil)
    }

    nonisolated override func tearDown() {
        JobAccessContext.updateViewer(nil)
        super.tearDown()
    }
    private func contract() throws -> [String: Any] {
        let bundle = Bundle(for: BankHolidayRulebookTests.self)
        let url = bundle.url(forResource: "CrossPlatformContract", withExtension: "json")
            ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("CrossPlatformContract.json")
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    private func canonicalJSON(_ value: Any) -> String {
        let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys])
        return data.flatMap { String(data: $0, encoding: .utf8) } ?? "<not JSON>"
    }

    private func regionCases() throws -> (rows: [String: [[String: Any]]], cases: [[String: Any]]) {
        let section = try XCTUnwrap(try contract()["bankHolidayRegions"] as? [String: Any])
        let rows = try XCTUnwrap(section["nagerRowsByCountry"] as? [String: [[String: Any]]])
        let cases = try XCTUnwrap(section["cases"] as? [[String: Any]])
        return (rows, cases)
    }

    private func dayKeys(_ region: String) throws -> [String] {
        let (rows, _) = try regionCases()
        let country = region == "UK" ? "GB" : String(region.prefix(2))
        return try XCTUnwrap(CanonicalBusinessEngine.bankHolidayDayKeysForRegion(nagerRows: rows[country] ?? [], region: region))
    }

    // MARK: Bank-holiday days per region (`bankHolidayRegions`)

    func testEveryContractRegionCaseMatchesThePackedRule() throws {
        let (rows, cases) = try regionCases()
        XCTAssertFalse(cases.isEmpty)
        for entry in cases {
            let region = try XCTUnwrap(entry["region"] as? String)
            let country = try XCTUnwrap(entry["country"] as? String)
            let expected = try XCTUnwrap(entry["expected"] as? [String])
            let got = CanonicalBusinessEngine.bankHolidayDayKeysForRegion(nagerRows: rows[country] ?? [], region: region)
            XCTAssertEqual(got, expected, "\(region) / \(country)")
            // The service's call (`bankHolidaysForRegion`) gives the same days, each with a name.
            let named = try XCTUnwrap(CanonicalBusinessEngine.bankHolidaysForRegion(nagerRows: rows[country] ?? [], region: region))
            XCTAssertEqual(named.map(\.dayKey), expected, "\(region) / \(country)")
            XCTAssertTrue(named.allSatisfy { !$0.name.isEmpty }, region)
        }
    }

    func testChristmas2026Is25And28DecemberInEveryUKRegion() throws {
        for region in ["GB-ENG-WLS", "GB-SCT", "GB-NIR", "GB", "UK"] {
            let december = try dayKeys(region).filter { $0.hasPrefix("2026-12") }
            XCTAssertEqual(december, ["2026-12-25", "2026-12-28"], region)
            XCTAssertFalse(december.contains("2026-12-29"), "29 Dec 2026 is not a bank holiday (\(region))")
        }
    }

    func testBareGBIsEveryNationAndEnglandAndWalesIsItsOwnDays() throws {
        let englandAndWales = try dayKeys("GB-ENG-WLS")
        let scotland = try dayKeys("GB-SCT")
        let northernIreland = try dayKeys("GB-NIR")
        let all = try dayKeys("GB")
        // 1.121.5 (owner, 8 Dec): bare GB / UK = England & Wales, Scotland and Northern Ireland together.
        XCTAssertEqual(all, Array(Set(englandAndWales + scotland + northernIreland)).sorted())
        XCTAssertEqual(try dayKeys("UK"), all)
        // St Andrew's Day is Scotland's, not England & Wales's.
        XCTAssertTrue(scotland.contains("2026-11-30"))
        XCTAssertFalse(englandAndWales.contains("2026-11-30"))
        XCTAssertTrue(all.contains("2026-11-30"))
    }

    func testTheDefaultRegionIsEnglandAndWales() {
        XCTAssertEqual(CanonicalBusinessEngine.defaultBankHolidayRegionId, "GB-ENG-WLS")
        XCTAssertEqual(CanonicalBusinessEngine.defaultBankHolidayRegionForCountry("GB"), "GB-ENG-WLS")
    }

    // MARK: Unbooked and leave cover (`ruleCalls`)

    func testEveryBankHolidayRuleCallMatchesThePackedScript() throws {
        let calls = try XCTUnwrap(try contract()["ruleCalls"] as? [[String: Any]])
        let wanted: Set<String> = ["unbookedLabourRows", "unbookedScanDays", "leaveCoverageRows"]
        let cases = calls.filter { wanted.contains($0["function"] as? String ?? "") }
        XCTAssertEqual(Set(cases.compactMap { $0["function"] as? String }), wanted)
        for entry in cases {
            let function = try XCTUnwrap(entry["function"] as? String)
            let input = try XCTUnwrap(entry["input"])
            let got = try XCTUnwrap(CanonicalBusinessEngine.callJSON(function, arguments: [input]), "\(function): no answer")
            XCTAssertEqual(canonicalJSON(got), canonicalJSON(entry["expected"] as Any), "\(function): \(entry["name"] ?? "")")
        }
    }

    /// The iPhone's own call site (Book labour, Daily Overview): nobody is unbooked on Christmas Day 2026 once the
    /// region's bank holidays are passed; without them everyone is (the bug build 29 fixes).
    func testNobodyIsUnbookedOnChristmasDayThroughTheSwiftCallSite() throws {
        func rows(on dayKey: String, bankHolidays: [String]) throws -> [CanonicalUnbookedLabourRow] {
            WarningsComputation.unbookedLabourRowsOnDay(
                day: try XCTUnwrap(CanonicalBusinessEngine.date(fromDayKey: dayKey)),
                users: [admin],
                operatives: [],
                operativeBookings: [],
                managerBookings: [],
                holidays: [],
                policy: .default,
                includeWeekends: false,
                excludedUserIds: [],
                bankHolidayDayKeys: bankHolidays
            )
        }
        let holidays = ["2026-12-25", "2026-12-28"]
        XCTAssertEqual(try rows(on: "2026-12-25", bankHolidays: []).count, 1, "guard: without bank holidays the admin is unbooked")
        XCTAssertTrue(try rows(on: "2026-12-25", bankHolidays: holidays).isEmpty, "25 Dec 2026: nobody unbooked")
        XCTAssertTrue(try rows(on: "2026-12-28", bankHolidays: holidays).isEmpty, "28 Dec 2026: nobody unbooked")
        XCTAssertEqual(try rows(on: "2026-12-29", bankHolidays: holidays).map(\.dayKey), ["2026-12-29"], "29 Dec is a working day")
    }

    /// Warnings and Home (the scan's snapshot): the same days drop out of the unbooked warnings.
    func testTheWarningScanListsNobodyOnTheBankHolidays() throws {
        func unbookedDays(bankHolidays: [String]) throws -> [String] {
            var input = WarningsComputationInput(
                operatives: [],
                bookings: [],
                projects: [],
                users: [admin],
                managerSiteBookings: [],
                holidayBookings: [],
                payrollTimePolicy: .default,
                warningDetection: .default,
                coverageStart: try XCTUnwrap(CanonicalBusinessEngine.date(fromDayKey: "2026-12-24")),
                coverageEnd: try XCTUnwrap(CanonicalBusinessEngine.date(fromDayKey: "2026-12-29")),
                materialOrderCutOffEnabled: false,
                materialCutOffOnSaturday: false,
                materialCutOffOnSunday: false,
                projectsWithTomorrowBookings: [],
                materialItemsForTomorrow: []
            )
            input.bankHolidayDayKeys = bankHolidays
            return WarningsComputation.generate(WarningsComputation.makeSnapshot(from: input))
                .filter { $0.type == .unbookedLabour }
                .compactMap { $0.occurrenceDate.map(OrganizationRulebookContext.dayKey) }
                .sorted()
        }
        XCTAssertEqual(try unbookedDays(bankHolidays: []), ["2026-12-24", "2026-12-25", "2026-12-28", "2026-12-29"])
        XCTAssertEqual(try unbookedDays(bankHolidays: ["2026-12-25", "2026-12-28"]), ["2026-12-24", "2026-12-29"])
    }

    private var admin: AppUser {
        AppUser(
            id: "TEST-ADMIN",
            email: "test.admin@site.test",
            organizationId: "org-test",
            role: .admin,
            firstName: "TEST",
            surname: "Admin",
            isActive: true,
            passwordSet: true,
            permissions: UserPermissions(adminAccess: true)
        )
    }

    /// The input structs carry the days to the script (key omitted when nil, as before).
    func testTheInputStructsSendBankHolidayDayKeys() throws {
        let input = CanonicalLeaveCoverageInput(
            startDayKey: "2026-12-21", endDayKey: "2026-12-27", day: nil, includeWeekends: false,
            excludedUserIds: nil, people: [], leave: [], bookings: [], bankHolidayDayKeys: ["2026-12-25"]
        )
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONEncoder().encode(input)) as? [String: Any])
        XCTAssertEqual(object["bankHolidayDayKeys"] as? [String], ["2026-12-25"])
        var none = input
        none.bankHolidayDayKeys = nil
        let bare = try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONEncoder().encode(none)) as? [String: Any])
        XCTAssertNil(bare["bankHolidayDayKeys"])
    }

    func testTheUnbookedScanSkipsChristmasDay() throws {
        let reference = LogicFixtures.day(2026, 12, 21, calendar: OrganizationRulebookContext.calendar)
        func scan(_ bankHolidays: [String]) -> [String]? {
            CanonicalBusinessEngine.unbookedScanDays(
                reference: reference,
                timeZone: "Europe/London",
                clashLookaheadMode: "endOfWorkingWeek",
                clashLookaheadDays: 7,
                paymentRunMode: "weekly",
                ranges: [],
                recurringRunStartDay: "monday",
                recurringRunEndDay: "friday",
                includeWeekends: false,
                bankHolidayDayKeys: bankHolidays
            )?.dayKeys
        }
        XCTAssertEqual(try XCTUnwrap(scan([])).last, "2026-12-25")
        XCTAssertEqual(scan(["2026-12-25"]), ["2026-12-21", "2026-12-22", "2026-12-23", "2026-12-24"])
    }
}
