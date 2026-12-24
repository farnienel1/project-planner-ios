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

    /// The times the End wheel offers beside a start. 24:00 is offered only while the finish is 24:00 (a leave cover up
    /// to midnight, or the hour after a late booking), so the wheel shows what Save writes.
    static func endRange(start: Int, end: Int) -> ClosedRange<Int> {
        let last = end >= minutesInDay ? minutesInDay : latest
        return min(max(0, start) + step, last)...last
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
