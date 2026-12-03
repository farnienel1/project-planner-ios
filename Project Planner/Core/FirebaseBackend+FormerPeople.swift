//
//  FirebaseBackend+FormerPeople.swift
//  Project Planner
//
//  RULEBOOK 1.59.0 §11 "Former people on old bookings": the reads and writes around the former-person record, the iOS
//  counterpart of web `lib/people/formerPeople.ts` `formerPersonNeededFor` and `lib/stores/operativeStore.ts`
//  `deleteOperative`. The record's shape and when one is needed are the packed script's
//  (`Rulebook+FormerPeopleWrites.swift`). The record is an optional write: when the security rules refuse it (older rules,
//  or an Operatives manager deleting a list row — only admins write a row's record) the delete runs on its own and the
//  deleter is told (`FORMER_PERSON_RECORD_SKIPPED_MESSAGE`).
//

import Foundation
import FirebaseAuth
@preconcurrency import FirebaseFirestore

extension FirebaseBackend {
    /// 1 when any document of `collection` has `field` in `values` (every spelling, 30 per query), 0 when none, nil when a
    /// read was refused or failed (`formerPersonRecordNeeded` reads nil as "may have records").
    private func formerAnyUnder(organizationId: String, collection: String, field: String, values: [String]) async -> Int? {
        let spellings = PersonRosterRows.idSpellings(values)
        guard !spellings.isEmpty else { return 0 }
        do {
            for start in stride(from: 0, to: spellings.count, by: 30) {
                let chunk = Array(spellings[start..<min(start + 30, spellings.count)])
                let snap = try await db.collection("organizations").document(organizationId).collection(collection)
                    .whereField(field, in: chunk).limit(to: 1).getDocuments(source: .server)
                if !snap.documents.isEmpty { return 1 }
            }
            return 0
        } catch {
            return nil
        }
    }

    /// Web `formerPersonNeededFor`: `bookings` / `managerSiteBookings` are what the delete already loaded (nil = could not
    /// read); leave (by `userId` — ids and emails — and by `operativeId`), pay history and timesheets are `limit(1)`
    /// queries under the person's ids. The decision is the rulebook's `formerPersonRecordNeeded`.
    func formerPersonNeeded(
        organizationId: String,
        ids: [String],
        bookings: Int?,
        managerSiteBookings: Int?,
        emails: [String] = []
    ) async -> Bool {
        if bookings != 0 || managerSiteBookings != 0 { return true }
        let leaveUserIds = ids + emails.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        async let leaveByUser = formerAnyUnder(organizationId: organizationId, collection: "holidayBookings", field: "userId", values: leaveUserIds)
        async let leaveByOperative = formerAnyUnder(organizationId: organizationId, collection: "holidayBookings", field: "operativeId", values: ids)
        async let payHistory = formerAnyUnder(organizationId: organizationId, collection: "operativeDayRateHistory", field: "userId", values: ids)
        async let timesheets = formerAnyUnder(organizationId: organizationId, collection: "settings", field: "userId", values: ids)
        let (byUser, byOperative, pay, sheets) = await (leaveByUser, leaveByOperative, payHistory, timesheets)
        let leave: Int? = (byUser ?? 0) > 0 || (byOperative ?? 0) > 0 ? 1 : (byUser == nil || byOperative == nil ? nil : 0)
        return CanonicalBusinessEngine.formerPersonRecordNeeded(counts: [
            "bookings": 0,
            "managerSiteBookings": 0,
            "leaveRecords": leave,
            "payHistoryRows": pay,
            "timesheets": sheets,
        ])
    }

    /// Deletes one `operatives` / `managers` row, keeping a former-person record when the row has records (web
    /// `operativeStore.deleteOperative`): the row's delete and its record in one batch (the rules accept the record only
    /// there); when the rules refuse the record, the row is deleted on its own. Returns true when a record was needed but
    /// could not be kept (the caller tells the deleter `formerPersonRecordSkippedMessage`).
    @discardableResult
    func deleteRosterRowKeepingFormerPerson(collection: String, documentId: String, organizationId: String) async throws -> Bool {
        let rowRef = db.collection("organizations").document(organizationId).collection(collection).document(documentId)
        // A failed read stops the delete (web `getDoc`): a record is never built from nothing.
        let rowData = try await rowRef.getDocument(source: .server).data() ?? [:]
        let bookingCollection = collection == "managers" ? "managerSiteBookings" : "bookings"
        let bookingField = collection == "managers" ? "userId" : "operativeId"
        let bookingsLeft = await formerAnyUnder(organizationId: organizationId, collection: bookingCollection, field: bookingField, values: [documentId])
        let keep = await formerPersonNeeded(
            organizationId: organizationId,
            ids: [documentId],
            bookings: collection == "managers" ? 0 : bookingsLeft,
            managerSiteBookings: collection == "managers" ? bookingsLeft : 0
        )
        let deletedBy = Auth.auth().currentUser?.uid ?? ""
        let record = keep
            ? CanonicalBusinessEngine.formerPersonRecordFields(
                person: CanonicalBusinessEngine.formerPersonRowSource(id: documentId, data: rowData),
                deletedBy: deletedBy
            )
            : nil
        guard let record, var fields = record["fields"] as? [String: Any] else {
            try await rowRef.delete()
            // A record that was due but could not be built (no deleter, an unusable id, the script not answering) is
            // not kept — the deleter is told, never silently left with "Unknown person".
            return keep
        }
        for field in record["serverTimestampFields"] as? [String] ?? ["deletedAt"] { fields[field] = FieldValue.serverTimestamp() }
        let batch = db.batch()
        batch.deleteDocument(rowRef)
        batch.setData(
            fields,
            forDocument: db.collection("organizations").document(organizationId)
                .collection(CanonicalBusinessEngine.deletedPeopleCollection).document(documentId)
        )
        do {
            try await batch.commit()
            return false
        } catch {
            guard Self.isPermissionDenied(error) else { throw error }
            // The same plan as the person delete: drop the optional record, still delete the row
            // (`UserStore.userDeleteRetryWithoutOptional`).
            print("🔥🔥🔥 DEBUG: ⚠️ former-person record skipped: \(error.localizedDescription)")
            try await rowRef.delete()
            return true
        }
    }
}
