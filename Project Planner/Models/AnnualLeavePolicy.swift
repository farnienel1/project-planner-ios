//
//  AnnualLeavePolicy.swift
//  Project Planner
//
//  Leave-year boundaries and consumption for per-user annual leave settings.
//

import Foundation

nonisolated struct AnnualLeaveUsageSummary: Equatable, Sendable {
    /// Human-readable leave year window, e.g. "Apr 2025 – Mar 2026".
    var leaveYearLabel: String
    var entitlementDays: Double
    var carryOverDays: Double
    var takenDays: Double
    var pendingDays: Double
    /// Nil when this person has no paid allowance. The year count is `usedThisYear`.
    var remainingDays: Double?
    var hasAllowance: Bool
    var usedThisYear: Double
    var yearKey: String
    /// RULEBOOK 1.40.0: this year's manual adjustments (already in `entitlementDays`); 0 with no allowance.
    var adjustmentDays: Double = 0
    /// RULEBOOK 1.40.0: leave taken this year on self-employed days, which does not come out of the allowance.
    var notCountedTakenDays: Double = 0
    /// RULEBOOK 1.40.0: the allowance is pro rata (start date, or the day PAYE began).
    var proRata: Bool = false
}

nonisolated enum AnnualLeavePolicy {
    static let defaultDaysPerYear: Double = 25
    static let defaultStartMonth: Int = 1
    static let defaultEndMonth: Int = 12
    static let defaultCarriesOver: Bool = false

    static func clampMonth(_ m: Int) -> Int {
        min(12, max(1, m))
    }

    static func clampDaysPerYear(_ d: Double) -> Double {
        min(366, max(0, d))
    }

    /// Inclusive leave year from `leaveYearBounds`. Dates are Europe/London midnights.
    static func leaveYearRange(
        containing date: Date,
        startMonth: Int,
        endMonth: Int,
        calendar: Calendar = OrganizationRulebookContext.calendar
    ) -> (start: Date, end: Date)? {
        _ = calendar
        let key = CanonicalBusinessEngine.dayKey(for: date)
        guard let bounds = CanonicalBusinessEngine.leaveYearBounds(
            startMonth: startMonth,
            endMonth: endMonth,
            onDayKey: key
        ),
        let start = CanonicalBusinessEngine.date(fromDayKey: bounds.startDayKey),
        let end = CanonicalBusinessEngine.date(fromDayKey: bounds.endDayKey) else {
            return nil
        }
        return (start, end)
    }

    static func previousLeaveYearRange(
        beforeCurrentYearStart start: Date,
        startMonth: Int,
        endMonth: Int,
        calendar: Calendar = OrganizationRulebookContext.calendar
    ) -> (start: Date, end: Date)? {
        guard let dayBefore = calendar.date(byAdding: .day, value: -1, to: start) else { return nil }
        return leaveYearRange(containing: dayBefore, startMonth: startMonth, endMonth: endMonth, calendar: calendar)
    }

    /// RULEBOOK §9 `annualLeaveBalance` over one person's records. `bookings` are already that person's own
    /// (`leaveRecordsForAccount`, `HolidayStore.myBookings(account:operatives:)`): this never matches a record to a
    /// person itself (it used to compare `userId` with the id or the email only, missing former and same-email ids).
    static func usageSummary(
        bookings: [HolidayBooking],
        daysPerYear: Double,
        startMonth: Int,
        endMonth: Int,
        carriesOver: Bool,
        referenceDate: Date = Date(),
        calendar: Calendar = OrganizationRulebookContext.calendar,
        annualLeaveEnabled: Bool = true,
        orgDaysPerYear: Double? = nil,
        orgStartMonth: Int? = nil,
        orgEndMonth: Int? = nil,
        yearAllowance: Double? = nil,
        yearAllowanceKey: String? = nil,
        nonWorkingDayKeys: [String]? = nil,
        employmentStartDayKey: String? = nil,
        maxCarryOverDays: Double? = OrganizationRulebookContext.annualLeaveDefaults?.maxCarryOverDays,
        employment: AnnualLeaveEmployment? = nil,
        adjustments: [AnnualLeaveAdjustmentRecord] = []
    ) -> AnnualLeaveUsageSummary {
        _ = calendar
        let records = bookings.map(leaveRecord)
        // Bank holidays inside a multi-day record are not taken from the allowance (§9).
        // RULEBOOK 1.13.0 §4.4: pro rata in the year joined (`employmentStartDayKey`) and the carry-over cap.
        // RULEBOOK 1.40.0 §4.4: the allowance applies only on PAYE days (`employment`), with this leave year's manual
        // adjustments on top (`adjustments`).
        let balance = CanonicalBusinessEngine.annualLeaveBalanceFull(
            annualLeaveEnabled: annualLeaveEnabled,
            daysPerYear: daysPerYear,
            startMonth: startMonth,
            endMonth: endMonth,
            orgDaysPerYear: orgDaysPerYear,
            orgStartMonth: orgStartMonth,
            orgEndMonth: orgEndMonth,
            carriesOver: carriesOver,
            yearAllowance: yearAllowance,
            yearAllowanceKey: yearAllowanceKey,
            bookings: records,
            onDayKey: CanonicalBusinessEngine.dayKey(for: referenceDate),
            nonWorkingDayKeys: nonWorkingDayKeys ?? OrganizationBankHolidays.dayKeys,
            employmentStartDayKey: employmentStartDayKey,
            maxCarryOverDays: maxCarryOverDays,
            employment: employment,
            adjustments: adjustments
        )
        guard let balance else {
            return AnnualLeaveUsageSummary(
                leaveYearLabel: "—",
                entitlementDays: 0,
                carryOverDays: 0,
                takenDays: 0,
                pendingDays: 0,
                remainingDays: nil,
                hasAllowance: annualLeaveEnabled,
                usedThisYear: 0,
                yearKey: ""
            )
        }
        let label = formattedLeaveYearLabel(startDayKey: balance.startDayKey, endDayKey: balance.endDayKey)
        return AnnualLeaveUsageSummary(
            leaveYearLabel: label,
            entitlementDays: balance.hasAllowance ? balance.allowanceBeforeAdjustments + balance.adjustmentDays : 0,
            carryOverDays: balance.carriedForward,
            // With an allowance, the leave that comes out of it (PAYE days only); otherwise every day.
            takenDays: balance.shownTaken,
            pendingDays: balance.shownPending,
            remainingDays: balance.remaining,
            hasAllowance: balance.hasAllowance,
            usedThisYear: balance.usedThisYear,
            yearKey: balance.yearKey,
            adjustmentDays: balance.adjustmentDays,
            notCountedTakenDays: balance.notCountedTaken,
            proRata: balance.proRata
        )
    }

    /// RULEBOOK 1.40.0 §9: the organisation's leave year containing `date` as a label ("Jan 2026 – Dec 2026") — the
    /// Team header, never the viewer's own leave year. Nil when the script did not answer.
    static func organizationLeaveYearLabel(startMonth: Int, endMonth: Int, on date: Date = Date()) -> String? {
        guard let bounds = CanonicalBusinessEngine.leaveYearBounds(
            startMonth: startMonth,
            endMonth: endMonth,
            onDayKey: CanonicalBusinessEngine.dayKey(for: date)
        ) else { return nil }
        return formattedLeaveYearLabel(startDayKey: bounds.startDayKey, endDayKey: bounds.endDayKey)
    }

    // MARK: - Allowance caps (book / request)

    private static let allowanceEpsilon = 0.001

    /// Human-friendly count of leave days for messages (half-day aware).
    static func formatAllowanceDays(_ d: Double) -> String {
        if abs(d - (d.rounded())) < allowanceEpsilon {
            return String(Int(d.rounded()))
        }
        return String(format: "%.1f", d)
    }

    /// RULEBOOK 1.123.0 §9 `leaveRequestCheck`: the warning when the picked days (each full, AM or PM) are more than the
    /// days left in a leave year, against the figures My annual leave shows (`inputs`). The request can still be sent.
    static func requestWarning(
        daySlots: [Date: HolidayTimeSlot],
        bookings: [HolidayBooking],
        inputs: AnnualLeaveAllowanceInputs
    ) -> String? {
        CanonicalBusinessEngine.leaveRequestWarning(
            picks: daySlots.sorted { $0.key < $1.key }.map {
                (dayKey: CanonicalBusinessEngine.dayKey(for: $0.key), timeSlot: $0.value.rawValue)
            },
            records: bookings.map(leaveRecord),
            balance: inputs
        )
    }

    /// RULEBOOK 1.201.0 §9 `leavePicksAfter`: the days left after the picked days, from the same figures as the warning.
    static func remainingAfter(
        daySlots: [Date: HolidayTimeSlot],
        bookings: [HolidayBooking],
        inputs: AnnualLeaveAllowanceInputs
    ) -> (text: String, over: Bool)? {
        CanonicalBusinessEngine.leaveRemainingAfterPicks(
            picks: daySlots.sorted { $0.key < $1.key }.map {
                (dayKey: CanonicalBusinessEngine.dayKey(for: $0.key), timeSlot: $0.value.rawValue)
            },
            records: bookings.map(leaveRecord),
            balance: inputs
        )
    }

    /// RULEBOOK 1.124.0 §9 `leaveSlotIncreaseCheck`: changing one of your own records to a longer day has to fit the
    /// days left on My annual leave (`inputs`, the figures shown there). Nil when it fits, else the words that refuse it.
    static func slotIncreaseRefusal(
        booking: HolidayBooking,
        newTimeSlot: HolidayTimeSlot,
        bookings: [HolidayBooking],
        inputs: AnnualLeaveAllowanceInputs
    ) -> String? {
        CanonicalBusinessEngine.leaveSlotIncreaseCheck(
            record: leaveRecord(booking),
            newTimeSlot: newTimeSlot.rawValue,
            records: bookings.map(leaveRecord),
            balance: inputs
        )
    }

    private static func leaveRecord(_ booking: HolidayBooking) -> CanonicalBusinessEngine.CanonicalLeaveBooking {
        CanonicalBusinessEngine.CanonicalLeaveBooking(
            startDayKey: booking.startDayKey,
            endDayKey: booking.endDayKey,
            timeSlot: booking.timeSlot.rawValue,
            status: booking.status.rawValue
        )
    }

    private static func formattedLeaveYearLabel(startDayKey: String, endDayKey: String) -> String {
        let calendar = CanonicalBusinessEngine.businessCalendar
        guard let start = CanonicalBusinessEngine.date(fromDayKey: startDayKey, calendar: calendar),
              let end = CanonicalBusinessEngine.date(fromDayKey: endDayKey, calendar: calendar) else {
            return "—"
        }
        let df = DateFormatter()
        df.calendar = calendar
        df.timeZone = calendar.timeZone
        df.dateFormat = "MMM yyyy"
        return "\(df.string(from: start)) – \(df.string(from: end))"
    }

    static func shortMonthSymbols(calendar: Calendar = .current) -> [String] {
        let df = DateFormatter()
        df.calendar = calendar
        df.locale = calendar.locale ?? .current
        return df.shortMonthSymbols
    }
}
