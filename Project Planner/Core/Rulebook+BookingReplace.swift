//
//  Rulebook+BookingReplace.swift
//  Project Planner
//
//  RULEBOOK 1.41.0 §5 (owner decision 11 Nov, "Replace existing booking"; web `lib/canonical/bookingReplace.ts`).
//  An orange double-booking row offers Replace beside ✓ and ✕ only when the viewer may delete every overlapping
//  booking on it (`bookingReplaceOffer`, `canDeleteBooking` through `JobAccessContext.bookingRemoveAction`); the save is
//  ONE Firestore batch — the new booking and each replaced booking's delete with its tombstone
//  (`bookingReplaceWrites`). Offline (RULEBOOK 1.86.0, `booking.replace` allowed offline) it is one queued outbox item
//  replayed through `offlineReplaceReplayDecision` (`Rulebook+OfflineReplace.swift`). Swift only maps inputs and writes
//  the batch; every decision is the script's.
//

import Foundation

/// A booking Replace removes: its collection (`bookings` / `managerSiteBookings`) and stored document id.
/// `fingerprint` (re-review 1.41 #3): `bookingDeleteFingerprint` of the booking as this phone showed it on the orange
/// row; the save compares the live document with it and refuses when it is missing.
nonisolated struct RulebookBookingReplaceRef: Hashable, Codable, Sendable {
    let collection: String
    let bookingId: String
    var fingerprint: String? = nil
}

/// One delete of `bookingReplaceWrites`: the booking path, its tombstone path and the tombstone fields (the app adds
/// `deletedAt` as the server timestamp).
nonisolated struct RulebookBookingReplaceDelete: @unchecked Sendable {
    let collection: String
    let bookingId: String
    let path: String
    let tombstonePath: String
    let tombstone: [String: Any]
}

nonisolated struct RulebookBookingReplacePlan: @unchecked Sendable {
    let bookingPath: String
    let deletes: [RulebookBookingReplaceDelete]
}

extension CanonicalBusinessEngine {
    /// `BOOKING_REPLACE_LABEL` ("Replace").
    nonisolated static var bookingReplaceLabel: String {
        constant("BOOKING_REPLACE_LABEL", as: String.self) ?? "Replace"
    }

    /// `BOOKING_REPLACE_HELP` ("Replace the existing booking with this one").
    nonisolated static var bookingReplaceHelp: String {
        constant("BOOKING_REPLACE_HELP", as: String.self) ?? "Replace the existing booking with this one"
    }

    /// `BOOKING_REPLACE_CHOSEN_TEXT` ("replaces the existing booking").
    nonisolated static var bookingReplaceChosenText: String {
        constant("BOOKING_REPLACE_CHOSEN_TEXT", as: String.self) ?? "replaces the existing booking"
    }

    /// RULEBOOK 1.41.0 `bookingReplaceOffer({ clashing })`: the bookings Replace would remove, or nil when Replace is not
    /// offered (any overlapping booking the viewer may not delete, or not a labour / manager schedule booking). Nil when
    /// the script did not answer — no Replace then.
    nonisolated static func bookingReplaceOffer(
        clashing: [(bookingId: String, collection: String, mayDelete: Bool)]
    ) -> [RulebookBookingReplaceRef]? {
        let input: [String: Any] = [
            "clashing": clashing.map { ["bookingId": $0.bookingId, "collection": $0.collection, "mayDelete": $0.mayDelete] },
        ]
        guard let row = callJSON("bookingReplaceOffer", arguments: [input]) as? [String: Any],
              row["offered"] as? Bool == true,
              let bookings = row["bookings"] as? [[String: Any]] else { return nil }
        let refs = bookings.compactMap { entry -> RulebookBookingReplaceRef? in
            guard let collection = entry["collection"] as? String, let id = entry["bookingId"] as? String else { return nil }
            return RulebookBookingReplaceRef(collection: collection, bookingId: id)
        }
        return refs.isEmpty ? nil : refs
    }

    /// RULEBOOK 1.41.0 `bookingReplaceWrites({ organizationId, booking, replaced, deletedBy, deletedFrom: 'ios' })`. Nil —
    /// write nothing — when the script refuses the plan (a replaced booking is the booking itself, an unusable id).
    nonisolated static func bookingReplaceWrites(
        organizationId: String,
        bookingCollection: String,
        bookingId: String,
        replaced: [RulebookBookingReplaceRef],
        deletedBy: String
    ) -> RulebookBookingReplacePlan? {
        let input: [String: Any] = [
            "organizationId": organizationId,
            "booking": ["collection": bookingCollection, "bookingId": bookingId],
            "replaced": replaced.map { ["collection": $0.collection, "bookingId": $0.bookingId] },
            "deletedBy": deletedBy,
            "deletedFrom": "ios",
        ]
        guard let row = callJSON("bookingReplaceWrites", arguments: [input]) as? [String: Any],
              let bookingPath = row["bookingPath"] as? String,
              let deletes = row["deletes"] as? [[String: Any]] else { return nil }
        let parsed = deletes.compactMap { entry -> RulebookBookingReplaceDelete? in
            guard let collection = entry["collection"] as? String,
                  let id = entry["bookingId"] as? String,
                  let path = entry["path"] as? String,
                  let tombstonePath = entry["tombstonePath"] as? String,
                  let tombstone = entry["tombstone"] as? [String: Any] else { return nil }
            return RulebookBookingReplaceDelete(collection: collection, bookingId: id, path: path, tombstonePath: tombstonePath, tombstone: tombstone)
        }
        guard parsed.count == deletes.count, !parsed.isEmpty else { return nil }
        return RulebookBookingReplacePlan(bookingPath: bookingPath, deletes: parsed)
    }
}

extension CanonicalBusinessEngine {
    /// `bookingReplaceOffer` for a row's overlapping bookings, each with `mayDelete` = `bookingRemoveAction == "delete"`
    /// (`canDeleteBooking` for the signed-in viewer on the booking's job). Swift only maps the bookings.
    @MainActor
    static func bookingReplaceOffer(labour: [Booking], manager: [ManagerSiteBooking]) -> [RulebookBookingReplaceRef]? {
        guard !(labour.isEmpty && manager.isEmpty) else { return nil }
        // Before the profile has loaded `bookingRemoveAction` reads "delete" (the rules still decide); Replace waits for
        // a known viewer.
        guard JobAccessContext.readViewer != nil else { return nil }
        let clashing: [(bookingId: String, collection: String, mayDelete: Bool)] =
            labour.map { booking in
                (
                    booking.documentKey,
                    "bookings",
                    JobAccessContext.bookingRemoveAction(collection: "bookings", projectId: booking.storedProjectId) == "delete"
                )
            } + manager.map { booking in
                let jobLocation = booking.locationType == .project || booking.locationType == .smallWork
                return (
                    booking.documentKey,
                    "managerSiteBookings",
                    JobAccessContext.bookingRemoveAction(
                        collection: "managerSiteBookings",
                        userId: booking.userId,
                        locationType: booking.locationType.rawValue,
                        locationId: jobLocation ? booking.storedLocationId : nil
                    ) == "delete"
                )
            }
        // Re-review 1.41 #3: each ref carries the fingerprint of the booking as shown on this row.
        var shown: [String: String] = [:]
        for booking in labour { shown["bookings/\(booking.documentKey.lowercased())"] = BookingWritePatch.deleteFingerprint(booking) }
        for booking in manager {
            shown["managerSiteBookings/\(booking.documentKey.lowercased())"] = BookingWritePatch.deleteFingerprint(booking)
        }
        return bookingReplaceOffer(clashing: clashing)?.map { ref in
            var stamped = ref
            stamped.fingerprint = shown["\(ref.collection)/\(ref.bookingId.lowercased())"]
            return stamped
        }
    }
}

// MARK: - Review 1.41: the bookings a Replace removes, as this phone shows them

/// A booking Replace removes, with the copy this phone showed (`BookingWritePatch.deleteFingerprint`) so the save can
/// refuse when it changed on another device in between (review 1.41 #3).
struct BookingReplaceTarget {
    let ref: RulebookBookingReplaceRef
    let fingerprint: String
    let labour: Booking?
    let manager: ManagerSiteBooking?

    /// Each ref resolved against the bookings on this phone. Nil — replace nothing — when any of them is no longer here
    /// (deleted or not loaded) or carries no shown fingerprint: Replace never removes a booking the person was not shown,
    /// and compares the live booking with the copy on the row (re-review 1.41 #3), not with the store now.
    static func resolve(
        _ refs: [RulebookBookingReplaceRef],
        bookings: [Booking],
        managerBookings: [ManagerSiteBooking]
    ) -> [BookingReplaceTarget]? {
        guard !refs.isEmpty else { return nil }
        var targets: [BookingReplaceTarget] = []
        for ref in refs {
            let key = ref.bookingId.lowercased()
            guard let fingerprint = ref.fingerprint, !fingerprint.isEmpty else { return nil }
            if ref.collection == "bookings",
               let booking = bookings.first(where: { $0.documentKey.lowercased() == key }) {
                targets.append(BookingReplaceTarget(ref: ref, fingerprint: fingerprint, labour: booking, manager: nil))
            } else if ref.collection == "managerSiteBookings",
                      let booking = managerBookings.first(where: { $0.documentKey.lowercased() == key }) {
                targets.append(BookingReplaceTarget(ref: ref, fingerprint: fingerprint, labour: nil, manager: booking))
            } else {
                return nil
            }
        }
        return targets
    }
}

/// What a Replace that saved nothing tells the person (review 1.41 #3, #4): the rulebook's own sentences since 1.187.0.
enum BookingReplaceMessages {
    static let changed = words("BOOKING_REPLACE_CHANGED_MESSAGE", "Changed on another device — not replaced.")
    static let alreadyGone = words("BOOKING_REPLACE_ALREADY_GONE_MESSAGE", "The existing booking was already removed on another device — not replaced.")
    static let refused = words("BOOKING_REPLACE_REFUSED_MESSAGE", "Not replaced — you can no longer remove the existing booking.")
    static let notConfirmed = words("BOOKING_REPLACE_NOT_CONFIRMED_MESSAGE", "Not saved — check connection. If the connection comes back, the schedule shows whether the change went through.")
    static let notSaved = words("BOOKING_REPLACE_NOT_SAVED_MESSAGE", "This booking could not replace the existing one. Nothing was saved.")
    static let notOnThisPhone = words("BOOKING_REPLACE_NOT_SHOWN_MESSAGE", "The existing booking is no longer on this phone — refresh and try again. Nothing was saved.")

    private static func words(_ name: String, _ fallback: String) -> String {
        CanonicalBusinessEngine.constant(name, as: String.self) ?? fallback
    }

    /// `onlineReplaceFailureMessage`: the server refused it (`permission-denied`), an existing booking was gone
    /// (`not-found`), or nobody knows whether it was saved (anything else).
    static func serverFailure(code: Int?) -> String {
        let name = code == 7 ? "permission-denied" : (code == 5 ? "not-found" : "")
        return CanonicalBusinessEngine.callJSON("onlineReplaceFailureMessage", arguments: [["code": name]]) as? String ?? notConfirmed
    }
}

/// `bookingReplaceSignedTimesheetQuestion`'s answer: the question, its two buttons and what "no" shows.
nonisolated struct BookingReplaceQuestion: Equatable, Sendable {
    let message: String
    let confirmLabel: String
    let cancelLabel: String
    let nothingSavedMessage: String
}

extension CanonicalBusinessEngine {
    /// RULEBOOK 1.190.0 `bookingReplaceSignedTimesheetQuestion({ dayKeys, sheets })`: the question when the day is inside
    /// one of the person's signed or exported timesheets, else nil. `sheets` as for `bookingDeleteSignedTimesheetWarning`.
    nonisolated static func bookingReplaceSignedTimesheetQuestion(dayKey: String, sheets: [[String: Any]]) -> BookingReplaceQuestion? {
        guard !sheets.isEmpty, JSONSerialization.isValidJSONObject(sheets) else { return nil }
        let input: [String: Any] = ["dayKeys": [dayKey], "sheets": sheets]
        guard let answer = callJSON("bookingReplaceSignedTimesheetQuestion", arguments: [input]) as? [String: Any],
              let message = answer["message"] as? String,
              let confirmLabel = answer["confirmLabel"] as? String,
              let cancelLabel = answer["cancelLabel"] as? String,
              let nothingSavedMessage = answer["nothingSavedMessage"] as? String else { return nil }
        return BookingReplaceQuestion(
            message: message, confirmLabel: confirmLabel, cancelLabel: cancelLabel, nothingSavedMessage: nothingSavedMessage
        )
    }

    /// RULEBOOK 1.23.0 `bookingRequestClashIds` for a Replace (review 1.41 #8, #9): the person's labour and manager
    /// schedule bookings the booking being made overlaps on its day — the day before's overnight booking included,
    /// which the rule reaches into this morning. Labour bookings that no longer occupy a day never count. Fails closed:
    /// when the script does not answer nothing is offered, never an interval guessed in Swift.
    @MainActor
    static func bookingReplaceCandidates(
        request: RulebookClashBooking,
        labour: [Booking],
        manager: [ManagerSiteBooking],
        policy: OrgPayrollTimePolicy
    ) -> (labour: [Booking], manager: [ManagerSiteBooking]) {
        let liveLabour = labour.filter(\.occupiesDay)
        guard !(liveLabour.isEmpty && manager.isEmpty) else { return ([], []) }
        var existing: [RulebookClashBooking] = []
        for booking in liveLabour {
            var row = booking.rulebookClashBooking
            row.id = "o:" + booking.id.uuidString
            existing.append(row)
        }
        for booking in manager {
            var row = booking.rulebookClashBooking
            row.id = "m:" + booking.id.uuidString
            existing.append(row)
        }
        guard let ids = bookingRequestClashIds(request: request, existing: existing, day: bookingDayInput(policy: policy)) else {
            return ([], [])
        }
        let hit = Set(ids)
        return (
            liveLabour.filter { hit.contains("o:" + $0.id.uuidString) },
            manager.filter { hit.contains("m:" + $0.id.uuidString) }
        )
    }
}

/// The follow-ups a normal delete sends, for each booking a Replace removes (review 1.41 #1, #2).
enum BookingReplaceNotices {
    /// Point 4: before a Replace is written, a replaced booking on one of the person's signed or exported timesheets asks
    /// first, as on the website (`CanonicalBusinessEngine.bookingReplaceSignedTimesheetQuestion`). Nil: go on. Otherwise
    /// the person said no, and this is what to show: nothing was saved. `offline` reads the timesheets on this phone.
    @MainActor
    static func stoppedOnSignedTimesheet(
        _ targets: [BookingReplaceTarget], organizationId: String, firebaseBackend: FirebaseBackend, offline: Bool = false
    ) async -> String? {
        for target in targets {
            // Every id the booked person goes by, sheets without `userId` too — the same people and sheets as a
            // normal delete and as web `signedTimesheetWarningForBookings` (platform guardrail 1).
            let personId: String
            let day: Date
            if let booking = target.labour {
                personId = booking.storedOperativeId
                day = booking.date
            } else if let booking = target.manager {
                personId = booking.userId
                day = booking.date
            } else {
                continue
            }
            let userIds = SignedTimesheetPeople.timesheetUserIds(personId: personId)
            guard !userIds.isEmpty else { continue }
            let sheets = await firebaseBackend.signedTimesheetCandidates(organizationId: organizationId, userIds: userIds, fromThisPhone: offline)
            if let question = CanonicalBusinessEngine.bookingReplaceSignedTimesheetQuestion(
                dayKey: OrganizationRulebookContext.dayKey(day),
                sheets: sheets
            ) {
                return await BookingReplaceQuestionAlert.ask(question) ? nil : question.nothingSavedMessage
            }
        }
        return nil
    }

    /// RULEBOOK 1.86.0: a Replace queued offline — the replaced bookings leave both stores on this device at once
    /// (`.offlineReplaceHidBookings`); the outbox keeps them gone until the item replays.
    @MainActor
    static func hideReplacedLocally(_ targets: [BookingReplaceTarget], organizationId: String) {
        NotificationCenter.default.post(
            name: .offlineReplaceHidBookings,
            object: nil,
            userInfo: [
                "organizationId": organizationId,
                "labourBookingIds": targets.compactMap { $0.labour?.id.uuidString },
                "managerBookingIds": targets.compactMap { $0.manager?.id.uuidString },
            ]
        )
    }

    /// RULEBOOK 1.33.0 §25 reopen: each replaced booking's PAYE overtime line, as after a normal delete.
    /// RULEBOOK 1.138.1 §13: and "Booking cancelled" for each one (the Replace is only ever applied whole).
    @MainActor
    static func reopenOvertime(_ targets: [BookingReplaceTarget], organizationId: String) {
        for target in targets {
            if let booking = target.labour {
                OvertimeReopenNotice.labour(before: booking, after: nil, organizationId: organizationId)
                BookingCancelledNotice.labour(booking, organizationId: organizationId)
            } else if let booking = target.manager {
                OvertimeReopenNotice.managerSite(before: booking, after: nil, organizationId: organizationId)
                BookingCancelledNotice.managerSite(booking, organizationId: organizationId)
            }
        }
    }
}
