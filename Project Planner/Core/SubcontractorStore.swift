import Foundation
import Combine
import FirebaseFirestore
import FirebaseAuth

@MainActor
class SubcontractorStore: ObservableObject {
    @Published var subcontractors: [Subcontractor] = []
    @Published var bookings: [SubcontractorBooking] = []
    @Published var isLoading = false
    @Published var errorMessage: String?
    /// The last read of the firms failed: an empty list says so, never "No sub contractors yet".
    @Published private(set) var listNotRead = false
    /// The organisation whose sub contractor bookings the server answered in the last `loadData`; nil when that read failed or
    /// this phone's own copy answered it. The Weekly report waits for it (RULEBOOK 1.176.0 §7).
    private(set) var serverReadOrganizationId: String?
    /// The same for the firms, whose names the bookings do not hold (RULEBOOK 1.186.0 §7).
    private(set) var firmsServerReadOrganizationId: String?
    
    private var firebaseBackend: FirebaseBackend?
    private var readPlanObserver: NSObjectProtocol?
    private var readPlanOrganizationId: String?
    private let newBookingPress = SubcontractorBookingPress()

    /// RULEBOOK 1.10.0 §17: the bookings listener follows the read plan (visible jobs, own ids, viewer).
    private func observeReadPlan(organizationId: String) {
        readPlanOrganizationId = organizationId
        guard readPlanObserver == nil else { return }
        readPlanObserver = NotificationCenter.default.addObserver(forName: .jobReadPlanDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let orgId = self.readPlanOrganizationId,
                      self.firebaseBackend?.currentOrganization?.firestoreDocumentId == orgId else { return }
                self.startLiveUpdates(organizationId: orgId)
            }
        }
    }
    
    func setFirebaseBackend(_ backend: FirebaseBackend) {
        firebaseBackend = backend
    }

    /// Live `subcontractors` and `subcontractorBookings` (one listener each for the organisation), read through
    /// `parseSubcontractorDocument` and `parseSubcontractorBookingDocument`. A firm or booking added, moved or
    /// deleted on web shows here without reopening the screen. Cached copy first; offline keeps the last copy.
    func startLiveUpdates(organizationId: String) {
        guard let firebaseBackend else { return }
        observeReadPlan(organizationId: organizationId)
        firebaseBackend.listenOrganizationQuery(
            key: "subcontractors",
            organizationId: organizationId,
            retryOnFailure: true,
            query: { $0.collection("subcontractors") }
        ) { [weak self] rows, fromCache in
            guard let self else { return }
            let firms = FirebaseBackend.subcontractors(fromDocuments: rows, organizationId: organizationId)
                .sorted(by: Subcontractor.byName)
                .map { firm -> Subcontractor in
                    // Duplicate contact ids crash SwiftUI ForEach (same as loadData).
                    var copy = firm
                    var seen = Set<UUID>()
                    copy.contacts = firm.contacts.filter { seen.insert($0.id).inserted }
                    return copy
                }
            if !ListNotRead.notRead(rows: firms.count, fromServer: !fromCache), self.listNotRead { self.listNotRead = false }
            guard let next = LiveSnapshotMerge.apply(existing: self.subcontractors, incoming: firms, fromCache: fromCache, rowCount: LiveSnapshotMerge.readableRowCount(rows), collection: "subcontractors"),
                  next != self.subcontractors else { return }
            self.subcontractors = next
        }
        // RULEBOOK 1.10.0 §17: `bookingQueryPlan` queries (re-planned on `jobReadPlanDidChange`).
        firebaseBackend.listenOrganizationPlan(
            key: "subcontractorBookings",
            organizationId: organizationId,
            plan: firebaseBackend.bookingReadSources(organizationId: organizationId, collection: "subcontractorBookings", startingOn: nil)
        ) { [weak self] rows, fromCache in
            guard let self else { return }
            StoredDateReads.note("subcontractorBookings", organizationId: organizationId, records: rows.map(\.data))
            let incoming = FirebaseBackend.subcontractorBookings(fromDocuments: rows)
            guard let next = LiveSnapshotMerge.apply(existing: self.bookings, incoming: incoming, fromCache: fromCache, rowCount: LiveSnapshotMerge.readableRowCount(rows), collection: "subcontractorBookings"),
                  next != self.bookings else { return }
            self.bookings = next
        }
    }
    
    /// Moves on each `discardInMemoryForOrganizationSwitch`, as in `BookingStore`: a load started before it never writes
    /// its rows afterwards.
    private var discardEpoch = 0

    /// Another company was opened, or nobody is signed in: nothing of the previous one stays.
    func discardInMemoryForOrganizationSwitch() {
        discardEpoch += 1
        isLoading = false
        errorMessage = nil
        listNotRead = false
        subcontractors = []
        bookings = []
        serverReadOrganizationId = nil
        firmsServerReadOrganizationId = nil
    }

    func loadData() async {
        guard let firebaseBackend,
              firebaseBackend.isAuthenticated,
              let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId else {
            return
        }
        let epoch = discardEpoch
        isLoading = true
        errorMessage = nil
        firmsServerReadOrganizationId = nil
        print("🔥🔥🔥 DEBUG: SubcontractorStore.loadData starting for org \(orgId)…")
        do {
            async let loadedSubcontractors = firebaseBackend.loadSubcontractorsReportingServer(organizationId: orgId)
            async let loadedBookings = firebaseBackend.loadSubcontractorBookings(organizationId: orgId)
            let firms = try await loadedSubcontractors
            guard epoch == discardEpoch else { return }
            firmsServerReadOrganizationId = firms.fromServer ? orgId : nil
            let firmBookings = try await loadedBookings
            guard epoch == discardEpoch else { return }
            // Deduplicate contact ids within each firm — duplicate ForEach ids crash SwiftUI.
            subcontractors = firms.firms.map { firm in
                var copy = firm
                var seen = Set<UUID>()
                copy.contacts = firm.contacts.filter { seen.insert($0.id).inserted }
                return copy
            }
            listNotRead = ListNotRead.notRead(rows: subcontractors.count, fromServer: firms.fromServer)
            bookings = firmBookings.bookings
            serverReadOrganizationId = firmBookings.fromServer ? orgId : nil
            print("🔥🔥🔥 DEBUG: SubcontractorStore.loadData finished — \(subcontractors.count) firms, \(bookings.count) bookings")
        } catch {
            guard epoch == discardEpoch else { return }
            serverReadOrganizationId = nil
            listNotRead = true
            errorMessage = error.localizedDescription
            print("🔥🔥🔥 DEBUG: SubcontractorStore.loadData failed: \(error.localizedDescription)")
        }
        isLoading = false
    }
    
    /// `opened` is the firm as the editor opened it (nil for a new one).
    func saveSubcontractor(_ subcontractor: Subcontractor, opened: Subcontractor?, mode: RecordSaveMode) async {
        guard let firebaseBackend,
              let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId else {
            errorMessage = "Organization is not loaded yet. Please try again."
            return
        }
        do {
            var saved = try await firebaseBackend.saveSubcontractor(subcontractor, opened: opened, organizationId: orgId, mode: mode)
            // Duplicate contact ids crash SwiftUI ForEach (same as loadData).
            var seen = Set<UUID>()
            saved.contacts = saved.contacts.filter { seen.insert($0.id).inserted }
            if let idx = subcontractors.firstIndex(where: { $0.id == subcontractor.id }) {
                subcontractors[idx] = saved
            } else {
                subcontractors.append(saved)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
    
    /// Returns the outcome (saved or refused; subcontractor bookings are online only) for the feedback sound (guide
    /// §4); what is written is unchanged.
    /// Point 33: waits at most `waitSeconds`. A new booking the server has not confirmed by then stays with Firestore, which
    /// sends it (Pending sync, as a labour booking); a change to a booking says there was no answer and can be saved again.
    /// `onLateAnswer` gets the answer that comes after the wait (nil: saved).
    /// `openedAs`: the booking Edit booking opened with; only what was changed from it is saved (`editLaid`).
    @discardableResult
    func saveBooking(
        _ booking: SubcontractorBooking,
        openedAs opened: SubcontractorBooking? = nil,
        waitSeconds: Double = FirestoreWriteAck.defaultTimeoutSeconds,
        onLateAnswer: (@MainActor (Error?) -> Void)? = nil
    ) async -> BookingSaveResult {
        guard let firebaseBackend,
              let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId else {
            errorMessage = "Organization is not loaded yet. Please try again."
            return .refused("Organization is not loaded yet. Please try again.")
        }
        let loaded = bookings.first { $0.id == booking.id }
        let booking = booking.editLaid(over: loaded, openedAs: opened)
        // RULEBOOK 1.10.0 §2, §16: `canWriteBooking` — admins, or a manager of the booking's job.
        if let refusal = JobAccessContext.bookingWriteRefusal(collection: "subcontractorBookings", projectId: booking.storedProjectId) {
            errorMessage = refusal
            return .refused(refusal)
        }
        let firm = subcontractors.first { $0.id == booking.subcontractorId }
        let isEdit = booking.firestoreDocumentId != nil
        // RULEBOOK 1.160.0 §4.3 (`hoursChanged` false): hours left as this phone loaded them are not written.
        let writesHours = !isEdit || loaded?.hasSameHours(as: booking) != true
        do {
            // RULEBOOK 1.160.0 §1 (owner 23 Dec): the same people picked → neither the ids nor the names are written, so
            // no name on the booking is lost; other people → both together.
            guard let operativeNames = CanonicalBusinessEngine.subcontractorBookingPeopleNames(
                contactIds: booking.bookedContactIds.map(\.uuidString),
                firmContacts: firm?.contacts.map { (id: $0.id.uuidString, name: $0.name) },
                stored: isEdit ? (
                    contactIds: booking.bookedContactKeys.map { WorkDocumentKeys.inAppId(for: $0).uuidString },
                    operativeNames: booking.storedOperativeNames
                ) : nil
            ) else {
                throw CanonicalWriteUnavailableError(function: "subcontractorBookingPeopleWriteFields")
            }
            var isPending = false
            do {
                try await FirestoreWriteAck.run(
                    timeoutSeconds: waitSeconds,
                    timeoutError: isEdit ? BoundedWait.TimedOut(seconds: waitSeconds) : FirestoreWriteAck.TimedOut(),
                    pendingKey: isEdit ? nil : SDKPendingWrites.key(
                        organizationId: orgId, collection: "subcontractorBookings", documentId: booking.documentId
                    ),
                    onSettledAfterTimeout: { [weak self] refusal in
                        // Refused after all: `SDKPendingWrites` tells the person.
                        if refusal != nil { self?.bookings.removeAll { $0.id == booking.id } }
                        onLateAnswer?(refusal)
                    }
                ) {
                    try await firebaseBackend.saveSubcontractorBooking(
                        booking,
                        organizationId: orgId,
                        editedFrom: loaded,
                        operativeNames: operativeNames,
                        writesHours: writesHours
                    )
                }
            } catch where FirestoreWriteAck.isPendingInSDK(error) {
                isPending = true
            }
            var saved = booking
            // Saved: from now on this booking is edited in place at its document, never created again.
            saved.firestoreDocumentId = booking.documentId
            if let operativeNames {
                saved.storedOperativeNames = operativeNames
                saved.bookedContactKeys = booking.storedContactIds
            } else {
                saved.bookedContactIds = booking.bookedContactKeys.map { WorkDocumentKeys.inAppId(for: $0) }
            }
            if let idx = bookings.firstIndex(where: { $0.id == booking.id }) {
                bookings[idx] = saved
            } else {
                bookings.append(saved)
            }
            return isPending ? .queued(BookingStore.pendingSyncMessage) : .saved
        } catch {
            errorMessage = error.localizedDescription
            return .refused(error.localizedDescription)
        }
    }

    /// Point 65: one press of "Confirm booking" (`SubcontractorBookingPress`). The outcome of each new booking, in the order given.
    func saveNewBookings(_ newBookings: [SubcontractorBooking]) async -> [BookingSaveResult] {
        func refuseAll(_ message: String) -> [BookingSaveResult] {
            errorMessage = message
            return newBookings.map { _ in .refused(message) }
        }
        guard let firebaseBackend, let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId else {
            return refuseAll("Organization is not loaded yet. Please try again.")
        }
        for booking in newBookings {
            if let refusal = JobAccessContext.bookingWriteRefusal(collection: "subcontractorBookings", projectId: booking.storedProjectId) {
                return refuseAll(refusal)
            }
        }
        return await newBookingPress.save(
            newBookings,
            owner: "\(firebaseBackend.currentUser?.uid ?? "")|\(orgId)",
            names: { booking in
                booking.bookedOperativeNames(subcontractor: self.subcontractors.first { $0.id == booking.subcontractorId })
            },
            io: firebaseBackend.subcontractorBookingPressIO(
                organizationId: orgId, isOnline: SmartCacheService.lastKnownOnline
            ) { booking, waitSeconds, late in
                // The days were read in this company; another one opened meanwhile gets nothing.
                guard organizationIdsMatch(firebaseBackend.currentOrganization?.firestoreDocumentId, orgId) else {
                    return .refused("Organization is not loaded yet. Please try again.")
                }
                return await self.saveBooking(booking, waitSeconds: waitSeconds, onLateAnswer: late)
            }
        )
    }

    func deleteBooking(_ booking: SubcontractorBooking) async {
        guard let firebaseBackend,
              let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId else {
            errorMessage = "Organization is not loaded yet. Please try again."
            return
        }
        if let refusal = JobAccessContext.bookingWriteRefusal(collection: "subcontractorBookings", projectId: booking.storedProjectId, isDelete: true) {
            errorMessage = refusal
            return
        }
        bookings.removeAll { $0.id == booking.id }
        ScheduleChangeNotifier.postBookingStoreDidChange()
        do {
            try await firebaseBackend.deleteSubcontractorBooking(booking, organizationId: orgId)
        } catch {
            bookings.append(booking)
            ScheduleChangeNotifier.postBookingStoreDidChange()
            errorMessage = error.localizedDescription
        }
    }
}
