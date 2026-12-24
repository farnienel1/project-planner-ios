//
//  Rulebook+ScheduleCalendar.swift
//  Project Planner
//
//  RULEBOOK 1.153.0 §10 (owner 23 Dec, P430): My Schedule's "Add this week to Calendar". `scheduleCalendarEvents` turns
//  the week's bookings into events in the organisation's time zone, and says which booking had no usable times;
//  `scheduleCalendarPackedEvent` is the one event a Google or Outlook screen takes. Swift passes rows and shows the answer.
//

import Foundation

/// One of `scheduleCalendarEvents(...).events`.
nonisolated struct ScheduleCalendarEvent: Codable, Equatable, Sendable {
    let id: String
    let collection: String
    let dayKey: String
    let title: String
    let startIso: String
    let endIso: String
    /// Wall-clock times in `timeZone`, "2026-12-21T07:30".
    let startLocal: String
    let endLocal: String
    let timeZone: String

    var start: Date? { ScheduleCalendarInstant.date(startIso) }
    var end: Date? { ScheduleCalendarInstant.date(endIso) }
}

/// `scheduleCalendarEvents(...)`: the week's events, and what to say about a booking that was left out ("" for none).
nonisolated struct ScheduleCalendarWeek: Decodable, Equatable, Sendable {
    let events: [ScheduleCalendarEvent]
    let leftOutMessage: String

    /// `message` followed by the left-out sentence, as the website joins them.
    func adding(leftOutTo message: String) -> String {
        [message, leftOutMessage].filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// What "Add this week to Calendar" says when there is nothing to add, or when the rulebook did not answer (`week` is
    /// nil). Nil when there are bookings to add.
    static func nothingToAddMessage(_ week: ScheduleCalendarWeek?) -> String? {
        guard let week else { return "The rulebook did not answer. Try again." }
        return week.events.isEmpty ? week.adding(leftOutTo: "No bookings this week to add.") : nil
    }
}

/// `scheduleCalendarPackedEvent(...)`: the week as one event.
nonisolated struct ScheduleCalendarPackedEvent: Decodable, Equatable, Sendable {
    let title: String
    let details: String
    let startIso: String
    let endIso: String
    let startLocal: String
    let endLocal: String
    let timeZone: String

    var start: Date? { ScheduleCalendarInstant.date(startIso) }
    var end: Date? { ScheduleCalendarInstant.date(endIso) }

    /// The Google app's dates, read in `ctz` = `timeZone`: "20261221T073000/20261221T160000".
    var googleAppDates: String { "\(Self.compact(startLocal))00/\(Self.compact(endLocal))00" }

    /// The Google website's dates, exact instants: "20261221T073000Z/20261221T160000Z".
    var googleWebDates: String { "\(Self.compact(startIso.prefix(19)))Z/\(Self.compact(endIso.prefix(19)))Z" }

    /// "2026-12-21T07:30" → "20261221T0730".
    private static func compact(_ text: some StringProtocol) -> String {
        String(text.filter { $0 != "-" && $0 != ":" })
    }
}

nonisolated enum ScheduleCalendarInstant {
    /// The script's `toISOString()`, "2026-12-21T07:30:00.000Z".
    static func date(_ iso: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: iso)
    }
}

/// `scheduleCalendarEvents` input from this app's records. A booking's notes are never passed.
enum ScheduleCalendarInput {
    /// Nil when the script did not answer.
    static func week(
        bookings: [Booking],
        managerBookings: [ManagerSiteBooking],
        jobs: [Project]
    ) -> ScheduleCalendarWeek? {
        let input: [String: Any] = [
            "labour": bookings.map { booking -> [String: Any] in
                var row = hours(
                    booking.id, booking.date, booking.timeSlot.rawValue,
                    booking.workStartTime, booking.workEndTime, booking.isBreakRemoved
                )
                row["projectId"] = booking.projectId.uuidString
                row["status"] = booking.status.rawValue
                return row
            },
            "managerSchedule": managerBookings.map { booking -> [String: Any] in
                var row = hours(
                    booking.id, booking.date, booking.timeSlot.rawValue,
                    booking.workStartTime, booking.workEndTime, booking.isBreakRemoved
                )
                row["locationType"] = booking.locationType.rawValue
                row["locationId"] = RulebookJSON.orNull(booking.locationId?.uuidString)
                row["customLocationName"] = RulebookJSON.orNull(booking.customLocationName)
                return row
            },
            "places": jobs.map {
                ["id": $0.id.uuidString, "jobNumber": $0.jobNumber, "siteName": $0.siteName] as [String: Any]
            },
            "policyState": RulebookJSON.orNull(CanonicalBusinessEngine.openOrganizationPayrollPolicyState),
            "timeZone": OrganizationRulebookContext.timeZoneIdentifier,
        ]
        return CanonicalBusinessEngine.scheduleCalendarEvents(input)
    }

    private static func hours(
        _ id: UUID, _ date: Date, _ timeSlot: String, _ start: String?, _ end: String?, _ breakRemoved: Bool
    ) -> [String: Any] {
        [
            "id": id.uuidString,
            "dayKey": CanonicalBusinessEngine.bookingDayKey(date),
            "timeSlot": timeSlot,
            "workStartTime": RulebookJSON.orNull(start),
            "workEndTime": RulebookJSON.orNull(end),
            "isBreakRemoved": breakRemoved,
        ]
    }
}

extension CanonicalBusinessEngine {
    /// RULEBOOK 1.153.0 §10 `scheduleCalendarEvents(input)`, by name. Nil when the script did not answer.
    nonisolated static func scheduleCalendarEvents(_ input: [String: Any]) -> ScheduleCalendarWeek? {
        RulebookJSON.decode(ScheduleCalendarWeek.self, from: callJSON("scheduleCalendarEvents", arguments: [input]))
    }

    /// RULEBOOK 1.153.0 §10 `scheduleCalendarPackedEvent({ events })`. Nil with no events or no answer.
    nonisolated static func scheduleCalendarPackedEvent(_ events: [ScheduleCalendarEvent]) -> ScheduleCalendarPackedEvent? {
        guard let rows = RulebookJSON.object(events) else { return nil }
        return RulebookJSON.decode(
            ScheduleCalendarPackedEvent.self,
            from: callJSON("scheduleCalendarPackedEvent", arguments: [["events": rows] as [String: Any]])
        )
    }
}
