//
//  OperativeBookingInterval.swift
//  Project Planner
//
//  Time overlap for operative project bookings (clock windows + legacy slots mapped to org standard day).
//

import Foundation

enum OperativeBookingInterval {
    /// Clock interval of a booking (labels, sort order, calendar export), in minutes from midnight: the canonical
    /// script's `slotInterval` with the stored slot and stored clock times. Clock times win; the named slot applies
    /// only when the script rejects the clock pair. RULEBOOK 1.23.1: the named slot is read on the booking's own day
    /// (`CanonicalBusinessEngine.bookingStandardDayOn`: the hours in effect that day; a Saturday or Sunday its own
    /// window). A finish before the start crosses midnight (1.13.0 Q5): the script runs it past 24:00.
    static func clashInterval(for booking: Booking, policy: OrgPayrollTimePolicy) -> (Int, Int)? {
        CanonicalBusinessEngine.slotInterval(
            timeSlot: booking.timeSlot.rawValue,
            workStartTime: booking.workStartTime,
            workEndTime: booking.workEndTime,
            day: CanonicalBusinessEngine.bookingStandardDayOn(policy: policy, dayKey: OrganizationRulebookContext.dayKey(booking.date))
        )?.tuple
    }

    static func closedIntervalsOverlap(_ a: (Int, Int), _ b: (Int, Int)) -> Bool {
        a.0 < b.1 && b.0 < a.1
    }

    /// RULEBOOK 1.23.0 §5 `CanonicalBusinessEngine.bookingRequestClashIds`: `a` (the booking being made) clashes with
    /// `b` when their `slotInterval`s overlap under the working hours in effect on the booked day (a weekend named slot
    /// on that day's own window, `bookingStandardDayOn`; an overnight `b` from the day before reaches that morning).
    /// True when the script did not answer, so the booker is asked rather than a clash missed.
    static func bookingsOverlap(_ a: Booking, _ b: Booking, policy: OrgPayrollTimePolicy) -> Bool {
        var existing = b.rulebookClashBooking
        existing.status = "Confirmed"
        guard let ids = CanonicalBusinessEngine.bookingRequestClashIds(
            request: a.rulebookClashBooking,
            existing: [existing],
            day: CanonicalBusinessEngine.bookingDayInput(policy: policy)
        ) else { return true }
        return !ids.isEmpty
    }

    static func coversFullStandardDay(_ booking: Booking, policy: OrgPayrollTimePolicy) -> Bool {
        guard let iv = clashInterval(for: booking, policy: policy) else { return false }
        let timeline = PayrollTimePolicyCatalog.timelinePolicy(for: booking.date, policy: policy)
        guard !timeline.allHoursAtMultiplier,
              let ws = timeline.standardWindowStartMinutes,
              let we = timeline.standardWindowEndMinutes else { return false }
        return iv.0 <= ws && iv.1 >= we
    }

    // Timesheet pay: every booking is paid on its own (rulebook §6). Overlaps are only flagged, with
    // `overlappingBookingIds` in TimesheetPayrollCollector; bookings are never merged.
}

extension Booking {
    func scheduleLabel(policy: OrgPayrollTimePolicy = .default) -> String {
        if timeSlot == .morning || timeSlot == .afternoon,
           let iv = OperativeBookingInterval.clashInterval(for: self, policy: policy) {
            return "\(ManagerScheduleInterval.formatMinutes(iv.0))–\(ManagerScheduleInterval.formatMinutes(iv.1))"
        }
        if let s = workStartTime, let e = workEndTime, !s.isEmpty, !e.isEmpty {
            var base = "\(s)–\(e)"
            if isBreakRemoved { base += " · no break" }
            return base
        }
        return timeSlot.displayName
    }

    /// Paid hours for UI: uses the shared payroll engine (weekday/weekend OT, multipliers, break rules).
    func paidBookedHours(policy: OrgPayrollTimePolicy = .default) -> Double {
        payrollHoursResult(policy: policy).totalPaidHours
    }

    /// Wall-clock overtime hours outside the standard window (weekday or weekend), for badges.
    func overtimeHoursBeyondPaidStandard(policy: OrgPayrollTimePolicy = .default) -> Double {
        let result = payrollHoursResult(policy: policy)
        return result.segments
            .filter { $0.kind == .outsideWindow || $0.kind == .allHoursMultiplier }
            .reduce(0) { $0 + $1.baseHours }
    }

    /// Second line under the person’s name (daily overview / my schedule): clock-first, full-day phrasing, OT hint.
    func scheduleCoverageSubtitle(policy: OrgPayrollTimePolicy = .default) -> (text: String, emphasizedOvertime: Bool) {
        let timeline = PayrollTimePolicyCatalog.timelinePolicy(for: date, policy: policy)
        // "Full standard day" only when nothing runs past it. A 07:30–19:15 day covers the standard
        // day too, but must show its clock times and overtime, as web does.
        let hasCustomClock = !(workStartTime ?? "").isEmpty && !(workEndTime ?? "").isEmpty
        let runsIntoOvertime = hasCustomClock && overtimeHoursBeyondPaidStandard(policy: policy) > 0.05
        // RULEBOOK §6 (1.20.2): a custom-hours booking shows its own times, "Custom 07:30–14:00" (web
        // `bookingTimesText`), even when they cover the day's standard window — a Saturday 07:30–14:00 read
        // "Full standard day · 07:30–14:00" on iOS only.
        let isCustomWithClock = timeSlot == .customHours && hasCustomClock
        let customPrefix = isCustomWithClock ? "Custom " : ""
        if !isCustomWithClock, OperativeBookingInterval.coversFullStandardDay(self, policy: policy), !runsIntoOvertime {
            if let start = timeline.standardWindowStart, let end = timeline.standardWindowEnd {
                return ("Full standard day · \(start)–\(end)", false)
            }
        }
        if let s = workStartTime, let e = workEndTime, !s.isEmpty, !e.isEmpty {
            let result = payrollHoursResult(policy: policy)
            // RULEBOOK 1.20.4 (`CanonicalBusinessEngine.payrollMultipliedHours`): hours at the multiplier as clock hours with the break as plain hours
            // (`payrollMultipliedHours` → "6.5h × 2 − 0.5h break = 12.5h"), never the back-calculated base.
            if let multiplied = result.multipliedHours, multiplied.clockHours > 0.05 {
                let stdShow = max(0, result.totalPaidHours - multiplied.paidHours)
                let text = stdShow > 0.005 ? "\(ScheduleCoverageFormat.hours(stdShow))h + \(multiplied.text)" : multiplied.text
                return ("\(customPrefix)\(s)–\(e) · \(text)", true)
            }
            var t = "\(customPrefix)\(s)–\(e)"
            // RULEBOOK 1.19.0: "break removed" only on a day that takes an unpaid break off (`unpaidBreakAppliesOnDay`).
            if isBreakRemoved,
               CanonicalBusinessEngine.unpaidBreakAppliesOnDay(policy: policy, dayKey: CanonicalBusinessEngine.bookingDayKey(date)) {
                t += " · break removed"
            }
            return (t, false)
        }
        switch timeSlot {
        case .fullDay:
            if let start = timeline.standardWindowStart, let end = timeline.standardWindowEnd {
                return ("Full standard day · \(start)–\(end)", false)
            }
            return ("Full standard day · \(policy.standardDayStart)–\(policy.standardDayEnd)", false)
        case .morning, .afternoon:
            return (scheduleLabel(policy: policy), false)
        default:
            return (scheduleLabel(policy: policy), false)
        }
    }

    func scheduleCoveragePillHours(policy: OrgPayrollTimePolicy = .default) -> String {
        ScheduleCoverageFormat.hours(paidBookedHours(policy: policy)) + "h"
    }

    /// The multiplier `payrollHoursResult` pays this booking's outside hours at (override, weekend day, or weekday).
    func effectiveWeekdayOtMultiplier(policy: OrgPayrollTimePolicy = .default) -> Double {
        payrollHoursResult(policy: policy).outsideMultiplier
    }

    func minutesSortKey(policy: OrgPayrollTimePolicy = .default) -> Int {
        OperativeBookingInterval.clashInterval(for: self, policy: policy)?.0 ?? 0
    }

    func calendarBlock(on day: Date, policy: OrgPayrollTimePolicy = .default) -> (start: Date, end: Date) {
        // The booking's organisation day and its clock times in the organisation zone (never the phone's, guardrail 2),
        // so a phone abroad exports and shows the booked hours at the right instants.
        let startOfDay = OrganizationRulebookContext.calendar.startOfDay(for: day)
        // The script's slotInterval with the stored slot and clocks (calendar export and reminders).
        guard let iv = OperativeBookingInterval.clashInterval(for: self, policy: policy) else {
            let end = OrganizationWeekSupport.wallClock(minutes: (8) * 60, on: startOfDay)
            return (startOfDay, end)
        }
        // Wall-clock hour and minute on the organisation day (never midnight plus elapsed minutes, so the clock-change
        // Sundays read right); a finish past 24:00 is on the next organisation day.
        let start = OrganizationWeekSupport.wallClock(minutes: iv.0, on: startOfDay)
        let end = OrganizationWeekSupport.wallClock(minutes: iv.1, on: startOfDay)
        return (start, end)
    }

    /// Clock hours this booking occupies: the length of its `slotInterval` (the rulebook's interval for the stored slot
    /// and clock times — an overnight 22:00–02:00 is 22:00 to 26:00, 4h; a FULL DAY / AM / PM its window). No Swift copy of
    /// the slot table or the overnight rule (`CanonicalBusinessEngine.slotInterval`); 0 when the script did not answer.
    func totalBookedHours(policy: OrgPayrollTimePolicy = .default) -> Double {
        guard let iv = OperativeBookingInterval.clashInterval(for: self, policy: policy) else { return 0 }
        return Double(max(0, iv.1 - iv.0)) / 60.0
    }
}

nonisolated enum ScheduleCoverageFormat {
    /// Hours as the pay rule gives them, to the hundredth with trailing zeros dropped (7.25 → "7.25", 3.5 → "3.5",
    /// 8 → "8"). RULEBOOK 1.20.0: a derived weekday day is often a quarter hour (owner example 7.25h), so the display
    /// never rounds it to the half hour (it used to show 7.25 as "7.5").
    static func hours(_ h: Double) -> String {
        let rounded = (h * 100).rounded() / 100
        var text = String(format: "%.2f", rounded)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text == "-0" ? "0" : text
    }

    static func multiplier(_ m: Double) -> String {
        if abs(m - m.rounded()) < 0.05 {
            return String(format: "%.0f", m)
        }
        return String(format: "%.1f", m)
    }

}

extension OperativeDayBookingChoice {
    /// Maps a persisted operative booking into the scheduling picker model.
    init(from booking: Booking) {
        if booking.timeSlot == .customHours,
           let s = booking.workStartTime, let e = booking.workEndTime,
           !s.isEmpty, !e.isEmpty {
            self.init(
                timeSlot: .customHours,
                workStartTime: s,
                workEndTime: e,
                isBreakRemoved: booking.isBreakRemoved,
                otMultiplierOverride: booking.otMultiplierOverride
            )
        } else {
            self.init(
                timeSlot: booking.timeSlot,
                workStartTime: booking.workStartTime,
                workEndTime: booking.workEndTime,
                isBreakRemoved: booking.isBreakRemoved,
                otMultiplierOverride: booking.otMultiplierOverride
            )
        }
    }

    func scheduleLabel(policy: OrgPayrollTimePolicy) -> String {
        let probe = Booking(
            operativeId: UUID(),
            projectId: UUID(),
            date: Date(),
            timeSlot: timeSlot,
            bookedBy: "",
            workStartTime: workStartTime,
            workEndTime: workEndTime,
            isBreakRemoved: isBreakRemoved,
            otMultiplierOverride: otMultiplierOverride
        )
        return probe.scheduleLabel(policy: policy)
    }

    func bookingProbe(operativeId: UUID, projectId: UUID, date: Date, bookedBy: String) -> Booking {
        Booking(
            operativeId: operativeId,
            projectId: projectId,
            date: date,
            timeSlot: timeSlot,
            bookedBy: bookedBy,
            workStartTime: workStartTime,
            workEndTime: workEndTime,
            isBreakRemoved: isBreakRemoved,
            otMultiplierOverride: otMultiplierOverride
        )
    }
}

/// RULEBOOK 1.53.0 §5 (review of web #331): a booking being made is checked against the person's bookings of the day
/// before (an overnight one reaching this morning), the day and the day after (this booking crossing midnight into the
/// next morning), all through one `bookingRequestClashIds` call under the working-hours state.
enum BookingClashWindow {
    /// Organisation-zone day keys of the day before, the day and the day after `date`.
    static func dayKeys(around date: Date) -> Set<String> {
        let calendar = OrganizationRulebookContext.calendar
        let day = calendar.startOfDay(for: date)
        return Set([-1, 0, 1].compactMap { offset in
            calendar.date(byAdding: .day, value: offset, to: day).map(OrganizationRulebookContext.dayKey)
        })
    }

    /// Whether `request` clashes with any of `existing` (labour and manager schedule rows). True when the script did
    /// not answer, so the booker is asked rather than a clash missed.
    static func clashes(request: RulebookClashBooking, existing: [RulebookClashBooking], policy: OrgPayrollTimePolicy) -> Bool {
        guard !existing.isEmpty else { return false }
        guard let ids = CanonicalBusinessEngine.bookingRequestClashIds(
            request: request,
            existing: existing,
            day: CanonicalBusinessEngine.bookingDayInput(policy: policy)
        ) else { return true }
        return !ids.isEmpty
    }

    /// "Book yourself in": the person's own bookings the new one overlaps, on the manager schedule and as an operative
    /// (RULEBOOK §5 "labour or manager schedule"; web `MyScheduleSelfBookingScreen`).
    static func ownOverlaps(
        with probe: ManagerSiteBooking, manager: [ManagerSiteBooking], operative: [Booking], policy: OrgPayrollTimePolicy
    ) -> (manager: [ManagerSiteBooking], operative: [Booking]) {
        let request = probe.rulebookClashBooking
        return (
            manager.filter { clashes(request: request, existing: [$0.rulebookClashBooking], policy: policy) },
            operative.filter { clashes(request: request, existing: [$0.rulebookClashBooking], policy: policy) }
        )
    }
}
