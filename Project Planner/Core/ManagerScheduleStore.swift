//
//  ManagerScheduleStore.swift
//  Project Planner
//
//  Holds manager/admin site bookings (where I'm working – AM, PM, Full Day, Office).
//

import Foundation
import Combine
import FirebaseAuth

@MainActor
class ManagerScheduleStore: ObservableObject {
    @Published var managerSiteBookings: [ManagerSiteBooking] = [] {
        didSet {
            JobAccessContext.updateOperativeJobIds(managerBookings: managerSiteBookings)
            revision &+= 1
        }
    }
    /// Bumped on every change to `managerSiteBookings`, so booking-flow conflict checks can be memoised per data version.
    private(set) var revision = 0
    @Published var isLoading = false
    @Published var errorMessage: String?
    /// The last server read failed and nothing (or only a cached copy) is on screen.
    @Published private(set) var lastLoadFailed = false
    @Published var isOffline = false
    /// The organisation whose manager bookings load last finished (read, offline copy, or failed).
    /// Warnings wait for it (`WarningInputsReadiness`).
    private(set) var finishedLoadOrganizationId: String?
    /// RULEBOOK 1.43.0 §8 (review r318): what the last server-answered read covered (organisation, lower bound) — never
    /// the offline copy, a cache fallback or a partial plan. Sign-off waits for it (`PayInputsLoad.periodBookings`).
    @Published private(set) var serverCoverage: BookingServerCoverage?
    /// RULEBOOK 1.43.0 §8 (review r318): the live listener's last authority report.
    private var listenerAuthority: BookingListenerAuthority?
    /// The organisation and window the live listener was last asked for (review r318: stale listeners are ignored).
    private var liveWindow: BookingServerCoverage?
    /// Moves on each `discardInMemoryForOrganizationSwitch` (as `BookingStore.discardEpoch`): a load started before it
    /// never fills the next company's list, nor listens for the old one.
    private var discardEpoch = 0

    private var firebaseBackend: FirebaseBackend?
    private var smartCache: SmartCacheService?
    private var cancellables = Set<AnyCancellable>()
    private var pendingSemanticKeys: Set<String> = []
    private let didChangeNotificationName = Notification.Name("managerScheduleDidChange")
    private var lastLoadAt: Date?
    private let minReloadInterval: TimeInterval = 8
    /// The signal came back while a load was out: it is read again if that load fails (`signalReturned`).
    private var reloadIfCurrentLoadFails = false

    var currentUserId: String? { firebaseBackend?.currentUser?.uid }

    #if DEBUG
    /// Tests only: answers the server write of `saveBookingReportingProblem` (the booking and its changed fields, nil for
    /// a create), so a save runs its real path without a server.
    var saveWriteTestSeam: (@MainActor (ManagerSiteBooking, Set<String>?) async throws -> Void)?
    #endif

    init() {
        NotificationCenter.default.addObserver(
            forName: .syncOfflineChanges,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard self?.firebaseBackend?.hasBootstrappedOrgDataLoad == true else { return }
                self?.loadData(force: true)
            }
        }

        // RULEBOOK §2: a refused replay is final. Drop the local row the server will never accept.
        NotificationCenter.default.addObserver(
            forName: .offlineBookingReplayRefused,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let collection = note.userInfo?["collection"] as? String
            let bookingId = note.userInfo?["bookingId"] as? String
            let operation = note.userInfo?["operation"] as? String
            Task { @MainActor [weak self] in
                guard let self, collection == "managerSiteBookings", let bookingId,
                      operation == OfflineOutboxEntry.Operation.saveManagerSiteBooking.rawValue,
                      let id = UUID(uuidString: bookingId) else { return }
                let shown = self.managerSiteBookings.contains { $0.id == id }
                self.dropLocalBooking(id: id)
                // One that is still there comes back with the server's values, as after a late refusal below.
                if shown { self.loadData(force: true) }
            }
        }

        // 1.33.1 review item 4: a write Firestore held after its wait timed out was refused by the server. Drop the
        // local optimistic copy and reload, so the server's copy (or none) is what shows.
        NotificationCenter.default.addObserver(
            forName: SDKPendingWrites.lateRefusalNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard note.userInfo?["collection"] as? String == "managerSiteBookings",
                  let documentId = note.userInfo?["documentId"] as? String else { return }
            let noteOrganizationId = note.userInfo?["organizationId"] as? String ?? ""
            Task { @MainActor [weak self] in
                guard let self else { return }
                let open = self.firebaseBackend?.resolvedOrganizationIdForOfflineWrites() ?? ""
                guard BookingPendingSync.sameOrganization(noteOrganizationId, open) else { return }
                let key = documentId.lowercased()
                if let id = self.managerSiteBookings.first(where: {
                    $0.documentKey.lowercased() == key || $0.id.uuidString.lowercased() == key
                })?.id {
                    self.dropLocalBooking(id: id)
                }
                self.loadData(force: true)
            }
        }

        // RULEBOOK 1.86.0: a Replace queued offline (from either store) removes its replaced manager bookings here too.
        NotificationCenter.default.addObserver(
            forName: .offlineReplaceHidBookings,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let ids = note.userInfo?["managerBookingIds"] as? [String] ?? []
            guard !ids.isEmpty else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                for id in ids.compactMap(UUID.init(uuidString:)) { self.dropLocalBooking(id: id) }
            }
        }

        // RULEBOOK 1.33.0: a queued delete was undone from the sync list or refused on replay — the booking comes back.
        NotificationCenter.default.addObserver(
            forName: .offlineBookingDeleteRestored,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard note.userInfo?["collection"] as? String == "managerSiteBookings",
                  let booking = note.userInfo?["managerBooking"] as? ManagerSiteBooking else { return }
            let noteOrganizationId = normalizedOrganizationId(note.userInfo?["organizationId"] as? String ?? "")
            Task { @MainActor [weak self] in
                guard let self, let orgId = self.firebaseBackend?.resolvedOrganizationIdForOfflineWrites() else { return }
                // Only into the open organisation: a queued delete of another company's booking never shows here.
                guard noteOrganizationId.isEmpty || noteOrganizationId == normalizedOrganizationId(orgId) else { return }
                guard !self.managerSiteBookings.contains(where: { $0.id == booking.id }) else { return }
                self.applyLocalSave(booking, organizationId: orgId)
                ScheduleChangeNotifier.postBookingStoreDidChange()
            }
        }
    }

    /// RULEBOOK 1.33.0 §2 `bookingRemoveAction` for this manager schedule booking: Delete for exactly the people who
    /// may delete it (admins; a manager their own non-job bookings and bookings on jobs they manage), else nothing.
    func canDeleteBooking(_ booking: ManagerSiteBooking) -> Bool {
        let jobLocation = booking.locationType == .project || booking.locationType == .smallWork
        return JobAccessContext.bookingRemoveAction(
            collection: "managerSiteBookings",
            userId: booking.userId,
            locationType: booking.locationType.rawValue,
            locationId: jobLocation ? (booking.locationKey ?? booking.locationId.map { WorkDocumentKeys.storedId(for: $0) }) : nil
        ) == "delete"
    }

    /// The manager schedule bookings this device has queued to delete in `organizationId` stay gone until the
    /// outbox replays (a cache or server snapshot never brings them back first).
    private func withoutQueuedDeletes(_ list: [ManagerSiteBooking], organizationId: String) -> [ManagerSiteBooking] {
        let deleted = OfflineOutboxStore.shared.pendingDeletedBookingIds(collection: "managerSiteBookings", organizationId: organizationId)
        guard !deleted.isEmpty else { return list }
        return list.filter { !deleted.contains($0.id) }
    }

    /// RULEBOOK 1.190.0 §2 (`offlinePendingBookingOverlay`): `list` as the server has it with this phone's own waiting
    /// changes laid over it, so a day booked with no signal stays on My Schedule, as Pending sync, until it is sent.
    static func overlayingQueue(
        _ list: [ManagerSiteBooking],
        queue: (items: [[String: Any]], bookings: [String: ManagerSiteBooking]),
        organizationId: String,
        userId: String?
    ) -> [ManagerSiteBooking]? {
        guard !queue.items.isEmpty else { return list }
        guard let rows = CanonicalBusinessEngine.offlinePendingBookingRows(
            storedIds: list.map(\.id.uuidString),
            queue: queue.items,
            collection: "managerSiteBookings",
            organizationId: organizationId,
            userId: userId
        ) else { return nil }
        let stored = Dictionary(list.map { ($0.id.uuidString.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
        return rows.compactMap { row in
            let id = row.id.lowercased()
            return row.isWaitingCopy ? (queue.bookings[id] ?? stored[id]) : stored[id]
        }
    }

    private func withQueuedChanges(_ list: [ManagerSiteBooking], organizationId: String) -> [ManagerSiteBooking] {
        Self.overlayingQueue(
            list,
            queue: OfflineOutboxStore.shared.queuedManagerChanges(organizationId: organizationId),
            organizationId: organizationId,
            userId: currentUserId
        ) ?? withoutQueuedDeletes(list, organizationId: organizationId)
    }

    /// RULEBOOK §2 "Pending sync" for a manager schedule booking row.
    /// 1.33.1 review item 3: also a write Firestore holds after its confirmation wait timed out.
    func isPendingSync(_ booking: ManagerSiteBooking) -> Bool {
        BookingPendingSync.isPending(bookingId: booking.id, collection: "managerSiteBookings", documentKey: booking.documentKey)
    }

    /// `savedTo`: the organisation a save kept its copy under, so it goes from there even after a switch.
    private func dropLocalBooking(id: UUID, savedTo: String? = nil) {
        if let savedTo { OfflineManagerScheduleLocalStore.remove(bookingId: id, organizationId: savedTo) }
        guard managerSiteBookings.contains(where: { $0.id == id }) else { return }
        managerSiteBookings.removeAll { $0.id == id }
        if let orgId = firebaseBackend?.resolvedOrganizationIdForOfflineWrites() {
            OfflineManagerScheduleLocalStore.remove(bookingId: id, organizationId: orgId)
        }
        NotificationCenter.default.post(name: didChangeNotificationName, object: nil)
        ScheduleChangeNotifier.postBookingStoreDidChange()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    func setFirebaseBackend(_ backend: FirebaseBackend) {
        guard LaunchStartupPolicy.shouldRewireStore(isSameInstance: firebaseBackend === backend) else { return }
        firebaseBackend = backend
    }

    func setSmartCache(_ smartCache: SmartCacheService) {
        self.smartCache = smartCache
        self.isOffline = !smartCache.isOnline
        smartCache.$isOnline
            .receive(on: DispatchQueue.main)
            .sink { [weak self] online in
                self?.isOffline = !online
            }
            .store(in: &cancellables)
    }

    func discardInMemoryForOrganizationSwitch() {
        discardEpoch += 1
        isLoading = false
        reloadIfCurrentLoadFails = false
        lastLoadFailed = false
        managerSiteBookings = []
        finishedLoadOrganizationId = nil
        serverCoverage = nil
        listenerAuthority = nil
        liveWindow = nil
        lastLoadAt = nil
        errorMessage = nil
    }

    func loadData(force: Bool = false) {
        if !force, let lastLoadAt, Date().timeIntervalSince(lastLoadAt) < minReloadInterval {
            return
        }
        guard let fb = firebaseBackend, fb.isAuthenticated else {
            managerSiteBookings = []
            return
        }

        let orgId = fb.resolvedOrganizationIdForOfflineWrites()
        guard let orgId else {
            return
        }

        if smartCache?.isOnline == false {
            managerSiteBookings = sortedOnce(withQueuedChanges(OfflineManagerScheduleLocalStore.load(organizationId: orgId), organizationId: orgId))
            finishedLoadOrganizationId = orgId
            // RULEBOOK 1.43.0 §8 (review r318): the offline copy never opens the timesheet bookings gate; it reopens on
            // the next server answer once online (`ensurePeriodBookings` on reconnect).
            serverCoverage = nil
            listenerAuthority = nil
            return
        }

        isLoading = true
        errorMessage = nil
        // RULEBOOK 1.43.0 §8 (review r318, 2nd round): a new read (window or plan may change) clears the period gate.
        serverCoverage = nil
        let epoch = discardEpoch
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                fb.prepareLaunchScheduleQueryIfNeeded()
                let queryStart = fb.scheduleBookingQueryStart()
                let read = try await fb.loadManagerSiteBookingsReportingAuthority(organizationId: orgId, startingOn: queryStart)
                // Another company was opened meanwhile (or they signed out): its own load fills the list.
                guard self.discardEpoch == epoch else { return }
                let list = read.bookings
                // RULEBOOK 1.43.0 §8 (review r318): only a read every query of which the server answered covers a period.
                self.serverCoverage = BookingServerCoverage.afterRead(
                    organizationId: orgId,
                    fromDate: queryStart,
                    readAuthoritative: read.authoritative,
                    listener: self.listenerAuthority
                )
                // RULEBOOK 1.183.0 §17: their own manager bookings had no answer just now (never an error): what is shown
                // stays, and the period gate above waits for the server.
                if read.authoritative || !list.isEmpty || self.managerSiteBookings.isEmpty {
                    self.managerSiteBookings = self.sortedOnce(self.withQueuedChanges(list, organizationId: orgId))
                    OfflineManagerScheduleLocalStore.save(self.managerSiteBookings, organizationId: orgId)
                }
                self.lastLoadAt = Date()
                self.lastLoadFailed = false
                self.smartCache?.markSynced()
                // Review r318: the window the live listener now serves; reports from another window are ignored.
                self.liveWindow = BookingServerCoverage(organizationId: orgId, fromDate: queryStart)
                fb.listenManagerSiteBookings(
                    organizationId: orgId,
                    startingOn: queryStart,
                    // RULEBOOK 1.43.0 §8 (review r318): every snapshot (metadata-only ones included) says whether the
                    // server answered the whole query with no pending local writes; the period gate follows it.
                    onAuthority: { [weak self] authoritative in
                        guard let self,
                              self.firebaseBackend?.currentOrganization?.firestoreDocumentId == orgId,
                              self.liveWindow == BookingServerCoverage(organizationId: orgId, fromDate: queryStart) else { return }
                        self.listenerAuthority = BookingListenerAuthority(
                            organizationId: orgId, fromDate: queryStart, authoritative: authoritative
                        )
                        self.serverCoverage = authoritative ? BookingServerCoverage(organizationId: orgId, fromDate: queryStart) : nil
                    }
                ) { [weak self] remote, fromCache in
                    guard let self else { return }
                    guard WarningsBookingScanScheduler.acceptsListener(
                        listenerOrganizationId: orgId,
                        currentOrganizationId: self.firebaseBackend?.currentOrganization?.firestoreDocumentId,
                        sessionOrganizationId: self.firebaseBackend?.sessionOrganizationId
                    ) else {
                        return
                    }
                    _ = fromCache
                    self.applyRemoteManagerBookings(remote, organizationId: orgId)
                }
                NotificationCenter.default.post(name: self.didChangeNotificationName, object: nil)
            } catch {
                guard self.discardEpoch == epoch else { return }
                NSLog("MANAGER_BOOKINGS_LOAD_FAILED org=%@ error=%@", orgId, error.localizedDescription)
                self.lastLoadFailed = true
                self.serverCoverage = nil
                let cached = OfflineManagerScheduleLocalStore.load(organizationId: orgId)
                if !cached.isEmpty {
                    self.managerSiteBookings = self.sortedOnce(self.withQueuedChanges(cached, organizationId: orgId))
                    self.errorMessage = "Showing cached schedule. Reconnect to refresh."
                } else {
                    self.errorMessage = error.localizedDescription
                    self.managerSiteBookings = []
                }
            }
            self.isLoading = false
            self.finishedLoadOrganizationId = orgId
            if self.reloadIfCurrentLoadFails {
                self.reloadIfCurrentLoadFails = false
                if self.lastLoadFailed { self.loadData(force: true) }
            }
        }
    }

    /// As `BookingStore.signalReturned`. Opened without a signal this list came from the phone and nothing listens yet.
    func signalReturned() {
        switch BookingSignalReturn.decide(
            launched: firebaseBackend?.hasBootstrappedOrgDataLoad == true,
            isLoading: isLoading,
            lastLoadFailed: lastLoadFailed,
            listens: liveWindow != nil
        ) {
        case .nothing: break
        case .readAgain: loadData(force: true)
        case .readAgainIfThisFails: reloadIfCurrentLoadFails = true
        }
    }

    /// RULEBOOK 1.10.0 §2, §16 (`canWriteBooking` / `canDeleteBooking`): a manager books themselves at a job they manage
    /// or at a place with no job; admins anyone anywhere; operatives never.
    private func writeRefusal(_ booking: ManagerSiteBooking, isDelete: Bool = false) -> String? {
        let jobLocation = booking.locationType == .project || booking.locationType == .smallWork
        return JobAccessContext.bookingWriteRefusal(
            collection: "managerSiteBookings",
            userId: booking.userId,
            locationType: booking.locationType.rawValue,
            locationId: jobLocation ? (booking.locationKey ?? booking.locationId.map { WorkDocumentKeys.storedId(for: $0) }) : nil,
            isDelete: isDelete
        )
    }

    /// RULEBOOK 1.41.0 §5: Replace for a manager schedule booking — one checked transaction
    /// (`FirebaseBackend.createBookingReplacing`, `CanonicalBusinessEngine.bookingReplaceWrites`); offline (1.86.0) one
    /// queued outbox item replayed through `offlineReplaceReplayDecision`.
    /// `labourBookings`: the labour bookings on this phone, so a replaced one is resolved from what the person was shown.
    /// The signed-timesheet question first (`CanonicalBusinessEngine.bookingReplaceSignedTimesheetQuestion`), the
    /// overtime reopen notices after (review 1.41 #1, #2). Returns nil when saved, else why nothing was saved.
    func saveBookingReplacing(
        _ booking: ManagerSiteBooking,
        replaces refs: [RulebookBookingReplaceRef],
        labourBookings: [Booking]
    ) async -> String? {
        guard let targets = BookingReplaceTarget.resolve(refs, bookings: labourBookings, managerBookings: managerSiteBookings) else {
            return BookingReplaceMessages.notOnThisPhone
        }
        guard let fb = firebaseBackend, let orgId = fb.resolvedOrganizationIdForOfflineWrites() else {
            return "This booking could not be saved."
        }
        if let refusal = writeRefusal(booking) {
            errorMessage = refusal
            return refusal
        }
        guard OfflinePolicy.isEnabled(.replaceBooking, isOnline: smartCache?.isOnline != false) else {
            return OfflinePolicy.onlineOnlyMessage
        }
        var normalized = booking
        normalized.date = BookingDay.organizationMidnight(for: booking.date)
        normalized.bookedByUserId = fb.currentUser?.uid
        normalized.updatedAt = Date()
        let offline = OfflinePolicy.queuesWhileOffline(.replaceBooking, isOnline: smartCache?.isOnline != false)
        if let stopped = await BookingReplaceNotices.stoppedOnSignedTimesheet(
            targets, organizationId: orgId, firebaseBackend: fb, offline: offline
        ) { return stopped }
        if offline {
            // RULEBOOK 1.86.0 §2 / §5: one queued item; the new booking shows "Pending sync", the replaced ones leave.
            if let problem = OfflineOutboxStore.shared.enqueueReplaceBooking(
                manager: normalized, replacing: targets, organizationId: orgId
            ) {
                errorMessage = problem
                return problem
            }
            BookingReplaceNotices.hideReplacedLocally(targets, organizationId: orgId)
            let gone = Set(targets.filter { $0.ref.collection == "managerSiteBookings" }.map { $0.ref.bookingId.lowercased() })
            managerSiteBookings.removeAll { gone.contains($0.documentKey.lowercased()) }
            applyLocalSave(normalized, organizationId: orgId)
            ScheduleChangeNotifier.postBookingStoreDidChange()
            return nil
        }
        do {
            try await fb.createBookingReplacing(manager: normalized, replacing: targets, organizationId: orgId,
                onLateApply: { BookingReplaceNotices.reopenOvertime(targets, organizationId: orgId) }
            )
        } catch {
            errorMessage = error.localizedDescription
            return error.localizedDescription
        }
        BookingReplaceNotices.reopenOvertime(targets, organizationId: orgId)
        let gone = Set(targets.filter { $0.ref.collection == "managerSiteBookings" }.map { $0.ref.bookingId.lowercased() })
        managerSiteBookings.removeAll { gone.contains($0.documentKey.lowercased()) }
        managerSiteBookings.append(normalized)
        ManagerBookedNotice.saved(normalized, organizationId: orgId)
        // A replaced booking of the other collection leaves that store through its live listener.
        return nil
    }

    /// Returns this save's own outcome (`saveBookingReportingProblem`) for the feedback sound; unchanged writes.
    @discardableResult
    func saveBooking(
        _ booking: ManagerSiteBooking, openedAs opened: ManagerSiteBooking? = nil, replacing: ManagerSiteBooking? = nil
    ) async -> BookingSaveResult {
        await saveBookingReportingProblem(booking, openedAs: opened, replacing: replacing)
    }

    /// RULEBOOK 1.138.1 §1 `bookedByUserId`: the signed-in person on a new booking; kept by an edit, also by one saved as a
    /// new document (`replacing`). A booking that stored nobody still stores nobody.
    static func bookerToStore(
        previous: ManagerSiteBooking?, replacing: ManagerSiteBooking?, signedInUserId: String?
    ) -> String? {
        if let kept = previous ?? replacing { return kept.bookedByUserId }
        return signedInUserId
    }

    /// Feedback (guide §4), read right after `deleteBooking` from what the store shows — writes nothing: still on this
    /// phone → refused; gone but Pending sync → queued; gone → saved (`BookingDeleteOutcome`).
    func deleteOutcome(of booking: ManagerSiteBooking) -> BookingSaveResult {
        BookingDeleteOutcome.decide(
            stillOnPhone: managerSiteBookings.contains(where: { $0.id == booking.id }),
            pendingSync: isPendingSync(booking),
            refusal: errorMessage ?? "This booking could not be deleted."
        )
    }

    /// `saveBooking`, then this save's own outcome: saved, queued as Pending sync, or refused with why (1.33.1 review
    /// item 2, the Scheduling grid's Edit booking). `organizationId`: the organisation captured when Save was pressed;
    /// nothing is written once another organisation is open (`BookingStore.organizationChanged`). `session`: the
    /// save's waits (`BookingWriteSession`). What is written is unchanged. `openedAs`: the booking the form opened with;
    /// only what was changed from it is saved (`BookingWritePatch.managerEdit`).
    @discardableResult
    func saveBookingReportingProblem(
        _ booking: ManagerSiteBooking,
        openedAs opened: ManagerSiteBooking? = nil,
        organizationId capturedOrganizationId: String? = nil,
        session: BookingWriteSession? = nil,
        replacing: ManagerSiteBooking? = nil
    ) async -> BookingSaveResult {
        let notSaved = "This booking could not be saved."
        guard let fb = firebaseBackend else { return .refused(notSaved) }
        let openOrganizationId = fb.resolvedOrganizationIdForOfflineWrites()
        if BookingStore.organizationChanged(captured: capturedOrganizationId, open: openOrganizationId) {
            errorMessage = BookingStore.organizationChangedMessage
            return .refused(BookingStore.organizationChangedMessage)
        }
        guard let orgId = capturedOrganizationId ?? openOrganizationId else { return .refused(notSaved) }
        // 1.33.1: every save is bounded by a session (Quick Add, My Schedule and Daily Overview passed none, so the
        // write waited 15 s for the server and the organisation check had no limit at all).
        let session = session ?? BookingWriteSession(organizationId: orgId)
        var booking = booking
        // RULEBOOK §1: organisation-zone midnight of the picked day (`BookingDay`), never the phone's midnight.
        booking.date = BookingDay.organizationMidnight(for: booking.date)
        if let opened {
            // RULEBOOK 1.9.0 §2: an edit of a booking that is gone is refused as for a labour booking (`BookingStore`).
            // Without a row to compare with it would be written, or wait to be sent, as a new booking.
            guard let live = managerSiteBookings.first(where: { $0.id == booking.id }) else {
                errorMessage = BookingStore.editedBookingGoneMessage
                return .refused(BookingStore.editedBookingGoneMessage)
            }
            booking = BookingWritePatch.managerEdit(booking, openedAs: opened, over: live)
        }
        // Both the job it was on and the job it moves to must be the viewer's, as `BookingStore.updateBooking`.
        let movedFrom = managerSiteBookings.first { $0.id == booking.id && $0.storedLocationId != booking.storedLocationId }
        if let refusal = writeRefusal(booking) ?? movedFrom.flatMap({ writeRefusal($0) }) {
            errorMessage = refusal
            return .refused(refusal)
        }

        var normalizedBooking = booking
        normalizedBooking.updatedAt = Date()
        let key = semanticKey(for: normalizedBooking)

        // One of two stored bookings that already look the same is still edited as before (both are shown since fault 90).
        let alreadyAlike = managerSiteBookings.first(where: { $0.id == normalizedBooking.id }).map { semanticKey(for: $0) == key } ?? false
        let clashesWithOther = !alreadyAlike && managerSiteBookings.contains { other in
            other.id != normalizedBooking.id && semanticKey(for: other) == key
        }
        if pendingSemanticKeys.contains(key) {
            // The same booking is already being saved (a double tap): that save reports it. Review NIT 5: never
            // `.saved`, which would report a save that may still fail as done.
            return .alreadySaving
        }
        if clashesWithOther {
            // Said, never silent (launch data audit #12).
            let message = "This booking is already on the schedule for that day and slot."
            errorMessage = message
            return .refused(message)
        }
        pendingSemanticKeys.insert(key)
        defer { pendingSemanticKeys.remove(key) }

        // RULEBOOK §1 partial writes: an edit writes only what changed against this device's copy;
        // a new booking writes every field.
        let previous = managerSiteBookings.first(where: { $0.id == normalizedBooking.id })
        // RULEBOOK 1.138.1 §1: who made it, set when it is created and kept by an edit.
        normalizedBooking.bookedByUserId = Self.bookerToStore(
            previous: previous, replacing: replacing, signedInUserId: fb.currentUser?.uid
        )
        let changedFields: Set<String>? = previous.map { BookingWritePatch.changedManagerFields(from: $0, to: normalizedBooking) }
        if let changedFields, changedFields.isEmpty { return .saved }
        // RULEBOOK 1.33.0: the copy before this edit, kept with a queued edit for a later offline delete.
        let baseline = previous.map { BookingWritePatch.deleteFingerprint($0) }

        applyLocalSave(normalizedBooking, organizationId: orgId)

        if smartCache?.isOnline == false {
            OfflineOutboxStore.shared.enqueueSaveManagerSiteBooking(
                normalizedBooking, changedFields: changedFields, organizationId: orgId, baselineFingerprint: baseline,
                previous: previous
            )
            return .queued(BookingStore.pendingSyncMessage)
        }

        do {
            #if DEBUG
            if let seam = saveWriteTestSeam {
                try await seam(normalizedBooking, changedFields)
            } else {
                try await fb.saveManagerSiteBooking(normalizedBooking, organizationId: orgId, changedFields: changedFields, session: session)
            }
            #else
            try await fb.saveManagerSiteBooking(normalizedBooking, organizationId: orgId, changedFields: changedFields, session: session)
            #endif
            // RULEBOOK 1.33.0 §25 reopen: an edit may reopen the PAYE overtime line (best effort, after the write).
            if let previous {
                // One notice per change: an older queued edit of this booking replays later, silently.
                OfflineOutboxStore.shared.clearManagerSiteReopenBaseline(bookingId: normalizedBooking.id)
                OvertimeReopenNotice.managerSite(before: previous, after: normalizedBooking, organizationId: orgId)
            } else if replacing == nil {
                ManagerBookedNotice.saved(normalizedBooking, organizationId: orgId)
            }
            loadData(force: true)
            return .saved
        } catch {
            session.note(error)
            if FirestoreWriteAck.isPendingInSDK(error) {
                // 1.33.1: the server did not confirm in time. Firestore holds the write and delivers it (later writes to
                // this booking go after it): Pending sync, and never a second copy in the app outbox.
                // RULEBOOK 1.33.0 §25 reopen: told when the server confirms the edit (also late), never if it refuses.
                if let previous, changedFields != nil {
                    let after = normalizedBooking
                    SDKPendingWrites.shared.whenConfirmed(ticket: FirestoreWriteAck.pendingTicket(error)) {
                        OfflineOutboxStore.shared.clearManagerSiteReopenBaseline(bookingId: after.id)
                        OvertimeReopenNotice.managerSite(before: previous, after: after, organizationId: orgId)
                    }
                } else if previous == nil, replacing == nil {
                    let created = normalizedBooking
                    SDKPendingWrites.shared.whenConfirmed(ticket: FirestoreWriteAck.pendingTicket(error)) {
                        ManagerBookedNotice.saved(created, organizationId: orgId)
                    }
                }
                errorMessage = BookingStore.pendingSyncMessage
                return .queued(BookingStore.pendingSyncMessage)
            } else if OfflineWriteSupport.shouldQueue(error: error, isOnline: smartCache?.isOnline ?? true) {
                OfflineOutboxStore.shared.enqueueSaveManagerSiteBooking(
                    normalizedBooking, changedFields: changedFields, organizationId: orgId, baselineFingerprint: baseline,
                    previous: previous
                )
                errorMessage = "Saved locally. Will sync when you're back online."
                return .queued(BookingStore.pendingSyncMessage)
            } else {
                // As a labour booking (`BookingStore.performWrites`): a refused create is never on the server, so it
                // leaves this phone whatever the reason. A refused edit comes back from the listener with the server's
                // values.
                let isCreate = changedFields == nil
                let isFinal = BookingWritePatch.isRefusedFinal(error, isCreate: isCreate)
                if isCreate || isFinal { dropLocalBooking(id: normalizedBooking.id, savedTo: orgId) }
                // Final for an edit: deleted on another device, or not allowed; the server's copy (or none) is shown.
                if isFinal && !isCreate { loadData(force: true) }
                let message = isFinal ? CanonicalBusinessEngine.bookingReplayRefusedMessage : error.localizedDescription
                errorMessage = message
                return .refused(message)
            }
        }
    }

    /// RULEBOOK 1.33.0 §2 (owner decision 4 Nov "Offline delete on iOS"): deletes a manager schedule booking with its
    /// tombstone; offline it is queued with `bookingDeleteFingerprint` (under the stored document id, so a lower-case id
    /// web wrote is deleted under its own spelling) and shows "Pending sync". Created and deleted offline sends nothing.
    /// `cancelledNotice`: set when this delete is not a cancellation (RULEBOOK 1.138.1 §13, `BookingCancelledNoticeHold`).
    func deleteBooking(_ booking: ManagerSiteBooking, cancelledNotice: BookingCancelledNoticeHold? = nil) async {
        let action = OfflinePolicy.deleteAction(collection: "managerSiteBookings")
        guard OfflinePolicy.isEnabled(action, isOnline: smartCache?.isOnline ?? true) else {
            errorMessage = OfflinePolicy.onlineOnlyMessage
            return
        }
        guard let fb = firebaseBackend else { return }
        guard let orgId = fb.resolvedOrganizationIdForOfflineWrites() else { return }
        if let refusal = writeRefusal(booking, isDelete: true) {
            errorMessage = refusal
            return
        }
        let fingerprint = BookingWritePatch.deleteFingerprint(booking)

        managerSiteBookings.removeAll { $0.id == booking.id }
        OfflineManagerScheduleLocalStore.remove(bookingId: booking.id, organizationId: orgId)
        NotificationCenter.default.post(name: didChangeNotificationName, object: nil)
        ScheduleChangeNotifier.postBookingStoreDidChange()
        warnIfOnSignedTimesheet(booking, organizationId: orgId)

        // 1.33.1: a booking whose create is still in Firestore's queue is deleted through Firestore (after it), never
        // through the app outbox (`BookingStore.deleteRoute`). Review fix 3: so is one whose queued write the outbox is
        // replaying right now.
        let outbox = OfflineOutboxStore.shared
        // RULEBOOK 1.86.0 `dropLocal`: the new booking of a queued Replace, deleted before it was sent.
        if outbox.dropQueuedReplace(newBookingId: booking.id) { return }
        let replayInFlight = outbox.isInFlight(bookingId: booking.id)
        let pendingInFirestore = replayInFlight
            || SDKPendingWrites.shared.contains(collection: "managerSiteBookings", documentId: booking.documentKey)
        if BookingStore.deleteRoute(
            queuesWhileOffline: OfflinePolicy.queuesWhileOffline(action, isOnline: smartCache?.isOnline ?? true),
            pendingInFirestore: pendingInFirestore
        ) == .outbox {
            outbox.enqueueDeleteManagerSiteBooking(
                booking, fingerprint: fingerprint, organizationId: orgId, sendsCancelledNotice: cancelledNotice?.isReleased ?? true
            )
            return
        }
        if replayInFlight {
            await outbox.waitUntilNotInFlight(bookingId: booking.id, timeoutSeconds: FirestoreWriteAck.defaultTimeoutSeconds)
        }

        // 1.33.1 review item 5: as `BookingStore.deleteBooking` — a queued change of this booking is taken out (RULEBOOK
        // §2), so it never replays after the delete; a create queued offline means nothing is sent. Review fix 1: a
        // delete that is refused or fails puts the entries back (`requeueBookingSaves`).
        let taken = outbox.takeQueuedBookingSaves(bookingId: booking.id)
        var queuedFingerprint = fingerprint
        switch taken.kind {
        case .create where !pendingInFirestore:
            return
        case .edit(let baseline):
            queuedFingerprint = baseline ?? fingerprint
        case .nothing, .create:
            break
        }

        let applied = FirebaseBackend.BookingDeleteApplied()
        do {
            // Deletes and writes the `deletedBookings` tombstone in one batch (RULEBOOK §2).
            if pendingInFirestore {
                // Bounded: a delete not confirmed in time is still with Firestore (Pending sync). Refused after its
                // wait timed out: the queued changes go back (review fix 1).
                let takenEntries = taken.entries
                do {
                    try await FirestoreWriteAck.run(
                        pendingKey: SDKPendingWrites.key(organizationId: orgId, collection: "managerSiteBookings", documentId: booking.documentKey),
                        onSettledAfterTimeout: { error in
                            if error != nil {
                                OfflineOutboxStore.shared.requeueBookingSaves(takenEntries)
                            } else {
                                // #209 review item 2: a delete Firestore held is announced only once the server has it.
                                OvertimeReopenNotice.managerSite(before: booking, after: nil, organizationId: orgId)
                                if applied.value { BookingCancelledNotice.managerSite(booking, organizationId: orgId, hold: cancelledNotice) }
                            }
                        }
                    ) {
                        applied.value = try await fb.deleteManagerSiteBooking(booking, organizationId: orgId)
                    }
                } catch is FirestoreWriteAck.TimedOut {
                    print("🔥🔥🔥 DEBUG: Manager schedule delete of \(booking.documentKey) is with Firestore, pending sync")
                    loadData(force: true)
                    return
                }
            } else {
                applied.value = try await fb.deleteManagerSiteBooking(booking, organizationId: orgId)
            }
            // RULEBOOK 1.33.0 §25 reopen (best effort, after the delete).
            OvertimeReopenNotice.managerSite(before: booking, after: nil, organizationId: orgId)
            // RULEBOOK 1.138.1 §13: the booker and the job's managers, only when this call deleted it.
            if applied.value { BookingCancelledNotice.managerSite(booking, organizationId: orgId, hold: cancelledNotice) }
            loadData(force: true)
        } catch {
            if OfflineWriteSupport.shouldQueue(error: error, isOnline: smartCache?.isOnline ?? true),
               OfflinePolicy.availability(action) == .allowedOffline {
                // The connection dropped: the delete waits in the outbox with its tombstone (§2).
                outbox.enqueueDeleteManagerSiteBooking(
                    booking, fingerprint: queuedFingerprint, organizationId: orgId,
                    sendsCancelledNotice: cancelledNotice?.isReleased ?? true
                )
                return
            }
            // Refused: the server still has it, so put it back on screen, with its queued edit (review fix 1).
            outbox.requeueBookingSaves(taken.entries)
            errorMessage = error.localizedDescription
            applyLocalSave(booking, organizationId: orgId)
            ScheduleChangeNotifier.postBookingStoreDidChange()
        }
    }

    /// `bookingDeleteSignedTimesheetWarning` for the person's timesheets: shown once, the delete still goes ahead.
    private func warnIfOnSignedTimesheet(_ booking: ManagerSiteBooking, organizationId: String) {
        guard let fb = firebaseBackend else { return }
        // Every id the booked person goes by, sheets without `userId` too (guardrail 1, as web).
        let userIds = SignedTimesheetPeople.timesheetUserIds(personId: booking.userId)
        guard !userIds.isEmpty else { return }
        let dayKey = OrganizationRulebookContext.dayKey(booking.date)
        Task { @MainActor in
            let sheets = await fb.signedTimesheetCandidates(organizationId: organizationId, userIds: userIds)
            if let warning = CanonicalBusinessEngine.bookingDeleteSignedTimesheetWarning(dayKey: dayKey, sheets: sheets) {
                OfflineOutboxStore.shared.lastNoticeMessage = warning
            }
        }
    }

    private func applyLocalSave(_ booking: ManagerSiteBooking, organizationId: String) {
        if !managerSiteBookings.contains(where: { $0.id == booking.id }) {
            managerSiteBookings.append(booking)
        } else {
            managerSiteBookings = managerSiteBookings.map { $0.id == booking.id ? booking : $0 }
        }
        managerSiteBookings = sortedOnce(managerSiteBookings)
        OfflineManagerScheduleLocalStore.save(managerSiteBookings, organizationId: organizationId)
        NotificationCenter.default.post(name: didChangeNotificationName, object: nil)
    }

    /// RULEBOOK 1.183.0 §17: the server's "none" is the answer, for everybody as for operatives' bookings: the last day taken
    /// off must leave the schedule. (A snapshot from this phone's copy that is empty never gets here.)
    func applyRemoteManagerBookings(_ remote: [ManagerSiteBooking], organizationId: String) {
        // RULEBOOK 1.33.0 §2: a queued delete stays gone until the outbox replays it.
        let remote = withoutQueuedDeletes(remote, organizationId: organizationId)
        // RULEBOOK 1.190.0 §2: their own waiting changes stay on screen over the server's list.
        let next = sortedOnce(withQueuedChanges(remote, organizationId: organizationId))
        let incoming = next.sorted { $0.id.uuidString < $1.id.uuidString }
        let current = managerSiteBookings.sorted { $0.id.uuidString < $1.id.uuidString }
        if incoming.count == current.count {
            let same = zip(incoming, current).allSatisfy { lhs, rhs in
                lhs.id == rhs.id && lhs.updatedAt == rhs.updatedAt && lhs.timeSlot == rhs.timeSlot
                    && lhs.locationType == rhs.locationType && lhs.locationId == rhs.locationId
                    && lhs.workStartTime == rhs.workStartTime && lhs.workEndTime == rhs.workEndTime
                    && lhs.userId == rhs.userId
                    && lhs.isBreakRemoved == rhs.isBreakRemoved && lhs.otMultiplierOverride == rhs.otMultiplierOverride
            }
            if same { return }
        }
        managerSiteBookings = next
        OfflineManagerScheduleLocalStore.save(next, organizationId: organizationId)
        lastLoadAt = Date()
        NotificationCenter.default.post(name: didChangeNotificationName, object: nil)
        ScheduleChangeNotifier.postBookingStoreDidChange()
    }

    func bookings(for userId: String, on date: Date) -> [ManagerSiteBooking] {
        let cal = OrganizationRulebookContext.calendar
        return managerSiteBookings.filter {
            $0.userId == userId && cal.isDate($0.date, inSameDayAs: date)
        }
    }

    func myBookings(on date: Date, matching accountIds: Set<String> = []) -> [ManagerSiteBooking] {
        var ids = accountIds
        if let uid = firebaseBackend?.currentUser?.uid {
            let trimmed = uid.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { ids.insert(trimmed) }
        }
        guard !ids.isEmpty else { return [] }
        let cal = OrganizationRulebookContext.calendar
        return managerSiteBookings.filter {
            ids.contains($0.userId) && cal.isDate($0.date, inSameDayAs: date)
        }
    }

    /// RULEBOOK 1.20.2 §2: two stored bookings are the same booking only by `bookingRequestIdentity` (same person,
    /// day, slot, place and — for custom hours — the same start, finish and break; and the same overtime rate, 1.125.0).
    /// The stored-field key below is the fallback when the script did not answer.
    private func semanticKey(for booking: ManagerSiteBooking) -> String {
        if let identity = CanonicalBusinessEngine.bookingRequestIdentity(booking.bookingRequest) { return identity }
        return legacySemanticKey(for: booking)
    }

    private func legacySemanticKey(for booking: ManagerSiteBooking) -> String {
        let day = OrganizationRulebookContext.calendar.startOfDay(for: booking.date).timeIntervalSince1970
        let locationKey = booking.locationId?.uuidString ?? (booking.customLocationName?.lowercased() ?? booking.locationType.rawValue)
        let ws = booking.workStartTime ?? ""
        let we = booking.workEndTime ?? ""
        let br = booking.isBreakRemoved ? "1" : "0"
        let rate = booking.otMultiplierOverride.map { "\($0)" } ?? ""
        return "\(booking.userId)|\(Int(day))|\(booking.timeSlot.rawValue)|\(booking.locationType.rawValue)|\(locationKey)|\(ws)|\(we)|\(br)|\(rate)"
    }

    /// The bookings by day and time, each stored booking once (its newest copy). Two stored bookings that look the same
    /// (same person, place, day and times) are both shown, as the website shows them, and nothing here deletes either: a
    /// person decides which one goes (owner 24 Dec, fault 90).
    func sortedOnce(_ bookings: [ManagerSiteBooking]) -> [ManagerSiteBooking] {
        var latestById: [UUID: ManagerSiteBooking] = [:]
        for booking in bookings {
            if let existing = latestById[booking.id], existing.updatedAt > booking.updatedAt { continue }
            latestById[booking.id] = booking
        }
        let policy = OrgPayrollTimePolicy.default
        return latestById.values.sorted { lhs, rhs in
            let cal = OrganizationRulebookContext.calendar
            if cal.startOfDay(for: lhs.date) == cal.startOfDay(for: rhs.date) {
                let ka = lhs.minutesSortKey(policy: policy)
                let kb = rhs.minutesSortKey(policy: policy)
                if ka != kb { return ka < kb }
                if lhs.timeSlot != rhs.timeSlot { return lhs.timeSlot.rawValue < rhs.timeSlot.rawValue }
                // Two that look the same keep their places from one load to the next.
                return lhs.id.uuidString < rhs.id.uuidString
            }
            return lhs.date < rhs.date
        }
    }
}
