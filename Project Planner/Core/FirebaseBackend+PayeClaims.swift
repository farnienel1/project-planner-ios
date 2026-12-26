//
//  FirebaseBackend+PayeClaims.swift
//  Project Planner
//
//  RULEBOOK 1.30.0 §26: PAYE price work, expenses, their saved report copies and personal site audits — reads and writes,
//  the iOS counterpart of web `lib/payeClaims/payeClaimsData.ts`. Every rule is in the packed script
//  (`Rulebook+PayeClaims.swift`): documents are read through the rulebook readers, writes are the rulebook's write fields
//  plus `createdAt` / `generatedAt` and the write metadata, and Storage paths are the rulebook's
//  (`payeClaimEvidencePath`, `personalSiteAuditImagePath`). Online only, except a new personal site audit, which waits on
//  the phone when there is no signal (`SiteAuditOfflineStore`).
//

import Foundation
import FirebaseAuth
@preconcurrency import FirebaseFirestore
import FirebaseStorage

/// Why a claim or audit save was refused before any write (the rulebook's message).
nonisolated struct PayeClaimRefused: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Rows of several `userId ==` listeners merged in id order (plumbing only, no rule): the latest rows per id.
@MainActor
final class PayeClaimListenerMerge<Row> {
    /// The ids, empty ones dropped and each listed once (as web's `Array.from(new Set(ids.filter(Boolean)))`), then any
    /// extra query keys (`add`).
    private(set) var ids: [String]
    private var byId: [String: [Row]] = [:]

    init(ids: [String]) {
        var seen = Set<String>()
        self.ids = ids.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    func set(_ id: String, _ rows: [Row]) { byId[id] = rows }

    /// One more query key (1.33.0: the `personUserId ==` query), merged after the ids.
    func add(_ key: String) {
        if !ids.contains(key) { ids.append(key) }
    }

    func rows() -> [Row] { ids.flatMap { byId[$0] ?? [] } }

    func rows(uniqueBy key: (Row) -> String) -> [Row] {
        var seen = Set<String>()
        return rows().filter { seen.insert(key($0)).inserted }
    }
}

extension FirebaseBackend {
    private func payeClaimsOrganizationRef() throws -> DocumentReference {
        guard let orgId = currentOrganization?.firestoreDocumentId, !orgId.isEmpty else {
            throw PayeClaimRefused(message: "No organisation is open.")
        }
        return db.collection("organizations").document(orgId)
    }

    /// The open organisation's document id (the Storage and Firestore path segment), or nil.
    var payeClaimsOrganizationId: String? {
        guard let orgId = currentOrganization?.firestoreDocumentId, !orgId.isEmpty else { return nil }
        return orgId
    }

    /// The signed-in Auth uid: the only person who may write their own claims and audits.
    var payeClaimsUid: String? { Auth.auth().currentUser?.uid }

    // MARK: Price work and expenses (LIVE_COLLECTIONS: listen while the screen is open)

    /// Live items of one person (`userId ==`, the query the read rules allow the person, their line managers and admins),
    /// read through `parsePriceWorkDocument` / `parseExpenseDocument` with the item owner's evidence filter.
    func listenPayeClaims(
        userId: String,
        kind: PayeClaimKind,
        onChange: @escaping ([PayeClaimItem]) -> Void,
        onError: @escaping (Error) -> Void
    ) -> ListenerRegistration? {
        guard let org = try? payeClaimsOrganizationRef() else { return nil }
        let orgId = org.documentID
        let collection = kind.collection
        return org.collection(collection).whereField("userId", isEqualTo: userId).addSnapshotListener { snapshot, error in
            if let error {
                Task { @MainActor in onError(error) }
                return
            }
            // RULEBOOK 1.190.0 §1: the screen adds these up and reports them, so one whose day is on no calendar is said,
            // never left out.
            let unread = FigureDates.unread(collection, (snapshot?.documents ?? []).map { $0.data() })
            guard unread.isEmpty else {
                Task { @MainActor in onError(FigureDates.unreadError(unread)) }
                return
            }
            let rows = (snapshot?.documents ?? []).compactMap { doc in
                CanonicalBusinessEngine.parsePayeClaimDocument(kind: kind, docId: doc.documentID, data: doc.data(), organizationId: orgId)
            }
            Task { @MainActor in onChange(rows) }
        }
    }

    /// RULEBOOK 1.32.0 (`overtimePersonIds`): live items of one person under every id they go by, one `userId ==` query
    /// per id, merged in id order (web `listenPersonPayeClaims`). The first id is the person's users id and its error is
    /// reported; a refused read under another id is left out silently. 1.33.0: plus the items stamped with the person's
    /// current users id (`personUserId ==` the first id, written on create and by the backfill) — the query the read
    /// rules allow the line manager for an item filed under another of the person's ids.
    func listenPersonPayeClaims(
        userIds: [String],
        kind: PayeClaimKind,
        onChange: @escaping ([PayeClaimItem]) -> Void,
        onError: @escaping (Error) -> Void
    ) -> [ListenerRegistration] {
        let merge = PayeClaimListenerMerge<PayeClaimItem>(ids: userIds)
        var registrations: [ListenerRegistration] = []
        for (index, id) in merge.ids.enumerated() {
            let registration = listenPayeClaims(
                userId: id,
                kind: kind,
                onChange: { rows in
                    merge.set(id, rows)
                    onChange(merge.rows(uniqueBy: \.id))
                },
                onError: { error in
                    if index == 0 || FigureDates.isUnreadError(error) {
                        onError(error)
                    } else {
                        merge.set(id, [])
                        onChange(merge.rows(uniqueBy: \.id))
                    }
                }
            )
            if let registration { registrations.append(registration) }
        }
        // On the person's own screen the `personUserId ==` query is not needed (their `userId ==` queries cover it)
        // and the read rules refuse it, so it is added only when the viewer is someone else.
        if let personUserId = merge.ids.first, personUserId != payeClaimsUid, let org = try? payeClaimsOrganizationRef() {
            let key = "personUserId:\(personUserId)"
            merge.add(key)
            let orgId = org.documentID
            let collection = kind.collection
            registrations.append(
                org.collection(collection).whereField("personUserId", isEqualTo: personUserId).addSnapshotListener { snapshot, error in
                    let unread = FigureDates.unread(collection, (snapshot?.documents ?? []).map { $0.data() })
                    guard unread.isEmpty else {
                        Task { @MainActor in onError(FigureDates.unreadError(unread)) }
                        return
                    }
                    let rows: [PayeClaimItem] = error != nil ? [] : (snapshot?.documents ?? []).compactMap { doc in
                        CanonicalBusinessEngine.parsePayeClaimDocument(kind: kind, docId: doc.documentID, data: doc.data(), organizationId: orgId)
                    }
                    Task { @MainActor in
                        merge.set(key, rows)
                        onChange(merge.rows(uniqueBy: \.id))
                    }
                }
            )
        }
        return registrations
    }

    /// RULEBOOK 1.32.0 §26 (LIVE_COLLECTIONS `payeClaimReviews`: listen while the screen is open): live reviews of one
    /// person's price work and expenses under every id they go by, read through `parsePayeClaimReviewDocument`
    /// (web `listenPayeClaimReviews`). A refused read under an id is left out. 1.33.0: plus the reviews carrying
    /// `personUserId ==` the person's users id (an item filed under another of their ids), deduplicated by id.
    func listenPayeClaimReviews(
        userIds: [String],
        onChange: @escaping ([PayeClaimReviewRecord]) -> Void
    ) -> [ListenerRegistration] {
        guard let org = try? payeClaimsOrganizationRef() else { return [] }
        let merge = PayeClaimListenerMerge<PayeClaimReviewRecord>(ids: userIds)
        let collection = CanonicalBusinessEngine.payeClaimReviewsCollection
        var queries: [(key: String, field: String, value: String)] = merge.ids.map { ($0, "userId", $0) }
        // Not on the person's own screen: the read rules refuse the `personUserId ==` query for the person themself.
        if let personUserId = merge.ids.first, personUserId != payeClaimsUid {
            let key = "personUserId:\(personUserId)"
            merge.add(key)
            queries.append((key, "personUserId", personUserId))
        }
        return queries.map { query in
            org.collection(collection).whereField(query.field, isEqualTo: query.value).addSnapshotListener { snapshot, error in
                let rows: [PayeClaimReviewRecord] = error != nil ? [] : (snapshot?.documents ?? []).compactMap { doc in
                    CanonicalBusinessEngine.parsePayeClaimReviewDocument(docId: doc.documentID, data: doc.data())
                }
                Task { @MainActor in
                    merge.set(query.key, rows)
                    onChange(merge.rows(uniqueBy: \.id))
                }
            }
        }
    }

    /// RULEBOOK 1.32.0 §26 Approve: every review of `payeClaimReviewWrites` in one batch, each with `reviewedAt` (server
    /// time) and the write metadata (web `savePayeClaimReviews`). Nothing is written when there are no writes.
    func savePayeClaimReviews(_ writes: [PayeClaimReviewWrite]) async throws {
        guard !writes.isEmpty else { return }
        let org = try payeClaimsOrganizationRef()
        guard let uid = payeClaimsUid else { throw PayeClaimRefused(message: "You must be signed in.") }
        let collection = CanonicalBusinessEngine.payeClaimReviewsCollection
        let batch = db.batch()
        for write in writes {
            var fields = write.fields
            fields["reviewedAt"] = FieldValue.serverTimestamp()
            batch.setData(WriteMetadata.stamped(fields, userId: uid), forDocument: org.collection(collection).document(write.docId))
        }
        try await batch.commit()
    }

    /// Saved report copies of one person (`parsePayeClaimReportDocument`). `listen: false`: read on open.
    func loadPayeClaimReports(userId: String) async throws -> [PayeClaimReportRecord] {
        let org = try payeClaimsOrganizationRef()
        let collection = CanonicalBusinessEngine.payeClaimText("PAYE_CLAIM_REPORTS_COLLECTION", fallback: "payeClaimReports")
        let snapshot = try await org.collection(collection).whereField("userId", isEqualTo: userId).getDocuments()
        return snapshot.documents.compactMap { doc in
            CanonicalBusinessEngine.parsePayeClaimReportDocument(docId: doc.documentID, data: doc.data())
        }
    }

    /// Uploads one evidence file into the signed-in person's claim folder (`payeClaimEvidencePath`) and returns its entry.
    /// Images are uploaded as JPEG and PDFs as PDF; the Storage rules refuse anything else (and SVG).
    func uploadPayeClaimEvidence(
        data: Data,
        name: String,
        contentType: String,
        kind: String,
        auditId: String? = nil
    ) async throws -> PayeClaimEvidence {
        guard let orgId = payeClaimsOrganizationId, let uid = payeClaimsUid else {
            throw PayeClaimRefused(message: "You must be signed in to upload evidence.")
        }
        let unixMs = StorageUploadPolicy.unixMillisecondsNow()
        func evidencePath(_ fileExtension: String) throws -> String {
            guard let path = CanonicalBusinessEngine.payeClaimEvidencePath(
                organizationId: orgId,
                userId: uid,
                unixMs: unixMs,
                fileExtension: fileExtension
            ) else {
                throw PayeClaimRefused(message: "You must be signed in to upload evidence.")
            }
            return path
        }
        // RULEBOOK 1.50.0 §24 (review of #235): the type is the one `uploadAllowed` reads from the bytes, never the
        // type the caller claimed; the object's extension and the stored entry follow it.
        let detected = try StorageUploadPolicy.checkedUploadContentType(
            storagePath: try evidencePath(Self.payeClaimFileExtension(for: contentType)), data: data, declaredContentType: contentType
        )
        let path = try evidencePath(Self.payeClaimFileExtension(for: detected))
        try await putPayeClaimData(data, path: path, contentType: detected)
        return PayeClaimEvidence(path: path, name: name, kind: kind, contentType: detected, auditId: auditId)
    }

    /// The object extension for a detected content type.
    static func payeClaimFileExtension(for contentType: String) -> String {
        switch contentType.lowercased() {
        case "application/pdf": return "pdf"
        case "image/png": return "png"
        case "image/heic": return "heic"
        case "image/heif": return "heif"
        case "image/webp": return "webp"
        default: return "jpg"
        }
    }

    private func putPayeClaimData(_ data: Data, path: String, contentType: String) async throws {
        let storageRef = storage.reference().child(path)
        let metadata = StorageMetadata()
        // RULEBOOK 1.50.0 §24: the one check before every upload (`uploadAllowed`), with the detected type.
        metadata.contentType = try StorageUploadPolicy.checkedUploadContentType(
            storagePath: path, data: data, declaredContentType: contentType
        )
        // Owner bug 17 Nov (a site audit stuck on "Uploading photo 1 of 6"): the Storage SDK retries a dropped
        // connection silently for up to 10 minutes. The variation-evidence watch cancels the task after
        // `siteAuditUploadStallSeconds` WITHOUT PROGRESS only — no total limit (review of #262: a slow but moving
        // 10 MB claim file must never be cut off) — so the screen shows a real error and the person can try again.
        let watch = VariationUploadWatch()
        let _ = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<StorageMetadata, Error>) in
            let task = storageRef.putData(data, metadata: metadata) { metadata, error in
                guard watch.finish() else { return }
                if watch.timedOut {
                    continuation.resume(throwing: PayeClaimRefused(
                        message: "A photo upload stopped and was cancelled. Check your connection and try again."
                    ))
                } else if let error {
                    continuation.resume(throwing: error)
                } else if let metadata {
                    continuation.resume(returning: metadata)
                } else {
                    continuation.resume(throwing: NSError(domain: "StorageReference", code: -1, userInfo: [NSLocalizedDescriptionKey: "Unknown error"]))
                }
            }
            task.observe(.progress) { _ in watch.touch() }
            Task {
                while !watch.isFinished {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    if watch.shouldGiveUp(
                        stallSeconds: FirebaseBackend.siteAuditUploadStallSeconds,
                        totalSeconds: .infinity
                    ) {
                        task.cancel()
                        break
                    }
                }
            }
        }
    }

    /// Add Price Work: refused with the rulebook message (`priceWorkValidationError`), else created with
    /// `priceWorkWriteFields`. `person` / `roster` are the approver rows (`PayeClaimPeople`).
    func addPriceWork(draft: [String: Any], person: [String: Any], roster: [[String: Any]]) async throws -> String {
        let org = try payeClaimsOrganizationRef()
        guard let uid = payeClaimsUid else { throw PayeClaimRefused(message: "You must be signed in.") }
        if let message = CanonicalBusinessEngine.priceWorkValidationError(draft: draft, person: person, roster: roster, organizationId: org.documentID) {
            throw PayeClaimRefused(message: message)
        }
        guard var fields = CanonicalBusinessEngine.priceWorkWriteFields(
            userId: uid,
            draft: draft,
            person: person,
            roster: roster,
            currency: OrganizationRulebookContext.currencyCode,
            organizationId: org.documentID
        ) else { throw PayeClaimRefused(message: "This price work cannot be added.") }
        fields["createdAt"] = FieldValue.serverTimestamp()
        let ref = org.collection(PayeClaimKind.priceWork.collection).document()
        try await ref.setData(WriteMetadata.stamped(fields, userId: uid))
        return ref.documentID
    }

    /// Add Expense: needs at least one piece of evidence (`expenseValidationError`), created with `expenseWriteFields`.
    func addExpense(draft: [String: Any]) async throws -> String {
        let org = try payeClaimsOrganizationRef()
        guard let uid = payeClaimsUid else { throw PayeClaimRefused(message: "You must be signed in.") }
        if let message = CanonicalBusinessEngine.expenseValidationError(draft: draft, organizationId: org.documentID, userId: uid) {
            throw PayeClaimRefused(message: message)
        }
        guard var fields = CanonicalBusinessEngine.expenseWriteFields(
            userId: uid,
            draft: draft,
            currency: OrganizationRulebookContext.currencyCode,
            organizationId: org.documentID
        ) else { throw PayeClaimRefused(message: "This expense cannot be added.") }
        fields["createdAt"] = FieldValue.serverTimestamp()
        let ref = org.collection(PayeClaimKind.expense.collection).document()
        try await ref.setData(WriteMetadata.stamped(fields, userId: uid))
        return ref.documentID
    }

    /// Deletes the person's own just-uploaded claim files that `payeClaimEvidenceToDelete` allows (inside the §24 undo
    /// window); every other file is kept. A refused or failed delete keeps the file (§24).
    func discardPayeClaimEvidence(_ evidence: [PayeClaimEvidence]) async {
        guard let orgId = payeClaimsOrganizationId, let uid = payeClaimsUid, !evidence.isEmpty else { return }
        let paths = CanonicalBusinessEngine.payeClaimEvidenceToDelete(evidence, organizationId: orgId, viewerUserId: uid)
        for path in paths {
            do {
                try await storage.reference().child(path).delete()
            } catch {
                logAndReportError("⚠️ [PayeClaims] evidence kept, delete refused or failed for \(path): \(error.localizedDescription)")
            }
        }
    }

    /// The person removes one of their own items (`canWritePayeClaim`); evidence uploaded within the undo window goes too.
    func removePayeClaim(_ item: PayeClaimItem) async throws {
        let org = try payeClaimsOrganizationRef()
        guard let uid = payeClaimsUid, CanonicalBusinessEngine.canWritePayeClaim(viewerId: uid, itemUserId: item.userId),
              let kind = PayeClaimKind(rawValue: item.kind) else {
            throw PayeClaimRefused(message: "Only the person can remove their own items.")
        }
        try await org.collection(kind.collection).document(item.id).delete()
        await discardPayeClaimEvidence(item.evidence)
    }

    /// RULEBOOK 1.45.0 §26: Save changes on the person's own item (`canEditPayeClaim`). The draft is checked as a new
    /// item; only the changed fields are written (`priceWorkUpdateWriteFields` / `expenseUpdateWriteFields`, a partial
    /// `updateData` with write metadata). Evidence the edit removed is deleted only inside the §24 undo window
    /// (`claimEvidenceRemoved` → `payeClaimEvidenceToDelete`); every other file is kept for recovery.
    func updatePayeClaim(
        _ item: PayeClaimItem,
        draft: [String: Any],
        newEvidence: [PayeClaimEvidence],
        person: [String: Any],
        roster: [[String: Any]]
    ) async throws {
        let org = try payeClaimsOrganizationRef()
        guard let uid = payeClaimsUid, CanonicalBusinessEngine.canEditPayeClaim(viewerId: uid, item: item),
              let kind = PayeClaimKind(rawValue: item.kind) else {
            throw PayeClaimRefused(message: "Only the person can change their own items.")
        }
        let refusal: String?
        let write: PayeClaimUpdateWrite?
        if kind == .priceWork {
            refusal = CanonicalBusinessEngine.priceWorkValidationError(draft: draft, person: person, roster: roster, organizationId: org.documentID)
            write = refusal == nil ? CanonicalBusinessEngine.priceWorkUpdateWriteFields(
                item: item, userId: uid, draft: draft, person: person, roster: roster, organizationId: org.documentID
            ) : nil
        } else {
            refusal = CanonicalBusinessEngine.expenseValidationError(draft: draft, organizationId: org.documentID, userId: uid)
            write = refusal == nil ? CanonicalBusinessEngine.expenseUpdateWriteFields(
                item: item, userId: uid, draft: draft, organizationId: org.documentID
            ) : nil
        }
        if let refusal { throw PayeClaimRefused(message: refusal) }
        guard let write else { throw PayeClaimRefused(message: "This item cannot be changed.") }
        if !write.isEmpty {
            var fields = write.set
            for key in write.remove { fields[key] = FieldValue.delete() }
            try await org.collection(kind.collection).document(item.id).updateData(WriteMetadata.stamped(fields, userId: uid))
        }
        await discardPayeClaimEvidence(CanonicalBusinessEngine.claimEvidenceRemoved(item.evidence, after: newEvidence))
    }

    /// RULEBOOK 1.45.0 §8 / §24: after an owner's timesheet save, the evidence files it removed that may go
    /// (`timesheetEntryEvidenceToDelete`: the viewer's own, inside the undo window); every other file is kept.
    func discardRemovedTimesheetEvidence(before: [PayeClaimEvidence], after: [PayeClaimEvidence]) async {
        guard let orgId = payeClaimsOrganizationId, let uid = payeClaimsUid, !before.isEmpty else { return }
        let paths = CanonicalBusinessEngine.timesheetEntryEvidenceToDelete(
            before: before, after: after, organizationId: orgId, viewerUserId: uid
        )
        for path in paths {
            do {
                try await storage.reference().child(path).delete()
            } catch {
                logAndReportError("⚠️ [Timesheet] evidence kept, delete refused or failed for \(path): \(error.localizedDescription)")
            }
        }
    }

    /// Generate price work / expenses report: saves the frozen copy (`payeClaimReportSnapshot`, written once) and returns
    /// it as read back, so the PDF is built from the saved copy.
    func savePayeClaimReport(
        kind: PayeClaimKind,
        person: AppUser,
        companyName: String,
        rangeStart: String,
        rangeEnd: String,
        items: [PayeClaimItem]
    ) async throws -> PayeClaimReportRecord {
        let org = try payeClaimsOrganizationRef()
        guard let uid = payeClaimsUid else { throw PayeClaimRefused(message: "You must be signed in.") }
        let name = person.fullName.isEmpty ? person.email : person.fullName
        guard var snapshot = CanonicalBusinessEngine.payeClaimReportSnapshot(
            kind: kind,
            userId: person.id,
            userName: name,
            companyName: companyName,
            currency: OrganizationRulebookContext.currencyCode,
            rangeStart: rangeStart,
            rangeEnd: rangeEnd,
            items: items,
            generatedBy: uid
        ) else { throw PayeClaimRefused(message: CanonicalBusinessEngine.claimReportNotSavedMessage) }
        let collection = CanonicalBusinessEngine.payeClaimText("PAYE_CLAIM_REPORTS_COLLECTION", fallback: "payeClaimReports")
        var readBack = snapshot
        snapshot["generatedAt"] = FieldValue.serverTimestamp()
        // RULEBOOK 1.186.0 §1: a lost answer never makes the same report twice.
        let reportId = try await NewRecordSave.ownReport(
            org.collection(collection), snapshot: readBack,
            fields: WriteMetadata.stamped(snapshot, userId: uid), userId: person.id
        )
        readBack["generatedAt"] = Date().timeIntervalSince1970 * 1000
        guard let record = CanonicalBusinessEngine.parsePayeClaimReportDocument(docId: reportId, data: readBack) else {
            throw PayeClaimRefused(message: "The report was saved but could not be read back.")
        }
        return record
    }

    /// A self-employed person's timesheets (`settings` where `userId ==`, ids `timesheet_*`) under every id they go by
    /// (`userIds`, the first their users id: a login from before is one of the others), each read through
    /// `parseTimesheetEntries`, as `{ id, entries }` for `timesheetClaimRows` (web `loadTimesheetClaimSheets`).
    func loadTimesheetClaimSheets(userIds: [String]) async throws -> [[String: Any]] {
        let org = try payeClaimsOrganizationRef()
        let documents = try await PersonTimesheetLookup.gatherEveryId(ids: userIds) { id in
            try await org.collection("settings").whereField("userId", isEqualTo: id).getDocuments()
                .documents.map { (documentId: $0.documentID, data: $0.data()) }
        }
        let unread = FigureDates.unread("settings", documents.map { $0.data })
        guard unread.isEmpty else { throw FigureDates.unreadError(unread) }
        // RULEBOOK 1.55.0 §8: a revision copies its pay run's entries — list each pay run once, from its latest version
        // (`timesheetLatestVersion`), never the original and its revisions side by side.
        let latest = FirebaseBackend.collapseTimesheetVersions(documents, versions: .latest)
        return latest
            .compactMap { row -> (id: String, data: [String: Any])? in
                guard let id = row["__documentId"] as? String, id.hasPrefix("timesheet_") else { return nil }
                return (id, row.filter { entry in !entry.key.hasPrefix("__") })
            }
            .compactMap { doc -> [String: Any]? in
                guard let entries = CanonicalBusinessEngine.parseTimesheetEntries(
                    sheetDocumentId: doc.id,
                    sheet: doc.data,
                    organizationId: org.documentID,
                    ownerUserIds: userIds
                ) else {
                    return nil
                }
                return ["id": doc.id, "entries": entries.raw]
            }
    }

    // MARK: Payrun Snapshot (RULEBOOK 1.33.0 §7, admins; web `loadPayrunSnapshotInputs`)

    /// Every price work item, expense item and claim report of the company, read once from the server through the rulebook
    /// readers.
    func loadPayrunSnapshotClaims() async throws -> (priceWork: [PayeClaimItem], expenses: [PayeClaimItem], reports: [PayeClaimReportRecord]) {
        let org = try payeClaimsOrganizationRef()
        let orgId = org.documentID
        let reportsCollection = CanonicalBusinessEngine.payeClaimText("PAYE_CLAIM_REPORTS_COLLECTION", fallback: "payeClaimReports")
        async let priceSnap = org.collection(PayeClaimKind.priceWork.collection).getDocuments(source: .server)
        async let expenseSnap = org.collection(PayeClaimKind.expense.collection).getDocuments(source: .server)
        async let reportSnap = org.collection(reportsCollection).getDocuments(source: .server)
        let (priceDocs, expenseDocs, reportDocs) = try await (priceSnap, expenseSnap, reportSnap)
        // RULEBOOK 1.190.0 §1: an item whose day is on no calendar could be in the period or not: a read that failed.
        var unread: [UnreadDateRecord] = []
        for (kind, docs) in [(PayeClaimKind.priceWork, priceDocs), (PayeClaimKind.expense, expenseDocs)] {
            let stored = docs.documents.map { $0.data() }
            StoredDateReads.note(kind.collection, organizationId: orgId, records: stored)
            unread += FigureDates.unread(kind.collection, stored)
        }
        guard unread.isEmpty else { throw FigureDates.unreadError(unread) }
        return (
            priceDocs.documents.compactMap {
                CanonicalBusinessEngine.parsePayeClaimDocument(kind: .priceWork, docId: $0.documentID, data: $0.data(), organizationId: orgId)
            },
            expenseDocs.documents.compactMap {
                CanonicalBusinessEngine.parsePayeClaimDocument(kind: .expense, docId: $0.documentID, data: $0.data(), organizationId: orgId)
            },
            reportDocs.documents.compactMap { CanonicalBusinessEngine.parsePayeClaimReportDocument(docId: $0.documentID, data: $0.data()) }
        )
    }

    /// The stored timesheets read for the Snapshot (`readStoredTimesheets`), each through `parsePayrunSnapshotSheet` with
    /// its stored draft, so its booking change can be read (RULEBOOK 1.47.0 §8, `signedTimesheetBookingChanges` → the
    /// sheet's `bookingsChange`), as web `loadPayrunSnapshotInputs`.
    func payrunSnapshotSheets(_ documents: [StoredReportDocument]) -> [(sheet: [String: Any], draft: TimesheetDraft?)] {
        documents.compactMap { doc -> (sheet: [String: Any], draft: TimesheetDraft?)? in
            let data = FirebaseBackend.firestoreJSON(doc.data) as? [String: Any] ?? [:]
            guard let sheet = CanonicalBusinessEngine.parsePayrunSnapshotSheet(docId: doc.id, data: data) else { return nil }
            return (sheet: sheet, draft: TimesheetDraftStore.decodeFirestoreMap(doc.data))
        }
    }

    /// The bytes of a stored file (the Storage rules decide who may read it). 25 MB cap.
    func payeClaimStoredFileData(path: String) async throws -> Data {
        let storageRef = storage.reference().child(path)
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            storageRef.getData(maxSize: 25 * 1024 * 1024) { data, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let data {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(throwing: NSError(domain: "StorageReference", code: -1, userInfo: [NSLocalizedDescriptionKey: "Unknown error"]))
                }
            }
        }
    }

    // MARK: Personal site audits (owner only)

    /// Live personal site audits of the signed-in person only (`ownerUserId ==`; nobody else can read them),
    /// newest first (`personalSiteAuditsFor`).
    func listenPersonalSiteAudits(
        onChange: @escaping ([PersonalSiteAudit]) -> Void,
        onError: @escaping (Error) -> Void
    ) -> ListenerRegistration? {
        guard let org = try? payeClaimsOrganizationRef(), let uid = payeClaimsUid else { return nil }
        let collection = CanonicalBusinessEngine.payeClaimText("PERSONAL_SITE_AUDITS_COLLECTION", fallback: "personalSiteAudits")
        return org.collection(collection).whereField("ownerUserId", isEqualTo: uid).addSnapshotListener { snapshot, error in
            if let error {
                Task { @MainActor in onError(error) }
                return
            }
            let rows = (snapshot?.documents ?? []).compactMap { doc in
                CanonicalBusinessEngine.parsePersonalSiteAuditDocument(docId: doc.documentID, data: doc.data())
            }
            let sorted = CanonicalBusinessEngine.personalSiteAuditsFor(rows, viewerUserId: uid)
            Task { @MainActor in onChange(sorted) }
        }
    }

    /// Uploads one personal audit photo (JPEG) into the owner's folder (`personalSiteAuditImagePath`); returns its path.
    /// `createdAtMs` / `index`: the audit's submit time and the photo's place (`siteAuditPhotoObjectPath`, final review
    /// of #389 / #262), so no two photos of one audit ever share a name. `kept`: an audit that waited on this phone, sent
    /// only as the person who made it and to the company it was made in, whichever is open now.
    func uploadPersonalSiteAuditPhoto(
        auditId: String, jpegData: Data, createdAtMs: Int64, index: Int, kept: PendingPersonalSiteAudit? = nil
    ) async throws -> String {
        guard let orgId = kept?.organizationId ?? payeClaimsOrganizationId, let uid = payeClaimsUid,
              kept == nil || kept?.ownerUserId == uid,
              let path = CanonicalBusinessEngine.siteAuditPhotoObjectPath(
                kind: "personal",
                organizationId: orgId,
                userId: uid,
                auditId: auditId,
                createdAtMs: createdAtMs,
                index: index,
                fileExtension: "jpg"
              ) else {
            throw PayeClaimRefused(message: "You must be signed in to upload photos.")
        }
        do {
            try await putPayeClaimData(jpegData, path: path, contentType: "image/jpeg")
        } catch {
            // Refused because an earlier try already put this photo there (its name is the audit's own): it has gone.
            guard kept != nil,
                  await Self.existingDownloadURLAfterRefusal(error, storageRef: storage.reference().child(path)) != nil else { throw error }
        }
        return path
    }

    /// Deletes the owner's just-uploaded audit photos after a refused save (the uploader's §24 undo window, checked by
    /// `fileDeletePermission`). `orgId`: the company the audit was made in, whichever is open now. A refused or failed delete
    /// keeps the file.
    func discardPersonalSiteAuditPhotos(_ paths: [String], organizationId orgId: String) async {
        guard let uid = payeClaimsUid else { return }
        for path in paths {
            let permission = CanonicalBusinessEngine.fileDeletePermission(
                storagePath: path,
                organizationId: orgId,
                viewerUserId: uid,
                viewerRole: CanonicalBusinessEngine.CanonicalStaffAccountRole(isSuperAdmin: false, isAdmin: false, isManager: false, isOperativeMode: false)
            )
            guard permission.allowed else { continue }
            do {
                try await storage.reference().child(path).delete()
            } catch {
                logAndReportError("⚠️ [PersonalSiteAudits] photo kept, delete refused or failed for \(path): \(error.localizedDescription)")
            }
        }
    }

    /// Create Personal Site Audit (`personalSiteAuditWriteFields`); the document id is the one its photos were filed under.
    /// Throws `FirestoreWriteAck.TimedOut` when the signal went and the server does not answer: Firestore holds the save.
    func savePersonalSiteAudit(auditId: String, draft: [String: Any]) async throws {
        let org = try payeClaimsOrganizationRef()
        guard let uid = payeClaimsUid else { throw PayeClaimRefused(message: "You must be signed in.") }
        if let message = CanonicalBusinessEngine.personalSiteAuditValidationError(draft: draft, organizationId: org.documentID, ownerUserId: uid) {
            throw PayeClaimRefused(message: message)
        }
        guard var fields = CanonicalBusinessEngine.personalSiteAuditWriteFields(ownerUserId: uid, draft: draft, organizationId: org.documentID) else {
            throw PayeClaimRefused(message: "This audit cannot be saved.")
        }
        fields["createdAt"] = FieldValue.serverTimestamp()
        let collection = CanonicalBusinessEngine.payeClaimText("PERSONAL_SITE_AUDITS_COLLECTION", fallback: "personalSiteAudits")
        let ref = org.collection(collection).document(auditId)
        let data = WriteMetadata.stamped(fields, userId: uid)
        // No `pendingKey`: a refusal that comes later shows on the waiting audit, not as a booking that was not saved.
        try await FirestoreWriteAck.run { try await ref.setData(data) }
    }

    /// Whether an audit that waited is already saved (web `personalSiteAuditSavedOnServer`): asked with the owner's query,
    /// never a plain get, which the rules may refuse for an audit that does not exist yet. Throws when the server did not
    /// answer. A save Firestore still holds on this phone is in the answer too, and does not count as saved, except where its
    /// photos would be deleted (`countingHeldSave`): that save can still arrive.
    func personalSiteAuditSavedOnServer(_ audit: PendingPersonalSiteAudit, countingHeldSave: Bool = false) async throws -> Bool {
        let collection = CanonicalBusinessEngine.payeClaimText("PERSONAL_SITE_AUDITS_COLLECTION", fallback: "personalSiteAudits")
        let snapshot = try await db.collection("organizations").document(audit.organizationId).collection(collection)
            .whereField("ownerUserId", isEqualTo: audit.ownerUserId)
            .order(by: FieldPath.documentID())
            .start(at: [audit.id.uuidString])
            .limit(to: 1)
            .getDocuments(source: .server)
        return snapshot.documents.contains { $0.documentID == audit.id.uuidString && (countingHeldSave || !$0.metadata.hasPendingWrites) }
    }

    /// Saves a personal audit that waited on this phone, once: as the person who made it, in the company it was made in, with
    /// the time it was made. One an earlier try already saved is left as it is on the server.
    func saveKeptPersonalSiteAudit(_ audit: PendingPersonalSiteAudit) async throws {
        guard payeClaimsUid == audit.ownerUserId else {
            throw PayeClaimRefused(message: "Sign in as the person who made this audit, then retry.")
        }
        do {
            if try await personalSiteAuditSavedOnServer(audit) { return }
        } catch {
            // As web (§26): a refused check is never a failed save. No answer is: the audit waits for the next try.
            let nsError = error as NSError
            guard nsError.domain == "FIRFirestoreErrorDomain", nsError.code == 7 else { throw error }
        }
        if let message = CanonicalBusinessEngine.personalSiteAuditValidationError(
            draft: audit.draft, organizationId: audit.organizationId, ownerUserId: audit.ownerUserId
        ) {
            throw PayeClaimRefused(message: message)
        }
        guard var fields = CanonicalBusinessEngine.personalSiteAuditWriteFields(
            ownerUserId: audit.ownerUserId, draft: audit.draft, organizationId: audit.organizationId
        ) else {
            throw PayeClaimRefused(message: "This audit cannot be saved.")
        }
        fields["createdAt"] = Timestamp(date: Date(timeIntervalSince1970: Double(audit.createdAtMs) / 1000))
        let collection = CanonicalBusinessEngine.payeClaimText("PERSONAL_SITE_AUDITS_COLLECTION", fallback: "personalSiteAudits")
        let ref = db.collection("organizations").document(audit.organizationId).collection(collection)
            .document(audit.id.uuidString)
        let data = WriteMetadata.stamped(fields, userId: audit.ownerUserId)
        try await FirestoreWriteAck.run { try await ref.setData(data) }
    }

    /// Attach a personal site audit: upload its frozen PDF copy into the claim folder and return the evidence entry
    /// (`personalSiteAuditEvidence`).
    func attachPersonalSiteAuditCopy(_ audit: PersonalSiteAudit, pdfData: Data) async throws -> PayeClaimEvidence {
        let uploaded = try await uploadPayeClaimEvidence(
            data: pdfData,
            name: "audit.pdf",
            contentType: "application/pdf",
            kind: "personalSiteAudit",
            auditId: audit.id
        )
        return CanonicalBusinessEngine.personalSiteAuditEvidence(audit, path: uploaded.path) ?? uploaded
    }
}
