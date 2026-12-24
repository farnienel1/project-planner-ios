//
//  Rulebook+JobScheduleDay.swift
//  Project Planner
//
//  RULEBOOK 1.149.0 §21 `jobScheduleDayList` (owner 23 Dec, C-Q3): in a job's day list a sub contractor shows start to
//  finish only, as on the week grid (`subcontractorScheduleCell`), and never counts in the day's overtime.
//

import Foundation

/// The overtime on a job's day card: the day's labour and manager bookings, never its firms (`overtimeHours`).
enum JobScheduleDayOvertime {
    static func hours(bookings: [Booking], managerBookings: [ManagerSiteBooking], policy: OrgPayrollTimePolicy) -> Double {
        bookings.reduce(0.0) { $0 + $1.overtimeHoursBeyondPaidStandard(policy: policy) }
            + managerBookings.reduce(0.0) { $0 + $1.overtimeHoursBeyondPaidStandard(policy: policy) }
    }
}

/// A firm's row on a job's day card.
enum JobScheduleDayFirm {
    /// `subcontractorScheduleCell` for the one booking: "07:30–16:00". The stored times, or the slot's name, when the script
    /// did not answer.
    static func timesText(_ booking: SubcontractorBooking, policy: OrgPayrollTimePolicy) -> String {
        let cell = CanonicalBusinessEngine.subcontractorScheduleCell(
            bookings: [(timeSlot: booking.timeSlot.rawValue, workStartTime: booking.workStartTime, workEndTime: booking.workEndTime)],
            policy: policy,
            dayKey: CanonicalBusinessEngine.bookingDayKey(booking.date)
        )
        if let times = cell?.timesText, !times.isEmpty { return times }
        let start = booking.workStartTime?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let end = booking.workEndTime?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return start.isEmpty || end.isEmpty ? booking.timeSlot.displayName : "\(start)–\(end)"
    }
}
