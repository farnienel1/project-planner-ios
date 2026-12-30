import XCTest
@testable import Project_Planner

@MainActor
final class SchedulePeriodTests: XCTestCase {
    func testWeekStartsMondayAndSundayBelongsToThatWeek() {
        let calendar = OrganizationRulebookContext.calendar
        let sunday = LogicFixtures.day(2026, 10, 11, hour: 15, calendar: calendar)
        XCTAssertEqual(calendar.component(.weekday, from: sunday), 1)
        let range = WeekRange.from(start: sunday)
        XCTAssertEqual(calendar.component(.weekday, from: range.start), 2)
        XCTAssertEqual(calendar.component(.weekday, from: range.end), 1)
        XCTAssertEqual(calendar.dateComponents([.day], from: range.start, to: range.end).day, 6)
        XCTAssertTrue(calendar.isDate(range.start, inSameDayAs: LogicFixtures.day(2026, 10, 5, calendar: calendar)))
    }

    func testWeekContainingMonthEndStaysSevenDays() {
        let calendar = OrganizationRulebookContext.calendar
        let saturday = LogicFixtures.day(2026, 10, 31, calendar: calendar)
        let sunday = LogicFixtures.day(2026, 11, 1, calendar: calendar)
        let fromSaturday = WeekRange.from(start: saturday)
        let fromSunday = WeekRange.from(start: sunday)
        XCTAssertTrue(calendar.isDate(fromSaturday.start, inSameDayAs: fromSunday.start))
        XCTAssertTrue(calendar.isDate(fromSaturday.start, inSameDayAs: LogicFixtures.day(2026, 10, 26, calendar: calendar)))
        XCTAssertTrue(calendar.isDate(fromSaturday.end, inSameDayAs: sunday))
    }

    func testClockChangeWeekStaysMondayToSunday() {
        var settings = OrganizationInvoicingSettings.default
        settings.paymentRunMode = .recurringTimeframe
        settings.recurringRunStartDay = .monday
        settings.recurringRunEndDay = .sunday
        // Pay periods are organisation-zone days (RULEBOOK §1), not the device or runner zone.
        let calendar = OrganizationRulebookContext.calendar
        let changeoverSunday = LogicFixtures.day(2026, 10, 25, hour: 1, minute: 30, calendar: calendar)
        let period = TimesheetPayrollPolicy.payPeriodContaining(
            referenceDate: changeoverSunday,
            settings: settings,
            calendar: calendar
        )
        XCTAssertEqual(calendar.component(.weekday, from: period.start), 2)
        XCTAssertEqual(calendar.component(.weekday, from: period.end), 1)
        XCTAssertEqual(calendar.dateComponents([.day], from: period.start, to: period.end).day, 6)
        let day = calendar.startOfDay(for: changeoverSunday)
        XCTAssertTrue(day >= period.start && day <= period.end)

        let nextMonday = LogicFixtures.day(2026, 10, 26, hour: 9, calendar: calendar)
        let nextWeek = TimesheetPayrollPolicy.payPeriodContaining(
            referenceDate: nextMonday,
            settings: settings,
            calendar: calendar
        )
        XCTAssertFalse(calendar.isDate(nextWeek.start, inSameDayAs: period.start))
        XCTAssertEqual(calendar.component(.weekday, from: nextWeek.start), 2)
    }

    func testSundayStartWeekWrapsToTheFollowingSaturday() {
        var settings = OrganizationInvoicingSettings.default
        settings.paymentRunMode = .recurringTimeframe
        settings.recurringRunStartDay = .sunday
        settings.recurringRunEndDay = .saturday
        let calendar = Calendar.current
        let wednesday = LogicFixtures.day(2026, 10, 7, hour: 9, calendar: calendar)
        let period = InvoicingPeriodResolver.resolve(
            invoicing: settings,
            referenceDate: wednesday,
            calendar: calendar
        )
        XCTAssertEqual(calendar.component(.weekday, from: period.currentPeriodStart), 1)
        XCTAssertEqual(calendar.component(.weekday, from: period.currentPeriodEnd), 7)
        XCTAssertEqual(
            calendar.dateComponents([.day], from: period.currentPeriodStart, to: period.currentPeriodEnd).day,
            6
        )
        XCTAssertTrue(wednesday >= period.currentPeriodStart && wednesday <= period.currentPeriodEnd)
    }

    func testMonthEndAndLeapDayClampThePaymentRun() {
        let calendar = LogicFixtures.utc
        var settings = OrganizationInvoicingSettings.default
        settings.paymentRunMode = .dateRanges
        settings.paymentRunDateRanges = [
            PaymentRunDateRange(startDay: 1, endDay: 15),
            PaymentRunDateRange(startDay: 16, endDay: 31),
        ]
        let february = InvoicingPeriodResolver.resolve(
            invoicing: settings,
            referenceDate: LogicFixtures.day(2026, 2, 20, calendar: calendar),
            calendar: calendar
        )
        XCTAssertEqual(calendar.component(.day, from: february.currentPeriodStart), 16)
        XCTAssertEqual(calendar.component(.day, from: february.currentPeriodEnd), 28)

        let leap = InvoicingPeriodResolver.resolve(
            invoicing: settings,
            referenceDate: LogicFixtures.day(2028, 2, 20, calendar: calendar),
            calendar: calendar
        )
        XCTAssertEqual(calendar.component(.day, from: leap.currentPeriodEnd), 29)

        let january = InvoicingPeriodResolver.resolve(
            invoicing: settings,
            referenceDate: LogicFixtures.day(2026, 1, 31, calendar: calendar),
            calendar: calendar
        )
        XCTAssertEqual(calendar.component(.day, from: january.currentPeriodEnd), 31)

        let firstHalf = InvoicingPeriodResolver.resolve(
            invoicing: settings,
            referenceDate: LogicFixtures.day(2026, 3, 10, calendar: calendar),
            calendar: calendar
        )
        XCTAssertEqual(calendar.component(.day, from: firstHalf.currentPeriodStart), 1)
        XCTAssertEqual(calendar.component(.day, from: firstHalf.currentPeriodEnd), 15)
    }

    func testCompletedPayRunIsThePreviousHalfMonth() {
        let calendar = CanonicalBusinessEngine.businessCalendar
        var settings = OrganizationInvoicingSettings.default
        settings.paymentRunMode = .dateRanges
        settings.paymentRunDateRanges = [
            PaymentRunDateRange(startDay: 1, endDay: 15),
            PaymentRunDateRange(startDay: 16, endDay: 31),
        ]
        let completed = TimesheetPayrollPolicy.timesheetWeekRange(
            for: settings,
            referenceDate: LogicFixtures.day(2026, 10, 10, calendar: calendar),
            calendar: calendar
        )
        XCTAssertEqual(calendar.component(.month, from: completed.start), 9)
        XCTAssertEqual(calendar.component(.day, from: completed.start), 16)
        XCTAssertEqual(calendar.component(.day, from: completed.end), 30)
    }

    /// Rulebook 1.200.0: a weekly run of Monday to Friday has earlier runs too; the day before a Monday is on none of them.
    func testShortWeeklyRunHasEarlierRuns() {
        let calendar = CanonicalBusinessEngine.businessCalendar
        var settings = OrganizationInvoicingSettings.default
        settings.paymentRunMode = .recurringTimeframe
        settings.recurringRunStartDay = .monday
        settings.recurringRunEndDay = .friday
        let wednesday = LogicFixtures.day(2026, 10, 28, calendar: calendar)
        let earlier = TimesheetPayrollPolicy.previousPayPeriods(before: wednesday, count: 3, settings: settings)
        XCTAssertEqual(earlier.map { calendar.dateComponents([.month, .day], from: $0.start) }.map { [$0.month, $0.day] }, [[10, 19], [10, 12], [10, 5]])
        let completed = TimesheetPayrollPolicy.timesheetWeekRange(for: settings, referenceDate: wednesday)
        XCTAssertEqual(calendar.component(.day, from: completed.start), 19)
        XCTAssertEqual(calendar.component(.day, from: completed.end), 23)
    }

    // MARK: Payment runs after the setting was changed (rulebook 1.201.0 §4.5)

    private typealias StoredRun = CanonicalBusinessEngine.CanonicalTimesheetPeriod

    /// Half months, made weeks from Monday to Sunday on 10 February 2026.
    private func halfMonthsMadeWeeks() throws -> OrganizationInvoicingSettings {
        var before = OrganizationInvoicingSettings.default
        before.paymentRunMode = .dateRanges
        before.paymentRunDateRanges = [PaymentRunDateRange(startDay: 1, endDay: 15), PaymentRunDateRange(startDay: 16, endDay: 31)]
        var weeks = before
        weeks.paymentRunMode = .recurringTimeframe
        weeks.recurringRunStartDay = .monday
        weeks.recurringRunEndDay = .sunday
        weeks.paymentRunHistory = try XCTUnwrap(CanonicalBusinessEngine.paymentRunHistoryAfterChange(
            previous: before.paymentRunWindow(), next: weeks.paymentRunWindow(), existingHistory: [], recordedAtDayKey: "2026-02-10"
        ))
        return weeks
    }

    private func days(_ run: WeekRange) -> String {
        "\(OrganizationRulebookContext.dayKey(run.start))|\(OrganizationRulebookContext.dayKey(run.end))"
    }

    private func day(_ key: String) throws -> Date { try XCTUnwrap(CanonicalBusinessEngine.date(fromDayKey: key)) }

    /// A sheet is filed by its first day: the stored one is listed, never also the week that begins on the same day, and it
    /// is the current pay run while it holds today.
    func testAStoredSheetIsListedInPlaceOfTheRunWithItsFirstDay() throws {
        let settings = try halfMonthsMadeWeeks()
        let today = try day("2026-02-18")
        let present = TimesheetPayrollPolicy.payPeriodContaining(referenceDate: today, settings: settings)
        XCTAssertEqual(days(present), "2026-02-16|2026-02-22")

        let halfMonth = StoredRun(startDayKey: "2026-02-16", endDayKey: "2026-02-28")
        let listed = TimesheetPayrollPolicy.selectablePayPeriods(settings: settings, observed: [halfMonth], referenceDate: today)
        XCTAssertEqual(Set(listed.map(\.start)).count, listed.count, "no two runs with one first day")
        XCTAssertTrue(listed.map { days($0) }.contains("2026-02-16|2026-02-28"))
        XCTAssertFalse(listed.map { days($0) }.contains("2026-02-16|2026-02-22"))
        XCTAssertEqual(days(TimesheetPayrollPolicy.openPayRun(present: present, listed: listed, today: today)), "2026-02-16|2026-02-28")

        let without = TimesheetPayrollPolicy.selectablePayPeriods(settings: settings, referenceDate: today)
        XCTAssertEqual(TimesheetPayrollPolicy.openPayRun(present: present, listed: without, today: today), present)
        XCTAssertEqual(TimesheetPayrollPolicy.openPayRun(present: present, listed: [], today: today), present, "nothing read yet")
    }

    /// The stored sheet has ended: the days only the present run held are a run of their own, and that is the current one.
    func testTheDaysAfterAStoredSheetAreTheCurrentRun() throws {
        var settings = OrganizationInvoicingSettings.default
        settings.paymentRunMode = .dateRanges
        settings.paymentRunDateRanges = [PaymentRunDateRange(startDay: 1, endDay: 15), PaymentRunDateRange(startDay: 16, endDay: 31)]
        let today = try day("2026-10-12")
        let present = TimesheetPayrollPolicy.payPeriodContaining(referenceDate: today, settings: settings)
        let listed = TimesheetPayrollPolicy.selectablePayPeriods(
            settings: settings, observed: [StoredRun(startDayKey: "2026-10-01", endDayKey: "2026-10-07")], referenceDate: today
        )
        XCTAssertEqual(listed.prefix(2).map { days($0) }, ["2026-10-08|2026-10-15", "2026-10-01|2026-10-07"])
        XCTAssertEqual(days(TimesheetPayrollPolicy.openPayRun(present: present, listed: listed, today: today)), "2026-10-08|2026-10-15")
    }

    // MARK: One day, one pay run (rulebook 1.204.0 §4.5)

    /// Weeks from Monday to Sunday, made half months on 10 February 2026.
    private func weeksMadeHalfMonths() throws -> OrganizationInvoicingSettings {
        var before = OrganizationInvoicingSettings.default
        before.paymentRunMode = .recurringTimeframe
        before.recurringRunStartDay = .monday
        before.recurringRunEndDay = .sunday
        var halves = before
        halves.paymentRunMode = .dateRanges
        halves.paymentRunDateRanges = [PaymentRunDateRange(startDay: 1, endDay: 15), PaymentRunDateRange(startDay: 16, endDay: 31)]
        halves.paymentRunHistory = try XCTUnwrap(CanonicalBusinessEngine.paymentRunHistoryAfterChange(
            previous: before.paymentRunWindow(), next: halves.paymentRunWindow(), existingHistory: [], recordedAtDayKey: "2026-02-10"
        ))
        return halves
    }

    private func assertEveryDayOnce(_ runs: [WeekRange], line: UInt = #line) {
        let inOrder = runs.sorted { $0.start < $1.start }
        for (earlier, later) in zip(inOrder, inOrder.dropFirst()) {
            XCTAssertLessThan(earlier.end, later.start, "\(days(earlier)) and \(days(later)) share a day", line: line)
        }
    }

    /// The first run of the new setting begins on the first day no ended run of the old one holds, in the list and as the
    /// current run, and the runs before it are the old setting's own.
    func testAfterAChangeNoDayIsOnTwoPayRuns() throws {
        let halves = try weeksMadeHalfMonths()
        let changed = try day("2026-02-10")
        let current = TimesheetPayrollPolicy.payPeriodContaining(referenceDate: changed, settings: halves)
        XCTAssertEqual(days(current), "2026-02-09|2026-02-15", "the week to 8 February had ended")
        let listed = TimesheetPayrollPolicy.selectablePayPeriods(settings: halves, referenceDate: changed)
        XCTAssertEqual(listed.prefix(3).map { days($0) }, ["2026-02-09|2026-02-15", "2026-02-02|2026-02-08", "2026-01-26|2026-02-01"])
        assertEveryDayOnce(listed)
        XCTAssertEqual(TimesheetPayrollPolicy.previousPayPeriods(before: changed, count: 2, settings: halves).map { days($0) },
                       ["2026-02-02|2026-02-08", "2026-01-26|2026-02-01"])
        XCTAssertEqual(days(TimesheetPayrollPolicy.timesheetWeekRange(for: halves, referenceDate: changed)), "2026-02-02|2026-02-08")
        XCTAssertEqual(days(TimesheetPayrollPolicy.payPeriodContaining(referenceDate: try day("2026-02-16"), settings: halves)),
                       "2026-02-16|2026-02-28", "whole again from the next run on")

        let weeks = try halfMonthsMadeWeeks()
        XCTAssertEqual(days(TimesheetPayrollPolicy.payPeriodContaining(referenceDate: try day("2026-02-01"), settings: weeks)),
                       "2026-02-01|2026-02-01", "the one day left between 31 January and the first whole week")
        let weekly = TimesheetPayrollPolicy.selectablePayPeriods(settings: weeks, referenceDate: changed)
        XCTAssertTrue(weekly.map { days($0) }.contains("2026-01-16|2026-01-31"))
        XCTAssertFalse(weekly.map { days($0) }.contains("2026-01-26|2026-02-01"))
        assertEveryDayOnce(weekly)
    }

    /// Somebody who had begun the sheet of the run that was going on keeps it, and it is their current one; the weeks go on
    /// after it.
    func testASheetThatWasBegunKeepsItsDays() throws {
        let weeks = try halfMonthsMadeWeeks()
        let changed = try day("2026-02-10")
        let begun = StoredRun(startDayKey: "2026-02-01", endDayKey: "2026-02-15")
        let listed = TimesheetPayrollPolicy.selectablePayPeriods(settings: weeks, observed: [begun], referenceDate: changed)
        assertEveryDayOnce(listed)
        XCTAssertEqual(listed.prefix(2).map { days($0) }, ["2026-02-01|2026-02-15", "2026-01-16|2026-01-31"])
        let present = TimesheetPayrollPolicy.payPeriodContaining(referenceDate: changed, settings: weeks)
        XCTAssertEqual(days(present), "2026-02-09|2026-02-15")
        XCTAssertEqual(days(TimesheetPayrollPolicy.openPayRun(present: present, listed: listed, today: changed)), "2026-02-01|2026-02-15")

        let later = try day("2026-02-18")
        let next = TimesheetPayrollPolicy.selectablePayPeriods(settings: weeks, observed: [begun], referenceDate: later)
        assertEveryDayOnce(next)
        XCTAssertEqual(next.prefix(2).map { days($0) }, ["2026-02-16|2026-02-22", "2026-02-01|2026-02-15"])
    }

    /// Before their stored sheets were read the present setting's run is a guess where the setting was ever changed: here
    /// 9 to 15 February for somebody whose sheet is 1 to 15. My Timesheets does not open it until then.
    func testTheCurrentRunAwaitsTheSheetsOnlyWhereTheSettingWasChanged() throws {
        let changed = try halfMonthsMadeWeeks()
        XCTAssertTrue(TimesheetPayrollPolicy.currentRunAwaitsSheets(settings: changed, sheetsRead: false))
        XCTAssertFalse(TimesheetPayrollPolicy.currentRunAwaitsSheets(settings: changed, sheetsRead: true))
        XCTAssertFalse(TimesheetPayrollPolicy.currentRunAwaitsSheets(settings: .default, sheetsRead: false), "never changed: no wait")
    }

    private func source(_ path: String, from first: String, to last: String) throws -> String {
        let file = try String(
            contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent(path),
            encoding: .utf8
        )
        let start = try XCTUnwrap(file.range(of: first), first)
        let end = try XCTUnwrap(file.range(of: last, range: start.upperBound..<file.endIndex), last)
        return String(file[start.lowerBound..<end.lowerBound])
    }

    private func myTimesheetsSource() throws -> String {
        try source(
            "Project Planner/Views/InvoicingView.swift",
            from: "private struct MyTimesheetsHubView: View {", to: "\nstruct MyTimesheetView: View {"
        )
    }

    /// Fails unless every one of `steps` stands in `text`, one after the other.
    private func assertInOrder(_ steps: [String], in text: String, line: UInt = #line) {
        var from = text.startIndex
        for step in steps {
            guard let found = text.range(of: step, range: from..<text.endIndex) else {
                return XCTFail("missing or out of order: \(step)", line: line)
            }
            from = found.upperBound
        }
    }

    /// My Timesheets hands the stored sheets to the list and adds none itself.
    func testMyTimesheetsListsTheRunsOfTheRulebookOnly() throws {
        let hub = try myTimesheetsSource()
        XCTAssertEqual(hub.components(separatedBy: "selectablePayPeriods(\n").count, 2, "one list")
        XCTAssertTrue(hub.contains("observed: stored.compactMap"))
        XCTAssertFalse(hub.contains("previousPayPeriods"), "Pending follows the list")
    }

    /// A sheet stored without its last day is a run of one day in the list. Beside the run with that first day it is the same
    /// sheet, so it is neither listed nor counted twice; alone it keeps its row.
    func testASheetStoredWithoutItsLastDayIsListedOnce() throws {
        let settings = try halfMonthsMadeWeeks()
        let today = try day("2026-06-16")
        let current = TimesheetPayrollPolicy.payPeriodContaining(referenceDate: today, settings: settings)
        XCTAssertEqual(days(current), "2026-06-15|2026-06-21")
        let listed = TimesheetPayrollPolicy.selectablePayPeriods(
            settings: settings,
            observed: ["2026-06-15", "2026-05-04", "2026-05-06"].map { StoredRun(startDayKey: $0, endDayKey: $0) },
            referenceDate: today
        )
        XCTAssertTrue(listed.map { days($0) }.contains("2026-05-04|2026-05-04"), "the rulebook lists both")
        XCTAssertEqual(TimesheetPayrollPolicy.openPayRun(present: current, listed: listed, today: today), current)

        let past = TimesheetPayrollPolicy.pastRuns(listed: listed, current: current).map { days($0) }
        XCTAssertEqual(past.filter { $0.hasPrefix("2026-05-04") }, ["2026-05-04|2026-05-10"])
        XCTAssertEqual(past.filter { $0.hasPrefix("2026-05-06") }, ["2026-05-06|2026-05-06"], "no other run has its first day")
        XCTAssertEqual(past.filter { $0.hasPrefix("2026-06-15") }, [], "the sheet of the current run")
        XCTAssertEqual(past.count, listed.count - 3)

        // Whoever opens the week opens that sheet, also when it is filed under a former login.
        func oneDay(_ key: String) throws -> WeekRange { WeekRange.titled(start: try day(key), end: try day(key)) }
        XCTAssertEqual(days(TimesheetPayrollPolicy.runOfSheet(try oneDay("2026-05-04"), listed: listed)), "2026-05-04|2026-05-10")
        XCTAssertEqual(days(TimesheetPayrollPolicy.runOfSheet(try oneDay("2026-05-06"), listed: listed)), "2026-05-06|2026-05-06")
        XCTAssertEqual(TimesheetPayrollPolicy.runOfSheet(current, listed: listed), current)
    }

    /// The triangle of the My Timesheets card looks at the days its row there has: those the sheet is stored with.
    func testTheTriangleReadsTheDaysTheSheetIsStoredWith() throws {
        let settings = try halfMonthsMadeWeeks()
        let week = WeekRange.titled(start: try day("2026-02-16"), end: try day("2026-02-22"))
        func run(_ storedEnd: String?) throws -> String {
            days(TimesheetPayrollPolicy.runAsStored(week, storedEnd: try storedEnd.map { try day($0) }, settings: settings))
        }
        XCTAssertEqual(try run("2026-02-28"), "2026-02-16|2026-02-28", "a half month of the earlier setting")
        XCTAssertEqual(try run("2026-02-22"), "2026-02-16|2026-02-22")
        XCTAssertEqual(try run(nil), "2026-02-16|2026-02-22", "no last day known")
        XCTAssertEqual(try run("2026-02-16"), "2026-02-16|2026-02-22", "stored without its last day, never a single day")

        let triangle = try source(
            "Project Planner/Core/Rulebook+SignedTimesheetChanges.swift",
            from: "func ownSheetTriangleMessage(", to: "\n    }\n"
        )
        assertInOrder([
            "storedPeriodEnd(userId: user.id, weekStart: run.start)", "runAsStored(run, storedEnd: storedEnd",
            "revisionDue(draft: draft, user: user, period: period)", "change(draft: draft, user: user, period: period)",
        ], in: triangle)
    }

    /// My Timesheets while the sheets are read: another company's are not kept under the open one, what this phone knew of a
    /// former login's sheet outlives a read that failed, and a timesheet opened meanwhile keeps its row.
    func testMyTimesheetsStaysAsItIsUnderAnOpenTimesheet() throws {
        let hub = try myTimesheetsSource()
        let load = try source(
            "Project Planner/Views/InvoicingView.swift",
            from: "private func loadPastWeeks(changed: Bool = false) async {", to: "\n    }\n"
        )
        assertInOrder([
            "await firebaseBackend.listPersonTimesheetStates(",
            "guard organizationIdsMatch(organizationId, orgId) else { return }",
            "TimesheetDraftStore.rememberBounds(", "TimesheetDraftStore.save(",
            ".merging(onPhone.otherIds) { read, _ in read }",
            "if isOnScreen {", "aliasSheetIds = sheetIds", "listedRuns = runs", "}",
            "TimesheetDraftStore.refreshFromCloud(", "userId: sheetIds[periodIdentity(week)] ?? userId",
        ], in: load)
        XCTAssertEqual(load.components(separatedBy: "listedRuns = ").count, 2, "drawn once, before the sheets are read one by one")
        XCTAssertEqual(load.components(separatedBy: "aliasSheetIds = ").count, 2)

        XCTAssertTrue(hub.contains("destination().onAppear { isOnScreen = false }"))
        // The row goes once the list is on the screen and the page is gone: a swipe back let go half-way is the first alone.
        assertInOrder([
            "if isOnScreen && !isPendingPageShown { openPendingRun = nil }", "if week == openPendingRun { return true }",
            "ForEach(pending, id: \\.self)", "openPendingRun = week", "isPendingPageShown = true",
            "guard week == openPendingRun else { return }", "isPendingPageShown = false", "forgetOpenPendingRunWhenBack()",
            "isOnScreen = true", "forgetOpenPendingRunWhenBack()",
        ], in: hub)
        XCTAssertEqual(hub.components(separatedBy: "openPendingRun = nil").count, 2)
    }

    /// The setting was changed after the notice was sent: no sheet is stored for its first day, and the run that opens begins on
    /// another one. The sheet stored for that day is opened with its own days and id, never blank.
    func testALinkAsksForTheSheetOfTheRunItOpens() async throws {
        let settings = try halfMonthsMadeWeeks()
        let today = try day("2026-06-16")
        typealias Sheets = [String: [String: [String: Any]]]
        func open(_ first: String, _ sheets: Sheets, failing: String? = nil) async throws -> (run: String, userId: String?, asked: [String]) {
            var asked: [String] = []
            let linked = try await TimesheetPayrollPolicy.payRunOfLink(
                try day(first), ids: ["U1", "INVITE-1"], settings: settings, referenceDate: today
            ) { id, start in
                let key = OrganizationRulebookContext.dayKey(start)
                asked.append("\(id) \(key)")
                if key == failing { throw NSError(domain: "FIRFirestoreErrorDomain", code: 14) }
                return sheets[id]?[key]
            }
            return (days(linked.run), linked.sheet?.userId, asked)
        }
        let halfMonth: [String: Any] = ["weekEndKey": "2026-02-15"]

        let stored = try await open("2026-02-01", ["U1": ["2026-02-01": halfMonth]])
        XCTAssertEqual(stored.run, "2026-02-01|2026-02-15")
        XCTAssertEqual(stored.asked, ["U1 2026-02-01"], "found at once")

        // 4 February: the week of the 2nd opens.
        let before = try await open("2026-02-04", ["INVITE-1": ["2026-02-02": halfMonth]])
        XCTAssertEqual(before.run, "2026-02-02|2026-02-15")
        XCTAssertEqual(before.userId, "INVITE-1")
        XCTAssertEqual(before.asked, ["U1 2026-02-04", "INVITE-1 2026-02-04", "U1 2026-02-02", "INVITE-1 2026-02-02"])
        let noLastDay = try await open("2026-02-04", ["U1": ["2026-02-02": [:]]])
        XCTAssertEqual(noLastDay.run, "2026-02-02|2026-02-08")
        XCTAssertEqual(noLastDay.userId, "U1")

        let none = try await open("2026-02-04", [:])
        XCTAssertEqual(none.run, "2026-02-02|2026-02-08")
        XCTAssertNil(none.userId)
        let sameDay = try await open("2026-02-16", [:])
        XCTAssertEqual(sameDay.run, "2026-02-16|2026-02-22")
        XCTAssertEqual(sameDay.asked.count, 2, "asked once")

        do {
            _ = try await open("2026-02-04", [:], failing: "2026-02-02")
            XCTFail("a sheet that could not be read was taken for none")
        } catch {}
    }

    /// A notification carries the first day only. The stored sheet says which run it is; without one the listed run with that
    /// first day, else the run of the present setting around the day.
    func testTheRunOfALinkWithAFirstDayOnly() throws {
        let settings = try halfMonthsMadeWeeks()
        let today = try day("2026-06-16")
        func run(_ first: String, _ stored: TimesheetSheetTarget.StoredSheet?, named: WeekRange? = nil) throws -> String {
            days(TimesheetPayrollPolicy.payRunOfFirstDay(
                try day(first), stored: stored, namedRun: named, settings: settings, referenceDate: today
            ))
        }
        func sheet(_ last: String?) throws -> TimesheetSheetTarget.StoredSheet {
            TimesheetSheetTarget.StoredSheet(userId: "U1", lastDay: try last.map { try day($0) })
        }
        XCTAssertEqual(try run("2026-02-01", sheet("2026-02-15")), "2026-02-01|2026-02-15", "a half month of the earlier setting")
        XCTAssertEqual(try run("2026-02-16", sheet("2026-02-28")), "2026-02-16|2026-02-28", "not the listed week of 16 February")
        XCTAssertEqual(try run("2026-02-16", nil), "2026-02-16|2026-02-22", "the listed week")
        XCTAssertEqual(try run("2026-01-01", nil), "2026-01-01|2026-01-15", "a listed run of the earlier setting")
        XCTAssertEqual(try run("2026-02-04", nil), "2026-02-02|2026-02-08", "never a single day")
        XCTAssertEqual(try run("2026-02-04", sheet(nil)), "2026-02-04|2026-02-08", "stored without its last day")
        // Payrun Snapshot names both days.
        let named = WeekRange.titled(start: try day("2026-02-01"), end: try day("2026-02-15"))
        XCTAssertEqual(try run("2026-02-01", nil, named: named), "2026-02-01|2026-02-15")
        XCTAssertEqual(try run("2026-02-01", sheet(nil), named: named), "2026-02-01|2026-02-15")
    }

    /// "Invoicing period" on the Weekly report's PDF and Excel: the run that holds the report's last day, of the setting in use
    /// then, not the run of today.
    func testTheWeeklyReportNamesTheRunOfItsLastDay() throws {
        let settings = try halfMonthsMadeWeeks()
        func named(_ lastDay: String, _ settings: OrganizationInvoicingSettings) throws -> String {
            let run = InvoicingPeriodResolver.reportPeriod(invoicing: settings, lastDay: try day(lastDay))
            return "\(OrganizationRulebookContext.dayKey(run.currentPeriodStart))|\(OrganizationRulebookContext.dayKey(run.currentPeriodEnd))"
        }
        XCTAssertEqual(try named("2026-01-20", settings), "2026-01-16|2026-01-31", "a half month of the setting before")
        XCTAssertEqual(try named("2026-02-18", settings), "2026-02-16|2026-02-22")
        XCTAssertEqual(try named("2026-06-21", settings), "2026-06-15|2026-06-21")

        // Older data with days on no run: the run the present setting gives for the day.
        var gaps = OrganizationInvoicingSettings.default
        gaps.paymentRunMode = .dateRanges
        gaps.paymentRunDateRanges = [PaymentRunDateRange(startDay: 1, endDay: 7), PaymentRunDateRange(startDay: 15, endDay: 22)]
        XCTAssertEqual(try named("2026-06-10", gaps), "2026-06-15|2026-06-22")

        let export = try source(
            "Project Planner/Views/WeeklyReportView.swift", from: "= try buildExportSections()", to: "WeeklyReportExportBuilder.makeExports("
        )
        assertInOrder([
            "let run = InvoicingPeriodResolver.reportPeriod(invoicing: invoicingSettings, lastDay: reportEndDay)",
            "invoicingPeriodLabel: run.currentPeriodLabel",
            "context.pdfInvoicingPeriod = CanonicalBusinessEngine.paymentRunPeriodText(start: run.currentPeriodStart, end: run.currentPeriodEnd)",
        ], in: export)
    }

    /// 1.36: quick select picks organisation-zone days (the days bookings are stored on), not the phone's days.
    func testQuickSelectSkipsWeekends() {
        var selected = Set<Date>()
        let calendar = OrganizationRulebookContext.calendar
        let friday = LogicFixtures.day(2026, 10, 2, calendar: calendar)
        ScheduleDateSelectionPolicy.quickSelect(count: 3, into: &selected, startingFrom: friday)
        let days = selected.sorted()
        XCTAssertEqual(days.count, 3)
        XCTAssertTrue(days.allSatisfy { PayrollTimePolicyCatalog.isWeekday($0, calendar: calendar) })
        XCTAssertTrue(calendar.isDate(days[0], inSameDayAs: friday))
        XCTAssertTrue(calendar.isDate(days[1], inSameDayAs: LogicFixtures.day(2026, 10, 5, calendar: calendar)))
        XCTAssertTrue(calendar.isDate(days[2], inSameDayAs: LogicFixtures.day(2026, 10, 6, calendar: calendar)))
        XCTAssertEqual(days.map { OrganizationRulebookContext.dayKey($0) }, ["2026-10-02", "2026-10-05", "2026-10-06"])
        XCTAssertTrue(days.allSatisfy { calendar.startOfDay(for: $0) == $0 }, "organisation-zone midnights")
    }
}
