//
//  FirebaseBackend+ReadPlans.swift
//  Project Planner
//
//  RULEBOOK 1.10.0 §17 "Reads are enforced": Firestore rules are not filters, so an operative may not list a whole
//  job or booking collection. Every job and booking read and listener here is built from `jobQueryPlan` /
//  `bookingQueryPlan` (through `CanonicalBusinessEngine`, see `Rulebook+JobAccess.swift`): one Firestore query per
//  plan entry (plus `date >= bookingLoadStart` where the collection has it), merged by document id. 1.33.0: admins
//  and every manager (outside operative mode) read whole job and booking collections (`seesEveryJob`,
//  `readsEveryBooking`); operatives read single job documents and their own bookings (`operativeId in`, 1.183.0 also
//  their own manager site bookings, `userId in`). The
//  per-manager (`managerUserIds array-contains`), per-kind and per-job queries are gone. App plumbing only; no rule is
//  decided here.
//

import Foundation
@preconcurrency import FirebaseFirestore

/// One Firestore read a plan entry turns into: a query (with the same query without the date bound, used while
/// the composite index is still building — Firestore answers "failed precondition" then), or one document.
nonisolated struct PlannedReadSource {
    enum Kind {
        case query(Query, withoutDateBound: Query?)
        case document(DocumentReference)
    }
    let kind: Kind
    /// RULEBOOK 1.183.0 §17 (web `OrgPlanPart.optional`): the person's own manager site bookings. When the security rules
    /// refuse this query the answer is "none", and when it cannot be read just now nothing on the screen is an error: only
    /// the signature waits for its answer (`authoritative`).
    var countsAsNoneWhenRefused = false
}

/// Several listeners that together are one list: each source's latest documents, merged by document id. Until every
/// source has answered from the server the merged list counts as a cache snapshot (it may only add, never remove).
nonisolated final class PlannedSnapshotMerge<Doc>: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: [Int: (docs: [Doc], fromCache: Bool)] = [:]
    /// RULEBOOK 1.43.0 §8 (review r318): per part, whether its last snapshot (data or metadata-only) was a server answer
    /// with no pending local writes.
    private var serverAnswered: [Int: Bool] = [:]
    private let sourceCount: Int
    private let documentId: (Doc) -> String

    init(sourceCount: Int, documentId: @escaping (Doc) -> String) {
        self.sourceCount = sourceCount
        self.documentId = documentId
    }

    func update(source: Int, docs: [Doc], fromCache: Bool, pendingWrites: Bool = false) -> (docs: [Doc], fromCache: Bool) {
        lock.lock(); defer { lock.unlock() }
        latest[source] = (docs, fromCache)
        serverAnswered[source] = !fromCache && !pendingWrites
        var seen = Set<String>()
        var merged: [Doc] = []
        for index in 0..<sourceCount {
            for doc in latest[index]?.docs ?? [] where seen.insert(documentId(doc)).inserted {
                merged.append(doc)
            }
        }
        let complete = latest.count == sourceCount && !latest.values.contains { $0.fromCache }
        return (merged, !complete)
    }

    /// RULEBOOK 1.43.0 §8 (review r318): records a part's snapshot state (also a metadata-only one) and answers whether
    /// the whole plan is now a server answer: every part answered by the server with no pending local writes — a
    /// snapshot carrying this device's unconfirmed writes is not one.
    func recordAuthority(source: Int, fromCache: Bool, pendingWrites: Bool) -> Bool {
        lock.lock(); defer { lock.unlock() }
        serverAnswered[source] = !fromCache && !pendingWrites
        return authoritativeLocked
    }

    var authoritative: Bool {
        lock.lock(); defer { lock.unlock() }
        return authoritativeLocked
    }

    private var authoritativeLocked: Bool {
        serverAnswered.count == sourceCount && !serverAnswered.values.contains(false)
    }
}

/// One registration standing for several Firestore listeners (one per plan entry).
nonisolated final class CompositeListenerRegistration: NSObject, ListenerRegistration, @unchecked Sendable {
    private let lock = NSLock()
    private var parts: [Int: ListenerRegistration] = [:]
    private var removed = false

    func set(_ index: Int, _ registration: ListenerRegistration) {
        lock.lock()
        if removed {
            lock.unlock()
            registration.remove()
            return
        }
        let previous = parts[index]
        parts[index] = registration
        lock.unlock()
        previous?.remove()
    }

    /// True once `remove()` ran: a scheduled re-attach does nothing then.
    var isRemoved: Bool {
        lock.lock()
        defer { lock.unlock() }
        return removed
    }

    func remove() {
        lock.lock()
        removed = true
        let all = Array(parts.values)
        parts.removeAll()
        lock.unlock()
        all.forEach { $0.remove() }
    }
}

extension FirebaseBackend {
    /// 1.37.1 (`ProjectStore.confirmRemovedJobs`): one job document read from the server, never the device cache,
    /// through the same reader as every job (`jobs(fromDocuments:)`, `parseJobDocument`). A failed read (offline,
    /// refused) is `.unknown`, so nothing is concluded from it.
    func readJobDocumentFromServer(organizationId: String, smallWorks: Bool, documentId: String) async -> ProjectStore.ServerJobRead {
        let orgId = normalizedOrganizationId(organizationId)
        let id = documentId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !orgId.isEmpty, !id.isEmpty, !id.contains("/") else { return .unknown }
        let ref = db.collection("organizations").document(orgId)
            .collection(smallWorks ? "smallWorks" : "projects").document(documentId)
        do {
            let snapshot = try await ref.getDocument(source: .server)
            guard snapshot.exists, let data = snapshot.data() else { return .gone }
            guard let job = Self.jobs(fromDocuments: [(id: snapshot.documentID, data: data)], smallWorks: smallWorks).first else {
                return .unknown
            }
            return .exists(job)
        } catch {
            NSLog("JOB_SERVER_READ_FAILED id=%@ error=%@", documentId, error.localizedDescription)
            return .unknown
        }
    }

    // MARK: Plans → Firestore

    /// The job reads for `collection` (`projects` / `smallWorks`): `jobQueryPlan(viewer, { documentIds })`, with the
    /// job ids of an operative's own bookings, tasks, deadlines and manager site bookings
    /// (`JobAccessContext.jobDocumentIds`). Before the profile is known (or when the script did not answer) the
    /// whole collection, as before 1.10.0. `signature` names the plan (listener targets re-attach when it changes).
    func jobReadSources(organizationId orgId: String, collection: String) -> (sources: [PlannedReadSource], signature: String) {
        let base = db.collection("organizations").document(orgId).collection(collection)
        // RULEBOOK 1.26.0 §17: `enforced` is the organisation's `enforcedReads` switch (`securitySwitches`).
        let enforced = SecuritySwitchContext.switches(organizationId: orgId).enforcedReads
        guard let viewer = JobAccessContext.readViewer,
              let plan = CanonicalBusinessEngine.jobQueryPlan(
                viewer,
                documentIds: JobAccessContext.jobDocumentIds(enforced: enforced),
                enforced: enforced
              ),
              let queries = plan["queries"] as? [[String: Any]] else {
            return ([PlannedReadSource(kind: .query(base, withoutDateBound: nil))], "all")
        }
        var sources: [PlannedReadSource] = []
        var parts: [String] = []
        for query in queries where query["collection"] as? String == collection {
            switch query["kind"] as? String {
            case "all":
                sources.append(PlannedReadSource(kind: .query(base, withoutDateBound: nil)))
                parts.append("all")
            case "documents":
                for id in query["ids"] as? [String] ?? [] where !id.isEmpty {
                    sources.append(PlannedReadSource(kind: .document(base.document(id))))
                    parts.append("doc:\(id)")
                }
            default:
                continue
            }
        }
        return (sources, parts.joined(separator: ","))
    }

    /// The booking reads for `collection` (`bookings`, `managerSiteBookings`, `subcontractorBookings`):
    /// `bookingQueryPlan(viewer, visibleJobIds, { ownBookingIds, ownManagerBookingIds })`, adding `date >= start` to
    /// `bookings` and `managerSiteBookings` when the download is bounded. Before the profile is known, the whole
    /// collection.
    func bookingReadSources(
        organizationId orgId: String,
        collection: String,
        startingOn start: Date?
    ) -> (sources: [PlannedReadSource], signature: String) {
        let base = db.collection("organizations").document(orgId).collection(collection)
        let datedCollection = collection == "bookings" || collection == "managerSiteBookings"
        func bounded(_ query: Query) -> PlannedReadSource {
            guard datedCollection, let start else { return PlannedReadSource(kind: .query(query, withoutDateBound: nil)) }
            return PlannedReadSource(kind: .query(
                query.whereField("date", isGreaterThanOrEqualTo: Timestamp(date: start)),
                withoutDateBound: query
            ))
        }
        let startPart = start.map { String(Int($0.timeIntervalSince1970)) } ?? "-"
        let enforced = SecuritySwitchContext.switches(organizationId: orgId).enforcedReads
        guard let viewer = JobAccessContext.readViewer,
              let plan = CanonicalBusinessEngine.bookingQueryPlan(
                viewer,
                visibleJobIds: JobAccessContext.visibleJobIds,
                ownBookingIds: JobAccessContext.bookingReadIds(organizationId: orgId, enforced: enforced),
                ownManagerBookingIds: JobAccessContext.managerBookingReadIds(organizationId: orgId, enforced: enforced),
                enforced: enforced
              ),
              let queries = plan["queries"] as? [[String: Any]] else {
            return ([bounded(base)], "all|\(startPart)")
        }
        var sources: [PlannedReadSource] = []
        var parts: [String] = []
        for query in queries where query["collection"] as? String == collection {
            switch query["kind"] as? String {
            case "all":
                sources.append(bounded(base))
                parts.append("all")
            case "own":
                // RULEBOOK 1.33.0 §17: the only filtered booking queries left are the viewer's own (`operativeId in`;
                // 1.183.0: their manager site bookings, `userId in`).
                guard let field = query["field"] as? String,
                      let values = query["values"] as? [String], !values.isEmpty else { continue }
                let filtered: Query = (query["op"] as? String) == "=="
                    ? base.whereField(field, isEqualTo: values[0])
                    : base.whereField(field, in: values)
                var source = bounded(filtered)
                source.countsAsNoneWhenRefused = collection == "managerSiteBookings"
                sources.append(source)
                parts.append("\(field):\(values.joined(separator: "+"))")
            default:
                continue
            }
        }
        return (sources, parts.joined(separator: ",") + "|\(startPart)")
    }

    // MARK: Annual leave (RULEBOOK 1.56.0 §9, §17)

    /// `leaveQueryPlan` for the signed-in viewer in `orgId` (`LeaveReadDecision.decide`): the viewer at their real level
    /// (`permissionLevelOf`), their own ids (`bookingIdsForAccount`, the same ids the booking plan takes, worked out now),
    /// their stored email, and `operativeOwnLeaveEnabled(platformConfig/app, orgId)`. Off or unread → the whole collection.
    func leaveReadDecision(organizationId orgId: String) -> LeaveReadDecision {
        LeaveReadDecision.decide(
            viewer: JobAccessContext.readViewer,
            operativeLevel: JobAccessContext.leaveOperativeLevel,
            ownIds: JobAccessContext.ownBookingIds,
            email: JobAccessContext.leaveEmail,
            operativeOwnLeave: SecuritySwitchContext.operativeOwnLeaveEnabled(organizationId: orgId)
        )
    }

    /// The Firestore reads of a leave decision under `organizations/{orgId}/holidayBookings`: the collection for `.all`,
    /// one `or` query per own query for `.own`, nothing for `.nothing`.
    func leaveReadSources(organizationId orgId: String, decision: LeaveReadDecision) -> [PlannedReadSource] {
        let base = db.collection("organizations").document(orgId).collection("holidayBookings")
        switch decision {
        case .all:
            return [PlannedReadSource(kind: .query(base, withoutDateBound: nil))]
        case .nothing, .unavailable:
            return []
        case .own(let queries):
            return queries.compactMap { Self.ownLeaveQuery(base, $0).map { PlannedReadSource(kind: .query($0, withoutDateBound: nil)) } }
        }
    }

    /// One own-leave query: `userId in <its values> OR operativeId in <its values>`, each part's own list, the values
    /// exactly as the plan gives them (no case variants). A part with no values is left out (Firestore refuses an
    /// empty `in`); nil when both are empty.
    nonisolated static func ownLeaveQuery(_ base: Query, _ query: RulebookOwnLeaveQuery) -> Query? {
        var filters: [Filter] = []
        if !query.userIdValues.isEmpty { filters.append(Filter.whereField("userId", in: query.userIdValues)) }
        if !query.operativeIdValues.isEmpty { filters.append(Filter.whereField("operativeId", in: query.operativeIdValues)) }
        switch filters.count {
        case 0: return nil
        case 1: return base.whereFilter(filters[0])
        default: return base.whereFilter(Filter.orFilter(filters))
        }
    }

    // MARK: One-off reads

    /// Every document the plan's queries return, merged by id. A query whose composite index is still building
    /// is read without the date bound. Throws only when every source failed.
    func readPlannedQueryDocuments(_ sources: [PlannedReadSource]) async throws -> [QueryDocumentSnapshot] {
        try await readPlannedQueryDocumentsReportingAuthority(sources).documents
    }

    /// `readPlannedQueryDocuments`, and whether the answer is authoritative (RULEBOOK 1.43.0 §8, review r318): every
    /// query of the plan answered from the server (`metadata.isFromCache == false`) — never a cache fallback, never a
    /// plan with a failed part. Sign-off waits for an authoritative read of the period's bookings.
    func readPlannedQueryDocumentsReportingAuthority(
        _ sources: [PlannedReadSource]
    ) async throws -> (documents: [QueryDocumentSnapshot], authoritative: Bool) {
        var seen = Set<String>()
        var out: [QueryDocumentSnapshot] = []
        var firstError: Error?
        var answered = 0
        var authoritative = true
        for source in sources {
            guard case let .query(query, withoutDateBound) = source.kind else { continue }
            if source.countsAsNoneWhenRefused {
                let read = await readOwnManagerBookingQuery(query, withoutDateBound: withoutDateBound)
                if !read.authoritative { authoritative = false }
                for doc in read.documents where seen.insert(doc.documentID).inserted { out.append(doc) }
                continue
            }
            do {
                let snapshot: QuerySnapshot
                do {
                    snapshot = try await getQueryPreferringServer(query)
                } catch {
                    guard let withoutDateBound, Self.isFailedPrecondition(error) else { throw error }
                    snapshot = try await getQueryPreferringServer(withoutDateBound)
                }
                answered += 1
                if snapshot.metadata.isFromCache { authoritative = false }
                for doc in snapshot.documents where seen.insert(doc.documentID).inserted { out.append(doc) }
            } catch {
                NSLog("PLANNED_READ_FAILED error=%@", error.localizedDescription)
                if firstError == nil { firstError = error }
                authoritative = false
            }
        }
        if answered == 0, let firstError { throw firstError }
        return (out, authoritative)
    }

    /// RULEBOOK 1.183.0 §17: one query of the person's own manager site bookings. It never throws. Refused by the rules is
    /// the answer "none" (never the copy this phone may still hold); no answer gives what the phone holds of it, not
    /// authoritative.
    private func readOwnManagerBookingQuery(
        _ query: Query,
        withoutDateBound: Query?
    ) async -> (documents: [QueryDocumentSnapshot], authoritative: Bool) {
        do {
            let snapshot: QuerySnapshot
            do {
                snapshot = try await Self.readCollectionFromServer(query, timeoutSeconds: 8)
            } catch {
                guard let withoutDateBound, Self.isFailedPrecondition(error) else { throw error }
                snapshot = try await Self.readCollectionFromServer(withoutDateBound, timeoutSeconds: 8)
            }
            return (snapshot.documents, !snapshot.metadata.isFromCache)
        } catch {
            NSLog("OWN_MANAGER_BOOKINGS_READ_FAILED error=%@", error.localizedDescription)
            if Self.isPermissionDenied(error) { return ([], true) }
            let held = try? await query.getDocuments(source: .cache)
            return (held?.documents ?? [], false)
        }
    }

    /// Every document the plan names (queries and single documents), as `(id, data)` rows for a rulebook reader.
    func readPlannedRows(_ sources: [PlannedReadSource]) async throws -> LiveDocumentRows {
        var rows: LiveDocumentRows = []
        var seen = Set<String>()
        let queryDocs = try await readPlannedQueryDocuments(sources.filter {
            if case .query = $0.kind { return true } else { return false }
        })
        for doc in queryDocs where seen.insert(doc.documentID).inserted { rows.append((id: doc.documentID, data: doc.data())) }
        for source in sources {
            guard case let .document(ref) = source.kind, !seen.contains(ref.documentID) else { continue }
            do {
                let snapshot = try await ref.getDocument()
                guard snapshot.exists, let data = snapshot.data() else { continue }
                seen.insert(ref.documentID)
                rows.append((id: ref.documentID, data: data))
            } catch {
                // A job the operative may not read (or that is gone) is simply not listed.
                NSLog("PLANNED_DOCUMENT_READ_FAILED path=%@ error=%@", ref.path, error.localizedDescription)
            }
        }
        return rows
    }

    /// Firestore "permission denied" (code 7): the security rules refused the read.
    nonisolated static func isPermissionDenied(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == "FIRFirestoreErrorDomain" && nsError.code == 7
    }

    nonisolated static func isFailedPrecondition(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == "FIRFirestoreErrorDomain" && nsError.code == 9
    }

    // MARK: Listeners

    /// One listener per plan source, merged into one list (`PlannedSnapshotMerge`). With no source (an operative
    /// with no bookings yet), one empty server answer. `onChange` runs on the main actor.
    nonisolated static func listenPlannedSources<Doc>(
        _ sources: [PlannedReadSource],
        label: String,
        fromQueryDocument: @escaping (QueryDocumentSnapshot) -> Doc,
        fromDocument: @escaping (DocumentSnapshot) -> Doc?,
        documentId: @escaping (Doc) -> String,
        onRefused: (@MainActor () -> Void)? = nil,
        parity: (key: String, organizationId: String)? = nil,
        /// RULEBOOK 1.43.0 §8 (review r318): called after every snapshot of any part (metadata-only ones included) with
        /// whether the whole plan is now a server answer with no pending local writes.
        onAuthority: (@MainActor (_ authoritative: Bool) -> Void)? = nil,
        /// RULEBOOK 1.56.0: true for a listener whose re-attaches after a failure are capped
        /// (`LiveListenerAttachPolicy.retryDelay`: a refusal once after 30 s, other errors a few times, then none until
        /// the next re-plan, foreground or organisation switch). False keeps the open-ended back-off.
        cappedRetries: Bool = false,
        /// With `cappedRetries`: a part stopped retrying (any error). The owner marks the plan for re-attach, so the
        /// next re-plan or foreground return starts it again (review of #246).
        onGaveUp: (@MainActor () -> Void)? = nil,
        onChange: @escaping @MainActor (_ docs: [Doc], _ fromCache: Bool) -> Void
    ) -> ListenerRegistration {
        let registration = CompositeListenerRegistration()
        // RULEBOOK 1.38.0 §27: what each part received, by stored document id, for the data check.
        let ledger = DataParityListenerLedger.shared
        let generation = parity.map { ledger.begin(key: $0.key, organizationId: $0.organizationId, sourceCount: sources.count) }
        /// Records the snapshot; true when the part's held ids changed. Without a ledger (no `parity`), true: the
        /// snapshot is always passed on.
        @discardableResult
        func ledgerRecord(_ index: Int, _ ids: [String], _ fromCache: Bool, _ pending: Bool) -> Bool {
            guard let parity, let generation else { return true }
            return ledger.record(key: parity.key, generation: generation, source: index, ids: ids, fromCache: fromCache, hasPendingWrites: pending)
        }
        func ledgerFailed(_ index: Int) {
            guard let parity, let generation else { return }
            ledger.markFailed(key: parity.key, generation: generation, source: index)
        }
        guard !sources.isEmpty else {
            Task { @MainActor in
                onChange([], false)
                onAuthority?(true)
            }
            return registration
        }
        let merge = PlannedSnapshotMerge<Doc>(sourceCount: sources.count, documentId: documentId)
        func deliver(_ index: Int, _ docs: [Doc], _ fromCache: Bool, pendingWrites: Bool = false) {
            let merged = merge.update(source: index, docs: docs, fromCache: fromCache, pendingWrites: pendingWrites)
            let authoritative = merge.authoritative
            Task { @MainActor in
                onChange(merged.docs, merged.fromCache)
                onAuthority?(authoritative)
            }
        }
        /// A snapshot that is not passed on (metadata-only) still tells the gate whether the server answered.
        func reportAuthority(_ index: Int, fromCache: Bool, pendingWrites: Bool) {
            guard let onAuthority else { return }
            let authoritative = merge.recordAuthority(source: index, fromCache: fromCache, pendingWrites: pendingWrites)
            Task { @MainActor in onAuthority(authoritative) }
        }
        func attach(_ index: Int, _ query: Query, fallback: Query?, attempt: Int = 0) {
            let countsAsNoneWhenRefused = sources[index].countsAsNoneWhenRefused
            // RULEBOOK 1.38.0 §27: metadata changes only tell the ledger the server answered; they never reach the store.
            let delivered = SnapshotDeliveredFlag()
            let lastDeliveredFromCache = SnapshotFromCacheFlag()
            let listener = query.addSnapshotListener(includeMetadataChanges: true) { snapshot, error in
                if let error {
                    if let fallback, Self.isFailedPrecondition(error) {
                        // The composite index is still building: listen without the date bound.
                        attach(index, fallback, fallback: nil)
                        return
                    }
                    NSLog("PLANNED_LISTENER_FAILED label=%@ source=%d attempt=%d error=%@", label, index, attempt, error.localizedDescription)
                    if countsAsNoneWhenRefused, Self.isPermissionDenied(error) {
                        // RULEBOOK 1.183.0 §17: refused is the answer "none". Nothing is told to the screens; it is asked
                        // again on the next re-plan (`onRefused` forgets the target).
                        ledgerRecord(index, [], false, false)
                        deliver(index, [], false)
                        if let onRefused { Task { @MainActor in onRefused() } }
                        return
                    }
                    ledgerFailed(index)
                    if countsAsNoneWhenRefused {
                        // No answer just now: the rows shown stay, and only the signature waits for the server.
                        reportAuthority(index, fromCache: true, pendingWrites: false)
                    } else {
                        // Counted as answered (from cache), so the other sources can still add their rows.
                        deliver(index, [], true)
                    }
                    // RULEBOOK 1.26.0: refused by the rules (a security switch the plan did not know about yet, or a
                    // passing refusal: billing reopened, a membership or token race). The owner also marks this plan for
                    // re-attach, so the next re-plan (switch change, foreground, plan input) replaces it — which removes
                    // this registration and so cancels its pending retry: never two listeners for one target.
                    if Self.isPermissionDenied(error), let onRefused {
                        Task { @MainActor in onRefused() }
                    }
                    // A failed listener is dead: say so (the "Last updated" offline state) and attach it again
                    // with backoff (2 s, 4 s, … up to 60 s) until it answers or the plan is replaced. The other sources
                    // of the plan keep delivering; this one counts as answered from cache meanwhile.
                    if !countsAsNoneWhenRefused { Self.postPlannedListenerFailed(label: label, error: error) }
                    let delay: Double
                    if cappedRetries {
                        guard let capped = LiveListenerAttachPolicy.retryDelay(
                            afterFailures: attempt + 1,
                            permissionDenied: Self.isPermissionDenied(error)
                        ) else {
                            // Retries ran out (refusal or any other error): never a dead listener for good.
                            if let onGaveUp { Task { @MainActor in onGaveUp() } }
                            return
                        }
                        delay = capped
                    } else {
                        delay = Self.plannedListenerRetryDelay(attempt: attempt)
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                        guard !registration.isRemoved else { return }
                        attach(index, query, fallback: nil, attempt: attempt + 1)
                    }
                    return
                }
                guard let snapshot else { return }
                let heldIdsChanged = ledgerRecord(index, snapshot.documents.map(\.documentID), snapshot.metadata.isFromCache, snapshot.metadata.hasPendingWrites)
                // RULEBOOK 1.43.0 §8 (review r318, 3rd round): a metadata-only snapshot is still passed on when it is the
                // server confirming rows last delivered from cache (a network blip), so a store's "server answered"
                // state (the timesheet bookings gate) comes back without a data change.
                let pending = snapshot.metadata.hasPendingWrites
                let serverConfirmsCachedRows = DataParityListenerLedger.serverConfirmsCachedRows(
                    fromCache: snapshot.metadata.isFromCache,
                    hasPendingWrites: pending,
                    lastDeliveredFromCache: lastDeliveredFromCache.value
                )
                if !serverConfirmsCachedRows, DataParityListenerLedger.isMetadataOnly(
                    documentChangeCount: snapshot.documentChanges.count,
                    deliveredBefore: delivered.wasDelivered,
                    heldIdsChanged: heldIdsChanged
                ) {
                    reportAuthority(index, fromCache: snapshot.metadata.isFromCache, pendingWrites: pending)
                    return
                }
                _ = delivered.markDelivered()
                // Review r318: a snapshot with this device's unconfirmed writes counts as not yet confirmed, so the
                // server's later metadata-only confirmation is passed on.
                lastDeliveredFromCache.value = snapshot.metadata.isFromCache || pending
                deliver(index, snapshot.documents.map(fromQueryDocument), snapshot.metadata.isFromCache, pendingWrites: pending)
            }
            registration.set(index, listener)
        }
        for (index, source) in sources.enumerated() {
            switch source.kind {
            case let .query(query, withoutDateBound):
                attach(index, query, fallback: withoutDateBound)
            case let .document(ref):
                // Metadata changes are on only so the ledger learns when the server answered (as the query parts);
                // a snapshot whose data did not change stops at the ledger (`DocumentSnapshotDeduper`).
                let deduper = DocumentSnapshotDeduper()
                let listener = ref.addSnapshotListener(includeMetadataChanges: true) { snapshot, error in
                    if let error {
                        NSLog("PLANNED_DOCUMENT_LISTENER_FAILED path=%@ error=%@", ref.path, error.localizedDescription)
                        // Answered (refused): the ledger counts it, so the data check and the stale-cache watchdog
                        // never wait on it.
                        ledgerFailed(index)
                        deliver(index, [], false)
                        // A job the operative may not read (or that is gone) is simply not listed; not a refusal of
                        // the plan, so it is not re-attached.
                        return
                    }
                    guard let snapshot else { return }
                    ledgerRecord(index, snapshot.exists ? [snapshot.documentID] : [], snapshot.metadata.isFromCache, snapshot.metadata.hasPendingWrites)
                    let data = snapshot.exists ? snapshot.data() : nil
                    guard deduper.shouldDeliver(data) else {
                        reportAuthority(index, fromCache: snapshot.metadata.isFromCache, pendingWrites: snapshot.metadata.hasPendingWrites)
                        return
                    }
                    let doc = snapshot.exists ? fromDocument(snapshot) : nil
                    deliver(index, doc.map { [$0] } ?? [], snapshot.metadata.isFromCache, pendingWrites: snapshot.metadata.hasPendingWrites)
                }
                registration.set(index, listener)
            }
        }
        return registration
    }

    /// Seconds before a failed planned listener is attached again: 2, 4, 8, 16, 32, then 60.
    nonisolated static func plannedListenerRetryDelay(attempt: Int) -> Double {
        min(60, pow(2, Double(min(max(attempt, 0), 6) + 1)))
    }

    /// Tells the screens a planned listener failed (`.plannedListenerFailed`; bookings and manager bookings also
    /// `.bookingsListenerFailed`, which shows the offline "Last updated" state).
    nonisolated static func postPlannedListenerFailed(label: String, error: Error) {
        let info: [String: Any] = ["label": label, "error": error.localizedDescription]
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .plannedListenerFailed, object: nil, userInfo: info)
            if label == "bookings" || label == "managerSiteBookings" {
                NotificationCenter.default.post(name: .bookingsListenerFailed, object: nil, userInfo: info)
            }
        }
    }

    /// `listenOrganizationQuery` for a planned read: one registry entry (`key`) whose target is the plan, so a
    /// new plan replaces the old listeners and the same plan is a no-op. Rows go to a rulebook reader.
    func listenOrganizationPlan(
        key: String,
        organizationId: String,
        plan: (sources: [PlannedReadSource], signature: String),
        cappedRetries: Bool = false,
        onRefused: (@MainActor () -> Void)? = nil,
        onGaveUp: (@MainActor () -> Void)? = nil,
        onChange: @escaping @MainActor (_ rows: LiveDocumentRows, _ fromCache: Bool) -> Void
    ) {
        let orgId = normalizedOrganizationId(organizationId)
        guard !orgId.isEmpty, isAuthenticated else { return }
        let target = "\(key):\(orgId)|plan:\(plan.signature)"
        let registry = liveListeners
        guard registry.needsAttach(key: key, target: target) else { return }
        let tokenBox = PlannedListenerToken()
        let registration = Self.listenPlannedSources(
            plan.sources,
            label: key,
            fromQueryDocument: { (id: $0.documentID, data: $0.data()) },
            fromDocument: { snapshot in snapshot.data().map { (id: snapshot.documentID, data: $0) } },
            documentId: { $0.id },
            onRefused: {
                // Keep this listener (it retries on backoff) but let the next re-plan replace it — only this one,
                // never a newer replacement.
                if let token = tokenBox.value { registry.markForReattach(key: key, token: token) }
                onRefused?()
            },
            parity: (key: key, organizationId: orgId),
            cappedRetries: cappedRetries,
            onGaveUp: {
                // RULEBOOK 1.56.0 (review of #246): retries ran out — the next re-plan or foreground re-attaches it.
                // Only while this listener is still the registered one (its token): a replaced listener giving up
                // late never marks the newer one.
                guard let token = tokenBox.value, registry.markForReattach(key: key, token: token) else { return }
                onGaveUp?()
            }
        ) { [weak self] rows, fromCache in
            guard let self, self.acceptsLiveSnapshot(organizationId: orgId) else { return }
            onChange(rows, fromCache)
        }
        tokenBox.value = registry.set(key: key, target: target, remove: { registration.remove() })
    }
}

/// The registry token of a planned listener, set right after it is stored (`listenOrganizationPlan`).
nonisolated final class PlannedListenerToken: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: UUID?
    var value: UUID? {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}
