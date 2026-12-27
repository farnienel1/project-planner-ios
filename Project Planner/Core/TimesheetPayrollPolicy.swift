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

    /// The company's Monday to Sunday week holding `start` (`organizationWeekDayKeys`). Only for true weekly ranges: prefer
    /// `periodMatchingStoredStart` for pay runs.
    static func from(start: Date) -> WeekRange {
        let cal = OrganizationRulebookContext.calendar
        let weekStart = OrganizationWeekSupport.weekStart(containing: start)
        let end = cal.date(byAdding: .day, value: 6, to: weekStart) ?? weekStart
        return titled(start: weekStart, end: end, calendar: cal)
    }

    static func titled(start: Date, end: Date, calendar: Calendar = OrganizationRulebookContext.calendar) -> WeekRange {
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

    /// A run as `selectablePayPeriods` takes a stored one (`observed`).
    static func storedRun(_ week: WeekRange) -> CanonicalBusinessEngine.CanonicalTimesheetPeriod? {
        guard let start = CanonicalBusinessEngine.dayKeyInOrganizationZone(week.start),
              let end = CanonicalBusinessEngine.dayKeyInOrganizationZone(week.end) else { return nil }
        return CanonicalBusinessEngine.CanonicalTimesheetPeriod(startDayKey: start, endDayKey: end)
    }

    /// RULEBOOK 1.201.0 §4.5 (website My Timesheets, `openRun`): the current pay run, `present`, unless a stored sheet of
    /// another run has its first day. The two would be one sheet, so `listed` (`selectablePayPeriods`) holds the stored run
    /// in its place, and the current one is the listed run that holds today.
    static func openPayRun(present: WeekRange, listed: [WeekRange], today: Date = Date()) -> WeekRange {
        let sameStart = listed.filter { $0.start == present.start }
        guard !sameStart.isEmpty, !sameStart.contains(where: { $0.end == present.end }) else { return present }
        let day = CanonicalBusinessEngine.businessCalendar.startOfDay(for: today)
        return listed.first { $0.start <= day && $0.end >= day } ?? present
    }

    /// RULEBOOK 1.201.0 §4.5: the run of a stored sheet in the list. A sheet stored without its last day is listed as a run of
    /// one day; a sheet is filed by its first day, so it is the sheet of the other listed run with that first day. `run` itself
    /// when there is none.
    static func runOfSheet(_ run: WeekRange, listed: [WeekRange]) -> WeekRange {
        guard run.start == run.end else { return run }
        return listed.first { $0.start == run.start && $0.end != run.end } ?? run
    }

    /// The listed runs beside the current one, each sheet once (`runOfSheet`).
    static func pastRuns(listed: [WeekRange], current: WeekRange) -> [WeekRange] {
        let runs = [current] + listed
        return listed.filter { run in
            guard run.start != current.start || run.end != current.end else { return false }
            return runOfSheet(run, listed: runs) == run
        }
    }

    /// `run` of the payment run settings with the last day (`storedEnd`) the sheet of its first day is stored with: it may be
    /// one of an earlier setting. `run` itself for a sheet stored without its last day, or none.
    static func runAsStored(_ run: WeekRange, storedEnd: Date?, settings: OrganizationInvoicingSettings) -> WeekRange {
        guard let storedEnd, storedEnd > run.start else { return run }
        return periodMatchingStoredStart(run.start, storedEnd: storedEnd, settings: settings)
    }

    /// RULEBOOK 1.201.0 §4.5 "A first day alone does not say which run" (website `payRunOfFirstDay`): the run a link means
    /// that carries the first day only. The run of the person's stored sheet (`stored`) first: it may be one of an earlier
    /// setting. Then the run the link names itself (`namedRun`: Payrun Snapshot), the listed run with that first day, or the
    /// run of the present setting around the day. A sheet stored without its last day keeps its first day.
    static func payRunOfFirstDay(
        _ firstDay: Date,
        stored: TimesheetSheetTarget.StoredSheet?,
        namedRun: WeekRange? = nil,
        settings: OrganizationInvoicingSettings,
        referenceDate: Date = Date()
    ) -> WeekRange {
        let calendar = CanonicalBusinessEngine.businessCalendar
        let start = calendar.startOfDay(for: firstDay)
        if let lastDay = stored?.lastDay, calendar.startOfDay(for: lastDay) >= start {
            return WeekRange.titled(start: start, end: lastDay, calendar: calendar)
        }
        if let namedRun { return namedRun }
        if let listed = selectablePayPeriods(settings: settings, referenceDate: referenceDate).first(where: { $0.start == start }) {
            return listed
        }
        let around = payPeriodContaining(referenceDate: start, settings: settings, calendar: calendar)
        return stored == nil ? around : WeekRange.titled(start: start, end: around.end, calendar: calendar)
    }

    /// `payRunOfFirstDay` with the person's stored sheet, asked under every id in `ids` (`read`: one id, one first day). With no
    /// sheet for the first day of the link the run may begin on another day (the setting was changed): a sheet stored for that
    /// day is the one that opens, so it is asked for as well. `ownPage`: `storedSheet`.
    static func payRunOfLink(
        _ firstDay: Date,
        ids: [String],
        ownPage: Bool = false,
        namedRun: WeekRange? = nil,
        settings: OrganizationInvoicingSettings,
        referenceDate: Date = Date(),
        read: @escaping (String, Date) async throws -> [String: Any]?
    ) async throws -> (run: WeekRange, sheet: TimesheetSheetTarget.StoredSheet?) {
        let sheet = try await TimesheetSheetTarget.storedSheet(ids: ids, ownPage: ownPage) { try await read($0, firstDay) }
        let run = payRunOfFirstDay(firstDay, stored: sheet, namedRun: namedRun, settings: settings, referenceDate: referenceDate)
        guard sheet == nil, run.start != CanonicalBusinessEngine.businessCalendar.startOfDay(for: firstDay),
              let other = try await TimesheetSheetTarget.storedSheet(ids: ids, ownPage: ownPage, read: { try await read($0, run.start) }) else {
            return (run, sheet)
        }
        return (payRunOfFirstDay(run.start, stored: other, namedRun: run, settings: settings, referenceDate: referenceDate), other)
    }

    /// RULEBOOK 1.200.0 §4.5 `paymentRunStepBackDays`: a weekly run of fewer than seven days leaves the day before it on
    /// no run, so the run before is a whole week back. One day when the script did not answer, as before.
    private static func stepBackDays(_ settings: OrganizationInvoicingSettings) -> Int {
        CanonicalBusinessEngine.paymentRunStepBackDays(settings.paymentRunMode.rawValue) ?? 1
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
            guard let dayBefore = orgCalendar.date(byAdding: .day, value: -stepBackDays(settings), to: current.start) else {
                return current
            }
            return payPeriodContaining(referenceDate: dayBefore, settings: settings, calendar: orgCalendar)
        }
        return current
    }

    /// RULEBOOK 1.11.0 §8 `showsMyTimesheets(user, period, timeZone)`: My Timesheets exists for the open pay run only
    /// when the person is self-employed on at least one day of it. A PAYE person never sees My Timesheets. False when
    /// the script did not answer.
    static func canAccessMyTimesheets(
        user: AppUser,
        settings: OrganizationInvoicingSettings,
        referenceDate: Date = Date()
    ) -> Bool {
        let period = payPeriodContaining(referenceDate: referenceDate, settings: settings, calendar: CanonicalBusinessEngine.businessCalendar)
        return CanonicalBusinessEngine.showsMyTimesheets(
            person: CanonicalBusinessEngine.timesheetPerson(user),
            startDayKey: OrganizationRulebookContext.dayKey(period.start),
            endDayKey: OrganizationRulebookContext.dayKey(period.end),
            timeZone: OrganizationRulebookContext.timeZoneIdentifier
        ) ?? false
    }

    /// Whether a person belongs on the fallback list of User Timesheets for one pay run: the rulebook's
    /// `showsMyTimesheets(user, period, timeZone)` (self-employed on a day of the run, active, not a ghost or a deleted
    /// profile), the test `userTimesheetQueue` makes for the list itself. The days are the company's.
    static func shouldAppearInOperativeTimesheetRoster(user: AppUser, week: WeekRange) -> Bool {
        let isTimesheetEligibleRole =
            user.permissions.operativeMode
            || user.permissions.manager
            || user.permissions.adminAccess
            || user.role == .manager
            || user.role == .admin
        guard isTimesheetEligibleRole else { return false }
        return CanonicalBusinessEngine.showsMyTimesheets(
            person: CanonicalBusinessEngine.timesheetPerson(user),
            startDayKey: OrganizationRulebookContext.dayKey(week.start),
            endDayKey: OrganizationRulebookContext.dayKey(week.end),
            timeZone: OrganizationRulebookContext.timeZoneIdentifier
        ) ?? false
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
            guard let dayBefore = orgCalendar.date(byAdding: .day, value: -stepBackDays(settings), to: cursor) else { break }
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
}
