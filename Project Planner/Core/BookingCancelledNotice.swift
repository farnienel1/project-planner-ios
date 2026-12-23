//
//  BookingCancelledNotice.swift
//  Project Planner
//
//  RULEBOOK 1.138.1 §13 `booking_cancelled` ("Booking cancelled"), the iOS counterpart of web
//  `lib/notifications/bookingCancelledNotices.ts`: once a labour or manager schedule booking has really been deleted, the
//  person who booked it and the job's managers are told. Who, the words and the row ids are the packed
//  `bookingCancelledNotices`; this file only turns the deleted booking into its input and hands it to
//  `NotificationService.notifyBookingCancelled`. Best effort: it never fails, delays or undoes a delete.
//

import Foundation

/// The deleted booking as `bookingCancelledNotices` reads it, plus the id of its job.
nonisolated struct CancelledBookingInput: Equatable, Sendable {
    var id: String
    /// `bookings` or `managerSiteBookings`.
    var collection: String
    /// `operativeId` of a labour booking, `userId` of a manager schedule booking, as stored.
    var personId: String
    /// Organisation-zone `YYYY-MM-DD`.
    var dayKey: String
    /// Nil on a manager schedule booking (it stores none).
    var status: String?
    var bookedBy: String?
    var bookedByUserId: String?
    var locationType: String?
    var customLocationName: String?
    /// The job's stored id; nil for Office, Working from home, Site survey and custom places.
    var jobId: String?

    init(
        id: String, collection: String, personId: String, dayKey: String, status: String? = nil, bookedBy: String? = nil,
        bookedByUserId: String? = nil, locationType: String? = nil, customLocationName: String? = nil, jobId: String? = nil
    ) {
        self.id = id
        self.collection = collection
        self.personId = personId
        self.dayKey = dayKey
        self.status = status
        self.bookedBy = bookedBy
        self.bookedByUserId = bookedByUserId
        self.locationType = locationType
        self.customLocationName = customLocationName
        let onJob = locationType == nil || locationType == "project" || locationType == "small_work"
        let trimmed = jobId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.jobId = onJob && !trimmed.isEmpty ? trimmed : nil
    }

    @MainActor init(_ booking: Booking) {
        self.init(
            id: booking.documentKey, collection: "bookings", personId: booking.storedOperativeId,
            dayKey: OrganizationRulebookContext.dayKey(booking.date), status: booking.status.rawValue,
            bookedBy: booking.bookedBy, bookedByUserId: booking.bookedByUserId, jobId: booking.storedProjectId
        )
    }

    @MainActor init(_ booking: ManagerSiteBooking) {
        self.init(
            id: booking.documentKey, collection: "managerSiteBookings", personId: booking.userId,
            dayKey: OrganizationRulebookContext.dayKey(booking.date), bookedByUserId: booking.bookedByUserId,
            locationType: booking.locationType.rawValue, customLocationName: booking.customLocationName,
            jobId: booking.storedLocationId
        )
    }

    /// A booking read fresh by the overtime screens (`OvertimeBookingInputs`).
    init(_ booking: OvertimeBookingInput) {
        self.init(
            id: booking.id, collection: booking.collection, personId: booking.personId, dayKey: booking.dayKey,
            status: booking.status, bookedBy: booking.bookedBy, bookedByUserId: booking.bookedByUserId,
            locationType: booking.locationType, customLocationName: booking.customLocationName, jobId: booking.jobId
        )
    }

    /// A stored document (`FirebaseBackend.firestoreJSON`) through the rulebook booking readers. Nil when unreadable.
    init?(collection: String, documentId: String, document: [String: Any]) {
        let payload: [[String: Any]] = [["id": documentId, "data": document]]
        if collection == "managerSiteBookings" {
            guard let input = OvertimeBookingInputs.managerSite(documents: payload).first else { return nil }
            self.init(input)
        } else if collection == "bookings" {
            guard let row = CanonicalBusinessEngine.parseBookingDocuments(payload)?.first else { return nil }
            self.init(OvertimeBookingInputs.labour(row))
        } else {
            return nil
        }
    }

    /// The script's `booking`.
    var json: [String: Any] {
        [
            "id": id,
            "collection": collection,
            "personId": personId,
            "dayKey": dayKey,
            "status": RulebookJSON.orNull(status),
            "bookedBy": RulebookJSON.orNull(bookedBy),
            "bookedByUserId": RulebookJSON.orNull(bookedByUserId),
            "locationType": RulebookJSON.orNull(locationType),
            "customLocationName": RulebookJSON.orNull(customLocationName),
        ]
    }
}

/// One row `bookingCancelledNotices` answers: written once at its `id`.
nonisolated struct RulebookBookingCancelledNotice: Equatable, Sendable {
    var recipientUserId: String
    var id: String
    var title: String
    var message: String
    var dayKey: String?
    var relatedId: String?
    var catalogue: String?
}

extension CanonicalBusinessEngine {
    /// `bookingCancelledNotices(input)`: the inbox rows for one deleted booking. Nil when the script did not answer (the
    /// caller then sends nothing); empty when nobody is told.
    nonisolated static func bookingCancelledNotices(
        booking: CancelledBookingInput,
        job: [String: Any]?,
        actor: [String: Any]?,
        roster: [[String: Any]],
        operatives: [[String: Any]],
        managers: [[String: Any]],
        todayDayKey: String,
        alreadyNotifiedUserIds: [String] = []
    ) -> [RulebookBookingCancelledNotice]? {
        let input: [String: Any] = [
            "booking": booking.json,
            "job": RulebookJSON.orNull(job),
            "actor": RulebookJSON.orNull(actor),
            "roster": roster,
            "operatives": operatives,
            "managers": managers,
            "todayDayKey": todayDayKey,
            "alreadyNotifiedUserIds": alreadyNotifiedUserIds,
        ]
        guard let rows = callJSON("bookingCancelledNotices", arguments: [input]) as? [[String: Any]] else { return nil }
        return rows.compactMap { row in
            guard let recipient = row["recipientUserId"] as? String, !recipient.isEmpty,
                  let id = row["id"] as? String,
                  let title = row["title"] as? String,
                  let message = row["message"] as? String else { return nil }
            return RulebookBookingCancelledNotice(
                recipientUserId: recipient, id: id, title: title, message: message,
                dayKey: row["dayKey"] as? String, relatedId: row["relatedId"] as? String,
                catalogue: row["catalogue"] as? String
            )
        }
    }
}

@MainActor
enum BookingCancelledNotice {
    /// The app's notification service (set by `NotificationService.setUserStore`).
    static weak var service: NotificationService?

    #if DEBUG
    /// Unit tests: every notice that would be sent.
    static var sentForTesting: (@MainActor (CancelledBookingInput) -> Void)?
    #endif

    /// A labour booking has been deleted. `organizationId`: the company the delete went to.
    static func labour(_ booking: Booking, organizationId: String?, hold: BookingCancelledNoticeHold? = nil) {
        deleted(CancelledBookingInput(booking), organizationId: organizationId, hold: hold)
    }

    /// A manager schedule booking has been deleted.
    static func managerSite(_ booking: ManagerSiteBooking, organizationId: String?, hold: BookingCancelledNoticeHold? = nil) {
        deleted(CancelledBookingInput(booking), organizationId: organizationId, hold: hold)
    }

    private static func deleted(_ booking: CancelledBookingInput, organizationId: String?, hold: BookingCancelledNoticeHold?) {
        if let hold {
            hold.deleted(booking, organizationId: organizationId)
        } else {
            send(booking, organizationId: organizationId)
        }
    }

    /// A queued offline delete has been decided (`offlineDeleteReplayDecision`): told only when it was applied, and not
    /// when it was queued as no cancellation.
    static func deleteReplayed(decision: String, payload: OfflineDeleteBookingPayload, organizationId: String?) {
        guard decision == "apply", payload.sendsCancelledNotice != false else { return }
        if let booking = payload.labourBooking {
            labour(booking, organizationId: organizationId)
        } else if let booking = payload.managerBooking {
            managerSite(booking, organizationId: organizationId)
        }
    }

    /// `alreadyNotified`: users ids another notice already told about this same delete.
    static func send(_ booking: CancelledBookingInput, organizationId: String?, alreadyNotified: [String] = []) {
        #if DEBUG
        sentForTesting?(booking)
        #endif
        guard let service else { return }
        // Read now, when the delete is confirmed: the lists may take seconds to load, and by then someone else may be
        // signed in or another company open.
        let job = service.cancelledBookingJob(booking)
        let session = service.cancelledNoticeSession
        Task { @MainActor in
            await service.notifyBookingCancelled(
                booking, job: job, session: session, organizationId: organizationId, alreadyNotified: alreadyNotified
            )
        }
    }
}

/// Who was signed in, and which company was open, when a delete was confirmed.
struct CancelledNoticeSession: Equatable {
    var userId: String
    /// Nil while the company is still opening (a replay at launch).
    var organizationId: String?

    /// The notice is dropped when the person or the company changed while the lists loaded.
    func isStill(_ now: CancelledNoticeSession) -> Bool {
        guard !userId.isEmpty, userId == now.userId else { return false }
        guard let organizationId else { return true }
        return organizationIdsMatch(organizationId, now.organizationId)
    }
}

/// RULEBOOK 1.138.1 §13: one delete that is not a cancellation — My Schedule's edit, which deletes the booking and saves it
/// again, or an operative being deleted. It belongs to that one delete, so it cannot silence a later delete of the same
/// booking after an Undo or a refused replay. `release` turns the delete into a cancellation (the re-save was refused).
@MainActor
final class BookingCancelledNoticeHold {
    private(set) var isReleased = false
    private var held: (booking: CancelledBookingInput, organizationId: String?)?

    /// The delete has really been applied (also late, once Firestore confirms it).
    func deleted(_ booking: CancelledBookingInput, organizationId: String?) {
        if isReleased {
            BookingCancelledNotice.send(booking, organizationId: organizationId)
        } else {
            held = (booking, organizationId)
        }
    }

    /// The booking is gone and nothing replaces it: told now, or once the delete is applied, queued ones included.
    func release(bookingId: UUID) {
        guard !isReleased else { return }
        isReleased = true
        if let held {
            self.held = nil
            BookingCancelledNotice.send(held.booking, organizationId: held.organizationId)
        }
        OfflineOutboxStore.shared.tellQueuedDelete(bookingId: bookingId)
    }

    /// After an edit: every new save was refused, so nothing replaced the deleted booking.
    func releaseUnlessReplaced(bookingId: UUID, saves: [BookingSaveResult]) {
        guard !saves.contains(where: { $0.keepsBooking }) else { return }
        release(bookingId: bookingId)
    }
}
