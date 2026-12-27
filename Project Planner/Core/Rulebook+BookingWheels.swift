//
//  Rulebook+BookingWheels.swift
//  Project Planner
//
//  RULEBOOK §37 (1.159.0, owner 23 and 24 Dec; web `lib/canonical/bookingWizard.ts`): the step and the last time of every
//  start and finish picker. Book labour's clock page reads its wheels from here.
//

import Foundation

/// What Book labour's Start and End wheels offer, in minutes from midnight. A finish always stays after the start, so
/// the page never holds a pair `customHoursTimesError` would refuse.
nonisolated enum BookLabourClockWheels {
    static let minutesInDay = 24 * 60

    /// `BOOKING_TIME_STEP_MINUTES` (15).
    static let step: Int = {
        let minutes = CanonicalBusinessEngine.constant("BOOKING_TIME_STEP_MINUTES", as: Int.self) ?? 15
        return minutes > 0 ? minutes : 15
    }()

    /// `BOOKING_WHEEL_LATEST` ("23:45").
    static let latest: Int = {
        let text = CanonicalBusinessEngine.constant("BOOKING_WHEEL_LATEST", as: String.self) ?? "23:45"
        return ManagerScheduleInterval.parseMinutes(text) ?? (23 * 60 + 45)
    }()

    /// Every time a wheel can show: 00:00 to 23:45 in quarter hours.
    static let minutes: [Int] = Array(stride(from: 0, through: latest, by: step))

    /// The times the Start wheel offers beside a finish.
    static func startRange(end: Int) -> ClosedRange<Int> {
        0...max(0, min(end - step, latest))
    }

    /// The times the End wheel offers beside a start. 24:00 is offered only while the rulebook says the booking finishes
    /// at midnight (1.166.0 `bookingWheelTimes(start, end).midnightFinish`: a leave cover up to midnight, or the hour
    /// after a late booking), so the wheel shows what Save writes.
    static func endRange(start: Int, end: Int) -> ClosedRange<Int> {
        let last = midnightFinish(start: start, end: end) ? minutesInDay : latest
        return min(max(0, start) + step, last)...last
    }

    /// `bookingWheelTimes(start, end).midnightFinish`. The script is asked only about a finish after the wheel's last time,
    /// the only one that can be midnight: this runs while a wheel turns.
    private static func midnightFinish(start: Int, end: Int) -> Bool {
        guard end > latest else { return false }
        let times = [start, end].map { String(format: "%02d:%02d", max(0, $0) / 60, max(0, $0) % 60) }
        let answer = CanonicalBusinessEngine.callJSON("bookingWheelTimes", arguments: times) as? [String: Any]
        return answer?["midnightFinish"] as? Bool ?? false
    }

    /// `bookingWheelTimes`: the row a quarter-hour wheel shows for a time, the nearest quarter hour to it and never past
    /// the last. Drawing only: a wheel nobody touches keeps its own time. The script is asked only about a time that has
    /// no row of its own.
    static func nearestRow(_ minute: Int) -> Int {
        guard minute % step != 0 || minute > latest else { return minute }
        let time = String(format: "%02d:%02d", max(0, minute) / 60, max(0, minute) % 60)
        let answer = CanonicalBusinessEngine.callJSON("bookingWheelTimes", arguments: [time, time]) as? [String: Any]
        return ManagerScheduleInterval.parseMinutes(answer?["end"] as? String ?? "") ?? min(latest, minute / step * step)
    }

    /// `nearestRow` among the rows a wheel lists in its range.
    static func nearestRow(_ minute: Int, in range: ClosedRange<Int>) -> Int {
        let rows = offered(in: range)
        guard !rows.contains(minute) else { return minute }
        let nearest = nearestRow(minute)
        return rows.min { abs($0 - nearest) < abs($1 - nearest) } ?? minute
    }

    /// The times a wheel lists inside its range.
    static func offered(in range: ClosedRange<Int>) -> [Int] {
        (minutes + [minutesInDay]).filter(range.contains)
    }

    /// A start and a finish kept inside one day, the finish after the start.
    static func kept(start: Int, end: Int) -> (start: Int, end: Int) {
        let from = max(0, min(start, latest))
        return (from, max(from + step, min(end, minutesInDay)))
    }
}

extension CanonicalBusinessEngine {
    /// `bookLabourOperativeDraft` with nothing set yet: the minutes Book labour's clock page opens on for one person, from
    /// the end of their last booking, and whether the unpaid break is off (never by itself). `bookings`: theirs of
    /// `dayKey` and the day before. The day's own hours when the script did not answer.
    nonisolated static func bookLabourOpening(
        dayKey: String,
        bookings: [Booking],
        policy: OrgPayrollTimePolicy,
        timeZone: String = OrganizationRulebookContext.timeZoneIdentifier
    ) -> (start: Int, end: Int, isBreakRemoved: Bool) {
        let personId = "person"
        let rows = bookings.map { booking in
            shortfallRow(booking).merging(
                ["personId": personId, "dayKey": bookingDayKey(booking.date), "status": booking.status.rawValue],
                uniquingKeysWith: { stored, _ in stored }
            )
        }
        if let policyJSON = payrollPolicyJSON(policy) {
            let input: [String: Any] = [
                "dayKey": dayKey, "personIds": [personId], "bookings": rows, "policy": policyJSON, "timeZone": timeZone,
            ]
            if let answer = memoCallJSON("bookLabourOperativeDraft", arguments: [input]) as? [String: Any],
               let start = ManagerScheduleInterval.parseMinutes(answer["start"] as? String ?? ""),
               let endText = answer["end"] as? String,
               let end = endText == "24:00" ? BookLabourClockWheels.minutesInDay : ManagerScheduleInterval.parseMinutes(endText) {
                return (start, end, answer["isBreakRemoved"] as? Bool ?? false)
            }
        }
        return (
            ManagerScheduleInterval.parseMinutes(policy.standardDayStart) ?? 450,
            ManagerScheduleInterval.parseMinutes(policy.standardDayEnd) ?? 960,
            false
        )
    }
}
