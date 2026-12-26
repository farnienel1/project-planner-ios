//
//  FirebaseBackend+OfflineReplace.swift
//  Project Planner
//
//  RULEBOOK 1.86.0 §2 / §5 (owner decision 24 Nov): replaying a Replace chosen offline. The new booking's document and
//  its tombstone and every replaced booking and its tombstone are read from the server, `offlineReplaceReplayDecision`
//  says what to do, and `apply` / `createOnly` are written in one Firestore transaction that reads everything again and
//  asks the rule again — the new booking as a plain create (never a merge) and each delete the rule lists with its
//  tombstone (`bookingReplaceWrites` for the paths and tombstones). App plumbing only; the rulebook decides.
//

import Foundation
import FirebaseAuth
@preconcurrency import FirebaseFirestore

extension FirebaseBackend {
    /// Replays one queued Replace and returns what was carried out. Throws when the server could not be reached (the
    /// item stays queued) or refused the write (read it with `offlineReplaceRefusalDecision`).
    func replayOfflineBookingReplace(
        _ payload: OfflineReplaceBookingPayload,
        organizationId: String
    ) async throws -> RulebookOfflineReplaceResult {
        let orgId = normalizedOrganizationId(organizationId)
        guard !orgId.isEmpty, let uid = currentUser?.uid, !uid.isEmpty,
              let newDocumentId = payload.newDocumentId, !newDocumentId.isEmpty,
              let newTombstonePath = CanonicalBusinessEngine.bookingTombstonePath(organizationId: orgId, bookingId: newDocumentId) else {
            throw NSError(
                domain: "FirebaseBackend",
                code: 400,
                userInfo: [NSLocalizedDescriptionKey: "Could not replace this booking: sign in again and retry."]
            )
        }
        let collection = payload.collection

        // The new booking's fields, exactly as the online Replace writes them (`createBookingReplacing`).
        var data: [String: Any]
        if let labour = payload.labourBooking {
            guard labour.writableOperativeId != nil else { throw UnresolvedBookingPersonError() }
            data = BookingWritePatch.labourValues(labour, deletesClearedFields: false)
            data["createdAt"] = Timestamp(date: labour.createdAt)
        } else if let manager = payload.managerBooking {
            data = BookingWritePatch.managerValues(manager, deletesClearedFields: false)
            data["organizationId"] = orgId
            data["createdAt"] = Timestamp(date: manager.createdAt)
        } else {
            return RulebookOfflineReplaceResult(decision: "dropLocal", deletes: [], message: nil)
        }
        data["id"] = newDocumentId

        // Every replaced booking the rule may delete, with its tombstone (`bookingReplaceWrites`). Rows the rule will
        // skip (created offline) are left out of the plan; the rule still sees them in `queuedReplaced`.
        let sendable = payload.replaced.filter { !$0.createdOffline }
        var plan: RulebookBookingReplacePlan?
        if !sendable.isEmpty {
            plan = CanonicalBusinessEngine.bookingReplaceWrites(
                organizationId: orgId,
                bookingCollection: collection,
                bookingId: newDocumentId,
                replaced: sendable.map { RulebookBookingReplaceRef(collection: $0.collection, bookingId: $0.documentId) },
                deletedBy: uid
            )
            // Review of #293: no plan (the script did not answer or refused the ids) is not a refusal — nothing is written
            // and the item stays queued (Retry / Discard after the attempt limit).
            guard plan != nil else { return .unanswered }
        }
        let bookingPath = plan?.bookingPath ?? "organizations/\(orgId)/\(collection)/\(newDocumentId)"
        let rows: [OfflineReplaceRow] = (plan?.deletes ?? []).map { row in
            var tombstone = row.tombstone
            tombstone["deletedAt"] = FieldValue.serverTimestamp()
            return OfflineReplaceRow(
                collection: row.collection,
                bookingId: row.bookingId,
                ref: db.document(row.path),
                tombstoneRef: db.document(row.tombstonePath),
                tombstone: RulebookJSONBox(object: tombstone)
            )
        }

        // The zone the queued fingerprints were taken in (the queued item's own company, as for an offline delete).
        // When another company's document cannot be read the item waits (never compared in the wrong zone).
        let openOrgId = normalizedOrganizationId(currentOrganization?.firestoreDocumentId ?? "")
        let sameOrganization = !openOrgId.isEmpty && openOrgId == orgId
        var entryCountryCode: String?? = .none
        if !sameOrganization {
            // Owner 24 Nov (choice 12 tightened, `offlineReplaceOrganizationReadDecision`): wait only on a network or
            // timeout failure; access lost or the company gone → refused for permission at once.
            let snapshot: DocumentSnapshot
            do {
                snapshot = try await db.collection("organizations").document(orgId).getDocument(source: .server)
            } catch {
                if CanonicalBusinessEngine.offlineReplaceOrganizationReadDecision(
                    code: BookingWritePatch.firestoreErrorCode(error), exists: nil
                ) == "refusePermission" {
                    return Self.offlineReplaceOrganizationRefused
                }
                throw error
            }
            guard snapshot.exists else {
                if CanonicalBusinessEngine.offlineReplaceOrganizationReadDecision(code: nil, exists: false) == "refusePermission" {
                    return Self.offlineReplaceOrganizationRefused
                }
                throw NSError(domain: "FirebaseBackend", code: 503, userInfo: [NSLocalizedDescriptionKey: "Waiting for the company's settings."])
            }
            entryCountryCode = .some(snapshot.data()?["countryCode"] as? String)
        }
        guard let timeZone = Self.offlineDeleteTimeZone(
            sameOrganization: sameOrganization,
            openTimeZone: OrganizationRulebookContext.timeZoneIdentifier,
            entryCountryCode: entryCountryCode
        ) else {
            throw NSError(domain: "FirebaseBackend", code: 503, userInfo: [NSLocalizedDescriptionKey: "Waiting for the company's settings."])
        }

        // `canDeleteBooking` per replaced booking, judged on the live copy (nil: the rules decide). Read once before
        // the transaction (the job list lives on the main actor), then passed in.
        var mayDelete: [String: Bool] = [:]
        for row in rows {
            let live = try await row.ref.getDocument(source: .server)
            if let data = live.data(),
               let allowed = Self.offlineDeleteAllowed(collection: row.collection, data: data, sameOrganization: sameOrganization) {
                mayDelete[Self.replaceKey(row.collection, row.bookingId)] = allowed
            }
        }

        let create = RulebookJSONBox(object: WriteMetadata.stamped(data, userId: uid))
        let queued = payload.replaced.map {
            RulebookQueuedReplaceTarget(
                collection: $0.collection,
                bookingId: $0.documentId,
                fingerprint: $0.fingerprint,
                createdOffline: $0.createdOffline
            )
        }
        let result = try await Self.runOfflineReplaceTransaction(
            db: db,
            createRef: db.document(bookingPath),
            newTombstoneRef: db.document(newTombstonePath),
            create: create,
            rows: rows,
            queued: queued,
            mayDelete: mayDelete,
            collection: collection,
            newDocumentId: newDocumentId,
            timeZone: timeZone
        )
        NSLog("BOOKING_REPLACE_REPLAY id=%@ decision=%@", newDocumentId, result.decision)
        return result
    }

    /// The replay transaction: every read first (the new booking and its tombstone, each replaced booking and its
    /// tombstone), the rule asked again, then — only for `apply` / `createOnly` — the create and the deletes the rule
    /// lists, each with its tombstone. `nonisolated` so the block never runs on the main actor.
    nonisolated private static func runOfflineReplaceTransaction(
        db: Firestore,
        createRef: DocumentReference,
        newTombstoneRef: DocumentReference,
        create: RulebookJSONBox,
        rows: [OfflineReplaceRow],
        queued: [RulebookQueuedReplaceTarget],
        mayDelete: [String: Bool],
        collection: String,
        newDocumentId: String,
        timeZone: String
    ) async throws -> RulebookOfflineReplaceResult {
        let box = OfflineReplaceResultBox()
        _ = try await db.runTransaction { transaction, errorPointer -> Any? in
            var reads: [RulebookOfflineReplaceLive] = []
            let newSnapshot: DocumentSnapshot
            let newTombstone: DocumentSnapshot
            do {
                newSnapshot = try transaction.getDocument(createRef)
                newTombstone = try transaction.getDocument(newTombstoneRef)
                for row in rows {
                    let live = try transaction.getDocument(row.ref)
                    let tombstone = try transaction.getDocument(row.tombstoneRef)
                    reads.append(RulebookOfflineReplaceLive(
                        collection: row.collection,
                        bookingId: row.bookingId,
                        live: live.exists ? live.data() : nil,
                        tombstoned: tombstone.exists,
                        mayDelete: mayDelete[FirebaseBackend.replaceKey(row.collection, row.bookingId)]
                    ))
                }
            } catch {
                errorPointer?.pointee = error as NSError
                return nil
            }
            let result = CanonicalBusinessEngine.offlineReplaceReplayDecision(
                bookingCollection: collection,
                bookingId: newDocumentId,
                queuedReplaced: queued,
                newBookingDeleted: false,
                newBookingExists: newSnapshot.exists,
                newBookingTombstoned: newTombstone.exists,
                replaced: reads,
                timeZone: timeZone
            )
            box.value = result
            guard result.decision == "apply" || result.decision == "createOnly" else { return nil }
            let deleting = Set(result.deletes.map { FirebaseBackend.replaceKey($0.collection, $0.bookingId) })
            // A plain create (never a merge onto an existing document, RULEBOOK 1.20.2).
            transaction.setData(create.object, forDocument: createRef)
            for row in rows where deleting.contains(FirebaseBackend.replaceKey(row.collection, row.bookingId)) {
                transaction.deleteDocument(row.ref)
                transaction.setData(row.tombstone.object, forDocument: row.tombstoneRef)
            }
            return nil
        }
        return box.value ?? .unanswered
    }

    /// A queued Replace for a company this person can no longer read (or that is gone): refused for permission.
    nonisolated static var offlineReplaceOrganizationRefused: RulebookOfflineReplaceResult {
        RulebookOfflineReplaceResult(
            decision: "refusePermission", deletes: [], message: CanonicalBusinessEngine.offlineReplaceRefusedMessage
        )
    }

    /// RULEBOOK 1.86.0 "Not synced": the booking as the server has it now, read after a refusal (best effort). `read`
    /// false when it could not be read; `data` nil with `read` true when it is gone (missing or tombstoned).
    func offlineSyncLiveBooking(collection: String, documentId: String, organizationId: String) async -> (read: Bool, data: [String: Any]?) {
        let orgId = normalizedOrganizationId(organizationId)
        guard !orgId.isEmpty, !documentId.isEmpty else { return (false, nil) }
        let ref = db.collection("organizations").document(orgId).collection(collection).document(documentId)
        guard let snapshot = try? await Self.boundedServerRead(ref) else { return (false, nil) }
        return (true, snapshot.exists ? snapshot.data() : nil)
    }

    /// RULEBOOK 1.198.0 §2: the company a refused queued booking belongs to, as the server has it now. `member`: false when
    /// this person may not open it any more or it is gone (`offlineReplaceOrganizationReadDecision`), nil when it could not
    /// be read. `timeZone` is that company's own (this phone's copy when the server no longer gives it), nil when unknown.
    func offlineSyncCompany(organizationId: String) async -> (member: Bool?, timeZone: String?) {
        let orgId = normalizedOrganizationId(organizationId)
        guard !orgId.isEmpty else { return (nil, nil) }
        let ref = db.collection("organizations").document(orgId)
        var member: Bool?
        var data: [String: Any]?
        do {
            let snapshot = try await Self.boundedServerRead(ref)
            member = snapshot.exists
            data = snapshot.data()
        } catch {
            if CanonicalBusinessEngine.offlineReplaceOrganizationReadDecision(
                code: BookingWritePatch.firestoreErrorCode(error), exists: nil
            ) == "refusePermission" { member = false }
        }
        if data == nil { data = (try? await ref.getDocument(source: .cache))?.data() }
        let zone = Self.offlineDeleteTimeZone(
            sameOrganization: normalizedOrganizationId(currentOrganization?.firestoreDocumentId ?? "") == orgId,
            openTimeZone: OrganizationRulebookContext.timeZoneIdentifier,
            entryCountryCode: data.map { $0["countryCode"] as? String }
        )
        return (member, zone)
    }

    /// RULEBOOK 1.198.0 §2: whether the booking was made and then removed elsewhere (`deletedBookings/{id}`), nil when
    /// that could not be read.
    func offlineSyncBookingTombstoned(bookingId: String, organizationId: String) async -> Bool? {
        guard let path = CanonicalBusinessEngine.bookingTombstonePath(
            organizationId: normalizedOrganizationId(organizationId), bookingId: bookingId
        ) else { return nil }
        return (try? await Self.boundedServerRead(db.document(path)))?.exists
    }

    /// RULEBOOK 1.198.0 §2: the label of a job in the booking's own company ("J-1042 · Station Road"): from the jobs on
    /// screen when that company is open, else from the job itself. "Deleted job" only when the server says it is not
    /// there; nil when it could not be read.
    func offlineSyncJobLabel(jobId: String?, organizationId: String) async -> String? {
        let id = (jobId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let orgId = normalizedOrganizationId(organizationId)
        guard !id.isEmpty, !orgId.isEmpty else { return nil }
        if normalizedOrganizationId(currentOrganization?.firestoreDocumentId ?? "") == orgId,
           let known = OfflineSyncSummary.jobLabelsById[id.lowercased()] { return known }
        var everyAnswerCame = true
        for collection in ["projects", "smallWorks"] {
            let ref = db.collection("organizations").document(orgId).collection(collection).document(id)
            var snapshot = try? await Self.boundedServerRead(ref)
            if snapshot == nil {
                everyAnswerCame = false
                snapshot = try? await ref.getDocument(source: .cache)
            }
            if let data = snapshot?.data() {
                return OfflineSyncSummary.jobLabel(number: data["jobNumber"] as? String, name: data["siteName"] as? String)
            }
        }
        return everyAnswerCame ? "Deleted job" : nil
    }

    nonisolated static func replaceKey(_ collection: String, _ bookingId: String) -> String {
        "\(collection)/\(bookingId.lowercased())"
    }

    /// One replaced booking for the replay transaction.
    nonisolated struct OfflineReplaceRow: @unchecked Sendable {
        let collection: String
        let bookingId: String
        let ref: DocumentReference
        let tombstoneRef: DocumentReference
        let tombstone: RulebookJSONBox
    }

    nonisolated final class OfflineReplaceResultBox: @unchecked Sendable {
        var value: RulebookOfflineReplaceResult?
    }
}
