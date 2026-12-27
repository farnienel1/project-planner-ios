//
//  TimesheetPayrollPolicy.swift
//  Project Planner
//
//  Shared rules for timesheet visibility, pay-run periods, and employment-type-aware rates.
//

import Foundation

struct WeekRange: Hashable {
    let start: Date
    let end: Date
    let title: String

    static func current(settings: OrganizationInvoicingSettings = .default) -> WeekRange {
        TimesheetPayrollPolicy.payPeriodContaining(referenceDate: Date(), settings: settings)
    }

    /// ISO week reconstruction — only for true weekly ranges. Prefer `periodMatchingStoredStart` for pay runs.
    static func from(start: Date) -> WeekRange {
        let cal = Calendar.current
        let normalized = cal.startOfDay(for: start)
        let weekStart = normalized.startOfISOWeek ?? normalized
        let end = cal.date(byAdding: .day, value: 6, to: weekStart) ?? weekStart
        return titled(start: weekStart, end: end, calendar: cal)
    }

    func offset(byWeeks weeks: Int) -> WeekRange {
        let cal = Calendar.current
        let shifted = cal.date(byAdding: .day, value: 7 * weeks, to: start) ?? start
        return .from(start: shifted)
    }

    static func titled(start: Date, end: Date, calendar: Calendar = .current) -> WeekRange {
        let s = calendar.startOfDay(for: start)
        let e = calendar.startOfDay(for: end)
        // `s` and `e` are midnights of `calendar`, so they are written in its zone (the company's, for every pay run).
        let style = Date.FormatStyle(date: .abbreviated, time: .omitted, timeZone: calendar.timeZone)
        let title = "\(s.formatted(style)) - \(e.formatted(style))"
        return WeekRange(start: s, end: e, title: title)
    }

    /// Point 119 (26 Dec): whether a search finds this pay run, in the short dates it is listed with ("16 Nov 2026") or the
    /// website's full ones ("16 – 30 November 2026", `paymentRunPeriodText`). `needle` is in small letters.
    func matchesSearch(_ needle: String) -> Bool {
        title.lowercased().contains(needle)
            || CanonicalBusinessEngine.paymentRunPeriodText(start: start, end: end)?.lowercased().contains(needle) == true
    }
}

enum TimesheetPayrollPolicy {
    /// Whether payroll amounts apply on a calendar day (self-employed only).
    static func isBillableSelfEmployedDay(_ user: AppUser, on day: Date, calendar: Calendar = .current) -> Bool {
        user.employmentType(on: calendar.startOfDay(for: day)) == .selfEmployed
    }

    /// The open organisation's business zone (`organizationTimeZone(countryCode)`, rulebook §1), never a fixed London.
    static var organizationTimeZone: String { OrganizationRulebookContext.timeZoneIdentifier }

    /// Pay run that **contains** `referenceDate`. The window comes from `timesheetPeriodFromInvoicing`.
    /// A nil script result is the reference day only, never a 1–15 or ISO-week window.
    static func payPeriodContaining(
        referenceDate: Date = Date(),
        settings: OrganizationInvoicingSettings,
        calendar: Calendar = CanonicalBusinessEngine.businessCalendar
    ) -> WeekRange {
        if let period = timesheetPeriod(referenceDate: referenceDate, settings: settings),
           let range = weekRange(for: period) {
            return range
        }
        let day = CanonicalBusinessEngine.businessCalendar.startOfDay(for: referenceDate)
        return WeekRange.titled(start: day, end: day, calendar: CanonicalBusinessEngine.businessCalendar)
    }

    /// A stored start and end stay that window. The live 1–15 setting does not rewrite a stored 1–7.
    static func periodMatchingStoredStart(
        _ storedStart: Date,
        storedEnd: Date? = nil,
        settings: OrganizationInvoicingSettings,
        calendar: Calendar = CanonicalBusinessEngine.businessCalendar
    ) -> WeekRange {
        let zone = organizationTimeZone
        let orgCalendar = CanonicalBusinessEngine.businessCalendar
        let startKey = CanonicalBusinessEngine.dayKeyInOrganizationZone(storedStart, timeZone: zone)
        let endKey = storedEnd.flatMap { CanonicalBusinessEngine.dayKeyInOrganizationZone($0, timeZone: zone) }
        let live = timesheetPeriod(referenceDate: Date(), settings: settings)
        if let startKey, let live,
           let resolved = CanonicalBusinessEngine.resolveTimesheetPeriod(
            storedStartDayKey: startKey,
            storedEndDayKey: endKey,
            currentPeriod: live
           ),
           let range = weekRange(for: resolved) {
            return range
        }
        let day = orgCalendar.startOfDay(for: storedStart)
        let end = storedEnd.map { orgCalendar.startOfDay(for: $0) } ?? day
        return WeekRange.titled(start: day, end: end, calendar: orgCalendar)
    }

    static func timesheetPeriod(
        referenceDate: Date = Date(),
        settings: OrganizationInvoicingSettings
    ) -> CanonicalBusinessEngine.CanonicalTimesheetPeriod? {
        guard let referenceDayKey = CanonicalBusinessEngine.dayKeyInOrganizationZone(
            referenceDate,
            timeZone: organizationTimeZone
        ) else {
            return nil
        }
        return CanonicalBusinessEngine.timesheetPeriodFromInvoicing(
            paymentRunMode: settings.paymentRunMode.rawValue,
            ranges: settings.paymentRunDateRanges.map {
                CanonicalBusinessEngine.CanonicalPaymentRunRange(startDay: $0.startDay, endDay: $0.endDay)
            },
            recurringRunStartDay: settings.recurringRunStartDay.rawValue,
            recurringRunEndDay: settings.recurringRunEndDay.rawValue,
            referenceDayKey: referenceDayKey,
            timeZone: organizationTimeZone
        )
    }

    static func weekRange(for period: CanonicalBusinessEngine.CanonicalTimesheetPeriod) -> WeekRange? {
        guard let start = CanonicalBusinessEngine.date(fromDayKey: period.startDayKey),
              let end = CanonicalBusinessEngine.date(fromDayKey: period.endDayKey) else {
            return nil
        }
        return WeekRange.titled(start: start, end: end, calendar: CanonicalBusinessEngine.businessCalendar)
    }

    /// Point 24 (26 Dec), RULEBOOK 1.190.0 `payRunListStartDayKey({ createdAt, storedDayKeys, timeZone })`: the first day a
    /// list of pay runs goes back to, the day the company was created. `createdAt`: the stored one only
    /// (`Organization.storedCreatedAt`). Nil = no bound (nothing stored, or the script did not answer): no run is left out.
    static func payRunListStartDayKey(createdAt: Date?, storedDayKeys: [String] = []) -> String? {
        let input: [String: Any] = [
            "createdAt": RulebookJSON.orNull(createdAt.map { $0.timeIntervalSince1970 * 1000 }),
            "storedDayKeys": storedDayKeys,
            "timeZone": organizationTimeZone,
        ]
        return CanonicalBusinessEngine.callJSON("payRunListStartDayKey", arguments: [input]) as? String
    }

    /// `notBeforeDayKey` (`payRunListStartDayKey`): a run that ends before it is left out, never one with a stored sheet
    /// (`observed`), as web `listSelectablePayPeriods`.
    static func selectablePayPeriods(
        settings: OrganizationInvoicingSettings,
        observed: [CanonicalBusinessEngine.CanonicalTimesheetPeriod] = [],
        referenceDate: Date = Date(),
        lookbackCount: Int = 120,
        notBeforeDayKey: String? = nil
    ) -> [WeekRange] {
        guard let referenceDayKey = CanonicalBusinessEngine.dayKeyInOrganizationZone(
            referenceDate,
            timeZone: organizationTimeZone
        ),
              let periods = CanonicalBusinessEngine.selectableTimesheetPaymentRunPeriods(
                current: settings.paymentRunWindow(),
                historicalWindows: settings.paymentRunHistory,
                observedPeriods: observed,
                referenceDayKey: referenceDayKey,
                lookbackCount: lookbackCount,
                timeZone: organizationTimeZone
              ) else {
            return []
        }
        let observedKeys = Set(observed.map { "\($0.startDayKey)|\($0.endDayKey)" })
        return periods.compactMap { period -> WeekRange? in
            if let notBeforeDayKey, period.source != "observed", period.endDayKey < notBeforeDayKey,
               !observedKeys.contains("\(period.startDayKey)|\(period.endDayKey)") { return nil }
            return weekRange(for: CanonicalBusinessEngine.CanonicalTimesheetPeriod(startDayKey: period.startDayKey, endDayKey: period.endDayKey))
        }
    }

    /// Most recent **completed** pay run (in arrears). Used for invoice generation of finished periods.
    static func timesheetWeekRange(
        for settings: OrganizationInvoicingSettings,
        referenceDate: Date = Date(),
        calendar: Calendar = CanonicalBusinessEngine.businessCalendar
    ) -> WeekRange {
        let orgCalendar = CanonicalBusinessEngine.businessCalendar
        let today = orgCalendar.startOfDay(for: referenceDate)
        let current = payPeriodContaining(referenceDate: today, settings: settings, calendar: orgCalendar)
        if current.end >= today {
            guard let dayBefore = orgCalendar.date(byAdding: .day, value: -1, to: current.start) else {
                return current
            }
            return payPeriodContaining(referenceDate: dayBefore, settings: settings, calendar: orgCalendar)
        }
        return current
    }

    /// Pay date for a completed timesheet period (when the user is considered paid).
    static func payDate(
        forPeriodEnding periodEnd: Date,
        settings: OrganizationInvoicingSettings,
        calendar: Calendar = .current
    ) -> Date? {
        let periodEndDay = calendar.startOfDay(for: periodEnd)

        if settings.paymentRunMode == .recurringTimeframe {
            if settings.paymentDateMode == .recurringDate {
                let dayAfterPeriod = calendar.date(byAdding: .day, value: 1, to: periodEndDay) ?? periodEndDay
                return nextCalendarWeekday(
                    settings.recurringPaymentDay,
                    onOrAfter: dayAfterPeriod,
                    calendar: calendar
                )
            }
            return specificMonthPayDate(after: periodEndDay, paymentDays: settings.normalizedPaymentDates, calendar: calendar)
        }

        return specificMonthPayDate(after: periodEndDay, paymentDays: settings.normalizedPaymentDates, calendar: calendar)
    }

    /// RULEBOOK 1.11.0 §8 `showsMyTimesheets(user, period, timeZone)`: My Timesheets exists for the open pay run only
    /// when the person is self-employed on at least one day of it. A PAYE person never sees My Timesheets. False when
    /// the script did not answer.
    static func canAccessMyTimesheets(
        user: AppUser,
        settings: OrganizationInvoicingSettings,
        referenceDate: Date = Date(),
        calendar: Calendar = .current
    ) -> Bool {
        _ = calendar
        let period = payPeriodContaining(referenceDate: referenceDate, settings: settings, calendar: CanonicalBusinessEngine.businessCalendar)
        return CanonicalBusinessEngine.showsMyTimesheets(
            person: CanonicalBusinessEngine.timesheetPerson(user),
            startDayKey: OrganizationRulebookContext.dayKey(period.start),
            endDayKey: OrganizationRulebookContext.dayKey(period.end),
            timeZone: OrganizationRulebookContext.timeZoneIdentifier
        ) ?? false
    }

    /// Whether a user should appear on a manager's operative-timesheet roster for a given week.
    static func shouldAppearInOperativeTimesheetRoster(
        user: AppUser,
        week: WeekRange,
        settings: OrganizationInvoicingSettings,
        referenceDate: Date = Date(),
        calendar: Calendar = .current
    ) -> Bool {
        guard user.isActive else { return false }
        guard user.participatesInTimesheets(on: referenceDate) else { return false }
        let isTimesheetEligibleRole =
            user.permissions.operativeMode
            || user.permissions.manager
            || user.permissions.adminAccess
            || user.role == .manager
            || user.role == .admin
        guard isTimesheetEligibleRole else { return false }

        if user.employmentType(on: referenceDate) == .selfEmployed {
            return true
        }

        let hasSelfEmployedDays = calendarDays(from: week.start, to: week.end, calendar: calendar)
            .contains { isBillableSelfEmployedDay(user, on: $0, calendar: calendar) }
        guard hasSelfEmployedDays else { return false }

        guard let payDate = payDate(forPeriodEnding: week.end, settings: settings, calendar: calendar) else {
            return true
        }
        return calendar.startOfDay(for: referenceDate) <= calendar.startOfDay(for: payDate)
    }

    /// Prior pay periods before the current (containing-today) period.
    /// Default ~5 years of semi-monthly runs (120) / weekly (~5 years).
    static func previousPayPeriods(
        before referenceDate: Date = Date(),
        count: Int = 120,
        settings: OrganizationInvoicingSettings,
        calendar: Calendar = CanonicalBusinessEngine.businessCalendar
    ) -> [WeekRange] {
        let orgCalendar = CanonicalBusinessEngine.businessCalendar
        var periods: [WeekRange] = []
        let current = payPeriodContaining(referenceDate: referenceDate, settings: settings, calendar: orgCalendar)
        var cursor = current.start
        for _ in 0..<max(1, count) {
            guard let dayBefore = orgCalendar.date(byAdding: .day, value: -1, to: cursor) else { break }
            let previous = payPeriodContaining(referenceDate: dayBefore, settings: settings, calendar: orgCalendar)
            if periods.contains(where: { orgCalendar.isDate($0.start, inSameDayAs: previous.start) }) { break }
            if orgCalendar.isDate(previous.start, inSameDayAs: current.start),
               orgCalendar.isDate(previous.end, inSameDayAs: current.end) {
                break
            }
            periods.append(previous)
            cursor = previous.start
        }
        return periods
    }

    static func calendarDays(from start: Date, to end: Date, calendar: Calendar = .current) -> [Date] {
        var days: [Date] = []
        var cursor = calendar.startOfDay(for: start)
        let endDay = calendar.startOfDay(for: end)
        while cursor <= endDay {
            days.append(cursor)
            guard let next = calendar.date(byAdding: .day, value: 1, to: cursor) else { break }
            cursor = next
        }
        return days
    }

    // MARK: - Private helpers

    private static func specificMonthPayDate(
        after periodEnd: Date,
        paymentDays: [Int],
        calendar: Calendar
    ) -> Date? {
        let sortedDays = paymentDays.sorted()
        guard !sortedDays.isEmpty else { return nil }

        var monthComponents = calendar.dateComponents([.year, .month], from: periodEnd)
        for day in sortedDays {
            monthComponents.day = day
            if let candidate = calendar.date(from: monthComponents),
               calendar.startOfDay(for: candidate) >= periodEnd {
                return calendar.startOfDay(for: candidate)
            }
        }

        guard let nextMonth = calendar.date(byAdding: .month, value: 1, to: periodEnd) else { return nil }
        var nextComponents = calendar.dateComponents([.year, .month], from: nextMonth)
        nextComponents.day = sortedDays[0]
        return nextComponents.date.map { calendar.startOfDay(for: $0) }
    }

    private static func nextCalendarWeekday(
        _ day: RecurringPaymentDay,
        onOrAfter date: Date,
        calendar: Calendar
    ) -> Date {
        let targetWeekday = day.calendarWeekday
        var cursor = calendar.startOfDay(for: date)
        for _ in 0..<7 {
            if calendar.component(.weekday, from: cursor) == targetWeekday {
                return cursor
            }
            cursor = calendar.date(byAdding: .day, value: 1, to: cursor) ?? cursor
        }
        return cursor
    }
}

extension RecurringPaymentDay {
    nonisolated var isoWeekOffset: Int {
        switch self {
        case .monday: return 0
        case .tuesday: return 1
        case .wednesday: return 2
        case .thursday: return 3
        case .friday: return 4
        case .saturday: return 5
        case .sunday: return 6
        }
    }

    /// `Calendar` weekday (Sunday = 1 … Saturday = 7).
    fileprivate nonisolated var calendarWeekday: Int {
        (isoWeekOffset + 1) % 7 + 1
    }
}

extension Date {
    nonisolated var startOfISOWeek: Date? {
        var cal = Calendar(identifier: .iso8601)
        cal.timeZone = .current
        let components = cal.dateComponents([.yearForWeekOfYear, .weekOfYear], from: self)
        return cal.date(from: components).map { Calendar.current.startOfDay(for: $0) }
    }
}
