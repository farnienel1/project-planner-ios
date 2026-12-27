import XCTest
@testable import Project_Planner

/// A day that is chosen, or that a rule asks about, is the company's (RULEBOOK §1, guardrail 2). Five date pickers showed
/// the phone's days and were read in the company's, so a phone in another zone saved the day before or after the one that
/// was tapped; the User Timesheets fallback and a day stored as text used the phone's calendar and UTC.
@MainActor
final class CompanyDayChoicesTests: XCTestCase {
    private var savedDefaultZone: TimeZone!

    override func setUp() async throws {
        savedDefaultZone = NSTimeZone.default
        OrganizationRulebookContext.update(from: Organization(firestoreDocumentId: "TEST-ORG-US", name: "TEST-Company US", countryCode: "US"))
    }

    override func tearDown() async throws {
        NSTimeZone.default = savedDefaultZone
        OrganizationRulebookContext.update(from: nil)
    }

    /// The same check with the phone west of the company, in its zone, and east of it.
    private func onPhones(_ body: (String) throws -> Void) rethrows {
        for zone in ["America/Los_Angeles", "America/New_York", "Europe/London", "Pacific/Auckland"] {
            NSTimeZone.default = TimeZone(identifier: zone)!
            try body(zone)
        }
    }

    private func midnight(_ dayKey: String) throws -> Date {
        try XCTUnwrap(OrganizationRulebookContext.date(fromDayKey: dayKey))
    }

    private var appRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Project Planner")
    }

    private func source(_ path: String) throws -> String {
        try String(contentsOf: appRoot.appendingPathComponent(path), encoding: .utf8)
    }

    // MARK: Date pickers

    /// Every date picker in the app is given the company's time zone within its own modifiers, or in the group it stands in.
    func testEveryDatePickerShowsTheCompanysDays() throws {
        let walker = try XCTUnwrap(FileManager.default.enumerator(at: appRoot, includingPropertiesForKeys: nil))
        var found = 0
        var phoneZone: [String] = []
        for case let url as URL in walker where url.pathExtension == "swift" {
            let lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: "\n")
            for (index, line) in lines.enumerated() where line.contains("DatePicker(") && !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                found += 1
                let following = lines[index..<min(index + 24, lines.count)]
                if !following.contains(where: { $0.contains(".environment(\\.timeZone, ") }) {
                    phoneZone.append("\(url.lastPathComponent):\(index + 1)")
                }
            }
        }
        XCTAssertGreaterThan(found, 40, "the scan found the app sources")
        XCTAssertEqual(phoneZone, [], "a date picker shows the phone's days; give it the company's calendar and time zone")
    }

    /// The pickers that had neither: the calendar's own zone follows the company too.
    func testTheRepairedPickersHaveTheCompanysCalendar() throws {
        for (path, pickers) in [
            ("Views/PayrunSnapshotView.swift", ["$customStart", "$customEnd"]),
            ("Views/Overtime/OvertimeViews.swift", ["$start, displayed", "$end, displayed"]),
            ("Views/ProjectsView.swift", ["$startDate", "$endDate"]),
            ("Views/MyScheduleView.swift", ["set: { applySelectedDay($0) }"]),
            ("Views/OrganisationWorkingHoursView.swift", ["$scheduleEffectiveDate"]),
        ] {
            let text = try source(path)
            for picker in pickers {
                let at = try XCTUnwrap(text.range(of: picker), picker)
                let next = text[at.upperBound...].components(separatedBy: "\n").prefix(8).joined(separator: "\n")
                XCTAssertTrue(next.contains(".environment(\\.calendar, OrganizationRulebookContext.calendar)"), "\(path) \(picker)")
                XCTAssertTrue(next.contains(".environment(\\.timeZone, OrganizationRulebookContext.timeZone)"), "\(path) \(picker)")
            }
        }
    }

    /// Schedule change (working hours): the first day that can be chosen is the company's tomorrow, and it is sent as that.
    func testAWorkingHoursChangeStartsOnTheCompanysTomorrow() throws {
        // 14 July, 21:00 in New York: already the 15th in London and Auckland.
        let evening = try XCTUnwrap(CanonicalBusinessEngine.date(fromIso: "2026-07-15T01:00:00Z"))
        try onPhones { zone in
            let first = BookingDay.organizationToday(plus: 1, now: evening)
            XCTAssertEqual(first, try midnight("2026-07-15"), zone)
            XCTAssertEqual(OrganizationRulebookContext.dayKey(first), "2026-07-15", zone)
            XCTAssertNil(CanonicalBusinessEngine.payrollTimePolicyScheduleDateError(
                effectiveFrom: OrganizationRulebookContext.dayKey(first), todayKey: OrganizationRulebookContext.dayKey(evening)
            ), zone)
        }
        XCTAssertTrue(try source("Views/OrganisationWorkingHoursView.swift").contains("BookingDay.organizationToday(plus: 1)"))
        XCTAssertTrue(try source("FirebaseBackend.swift").contains("let effectiveKey = OrganizationRulebookContext.dayKey(effectiveFrom)"))
    }

    // MARK: User Timesheets

    /// The list used when the rulebook's queue does not answer: a day of the run on which the person is self-employed, as
    /// `showsMyTimesheets` says, by the company's days.
    func testThePayRunListAsksTheRulebookByTheCompanysDays() throws {
        var person = LogicFixtures.selfEmployedUser()
        person.employmentType = .paye
        person.employmentTypeTransitionFrom = .selfEmployed
        person.employmentTypeEffectiveAt = try midnight("2026-07-16")
        let first = WeekRange.titled(start: try midnight("2026-07-01"), end: try midnight("2026-07-15"))
        let second = WeekRange.titled(start: try midnight("2026-07-16"), end: try midnight("2026-07-31"))
        var inactive = LogicFixtures.selfEmployedUser()
        inactive.isActive = false
        onPhones { zone in
            XCTAssertTrue(TimesheetPayrollPolicy.shouldAppearInOperativeTimesheetRoster(user: person, week: first), zone)
            XCTAssertFalse(TimesheetPayrollPolicy.shouldAppearInOperativeTimesheetRoster(user: person, week: second), zone)
            XCTAssertTrue(TimesheetPayrollPolicy.shouldAppearInOperativeTimesheetRoster(user: LogicFixtures.selfEmployedUser(), week: second), zone)
            XCTAssertFalse(TimesheetPayrollPolicy.shouldAppearInOperativeTimesheetRoster(user: inactive, week: first), zone)
        }
    }

    /// Sunday 23:30 in New York belongs to the week that began on the Monday before, on every phone.
    func testAWeekIsTheCompanysMondayToSunday() throws {
        let sundayNight = try midnight("2026-07-19").addingTimeInterval(23.5 * 3600)
        try onPhones { zone in
            let week = WeekRange.from(start: sundayNight)
            XCTAssertEqual(week.start, try midnight("2026-07-13"), zone)
            XCTAssertEqual(week.end, try midnight("2026-07-19"), zone)
        }
    }

    // MARK: A day stored as text

    /// `documentDayKey` (RULEBOOK §1): a plain day is that day in every time zone. It was read as midnight UTC, the evening
    /// before in New York.
    func testADayStoredAsTextIsThatDay() throws {
        for org in [Organization(firestoreDocumentId: "TEST-ORG-US", name: "TEST-Company US", countryCode: "US"), nil] {
            OrganizationRulebookContext.update(from: org)
            try onPhones { zone in
                for day in ["2026-07-15", "2026-01-15"] {
                    XCTAssertEqual(firestoreDate(day), try midnight(day), zone)
                    let rulebook = CanonicalBusinessEngine.callJSON("documentDayKey", arguments: [day, OrganizationRulebookContext.timeZoneIdentifier]) as? String
                    XCTAssertEqual(firestoreDate(day).map { OrganizationRulebookContext.dayKey($0) }, rulebook, zone)
                }
                XCTAssertEqual(TimesheetSheetTarget.startDayKey(of: ["weekStart": "2026-07-16"]), "2026-07-16", zone)
            }
        }
        // A day that does not exist is the day the rulebook makes of it (30 February is 2 March), as on the website.
        let noSuchDay = CanonicalBusinessEngine.callJSON("documentDayKey", arguments: ["2026-02-30", OrganizationRulebookContext.timeZoneIdentifier]) as? String
        XCTAssertEqual(noSuchDay, "2026-03-02")
        XCTAssertEqual(firestoreDate("2026-02-30").map { OrganizationRulebookContext.dayKey($0) }, noSuchDay)
        XCTAssertNil(firestoreDate("not a day"))
        // An instant stays the instant it is.
        XCTAssertEqual(firestoreDate("2026-07-15T04:00:00Z"), CanonicalBusinessEngine.date(fromIso: "2026-07-15T04:00:00Z"))
    }

    // MARK: Edit user: the rate

    /// A rate typed on a page that opened with a day rate is never saved per hour, nor the other way round.
    func testARateIsNotSavedUnderABasisAColleagueChanged() throws {
        var day = LogicFixtures.selfEmployedUser()
        day.payBasis = "day"
        var hourly = day
        UserStore.applyStoredPay(to: &hourly, basis: "hourly", amount: 22)
        var otherAmount = day
        UserStore.applyStoredPay(to: &otherAmount, basis: "day", amount: 250)
        var none = day
        UserStore.applyStoredPay(to: &none, basis: "day", amount: nil)

        let sentence = "Pay settings changed while this form was open and could not be reloaded. Reopen this person before saving."
        XCTAssertEqual(UserStore.payBasisChangedRefusal(opened: day, stored: hourly), sentence)
        XCTAssertEqual(UserStore.payBasisChangedRefusal(opened: hourly, stored: day), sentence)
        XCTAssertEqual(UserStore.payBasisChangedRefusal(opened: none, stored: hourly), sentence, "the empty field said Day rate")
        XCTAssertNil(UserStore.payBasisChangedRefusal(opened: day, stored: otherAmount))
        XCTAssertNil(UserStore.payBasisChangedRefusal(opened: none, stored: day))
        XCTAssertNil(UserStore.payBasisChangedRefusal(opened: hourly, stored: hourly))
    }

    /// Both saves of a rate ask before anything is written.
    func testBothRateSavesAskFirst() throws {
        let store = try source("Core/UserStore.swift")
        for (function, question, write) in [
            ("func updateOperativeProfileFields(", "payBasisChangedRefusal(opened: user, stored: original)", "try await firebaseBackend.updateOperativeProfileMetadata("),
            ("func updateManagerDayRate(", "payBasisChangedRefusal(opened: user, stored: row)", "try await firebaseBackend.updateUserDayRateMetadata("),
        ] {
            let start = try XCTUnwrap(store.range(of: function), function)
            let asked = try XCTUnwrap(store.range(of: question, range: start.upperBound..<store.endIndex), function)
            let refused = try XCTUnwrap(store.range(of: "errorMessage = basisRefusal", range: asked.upperBound..<store.endIndex), function)
            let written = try XCTUnwrap(store.range(of: write, range: start.upperBound..<store.endIndex), function)
            XCTAssertLessThan(refused.lowerBound, written.lowerBound, function)
        }
    }

    /// While the person's pay is still being read the row does not say "Day rate": they can be paid by the hour.
    func testTheRateRowIsNotNamedBeforeThePayIsRead() throws {
        XCTAssertEqual(ManageUserDayRateEditRow.label(isHourly: nil), "Pay rate")
        XCTAssertEqual(ManageUserDayRateEditRow.label(isHourly: true), "Hourly rate")
        XCTAssertEqual(ManageUserDayRateEditRow.label(isHourly: false), "Day rate")
        XCTAssertTrue(try source("Views/ManageUsersView.swift").contains("isHourly: payRecordLoading ? nil : UserStore.storedPay(of: payBaselineUser).basis == \"hourly\""))
    }
}
