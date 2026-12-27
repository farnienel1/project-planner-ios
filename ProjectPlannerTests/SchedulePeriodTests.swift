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
