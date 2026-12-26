//
//  ManagerBookedNotice.swift
//  Project Planner
//
//  RULEBOOK 1.188.0 §13 (point 66, owner 26 Dec): a manager booked by somebody else is told ("You've Been Booked"), as an
//  operative is, on a job or off one. Who, the words, the days and the row ids are the packed `bookingCreatedNotices`
//  (never the booker). The bookings of one save arrive one by one, so those within `gatherSeconds` of each other at the same
//  place become one row for each person, as on the website (`lib/notifications/bookingNotices.ts`). Best effort, after the
//  write: it never fails or delays a save.
//

import Foundation

/// The person's id in their bookings of one save, the organisation days and the bookings' own ids
/// (`bookingCreatedNotices` `booked`). The ids make a second booking of the same day and job a notice of its own.
nonisolated struct RulebookBookedDays: Equatable, Sendable {
    var personId: String
    var dayKeys: [String]
    var bookingIds: [String] = []
}

/// One row `bookingCreatedNotices` answers: written once at its `id`.
nonisolated struct RulebookBookingCreatedNotice: Equatable, Sendable {
    var recipientUserId: String
    var id: UUID
    var title: String
    var message: String
    var dayKey: String?
    var relatedId: String?
}

extension CanonicalBusinessEngine {
    /// `bookingCreatedNotices(input)`. `job`: `{ id, jobNumber, siteName }`; `place`: `{ locationType, customLocationName }`
    /// of a manager's booking that is not on a job.
    nonisolated static func bookingCreatedNotices(
        booked: [RulebookBookedDays],
        booker: Any,
        roster: [[String: Any]],
        operatives: [[String: Any]],
        bookedBy: String,
        job: [String: Any]?,
        place: [String: Any]?
    ) -> [RulebookBookingCreatedNotice] {
        let input: [String: Any] = [
            "booked": booked.map { ["personId": $0.personId, "dayKeys": $0.dayKeys, "bookingIds": $0.bookingIds] as [String: Any] },
            "booker": booker,
            "roster": roster,
            "operatives": operatives,
            "bookedBy": bookedBy,
            "job": RulebookJSON.orNull(job),
            "place": RulebookJSON.orNull(place),
        ]
        let rows = callJSON("bookingCreatedNotices", arguments: [input]) as? [[String: Any]] ?? []
        return rows.compactMap { row in
            guard let recipient = row["recipientUserId"] as? String, !recipient.isEmpty,
                  let id = (row["id"] as? String).flatMap({ UUID(uuidString: $0) }),
                  let title = row["title"] as? String, let message = row["message"] as? String else { return nil }
            return RulebookBookingCreatedNotice(
                recipientUserId: recipient, id: id, title: title, message: message,
                dayKey: row["dayKey"] as? String, relatedId: row["relatedId"] as? String
            )
        }
    }
}

@MainActor
enum ManagerBookedNotice {
    /// How long after the last booking of a save its notice waits for more of the same save.
    static var gatherSeconds: Double = 2.5

    #if DEBUG
    /// Unit tests: the bookings one notice would be written for.
    static var sentForTesting: (@MainActor ([ManagerSiteBooking]) -> Void)?
    #endif

    private static var waiting: [String: (bookings: [ManagerSiteBooking], timer: Task<Void, Never>)] = [:]

    /// Where the booking is, for the rule: on a job its id only, else the place.
    static func place(_ booking: ManagerSiteBooking) -> (jobId: String?, place: [String: Any]?) {
        let input = CancelledBookingInput(booking)
        if let jobId = input.jobId { return (jobId, nil) }
        return (nil, [
            "locationType": booking.locationType.rawValue, "customLocationName": RulebookJSON.orNull(booking.customLocationName),
        ])
    }

    /// A NEW manager booking has been saved to `organizationId`. Never for an edit or a moved booking.
    static func saved(_ booking: ManagerSiteBooking, organizationId: String) {
        let key = [
            organizationId, booking.locationType.rawValue, booking.storedLocationId ?? "", booking.customLocationName ?? "",
        ].joined(separator: "|").lowercased()
        let bookings = (waiting[key]?.bookings ?? []) + [booking]
        waiting[key]?.timer.cancel()
        let session = BookingCancelledNotice.service?.cancelledNoticeSession
        waiting[key] = (bookings, Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(gatherSeconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            waiting[key] = nil
            #if DEBUG
            sentForTesting?(bookings)
            #endif
            guard let session, let service = BookingCancelledNotice.service else { return }
            await service.notifyManagersBooked(bookings, session: session, organizationId: organizationId)
        })
    }
}
