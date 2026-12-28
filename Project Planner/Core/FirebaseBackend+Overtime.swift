//
//  FirebaseBackend+Overtime.swift
//  Project Planner
//
//  RULEBOOK 1.29.0 §4.5, §25: PAYE overtime reads and writes, the iOS counterpart of web `lib/overtime/overtimeData.ts`.
//  Every rule is in the packed script (`Rulebook+PayeOvertime.swift`); this file only reads documents through the
//  rulebook readers and turns the rulebook's write fields into Firestore calls with write metadata. Online only
//  (no offline queue; `offlineAvailability` of an unlisted action is online only).
//
//  RULEBOOK 1.33.0: Send for approval withdraws the requests it supersedes (`overtimeRequestsSuperseded`); Return
//  overtime is one transaction from `overtimeReturnWrites` (booking writes, booking deletes with their tombstone naming
//  the request, reviews, the request); a direct red X on an all-overtime day deletes the booking with its tombstone.
//

import Foundation
import FirebaseAuth
@preconcurrency import FirebaseFirestore

/// Why a Return was refused (`overtimeReturnWrites` → `notPending` / `undecided`, with the script's message): nothing
/// was written.
nonisolated struct OvertimeReturnRefused: LocalizedError {
    let message: String
    let bookingIds: [String]
    var errorDescription: String? { message }
}

/// The person's own ✓ ✕ ⚙ on a booking somebody else changed or deleted while it was on the screen: nothing was written.
nonisolated struct OvertimeBookingChangedMeanwhile: LocalizedError {
    var errorDescription: String? {
        CanonicalBusinessEngine.overtimeText(
            "OVERTIME_BOOKING_CHANGED_MEANWHILE_MESSAGE",
            fallback: "Somebody else changed this booking in the meantime. Nothing was saved. Look at it and try again."
        )
    }

    /// Nil while `stored` still is the booking `shown` (`overtimeLineIsStale`).
    static func refusal(shown: OvertimeBookingInput, stored: OvertimeBookingInput?) -> OvertimeBookingChangedMeanwhile? {
        let fingerprint = CanonicalBusinessEngine.overtimeBookingFingerprint(shown)
        return CanonicalBusinessEngine.overtimeLineIsStale(storedFingerprint: fingerprint, booking: stored) ? OvertimeBookingChangedMeanwhile() : nil
    }

    /// `stored` is what `plan` itself wrote: the booking as it left it, or gone when it deletes it.
    static func isWritten(by plan: OvertimeDirectPlan, stored: OvertimeBookingInput?) -> Bool {
        if plan.bookingDelete != nil { return stored == nil }
        guard let fingerprint = plan.reviewWrite.fields["fingerprint"] as? String else { return false }
        return !CanonicalBusinessEngine.overtimeLineIsStale(storedFingerprint: fingerprint, booking: stored)
    }
}

/// Whether a run of a transaction before this one got as far as its writes.
nonisolated private final class OvertimeWriteAttempt: @unchecked Sendable {
    var written = false
}

/// What a run of a Return's transaction before this one wrote on the request, with its answer. When the answer to a save is
/// lost, Firestore runs the steps again and reads this press's own write: a request that stands with the `status`,
/// `decidedBy` and `decisions` this press wrote is saved, with the answer of the first run (web `returnOvertimeRequest`).
/// Another decision, somebody else's or their own from another phone, is never taken for it.
nonisolated final class OvertimeReturnAttempt: @unchecked Sendable {
    private var left: [String: Any] = [:]
    private var answer: NSDictionary?

    func wrote(_ requestFields: [String: Any], answer: NSDictionary) {
        left = requestFields
        self.answer = answer
    }

    /// The answer of the run before, when the request `stored` now is as that run left it. Nil: decide as usual.
    func savedAnswer(stored: [String: Any]) -> NSDictionary? {
        guard let status = left["status"] as? String, let decidedBy = left["decidedBy"] as? String,
              stored["status"] as? String == status, stored["decidedBy"] as? String == decidedBy,
              stored["decisions"] as? NSDictionary == left["decisions"] as? NSDictionary else { return nil }
        return answer
    }
}

/// What a Return returned, sent back to the person and left out (1.33.0), and the script's `message`.
nonisolated struct OvertimeReturnResult: Sendable {
    var appliedBookingIds: [String]
    var staleBookingIds: [String]
    var deletedBookingIds: [String]
    var droppedBookingIds: [String]
    /// `overtimeReturnMessage`: "Returned 5 lines. …".
    var message: String
    var requesterUserId: String
    var rangeStart: String
    /// RULEBOOK 1.138.1 §13: each deleted booking as the transaction read it, for "Booking cancelled".
    var deletedBookings: [OvertimeBookingInput] = []
}

/// The person's booking rows per query, joined on every snapshot, and how far each query has come.
final class OvertimeBookingParts {
    var parts: [String: [OvertimeBookingInput]] = [:]
    var labour: [String: OvertimeReportsState] = [:]
    var managerSite: [String: OvertimeReportsState] = [:]
}

/// What one listener has given so far (its snapshots come one at a time).
nonisolated private final class OvertimeListenerState: @unchecked Sendable {
    private var delivered = false
    /// The last rows could not be read.
    var unreadable = false

    /// The first snapshot, and every one with a changed document; the others only say where the rows came from.
    func carriesRows(_ snapshot: QuerySnapshot) -> Bool {
        defer { delivered = true }
        return !delivered || !snapshot.documentChanges.isEmpty
    }
}

/// Live listeners the Overtime screens hold while open. `stop()` removes them all.
final class OvertimeListeners {
    private var registrations: [ListenerRegistration] = []

    func add(_ registration: ListenerRegistration) { registrations.append(registration) }

    func stop() {
        registrations.forEach { $0.remove() }
        registrations = []
    }

    deinit { registrations.forEach { $0.remove() } }
}

extension FirebaseBackend {
    private func overtimeOrganizationRef() throws -> DocumentReference {
        guard let orgId = currentOrganization?.firestoreDocumentId, !orgId.isEmpty else {
            throw NSError(domain: "FirebaseBackend", code: 0, userInfo: [NSLocalizedDescriptionKey: "No organization loaded"])
        }
        return db.collection("organizations").document(orgId)
    }

    private var overtimeUid: String? { auth.currentUser?.uid }

    // MARK: Reads (LIVE_COLLECTIONS overtimeRequests / overtimeReviews listen while the screen is open)

    /// One listener (web `listenRows`): its rows whenever they change, and in `onRead` how far it has come. Rows out of the
    /// phone's own copy may be only some of them: they are given, but only the server's own answer counts as read
    /// (`overtimeReportCheck`). Rows `parse` cannot read are said, never left out.
    private func listenOvertimeRows<Row>(
        _ query: Query,
        parse: @escaping ([QueryDocumentSnapshot]) throws -> [Row],
        onChange: @escaping ([Row]) -> Void,
        onRead: @escaping (OvertimeReportsState) -> Void,
        onError: @escaping (Error) -> Void
    ) -> ListenerRegistration {
        let state = OvertimeListenerState()
        return query.addSnapshotListener(includeMetadataChanges: true) { snapshot, error in
            if let error {
                Task { @MainActor in
                    onRead(.failed)
                    onError(error)
                }
                return
            }
            guard let snapshot else { return }
            let fromServer = !snapshot.metadata.isFromCache
            guard state.carriesRows(snapshot) else {
                if fromServer, !state.unreadable { Task { @MainActor in onRead(.read) } }
                return
            }
            do {
                let rows = try parse(snapshot.documents)
                state.unreadable = false
                Task { @MainActor in
                    onChange(rows)
                    if fromServer { onRead(.read) }
                }
            } catch {
                state.unreadable = true
                Task { @MainActor in
                    onRead(.failed)
                    onError(error)
                }
            }
        }
    }

    /// Live overtime requests of one person (`parseOvertimeRequestDocument`), newest first.
    func listenOvertimeRequests(
        userId: String,
        onChange: @escaping ([OvertimeRequestRecord]) -> Void,
        onRead: @escaping (OvertimeReportsState) -> Void = { _ in },
        onError: @escaping (Error) -> Void
    ) -> ListenerRegistration? {
        guard let org = try? overtimeOrganizationRef() else { return nil }
        return listenOvertimeRows(
            org.collection("overtimeRequests").whereField("userId", isEqualTo: userId),
            parse: { documents in
                documents.compactMap { doc in
                    CanonicalBusinessEngine.parseOvertimeRequestDocument(
                        docId: doc.documentID,
                        data: FirebaseBackend.firestoreJSON(doc.data()) as? [String: Any] ?? [:]
                    )
                }
                .sorted { ($0.createdAtMs ?? 0) > ($1.createdAtMs ?? 0) }
            },
            onChange: onChange, onRead: onRead, onError: onError
        )
    }

    /// Live approved lines of one person (`parseOvertimeReviewDocument`).
    func listenOvertimeReviews(
        userId: String,
        onChange: @escaping ([OvertimeReviewRecord]) -> Void,
        onRead: @escaping (OvertimeReportsState) -> Void = { _ in },
        onError: @escaping (Error) -> Void
    ) -> ListenerRegistration? {
        guard let org = try? overtimeOrganizationRef() else { return nil }
        return listenOvertimeRows(
            org.collection("overtimeReviews").whereField("userId", isEqualTo: userId),
            parse: { documents in
                documents.compactMap { doc in
                    CanonicalBusinessEngine.parseOvertimeReviewDocument(
                        docId: doc.documentID,
                        data: FirebaseBackend.firestoreJSON(doc.data()) as? [String: Any] ?? [:]
                    )
                }
            },
            onChange: onChange, onRead: onRead, onError: onError
        )
    }

    /// Saved reports of one person (`parseOvertimeReportDocument`), newest first, and whether the server gave them.
    /// `listen: false`: read on open.
    func loadOvertimeReports(userId: String) async throws -> (rows: [OvertimeReportRecord], state: OvertimeReportsState) {
        let org = try overtimeOrganizationRef()
        let snapshot = try await org.collection("overtimeReports").whereField("userId", isEqualTo: userId).getDocuments()
        let rows = snapshot.documents
            .compactMap { doc in
                CanonicalBusinessEngine.parseOvertimeReportDocument(
                    docId: doc.documentID,
                    data: FirebaseBackend.firestoreJSON(doc.data()) as? [String: Any] ?? [:]
                )
            }
            .sorted { ($0.generatedAtMs ?? 0) > ($1.generatedAtMs ?? 0) }
        return (rows, OvertimeReportsState(fromCache: snapshot.metadata.isFromCache))
    }

    /// Live bookings of one person for the Overtime screens (web `listenPersonOvertimeBookings`): labour bookings under
    /// each of their ids (`operativeId ==`, one query per id, as the read rules require) and their manager site bookings
    /// (`userId ==`), read through `parseBookingDocument` / `parseManagerSiteBookingDocument`. Job number and name come
    /// from `jobs`. `managerBookingsMayBeNone` (RULEBOOK 1.183.0 §25, web `isOperative`): the person is at operative level,
    /// so the manager site bookings are from when they were a manager; a refused read of them counts as none. `onReads`:
    /// how far the bookings and the manager site bookings have come, each over all of their ids.
    func listenPersonOvertimeBookings(
        operativeIds: [String],
        userIds: [String],
        managerBookingsMayBeNone: Bool = false,
        jobs: @escaping () -> [Project],
        into listeners: OvertimeListeners,
        onChange: @escaping ([OvertimeBookingInput]) -> Void,
        onReads: @escaping (_ bookings: OvertimeReportsState, _ managerSiteBookings: OvertimeReportsState) -> Void,
        onError: @escaping (Error) -> Void
    ) {
        guard let org = try? overtimeOrganizationRef() else { return }
        let labourIds = Array(Set(operativeIds.filter { !$0.isEmpty })).sorted()
        let managerIds = Array(Set(userIds.filter { !$0.isEmpty })).sorted()
        let box = OvertimeBookingParts()
        box.labour = Dictionary(uniqueKeysWithValues: labourIds.map { ($0, .reading) })
        box.managerSite = Dictionary(uniqueKeysWithValues: managerIds.map { ($0, .reading) })
        let said: @MainActor () -> Void = {
            onReads(.together(Array(box.labour.values)), .together(Array(box.managerSite.values)))
        }
        let emit: @MainActor () -> Void = {
            var seen = Set<String>()
            var out: [OvertimeBookingInput] = []
            for key in box.parts.keys.sorted() {
                for row in box.parts[key] ?? [] where seen.insert(row.lookupKey).inserted { out.append(row) }
            }
            onChange(OvertimeBookingInputs.withJobs(out, jobs: jobs()))
        }
        // RULEBOOK 1.190.0 §1: the screen adds these up and reports them, so one whose day is on no calendar is said,
        // never left out.
        func payload(_ collection: String, _ documents: [QueryDocumentSnapshot]) throws -> [[String: Any]] {
            let unread = FigureDates.unread(collection, documents.map { $0.data() })
            guard unread.isEmpty else { throw FigureDates.unreadError(unread) }
            return documents.map { ["id": $0.documentID, "data": FirebaseBackend.firestoreJSON($0.data())] }
        }
        for id in labourIds {
            listeners.add(listenOvertimeRows(
                org.collection("bookings").whereField("operativeId", isEqualTo: id),
                parse: { documents in
                    (CanonicalBusinessEngine.parseBookingDocuments(try payload("bookings", documents)) ?? [])
                        .map { OvertimeBookingInputs.labour($0) }
                },
                onChange: { rows in
                    box.parts["b:\(id)"] = rows
                    emit()
                },
                onRead: { state in
                    box.labour[id] = state
                    said()
                },
                onError: onError
            ))
        }
        for id in managerIds {
            let takeRows: ([OvertimeBookingInput]) -> Void = { rows in
                box.parts["m:\(id)"] = rows
                emit()
            }
            let takeState: (OvertimeReportsState) -> Void = { state in
                box.managerSite[id] = state
                said()
            }
            listeners.add(listenOvertimeRows(
                org.collection("managerSiteBookings").whereField("userId", isEqualTo: id),
                parse: { documents in OvertimeBookingInputs.managerSite(documents: try payload("managerSiteBookings", documents)) },
                onChange: takeRows,
                onRead: takeState,
                onError: { error in
                    guard managerBookingsMayBeNone, FirebaseBackend.isPermissionDenied(error) else { return onError(error) }
                    NSLog("OWN_MANAGER_BOOKINGS_OVERTIME_READ_REFUSED error=%@", error.localizedDescription)
                    takeRows([])
                    takeState(.read)
                }
            ))
        }
    }

    // MARK: Requests (the PAYE person)

    /// Send for approval (web `sendOvertimeRequest`, 1.33.0): `lines` come from `overtimeSubmitLines`. Withdraws the
    /// person's pending requests every waiting line of which is sent again (`overtimeRequestsSuperseded`) and creates
    /// the new one (`overtimeRequestWriteFields`) in one batch. Returns the new request id, or nil with no lines.
    func sendOvertimeRequest(
        requester: AppUser,
        rangeStart: String,
        rangeEnd: String,
        lines: [[String: Any]],
        existing: [OvertimeRequestRecord],
        personIds: [String],
        bookings: [OvertimeBookingInput]
    ) async throws -> String? {
        let org = try overtimeOrganizationRef()
        guard let fields = CanonicalBusinessEngine.overtimeRequestWriteFields(
            userId: requester.id,
            rangeStart: rangeStart,
            rangeEnd: rangeEnd,
            lines: lines,
            personIds: personIds,
            bookings: bookings
        ) else { return nil }
        let uid = overtimeUid
        let batch = db.batch()
        let sentIds = lines.compactMap { $0["bookingId"] as? String }
        for id in CanonicalBusinessEngine.overtimeRequestsSuperseded(existing, userId: requester.id, bookingIds: sentIds) {
            batch.updateData(
                WriteMetadata.stamped(["status": "withdrawn", "withdrawnAt": FieldValue.serverTimestamp()], userId: uid),
                forDocument: org.collection("overtimeRequests").document(id)
            )
        }
        let ref = org.collection("overtimeRequests").document()
        var create = fields
        create["createdAt"] = FieldValue.serverTimestamp()
        batch.setData(WriteMetadata.stamped(create, userId: uid), forDocument: ref)
        try await batch.commit()
        return ref.documentID
    }

    /// The person withdraws their pending request (`overtimeRequestWithdrawWriteFields`).
    func withdrawOvertimeRequest(_ request: OvertimeRequestRecord) async throws {
        guard var fields = CanonicalBusinessEngine.overtimeRequestWithdrawWriteFields(request) else { return }
        fields["withdrawnAt"] = FieldValue.serverTimestamp()
        try await overtimeOrganizationRef().collection("overtimeRequests").document(request.id)
            .updateData(WriteMetadata.stamped(fields, userId: overtimeUid))
    }

    // MARK: Return (line manager or admin, one transaction)

    /// Return overtime (web `returnOvertimeRequest`, 1.33.0): bookings the decider cannot read are left out (never read
    /// inside the transaction); then one transaction re-reads the request and every booking and writes everything
    /// `overtimeReturnWrites` says together — booking changes, the deletes of all-overtime bookings an approved red X
    /// removes (each with its tombstone carrying `overtimeRequestId`), one review per returned line and the request
    /// (`approved`, `staleBookingIds`, `deletedBookingIds`). Throws `OvertimeReturnRefused` with the script's message.
    func returnOvertimeRequest(
        requestId: String,
        decisions: [String: OvertimeAction],
        organization: [String: Any],
        deciderId: String,
        requesterIds: [String]
    ) async throws -> OvertimeReturnResult {
        let org = try overtimeOrganizationRef()
        let requestRef = org.collection("overtimeRequests").document(requestId)
        var unreadable: [String] = []
        let before = try await requestRef.getDocument()
        if before.exists,
           let pre = CanonicalBusinessEngine.parseOvertimeRequestDocument(
            docId: before.documentID,
            data: FirebaseBackend.firestoreJSON(before.data() ?? [:]) as? [String: Any] ?? [:]
           ) {
            for line in pre.lines {
                do {
                    _ = try await org.collection(line.collection).document(line.bookingId).getDocument()
                } catch {
                    let nsError = error as NSError
                    // Firestore permission-denied (code 7): the rules do not let this decider read the booking.
                    if nsError.domain == "FIRFirestoreErrorDomain", nsError.code == 7 {
                        unreadable.append(line.bookingId)
                    } else {
                        throw error
                    }
                }
            }
        }
        return try await Self.runOvertimeReturn(
            db: db,
            org: org,
            requestRef: requestRef,
            decisions: decisions,
            organization: organization,
            deciderId: deciderId,
            requesterIds: requesterIds,
            unreadable: unreadable,
            uid: overtimeUid
        )
    }

    /// A stored booking as the overtime rules read it; nil when it is gone or could not be read.
    nonisolated private static func storedOvertimeBooking(collection: String, _ snap: DocumentSnapshot) -> OvertimeBookingInput? {
        guard snap.exists, let data = snap.data() else { return nil }
        let payload: [[String: Any]] = [["id": snap.documentID, "data": FirebaseBackend.firestoreJSON(data)]]
        if collection == "managerSiteBookings" { return OvertimeBookingInputs.managerSite(documents: payload).first }
        return CanonicalBusinessEngine.parseBookingDocuments(payload)?.first.map { OvertimeBookingInputs.labour($0) }
    }

    nonisolated private static func runOvertimeReturn(
        db: Firestore,
        org: DocumentReference,
        requestRef: DocumentReference,
        decisions: [String: OvertimeAction],
        organization: [String: Any],
        deciderId: String,
        requesterIds: [String],
        unreadable: [String],
        uid: String?
    ) async throws -> OvertimeReturnResult {
        let attempt = OvertimeReturnAttempt()
        let answer = try await db.runTransaction { transaction, errorPointer -> Any? in
            do {
                let requestSnap = try transaction.getDocument(requestRef)
                if let saved = attempt.savedAnswer(stored: requestSnap.data() ?? [:]) { return saved }
                guard requestSnap.exists,
                      let request = CanonicalBusinessEngine.parseOvertimeRequestDocument(
                        docId: requestSnap.documentID,
                        data: FirebaseBackend.firestoreJSON(requestSnap.data() ?? [:]) as? [String: Any] ?? [:]
                      ) else {
                    errorPointer?.pointee = OvertimeReturnRefused(message: "This request no longer exists.", bookingIds: []) as NSError
                    return nil
                }
                var live: [String: OvertimeBookingInput] = [:]
                for line in request.lines where !unreadable.contains(line.bookingId) {
                    let snap = try transaction.getDocument(org.collection(line.collection).document(line.bookingId))
                    if let parsed = Self.storedOvertimeBooking(collection: line.collection, snap) { live[line.bookingId] = parsed }
                }
                guard let plan = CanonicalBusinessEngine.overtimeReturnWrites(
                    request: request,
                    decisions: decisions,
                    bookings: live,
                    organization: organization,
                    deciderId: deciderId,
                    requesterIds: requesterIds,
                    unreadableBookingIds: unreadable
                ) else {
                    errorPointer?.pointee = CanonicalWriteUnavailableError(function: "overtimeReturnWrites") as NSError
                    return nil
                }
                guard plan.ok else {
                    errorPointer?.pointee = OvertimeReturnRefused(message: plan.message, bookingIds: plan.bookingIds) as NSError
                    return nil
                }
                for write in plan.bookingWrites {
                    var update = write.set
                    for key in write.remove { update[key] = FieldValue.delete() }
                    transaction.updateData(
                        WriteMetadata.stamped(update, userId: uid),
                        forDocument: org.collection(write.collection).document(write.bookingId)
                    )
                }
                // 1.33.0 item f: the booking and its tombstone (naming the request) in the same transaction. The
                // tombstone carries only its own fields plus the server `deletedAt` (the rules allow nothing else).
                for delete in plan.bookingDeletes {
                    var tombstone = delete.tombstone
                    tombstone["deletedAt"] = FieldValue.serverTimestamp()
                    transaction.deleteDocument(org.collection(delete.collection).document(delete.bookingId))
                    transaction.setData(tombstone, forDocument: org.collection(CanonicalBusinessEngine.bookingTombstoneCollection).document(delete.bookingId))
                }
                for review in plan.reviewWrites {
                    var fields = review.fields
                    fields["reviewedAt"] = FieldValue.serverTimestamp()
                    transaction.setData(
                        WriteMetadata.stamped(fields, userId: uid),
                        forDocument: org.collection("overtimeReviews").document(review.docId)
                    )
                }
                var requestUpdate = plan.requestFields
                requestUpdate["decidedAt"] = FieldValue.serverTimestamp()
                transaction.updateData(WriteMetadata.stamped(requestUpdate, userId: uid), forDocument: requestRef)
                let deletedBookings: [OvertimeBookingInput] = plan.bookingDeletes.compactMap { delete in
                    let key = "\(delete.collection)/\(delete.bookingId.lowercased())"
                    return live.values.first { $0.lookupKey == key }
                }
                let saved = [
                    "applied": plan.appliedBookingIds,
                    "stale": plan.staleBookingIds,
                    "deleted": plan.deletedBookingIds,
                    "deletedBookings": deletedBookings,
                    "dropped": plan.droppedBookingIds,
                    "message": plan.message,
                    "userId": request.userId,
                    "rangeStart": request.rangeStart,
                ] as NSDictionary
                attempt.wrote(plan.requestFields, answer: saved)
                return saved
            } catch {
                errorPointer?.pointee = error as NSError
                return nil
            }
        }
        let row = answer as? [String: Any] ?? [:]
        return OvertimeReturnResult(
            appliedBookingIds: row["applied"] as? [String] ?? [],
            staleBookingIds: row["stale"] as? [String] ?? [],
            deletedBookingIds: row["deleted"] as? [String] ?? [],
            droppedBookingIds: row["dropped"] as? [String] ?? [],
            message: row["message"] as? String ?? "",
            requesterUserId: row["userId"] as? String ?? "",
            rangeStart: row["rangeStart"] as? String ?? "",
            deletedBookings: row["deletedBookings"] as? [OvertimeBookingInput] ?? []
        )
    }

    // MARK: Direct changes (PAYE admin, or a PAYE manager who may edit the booking)

    /// A direct tick, cross or cog (`overtimeDirectWrites`): the booking change — 1.33.0 or its delete with the tombstone,
    /// for a red X on an all-overtime day — and the line's review in one transaction. Returns the plan (its `hoursChanged`
    /// sends `booking_hours_changed_by_owner`), or nil when not allowed.
    func applyDirectOvertime(
        booking: OvertimeBookingInput,
        action: OvertimeAction,
        person: AppUser,
        organization: [String: Any]
    ) async throws -> OvertimeDirectPlan? {
        let org = try overtimeOrganizationRef()
        guard let plan = CanonicalBusinessEngine.overtimeDirectWrites(
            booking,
            action: action,
            userId: person.id,
            reviewerId: person.id,
            organization: organization
        ) else { return nil }
        try await Self.runDirectOvertime(db: db, org: org, booking: booking, plan: plan, uid: overtimeUid)
        return plan
    }

    /// As in a Return: the booking is read in the transaction that writes, and one that is no longer the booking shown
    /// (`overtimeLineIsStale`) is left as it is (web `applyDirectOvertime`). When the answer to a save is lost, Firestore
    /// runs these steps again and reads this press's own write: a booking that is now as this press left it is saved.
    nonisolated private static func runDirectOvertime(
        db: Firestore,
        org: DocumentReference,
        booking: OvertimeBookingInput,
        plan: OvertimeDirectPlan,
        uid: String?
    ) async throws {
        let bookingRef = org.collection(booking.collection).document(booking.id)
        let attempt = OvertimeWriteAttempt()
        _ = try await db.runTransaction { transaction, errorPointer -> Any? in
            var stored: OvertimeBookingInput?
            do {
                stored = Self.storedOvertimeBooking(collection: booking.collection, try transaction.getDocument(bookingRef))
            } catch {
                // The rules refuse somebody who may not see every booking a booking that is gone, or is theirs no more.
                guard Self.isPermissionDenied(error) else {
                    errorPointer?.pointee = error as NSError
                    return nil
                }
            }
            if let refused = OvertimeBookingChangedMeanwhile.refusal(shown: booking, stored: stored) {
                if attempt.written, OvertimeBookingChangedMeanwhile.isWritten(by: plan, stored: stored) { return nil }
                errorPointer?.pointee = refused as NSError
                return nil
            }
            attempt.written = true
            if let delete = plan.bookingDelete {
                var tombstone = delete.tombstone
                tombstone["deletedAt"] = FieldValue.serverTimestamp()
                transaction.deleteDocument(org.collection(delete.collection).document(delete.bookingId))
                transaction.setData(tombstone, forDocument: org.collection(CanonicalBusinessEngine.bookingTombstoneCollection).document(delete.bookingId))
            }
            if let write = plan.bookingWrite {
                var update = write.set
                for key in write.remove { update[key] = FieldValue.delete() }
                transaction.updateData(
                    WriteMetadata.stamped(update, userId: uid),
                    forDocument: org.collection(write.collection).document(write.bookingId)
                )
            }
            var review = plan.reviewWrite.fields
            review["reviewedAt"] = FieldValue.serverTimestamp()
            transaction.setData(
                WriteMetadata.stamped(review, userId: uid),
                forDocument: org.collection("overtimeReviews").document(plan.reviewWrite.docId)
            )
            return nil
        }
    }

    // MARK: Reports

    /// Generate overtime report: saves the snapshot (`overtimeReportSnapshot`, written once) and returns it as read back.
    func saveOvertimeReport(
        person: AppUser,
        companyName: String,
        rangeStart: String,
        rangeEnd: String,
        lines: [OvertimeLine]
    ) async throws -> OvertimeReportRecord? {
        let org = try overtimeOrganizationRef()
        let name = person.fullName.isEmpty ? person.email : person.fullName
        guard var snapshot = CanonicalBusinessEngine.overtimeReportSnapshot(
            userId: person.id,
            userName: name,
            companyName: companyName,
            rangeStart: rangeStart,
            rangeEnd: rangeEnd,
            lines: lines,
            generatedBy: person.id
        ) else { return nil }
        let copy = snapshot
        snapshot["generatedAt"] = FieldValue.serverTimestamp()
        // RULEBOOK 1.186.0 §1: a lost answer never makes the same report twice.
        let reportId = try await NewRecordSave.ownReport(
            org.collection("overtimeReports"), snapshot: copy,
            fields: WriteMetadata.stamped(snapshot, userId: overtimeUid), userId: person.id
        )
        var readBack = copy
        readBack["generatedAt"] = Date().timeIntervalSince1970 * 1000
        return CanonicalBusinessEngine.parseOvertimeReportDocument(docId: reportId, data: readBack)
    }

    // MARK: One-off reads (reopen notice, Payrun Snapshot)

    /// One person's overtime reviews and requests, read once (`overtimeLineReopened`). Nil when this account may not
    /// read them (only admins, the person and their line manager may): the rule then treats any overtime change as
    /// reopened, as web `overtimeReopenNotice.ts`.
    func readOvertimeRecords(userId: String) async -> (reviews: [OvertimeReviewRecord], requests: [OvertimeRequestRecord])? {
        guard let org = try? overtimeOrganizationRef() else { return nil }
        do {
            async let reviewSnap = org.collection("overtimeReviews").whereField("userId", isEqualTo: userId).getDocuments()
            async let requestSnap = org.collection("overtimeRequests").whereField("userId", isEqualTo: userId).getDocuments()
            let (reviewDocs, requestDocs) = try await (reviewSnap, requestSnap)
            let reviews = reviewDocs.documents.compactMap { doc in
                CanonicalBusinessEngine.parseOvertimeReviewDocument(
                    docId: doc.documentID,
                    data: FirebaseBackend.firestoreJSON(doc.data()) as? [String: Any] ?? [:]
                )
            }
            let requests = requestDocs.documents.compactMap { doc in
                CanonicalBusinessEngine.parseOvertimeRequestDocument(
                    docId: doc.documentID,
                    data: FirebaseBackend.firestoreJSON(doc.data()) as? [String: Any] ?? [:]
                )
            }
            return (reviews, requests)
        } catch {
            return nil
        }
    }

    /// Payrun Snapshot (admins, web `loadPayrunSnapshotInputs`): every overtime request, review and report of the
    /// company, read once through the rulebook readers.
    func loadAllOvertimeRecords() async throws -> (
        requests: [OvertimeRequestRecord],
        reviews: [OvertimeReviewRecord],
        reports: [OvertimeReportRecord]
    ) {
        let org = try overtimeOrganizationRef()
        async let requestSnap = org.collection("overtimeRequests").getDocuments(source: .server)
        async let reviewSnap = org.collection("overtimeReviews").getDocuments(source: .server)
        async let reportSnap = org.collection("overtimeReports").getDocuments(source: .server)
        let (requestDocs, reviewDocs, reportDocs) = try await (requestSnap, reviewSnap, reportSnap)
        func json(_ data: [String: Any]) -> [String: Any] { FirebaseBackend.firestoreJSON(data) as? [String: Any] ?? [:] }
        return (
            requestDocs.documents.compactMap { CanonicalBusinessEngine.parseOvertimeRequestDocument(docId: $0.documentID, data: json($0.data())) },
            reviewDocs.documents.compactMap { CanonicalBusinessEngine.parseOvertimeReviewDocument(docId: $0.documentID, data: json($0.data())) },
            reportDocs.documents.compactMap { CanonicalBusinessEngine.parseOvertimeReportDocument(docId: $0.documentID, data: json($0.data())) }
        )
    }
}
