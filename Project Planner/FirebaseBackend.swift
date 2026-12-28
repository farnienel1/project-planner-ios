import Foundation
import FirebaseAuth
import FirebaseCore
import FirebaseFirestore
#if canImport(FirebaseMessaging)
import FirebaseMessaging
#endif
#if canImport(UIKit)
import UIKit
#endif
#if canImport(FirebaseStorage)
import FirebaseStorage
#endif
@preconcurrency import FirebaseFirestoreInternal
import Combine

// MARK: - Firestore field normalization

/// Resolves `organizationId` whether stored as String, DocumentReference, or legacy path strings.
func organizationIdFromFirestore(_ value: Any?) -> String? {
    if let ref = value as? DocumentReference {
        let id = ref.documentID.trimmingCharacters(in: .whitespacesAndNewlines)
        return id.isEmpty ? nil : id
    }
    if let s = value as? String {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return nil }
        if t.contains("/") {
            return String(t.split(separator: "/").last ?? Substring(t))
        }
        return t
    }
    return nil
}

func organizationIdsMatch(_ lhs: String?, _ rhs: String?) -> Bool {
    guard let left = lhs?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
          let right = rhs?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
          !left.isEmpty,
          !right.isEmpty else {
        return false
    }
    return left == right
}

/// Firestore often delivers booleans as `Bool`, as `NSNumber` (0/1), or as `"true"` / `"1"`.
/// `as? Bool` only accepts a real boolean, so a number or string becomes "missing" and the roster hides that person.
nonisolated func firestoreBool(_ value: Any?) -> Bool? {
    if let bool = value as? Bool { return bool }
    if let number = value as? NSNumber { return number.boolValue }
    if let int = value as? Int { return int != 0 }
    if let int = value as? Int64 { return int != 0 }
    if let double = value as? Double { return double != 0 }
    if let string = value as? String {
        switch string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "true", "yes", "1": return true
        case "false", "no", "0": return false
        default: return nil
        }
    }
    return nil
}

/// Firestore dates arrive as Timestamps, ISO strings, `yyyy-MM-dd`, epoch numbers, or `{seconds:}` maps.
nonisolated func firestoreDate(_ value: Any?) -> Date? {
    if let timestamp = value as? Timestamp { return timestamp.dateValue() }
    if let date = value as? Date { return date }
    if let map = value as? [String: Any] {
        let seconds = (map["seconds"] as? NSNumber)?.doubleValue
            ?? (map["_seconds"] as? NSNumber)?.doubleValue
            ?? (map["seconds"] as? Double)
            ?? (map["_seconds"] as? Double)
        if let seconds {
            return Date(timeIntervalSince1970: seconds)
        }
    }
    if let number = value as? NSNumber {
        return firestoreDate(fromEpoch: number.doubleValue)
    }
    if let number = value as? Double {
        return firestoreDate(fromEpoch: number)
    }
    if let number = value as? Int {
        return firestoreDate(fromEpoch: Double(number))
    }
    if let text = value as? String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        if let parsed = ISO8601DateFormatter().date(from: trimmed) { return parsed }
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let parsed = withFraction.date(from: trimmed) { return parsed }
        let day = DateFormatter()
        day.calendar = Calendar(identifier: .gregorian)
        day.locale = Locale(identifier: "en_US_POSIX")
        day.timeZone = TimeZone(secondsFromGMT: 0)
        for format in ["yyyy-MM-dd", "yyyy/MM/dd", "dd/MM/yyyy", "dd-MM-yyyy"] {
            day.dateFormat = format
            guard let parsed = day.date(from: trimmed) else { continue }
            // RULEBOOK §1 `documentDayKey` (1.166.0): a plain "2026-07-15" is that day in every time zone, so it is that
            // day's midnight in the company's zone, as `timesheetStoredStartDayKey` reads a pay run's start. Midnight UTC
            // is the day before there for a company in the Americas.
            return format == "yyyy-MM-dd" ? OrganizationRulebookContext.date(fromDayKey: trimmed) ?? parsed : parsed
        }
    }
    return nil
}

private nonisolated func firestoreDate(fromEpoch value: Double) -> Date? {
    guard value > 0 else { return nil }
    let seconds = value > 10_000_000_000 ? value / 1000 : value
    return Date(timeIntervalSince1970: seconds)
}

/// Result of reading one `users/{id}` document from the server while deciding whether they may leave the roster.
enum OrganizationUserProbe {
    case present(AppUser)
    case confirmedMissing
    /// The rules refused this document. That is not proof it still exists.
    case permissionDenied
    case unconfirmed
}

/// Shared by `FirebaseBackend` and its membership extension (separate file).
func normalizedOrganizationId(_ organizationId: String) -> String {
    organizationId.trimmingCharacters(in: .whitespacesAndNewlines)
}

private func isOfflineNetworkError(_ error: Error) -> Bool {
    let nsError = error as NSError
    if nsError.domain == NSURLErrorDomain {
        switch nsError.code {
        case NSURLErrorNotConnectedToInternet,
             NSURLErrorNetworkConnectionLost,
             NSURLErrorTimedOut,
             NSURLErrorCannotConnectToHost,
             NSURLErrorCannotFindHost,
             NSURLErrorDNSLookupFailed,
             NSURLErrorInternationalRoamingOff,
             NSURLErrorDataNotAllowed,
             NSURLErrorCallIsActive:
            return true
        default:
            break
        }
    }
    if nsError.domain == "FIRFirestoreErrorDomain" {
        // 4 deadline exceeded, 8 resource exhausted, 13 internal, 14 unavailable
        if [4, 8, 13, 14].contains(nsError.code) { return true }
    }
    if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
        if isOfflineNetworkError(underlying) { return true }
    }
    let message = nsError.localizedDescription.lowercased()
    if message.contains("offline") { return true }
    if message.contains("network") { return true }
    if message.contains("unavailable") { return true }
    if message.contains("local cache") { return true }
    if message.contains("failed to get document from server") { return true }
    if message.contains("failed to get documents from server") { return true }
    if message.contains("the internet connection appears to be offline") { return true }
    return false
}

// MARK: - Firebase Backend Manager

@MainActor
class FirebaseBackend: ObservableObject {
    @Published var isAuthenticated = false
    @Published var currentUser: FirebaseAuth.User? {
        // Someone is signed in: until their profile loads, the warning and Daily Overview scopes show nobody
        // (`JobAccessContext.viewerPending`), never the whole company.
        didSet { JobAccessContext.updateSignedIn(currentUser != nil) }
    }
    /// The pay-rate history the timesheet pages have read (`loadOperativeDayRateHistory`, `keepsRead`).
    private var payHistoryRead = PayHistoryRead()
    @Published var isLoading = false
    @Published var errorMessage: String?
    /// What a person reads when the open company could not be read or is not known yet; the cause goes to the print.
    nonisolated static let companyNotOpenedMessage = "This company could not be opened. Check your connection and try again."
    /// Why the last Add User invitation email was not sent (nil when it was): the invitation itself is created, so
    /// Add User says the email failed instead of "An invitation email has been sent" (review of #242).
    @Published var lastInviteEmailProblem: String?
    /// Bumped on every change to `currentOrganization` (settings, working hours, schedule options), so answers built
    /// from it can be memoised per revision.
    private(set) var organizationRevision = 0
    @Published var currentOrganization: Organization? {
        didSet {
            organizationRevision &+= 1
            if currentOrganization != nil { sessionHasNoOrganization = false }
            OrganizationDocumentAbbreviation.update(from: currentOrganization)
            OrganizationRulebookContext.update(from: currentOrganization)
            // RULEBOOK 1.120.0 §5: the open organisation's bank holidays, for Warnings, Home, Book labour and Daily
            // Overview (nobody is unbooked on one); a switch drops the previous company's dates first.
            BankHolidayService.shared.organizationDidChange(currentOrganization)
            // Users parsed before the organisation's leave defaults were known (`annualLeaveDefaultsPending` from
            // `CanonicalBusinessEngine.parseUserDocument`) are read again once they arrive or change.
            if let next = currentOrganization {
                let sameOrganization = oldValue != nil
                    && organizationIdsMatch(oldValue?.firestoreDocumentId, next.firestoreDocumentId)
                let defaultsChanged = sameOrganization
                    && oldValue?.settings.annualLeaveDefaults != next.settings.annualLeaveDefaults
                if !sameOrganization || defaultsChanged {
                    NotificationCenter.default.post(
                        name: .organizationAnnualLeaveDefaultsDidChange,
                        object: nil,
                        userInfo: ["changed": defaultsChanged]
                    )
                }
            }
        }
    }
    @Published var userRole: UserRole = .basic
    /// RULEBOOK 1.12.2 §11: the open organisation's `members` map (uid → role) from the live `organizations/{orgId}`
    /// listener, keyed by that organisation id so another company's map is never read after a switch. Input to
    /// `accountTypeSyncState` in Manage Users and Edit User.
    /// `hasMap` is false when the organisation document stores no `members` map at all (rulebook 1.132.0, row 5: such a
    /// company flags nobody as partly saved); `members` is then empty.
    @Published var organizationMembersSnapshot: (organizationId: String, members: [String: String], hasMap: Bool)?
    /// True when the session chooser answered that the signed-in account belongs to no organisation and recovery did
    /// not find one. The root shows "You're not a member of an organisation yet" instead of an empty Home.
    @Published var sessionHasNoOrganization = false
    /// Set after the root shell has kicked off the first org-wide store load (prevents duplicate parallel reloads on launch).
    @Published var hasBootstrappedOrgDataLoad = false
    /// True while `PlannerStoreWiring.bootstrapOrgDataIfNeeded` is in flight (including waiting for org).
    /// Prevents a second caller from starting another full bootstrap after the wait loop yields.
    var isBootstrappingOrgDataLoad = false
    /// While `Date() < launchQuietUntil`, skip heavy post-launch work (warnings, reminder storms).
    /// Set when home-critical bootstrap finishes so Holidays publishing cannot immediately freeze Home.
    var launchQuietUntil: Date?
    /// The organisation whose `organizations/{orgId}` document (warning detection, payment runs, working hours,
    /// material cut-off) has been read by the live listener or a server read. Warnings wait for it
    /// (`WarningInputsReadiness`) so defaults are never scanned or shown as the organisation's settings.
    @Published private(set) var warningSettingsLoadedOrganizationId: String?
    /// The warnings scan's bounded server read of `organizations/{orgId}` (`refreshWarningDetectionFromServer`): out,
    /// answered, or unanswered. The Warnings screen says "Weak signal" only when something like this is really still
    /// coming from the server (`WarningsWeakSignal.note`). Not published.
    private(set) var warningOrganizationRead = WarningOrganizationReadState()

    /// Whether the open organisation's warnings read is unanswered or has been out a while.
    func warningOrganizationReadIsWaiting(now: Date = Date()) -> Bool {
        warningOrganizationRead.isWaitingForServer(currentOrganizationId: currentOrganization?.firestoreDocumentId, now: now)
    }
    /// True while the user is moving from one organisation to another. Root shows the login splash.
    @Published var isSwitchingOrganization = false
    /// Bumped when Settings or the deactivated gate asks to switch. Root performs the switch.
    @Published var organizationSwitchToken: UUID?
    var organizationSwitchTargetId: String?
    @Published var organizationSwitchErrorMessage: String?
    /// While set, store loads must not restore the previous organisation from memory or disk.
    var suppressStaleOrganizationCache = false
    /// The job collections (`projects`, `smallWorks`) whose last whole read this phone's own copy answered, because the
    /// server did not (RULEBOOK 1.176.0 §7: the Weekly report is not built from such a list).
    private(set) var jobCollectionsReadFromCache: Set<String> = []
    
    /// Lazy so `FirebaseBackend` can be constructed before `application(_:didFinishLaunchingWithOptions:)` calls `FirebaseApp.configure()`.
    /// `internal` so `FirebaseBackend+OrganizationMembership` (separate file) can use the same clients.
    lazy var auth: Auth = Auth.auth()
    lazy var db: Firestore = Firestore.firestore()
    #if canImport(FirebaseStorage)
    lazy var storage: Storage = Storage.storage()
    #endif
    private var authHandle: AuthStateDidChangeListenerHandle?
    /// RULEBOOK 1.32.4 §16: the one `users/{uid}/private/authClaims` marker listener (`FirebaseBackend+AuthClaims`).
    let authClaimsMarkerWatch = AuthClaimsMarkerWatch()
    /// Single-flight attach: `await` yields MainActor, so a second caller must wait instead of starting a parallel `perform` (duplicate listeners / races).
    private var authAttachInProgress = false
    
    // Local storage keys. The company this phone reopens is `cached_organizationId`
    // (`IOS_SESSION_ORGANIZATION_STORAGE_KEY`). The owner uid is only so a different
    // account can clear that one slot; it is not a second organisation id.
    private let organizationIdKey = "cached_organizationId"
    private let organizationNameKey = "cached_organizationName"
    private let organizationOwnerUserIdKey = "cached_organizationOwnerUserId"
    /// Company `chooseSessionOrganization` has opened for this process. Booking snapshots for this id are applied.
    var sessionOrganizationId: String = ""
    /// False when the script's `persistOrganizationId` is null, so a user-document company is not written into `cached_organizationId`.
    var persistRememberedOrganizationId = true
    /// Last switcher rows. A finished members query still keeps these, plus the remembered company and the user-document company.
    var listedOrganizationMemberships: [OrgMembershipSummary] = []

    struct OperativeProfileMetadata {
        let userId: String
        let assignedManagerUserId: String?
        let dayRate: Double?
        /// `day` / `hourly` from `parseOperativeProfileDocument` (an hourly mirror stays hourly).
        var payBasis: String? = nil
        var hourlyRate: Double? = nil
        var assignedManagerUserIds: [String] = []
    }
    
    /// Breaks recover → loadUserOrganization → org read fails → recover again loops (see firestore org self-read rules).
    private var suppressOrganizationReadPermissionRecovery = false
    /// Prevents parallel org load/recovery storms from multiple stores/views.
    private(set) var organizationLoadInProgress = false
    /// Recover is kicked from org load, stores, and the root shell. Never allow those to stack a full scan.
    var isRecoveringOrganizationLink = false
    /// How many of this person's waiting changes the last sign-out the app made kept on this phone.
    private(set) var keptChangesAtLastSignOut = 0
    /// The signed-in person's notification switches as they are stored, read raw: one never stored is not in it (the
    /// screen shows the default). Nil until they were read.
    private(set) var storedNotificationSwitches: (userId: String, stored: [String: Any])?
    /// De-duplicates `organizationDidLoad` broadcasts for the same org within a short window.
    private var lastOrganizationDidLoadBroadcastOrgId: String?
    private var lastOrganizationDidLoadBroadcastAt: Date?
    private var organizationDocumentListener: ListenerRegistration?
    private var organizationDocumentListenerTarget: String?
    /// Which attach of the settings listener is current, so a late failure of a replaced one changes nothing.
    private var organizationDocumentListenerGeneration = UUID()
    private var bookingsLiveListener: ListenerRegistration?
    private var bookingsLiveListenerTarget: String?
    /// Counts from the last booking read: how many documents the shared parser kept or refused.
    @Published private(set) var lastBookingDecodeReport: BookingDecodeReport?
    private var managerScheduleLiveListener: ListenerRegistration?
    private var managerScheduleLiveListenerTarget: String?
    /// RULEBOOK 1.10.0 §17: the last `listenBookings` / `listenManagerSiteBookings` request, run again when the read
    /// plan changes (`jobReadPlanDidChange`) so the listeners follow the visible jobs.
    var bookingsLiveRequest: (@MainActor () -> Void)?
    var managerScheduleLiveRequest: (@MainActor () -> Void)?
    /// RULEBOOK 1.38.0 §27 (data check): the `startingOn` of the last booking / manager schedule listener request, so
    /// the server count runs exactly the listener's query (`bookingReadSources`). `.some(nil)` = every date.
    private(set) var dataParityBookingsListenStart: Date??
    private(set) var dataParityManagerScheduleListenStart: Date??
    var jobReadPlanObserver: NSObjectProtocol?
    /// Every other organisation-scoped live listener (`OrgLiveListeners.swift`). Emptied with the schedule
    /// listeners on an organisation switch and on sign-out.
    let liveListeners = OrgListenerRegistry()
    /// Lower bound of the launch booking and manager-site listeners. Nil with `scheduleHistoryIsFull` means every date.
    var scheduleHistoryStart: Date?
    private var scheduleHistoryIsFull = false
    /// Inbox ids already accepted for an only-if-missing write. A token refresh must not write the same row twice.
    private var acceptedMissingNotificationIds = Set<String>()
    /// The FCM token this device last wrote to the signed-in account, so sign-out can remove it (RULEBOOK §13).
    private var registeredPushToken: String?
    /// `userEmails` documents confirmed missing. A second launch lookup does not retry them.
    private var userEmailClaimMisses = Set<String>()
    /// True when `organizations/{orgId}.settings.myScheduleOptions` exists in Firestore.
    /// Writable from membership helpers in `FirebaseBackend+OrganizationMembership`.
    var organizationHasFirestoreMyScheduleOptions = false

    /// Ensures org id is non-empty and org document is readable before subcollection reads.
    func ensureReadableOrganization(_ organizationId: String) async throws -> String {
        let trimmedOrgId = normalizedOrganizationId(organizationId)
        guard !trimmedOrgId.isEmpty else {
            print("🔥🔥🔥 DEBUG: ❌ Refusing Firebase read with empty organizationId")
            throw NSError(
                domain: "FirebaseBackend",
                code: 400,
                userInfo: [NSLocalizedDescriptionKey: Self.companyNotOpenedMessage]
            )
        }
        do {
            _ = try await getDocumentWithServerTimeoutAndCacheFallback(
                db.collection("organizations").document(trimmedOrgId)
            )
        } catch {
            let nsError = error as NSError
            if nsError.domain == "FIRFirestoreErrorDomain" && nsError.code == 7 {
                // Some deployments deny org root read while allowing subcollection access.
                // Do not block projects/smallWorks/clients/operatives reads in that case.
                print("🔥🔥🔥 DEBUG: ⚠️ Org root read denied for \(trimmedOrgId), continuing with subcollection reads")
                return trimmedOrgId
            }
            if isOfflineNetworkError(error) {
                print("🔥🔥🔥 DEBUG: ⚠️ Org root offline/cache miss for \(trimmedOrgId), continuing with subcollection reads")
                return trimmedOrgId
            }
            throw error
        }
        return trimmedOrgId
    }

    func isFirestorePermissionDenied(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == "FIRFirestoreErrorDomain" && nsError.code == 7
    }

    @MainActor
    func broadcastOrganizationDidLoadIfNeeded(force: Bool = false) {
        guard let orgId = currentOrganization?.firestoreDocumentId else { return }
        let now = Date()
        if !force,
           lastOrganizationDidLoadBroadcastOrgId == orgId,
           let lastAt = lastOrganizationDidLoadBroadcastAt,
           now.timeIntervalSince(lastAt) < 1.5 {
            return
        }
        lastOrganizationDidLoadBroadcastOrgId = orgId
        lastOrganizationDidLoadBroadcastAt = now
        startOrganizationDocumentListener(organizationId: orgId)
        NotificationCenter.default.post(name: .organizationDidLoad, object: nil)
    }

    /// Starts an organisation switch on the root shell so the login splash can cover the app
    /// and the work is not cancelled when Settings is removed from the screen.
    func queueOrganizationSwitch(to organizationId: String) {
        let trimmed = normalizedOrganizationId(organizationId)
        guard !trimmed.isEmpty else { return }
        guard !isSwitchingOrganization else { return }
        organizationSwitchErrorMessage = nil
        organizationSwitchTargetId = trimmed
        isSwitchingOrganization = true
        organizationSwitchToken = UUID()
    }

    private func stopOrganizationDocumentListener() {
        // Review of #246: the first settings-listener attach at launch (no organisation listened to before) is not
        // a switch — the job access context and the viewer already belong to this company and are kept.
        let wasListening = !(organizationDocumentListenerTarget ?? "").isEmpty
        organizationDocumentListener?.remove()
        organizationDocumentListener = nil
        organizationDocumentListenerTarget = nil
        organizationMembersSnapshot = nil
        warningSettingsLoadedOrganizationId = nil
        stopScheduleLiveListeners(resetsJobAccess: wasListening)
    }

    /// RULEBOOK 1.38.0 §27 self-heal: removes the booking (or manager schedule) listener and asks for it again, so its
    /// first snapshot is a fresh read. False when no listener was requested.
    @discardableResult
    func reattachScheduleListenerForDataCheck(collection: String) -> Bool {
        if collection == "bookings" {
            guard let request = bookingsLiveRequest else { return false }
            bookingsLiveListener?.remove()
            bookingsLiveListener = nil
            bookingsLiveListenerTarget = nil
            request()
            return true
        }
        guard let request = managerScheduleLiveRequest else { return false }
        managerScheduleLiveListener?.remove()
        managerScheduleLiveListener = nil
        managerScheduleLiveListenerTarget = nil
        request()
        return true
    }

    func stopScheduleLiveListeners(resetsJobAccess: Bool = true) {
        dataParityBookingsListenStart = nil
        dataParityManagerScheduleListenStart = nil
        DataParityListenerLedger.shared.end(key: "bookings")
        DataParityListenerLedger.shared.end(key: "managerSiteBookings")
        bookingsLiveListener?.remove()
        bookingsLiveListener = nil
        bookingsLiveListenerTarget = nil
        bookingsLiveRequest = nil
        managerScheduleLiveListener?.remove()
        managerScheduleLiveListener = nil
        managerScheduleLiveListenerTarget = nil
        managerScheduleLiveRequest = nil
        liveListeners.removeAll()
        // Organisation switch and sign-out: no attach time, server time or failure count carries over.
        LiveListenerClock.shared.reset()
        DataParityListenerLedger.shared.removeAll()
        if resetsJobAccess {
            JobAccessContext.resetForOrganizationSwitchAndRederiveViewer()
        }
    }

    /// RULEBOOK 1.10.0 §17: when the inputs of `jobQueryPlan` / `bookingQueryPlan` change, the booking listeners
    /// ask again (their target names the plan, so an unchanged plan keeps its listeners).
    func observeJobReadPlanChanges() {
        guard jobReadPlanObserver == nil else { return }
        jobReadPlanObserver = NotificationCenter.default.addObserver(forName: .jobReadPlanDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.bookingsLiveRequest?()
                self?.managerScheduleLiveRequest?()
            }
        }
    }

    /// Attaches the open organisation's live listener again when it is not attached (it failed, or its retries ran
    /// out). An attached listener is kept, never doubled. Used by screens that must not stand on a stub copy.
    func ensureOrganizationDocumentListener() {
        guard isAuthenticated, let orgId = currentOrganization?.firestoreDocumentId, !orgId.isEmpty else { return }
        startOrganizationDocumentListener(organizationId: orgId)
    }

    private func startOrganizationDocumentListener(organizationId: String) {
        let orgId = normalizedOrganizationId(organizationId)
        guard !orgId.isEmpty else { return }
        let target = "org:\(orgId)"
        // RULEBOOK §1: a failed settings listener is attached again on its own (before 13 Nov its target stayed set
        // after the failure, so neither a retry nor a foreground return ever attached it again that session).
        switch LiveListenerAttachPolicy.organizationDocumentAttach(
            activeTarget: organizationDocumentListenerTarget,
            requestedTarget: target,
            hasRegistration: organizationDocumentListener != nil
        ) {
        case .keep:
            return
        case .reattachSameOrganization:
            break
        case .replace:
            stopOrganizationDocumentListener()
        }
        organizationDocumentListenerTarget = target
        attachOrganizationDocumentListener(orgId: orgId)
    }

    /// The stale-cache watchdog: the settings listener has had no server snapshot, so it is attached afresh (its
    /// first snapshot is a new read). Only the settings listener; every other listener stays.
    func reattachOrganizationDocumentListenerIfCurrent(organizationId: String) {
        let orgId = normalizedOrganizationId(organizationId)
        guard LiveListenerAttachPolicy.mayRetryAttach(
            listenerOrganizationId: orgId,
            currentOrganizationId: currentOrganization?.firestoreDocumentId,
            isAuthenticated: isAuthenticated
        ), organizationDocumentListenerTarget == "org:\(orgId)" else { return }
        organizationDocumentListener?.remove()
        organizationDocumentListener = nil
        attachOrganizationDocumentListener(orgId: orgId)
    }

    private func attachOrganizationDocumentListener(orgId: String) {
        let generation = UUID()
        organizationDocumentListenerGeneration = generation
        let deduper = DocumentSnapshotDeduper()
        // Metadata changes are on only so `LiveListenerClock` learns when the server answered; the settings are
        // applied only when the document's data changed (`DocumentSnapshotDeduper`), as before.
        organizationDocumentListener = db.collection("organizations").document(orgId)
            .addSnapshotListener(includeMetadataChanges: true) { [weak self] snapshot, error in
                if let error {
                    NSLog("LIVE_LISTENER_FAILED key=organization org=%@ error=%@", orgId, error.localizedDescription)
                    let permissionDenied = LiveListenerAttachPolicy.isPermissionDenied(error)
                    Task { @MainActor [weak self] in
                        self?.organizationDocumentListenerFailed(
                            orgId: orgId,
                            generation: generation,
                            permissionDenied: permissionDenied
                        )
                    }
                    return
                }
                guard let snapshot else { return }
                if !snapshot.metadata.isFromCache {
                    LiveListenerClock.shared.markServerSnapshot(key: "organization", organizationId: orgId)
                }
                guard snapshot.exists, let data = snapshot.data(), deduper.shouldDeliver(data) else { return }
                guard let self else { return }
                Task { @MainActor in
                    // A snapshot for a company the user has since left is ignored.
                    guard organizationIdsMatch(self.currentOrganization?.firestoreDocumentId, orgId) else { return }
                    let firstSettings = !organizationIdsMatch(self.warningSettingsLoadedOrganizationId, orgId)
                    self.warningSettingsLoadedOrganizationId = orgId
                    self.applyOrganizationDocumentSettings(from: data, organizationId: orgId)
                    if firstSettings {
                        // The warnings scan was waiting for these settings (`WarningInputsReadiness`).
                        NotificationCenter.default.post(name: .liveWarningInputsDidChange, object: nil)
                    }
                    self.applyOrganizationDocumentBilling(from: data, organizationId: orgId)
                    let storedMembers = data["members"] as? [String: Any]
                    let members = (storedMembers ?? [:]).compactMapValues { $0 as? String }
                    self.organizationMembersSnapshot = (organizationId: orgId, members: members, hasMap: storedMembers != nil)
                }
            }
        LiveListenerClock.shared.markAttached(key: "organization", organizationId: orgId)
    }

    /// A failed settings listener drops its registration (keeping its target, so an organisation switch is still a
    /// switch) and is attached again after `LiveListenerAttachPolicy.retryDelay` while the same organisation is open
    /// and someone is signed in. A foreground return (`broadcastOrganizationDidLoadIfNeeded`) attaches it sooner.
    private func organizationDocumentListenerFailed(orgId: String, generation: UUID, permissionDenied: Bool) {
        guard LiveListenerAttachPolicy.acceptsOrganizationDocumentFailure(
            failedGeneration: generation,
            currentGeneration: organizationDocumentListenerGeneration,
            failedTarget: "org:\(orgId)",
            activeTarget: organizationDocumentListenerTarget
        ) else { return }
        organizationDocumentListener?.remove()
        organizationDocumentListener = nil
        let failures = LiveListenerClock.shared.markFailed(key: "organization", organizationId: orgId)
        guard let delay = LiveListenerAttachPolicy.retryDelay(afterFailures: failures, permissionDenied: permissionDenied) else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, LiveListenerAttachPolicy.mayRetryAttach(
                listenerOrganizationId: orgId,
                currentOrganizationId: self.currentOrganization?.firestoreDocumentId,
                isAuthenticated: self.isAuthenticated
            ) else { return }
            // `.keep` when it was attached again meanwhile; never a second listener.
            self.startOrganizationDocumentListener(organizationId: orgId)
        }
    }

    /// Every snapshot of `organizations/{orgId}` re-parses ALL settings (working hours incl. prior and
    /// scheduled, warning detection, invoicing, currency, bank holiday region, company details, annual
    /// leave defaults, schedule options, material cut-off) with the same reader as the first load, so a
    /// web save shows on iOS without a reload. The server always wins over the in-memory copy.
    @MainActor
    private func applyOrganizationDocumentSettings(from data: [String: Any], organizationId: String) {
        guard var org = currentOrganization,
              organizationIdsMatch(org.firestoreDocumentId, organizationId) else { return }
        let parsed = buildOrganizationFromDocument(orgId: org.firestoreDocumentId, data: data)
        let previous = org
        org.name = parsed.name
        org.settings = parsed.settings
        org.officeAddressLine1 = parsed.officeAddressLine1
        org.officeAddressLine2 = parsed.officeAddressLine2
        org.officeCity = parsed.officeCity
        org.officeCounty = parsed.officeCounty
        org.officePostcode = parsed.officePostcode
        org.countryCode = parsed.countryCode
        org.defaultLatitude = parsed.defaultLatitude
        org.defaultLongitude = parsed.defaultLongitude
        org.companyLogoURL = parsed.companyLogoURL
        org.documentAbbreviation = parsed.documentAbbreviation
        org.companyDetailsLoaded = true
        if let creator = parsed.creatorUserId, !creator.isEmpty {
            org.creatorUserId = creator
        }
        org.payrollTimePolicyPrior = parsed.payrollTimePolicyPrior
        org.payrollTimePolicyEffectiveFrom = parsed.payrollTimePolicyEffectiveFrom
        org.payrollTimePolicyScheduled = parsed.payrollTimePolicyScheduled
        org.payrollPolicyStateJSON = parsed.payrollPolicyStateJSON
        org.payePaydayJSON = parsed.payePaydayJSON
        org.onboardingDocumentJSON = parsed.onboardingDocumentJSON
        guard org != previous else { return }
        currentOrganization = org
        storeOrganizationLocally(org)
        if previous.settings.myScheduleOptions != org.settings.myScheduleOptions {
            NotificationCenter.default.post(name: .organizationMyScheduleOptionsDidChange, object: nil)
        }
        if previous.settings.materialCutOff != org.settings.materialCutOff {
            NotificationCenter.default.post(name: .organizationMaterialCutOffDidChange, object: nil)
        }
        // RULEBOOK §5: warnings refresh when settings change (detection, payment runs, working hours, cut-off).
        if previous.settings != org.settings
            || previous.payrollTimePolicyScheduled != org.payrollTimePolicyScheduled
            || previous.payrollTimePolicyEffectiveFrom != org.payrollTimePolicyEffectiveFrom
            || previous.payrollPolicyStateJSON != org.payrollPolicyStateJSON
            || previous.countryCode != org.countryCode {
            NotificationCenter.default.post(name: .liveWarningInputsDidChange, object: nil)
        }
    }

    /// Re-reads nested `billing` when the organisation document changes. Does not write billing back.
    @MainActor
    func applyOrganizationDocumentBilling(from data: [String: Any], organizationId: String) {
        guard var org = currentOrganization else { return }
        guard organizationIdsMatch(org.firestoreDocumentId, organizationId) else { return }
        let next = OrganizationBillingMap.storedJSON(from: data)
        // RULEBOOK 1.15.0 §20: the `deletion` map follows the live organisation document too.
        let nextDeletion = OrganizationBillingMap.storedJSON(field: "deletion", from: data)
        guard org.billingJSON != next || !org.billingResolved || org.deletionJSON != nextDeletion else { return }
        org.billingJSON = next
        org.billingResolved = true
        org.deletionJSON = nextDeletion
        currentOrganization = org
        cacheBillingJSON(org)
    }

    @MainActor
    private func setCurrentOrganizationFromRecovery(orgId: String, orgData: [String: Any], fallbackRole: String = "member") async {
        if OrganizationTrialPolicy.isAccessBlocked(orgData) {
            errorMessage = OrganizationTrialPolicy.blockedMessage(from: orgData)
            currentOrganization = nil
            return
        }
        let orgSettings = Self.organizationSettingsFromOrgDocument(orgData)
        organizationHasFirestoreMyScheduleOptions = Self.organizationHasMyScheduleOptionsInDocument(orgData)
        var recovered = Organization.make(
            fromFirestoreId: orgId,
            data: orgData,
            settings: orgSettings,
            fallbackName: "Recovered Organization"
        )
        // RULEBOOK 1.19.0 / 1.29.0 §4.5: the stored working-hours state and the PAYE payday, as every other path that
        // builds the organisation (`buildOrganizationFromDocument`); without it the payday read as "Not set" until the
        // next live update.
        Self.applyPayrollPolicyFields(from: orgData, to: &recovered)
        let organization = organizationKeepingKnownName(recovered)
        let remembered = cachedOrganizationIdString()
        var probes = [orgId: "allowed"]
        if let remembered, !remembered.isEmpty, !organizationIdsMatch(remembered, orgId),
           let userId = currentUser?.uid {
            probes[remembered] = await probeSessionOrganizationAccess(userId: userId, organizationId: remembered)
        }
        guard let choice = CanonicalBusinessEngine.chooseSessionOrganization(
            explicitOrganizationId: nil,
            rememberedOrganizationId: remembered,
            documentOrganizationId: orgId,
            probes: probes
        ), !choice.organizationId.isEmpty else {
            return
        }
        if !organizationIdsMatch(choice.organizationId, orgId) {
            publishSessionOrganizationIfNeeded(choice.organizationId)
            return
        }
        persistRememberedOrganizationId = !(choice.persistOrganizationId ?? "").isEmpty
        sessionOrganizationId = normalizedOrganizationId(orgId)
        currentOrganization = organization
        userRole = UserRole(rawValue: fallbackRole) ?? .basic
        errorMessage = nil
        storeOrganizationLocally(organization)
        print("🔥🔥🔥 DEBUG: ✅ Recovery set currentOrganization directly: \(organization.name) (\(orgId))")
    }
    
    init() {
        print("🔥🔥🔥 DEBUG: FirebaseBackend init — deferring Auth/Firestore until default app exists")
        Task { @MainActor [self] in
            await self.attachAuthStateListenerWhenReady()
        }
        observeJobReadPlanChanges()
    }

    /// Call immediately before any `Auth`/`Firestore` use if launch-time configure was skipped (e.g. bad plist path).
    private func ensureFirebaseAppConfigured() {
        PlannerAppCheckProviderFactory.installIfNeeded()
        guard FirebaseApp.app() == nil else { return }
        let names = ["GoogleService-Info", "GoogleService-Info 2"]
        for name in names {
            if let path = Bundle.main.path(forResource: name, ofType: "plist"),
               let options = FirebaseOptions(contentsOfFile: path) {
                FirebaseApp.configure(options: options)
                print("🔥🔥🔥 DEBUG: ensureFirebaseAppConfigured — using \(name).plist")
                print("🔥🔥🔥 DEBUG: ensureFirebaseAppConfigured — default app exists: \(FirebaseApp.app() != nil)")
                return
            }
        }
        FirebaseApp.configure()
        print("🔥🔥🔥 DEBUG: ensureFirebaseAppConfigured — default app exists: \(FirebaseApp.app() != nil)")
    }

    /// Binds Auth after `FirebaseApp.configure()` (SwiftUI may create this object before `application(_:didFinishLaunchingWithOptions:)` returns).
    private func attachAuthStateListenerWhenReady() async {
        if authHandle != nil { return }
        if authAttachInProgress {
            while authAttachInProgress {
                try? await Task.sleep(nanoseconds: 40_000_000)
            }
            if authHandle != nil { return }
            // Fall through: first attempt failed to attach — try once more (no recursion).
        }
        authAttachInProgress = true
        defer { authAttachInProgress = false }
        await performAuthStateListenerAttach()
    }

    private func performAuthStateListenerAttach() async {
        guard authHandle == nil else { return }
        ensureFirebaseAppConfigured()
        var attempts = 0
        while FirebaseApp.app() == nil && attempts < 320 {
            try? await Task.sleep(nanoseconds: 16_000_000)
            attempts += 1
        }
        guard FirebaseApp.app() != nil else {
            print("🔥🔥🔥 DEBUG: ❌ Firebase default app still nil after wait — check GoogleService-Info.plist is in the built app (target membership).")
            return
        }

        #if DEBUG
        let keepUITestSession = UITestingMode.isEnabled && UITestingMode.autoLoginRole != nil
        #else
        let keepUITestSession = false
        #endif
        if !keepUITestSession {
            let sessionUser = auth.currentUser
            currentUser = sessionUser
            isAuthenticated = sessionUser != nil
        }

        authHandle = auth.addStateDidChangeListener { [weak self] _, user in
            Task { @MainActor [weak self] in
                guard let self else { return }
                #if DEBUG
                if UITestingMode.isEnabled, UITestingMode.autoLoginRole != nil { return }
                #endif
                self.currentUser = user
                self.isAuthenticated = user != nil
                // RULEBOOK 1.32.4 §16: follow the signed-in person's auth-claims marker (replaced on a uid change,
                // stopped on sign-out).
                self.watchAuthClaimsMarker(for: user)
                if let user = user {
                    print("🔥🔥🔥 Firebase user signed in: \(user.email ?? "N/A")")

                    if self.currentOrganization == nil {
                        Task { [weak self] in
                            await self?.loadUserOrganizationWithRecovery(userId: user.uid)
                        }
                    }
                    // Do not broadcast organizationDidLoad here when org is already set.
                    // Sign-in + org-load + bootstrap were each kicking full store loads (Simulator jetsam).

                    NotificationCenter.default.post(name: .userDidSignIn, object: user.email)
                } else {
                    print("Firebase user signed out.")
                    if !OfflineOutboxStore.shared.entries.isEmpty {
                        // Firebase ended the session itself, with nobody asked: kept as at any sign-out the app makes.
                        self.keptChangesAtLastSignOut = OfflineOutboxStore.shared.signedOutByApp(userId: self.lastSignedInUserId ?? "")
                    }
                    self.stopOrganizationDocumentListener()
                    self.organizationHasFirestoreMyScheduleOptions = false
                    self.currentOrganization = nil
                    self.sessionOrganizationId = ""
                    self.userRole = .basic
                    // As at a sign-out the app makes (`clearDeviceQueuesOnSignOut`): never read for the next person.
                    self.sharedUserOrganizationId = nil
                    self.deviceSessionProfile = nil
                    self.endVisit()
                    self.blockedCompany = nil
                    self.hasBootstrappedOrgDataLoad = false
                    self.isBootstrappingOrgDataLoad = false
                    self.launchQuietUntil = nil
                    // Same-user sign-out keeps cached_organizationId. A different uid clears it on the next sign-in.
                    if CanonicalBusinessEngine.rememberedOrganizationSurvivesSignOut() == false {
                        self.clearLocalOrganizationCache()
                    }
                    NotificationCenter.default.post(name: .userDidSignOut, object: nil)
                }
            }
        }
    }

    /// Call before sign-in / sign-up if the launch-time listener attach failed or hasn’t run yet.
    private func ensureAuthStateListenerAttached() async {
        if authHandle != nil { return }
        await attachAuthStateListenerWhenReady()
    }

    /// Signed-in launch must already have a profile before the first frame.
    /// Putting Home in after the window appears leaves a blank white screen.
    func installLaunchSession(into userStore: UserStore) {
        syncPublishedAuthFromAuthSession()
        prepareRememberedOrganizationOwner(for: currentUser?.uid)
        let remembered = cachedOrganizationIdString()
        let provisional = CanonicalBusinessEngine.provisionalOrganizationId(
            explicitOrganizationId: nil,
            rememberedOrganizationId: remembered,
            documentOrganizationId: nil
        ) ?? ""
        if !provisional.isEmpty {
            sessionOrganizationId = provisional
        }
        // A company that did not open last time is asked first, as at a sign-in (`rejectTrialBlockedOrganizationIfNeeded`).
        let blocked = UserDefaults.standard.string(forKey: Self.blockedCompanyKey)
        if currentOrganization == nil, !organizationIdsMatch(blocked, provisional) {
            publishSessionOrganizationIfNeeded(provisional)
        }
        userStore.setFirebaseBackend(self)
        userStore.unblockLaunchProfileIfNeeded()
        print("🔥🔥🔥 DEBUG: Launch session before first frame auth=\(isAuthenticated) user=\(userStore.currentUser != nil)")
    }

    /// Pushes `Auth.auth().currentUser` into `@Published` immediately (no listener required). Use so UI gates don’t spin forever while attach runs.
    func syncPublishedAuthFromAuthSession() {
        ensureFirebaseAppConfigured()
        guard FirebaseApp.app() != nil else { return }
        #if DEBUG
        if UITestingMode.isEnabled, UITestingMode.autoLoginRole != nil { return }
        #endif
        let user = auth.currentUser
        currentUser = user
        isAuthenticated = user != nil
    }

    /// After launch, re-attach the auth listener if needed and align `isAuthenticated` with Firebase’s session (e.g. persisted login).
    func syncAuthStateFromSessionIfNeeded() async {
        ensureFirebaseAppConfigured()
        syncPublishedAuthFromAuthSession()
        await ensureAuthStateListenerAttached()
        guard FirebaseApp.app() != nil else { return }
        #if DEBUG
        if UITestingMode.isEnabled, UITestingMode.autoLoginRole != nil { return }
        #endif
        let user = auth.currentUser
        currentUser = user
        isAuthenticated = user != nil
    }

    deinit {
        if let handle = authHandle {
            Auth.auth().removeStateDidChangeListener(handle)
        }
    }
    
    // MARK: - Authentication Methods
    
    func signUp(email: String, password: String, organizationName: String) async throws {
        print("🔥🔥🔥 DEBUG: FirebaseBackend.signUp() called with email: \(email), organization: \(organizationName)")
        ensureFirebaseAppConfigured()
        isLoading = true
        errorMessage = nil
        guard FirebaseApp.app() != nil else {
            isLoading = false
            let msg = "Firebase did not start (missing or invalid GoogleService-Info.plist in the app). Add the plist from Firebase Console to the app target, then clean build."
            errorMessage = msg
            throw NSError(domain: "FirebaseBackend", code: 500, userInfo: [NSLocalizedDescriptionKey: msg])
        }
        // RULEBOOK §14: `passwordPolicyError` (8 characters; the platform owner's developer account 10).
        switch CanonicalBusinessEngine.passwordPolicyError(password, email: email) {
        case .accepted:
            break
        case .rejected(let message):
            isLoading = false
            errorMessage = message
            throw NSError(domain: "FirebaseBackend", code: 400, userInfo: [NSLocalizedDescriptionKey: message])
        case .unavailable:
            isLoading = false
            let message = "Could not check the password. Please try again."
            errorMessage = message
            throw NSError(domain: "FirebaseBackend", code: 500, userInfo: [NSLocalizedDescriptionKey: message])
        }

        do {
            // Create user account
            print("🔥🔥🔥 DEBUG: Creating Firebase user with email: \(email)")
            let result = try await auth.createUser(withEmail: email, password: password)
            print("🔥🔥🔥 DEBUG: Firebase user created successfully: \(result.user.uid)")
            
            // Create organization first; store creator so only they can ever be super admin
            let organizationId = UUID().uuidString
            guard let nameFields = CanonicalBusinessEngine.organizationNameToFirestore(organizationName),
                  let writtenName = nameFields["name"] as? String,
                  !writtenName.isEmpty else {
                throw NSError(
                    domain: "FirebaseBackend",
                    code: 0,
                    userInfo: [NSLocalizedDescriptionKey: "Organisation name is required"]
                )
            }
            // RULEBOOK 1.9.0 §14, §16: the whole new organisation document is `organizationCreateFields` (members,
            // creator, pending subscription and billing written at create only, team onboarding, timestamps).
            var setupFields: [String: Any] = nameFields
            setupFields.removeValue(forKey: "name")
            setupFields["countryCode"] = "GB"
            let createdAt = Timestamp(date: Date())
            guard let organizationData = CanonicalBusinessEngine.organizationCreateFields(
                name: writtenName,
                creatorUserId: result.user.uid,
                planKey: nil,
                createdAt: createdAt,
                updatedAt: createdAt,
                setupFields: setupFields,
                settings: [:]
            ) else {
                throw CanonicalWriteUnavailableError(function: "organizationCreateFields")
            }
            
            print("🔥🔥🔥 DEBUG: Creating organization with ID: \(organizationId)")
            try await db.collection("organizations").document(organizationId).setData(organizationData)
            
            // Create initial subcollections structure for the organization
            print("🔥🔥🔥 DEBUG: Creating initial subcollections structure")
            
            // No longer creating placeholder documents - subcollections will be created automatically when first document is added
            print("🔥🔥🔥 DEBUG: Organization structure ready - subcollections will be created when first documents are added")
            
            // Create user document with organization reference
            let userData: [String: Any] = [
                "email": email,
                "displayName": email,
                "organizationId": organizationId,
                "role": "admin",
                "firstName": "",
                "surname": "",
                "isActive": true,
                "passwordSet": true, // User signed up with password, so password is set
                "adminAccess": true, // Super admin gets full permissions
                "operatives": true,
                "skills": false,
                "qualifications": true,
                "isSuperAdmin": true, // Organization creator is super admin
                "createdAt": Timestamp(date: Date()),
                "updatedAt": Timestamp(date: Date())
            ]
            
            print("🔥🔥🔥 DEBUG: Creating user document for: \(result.user.uid)")
            #if DEBUG
            print("🔥🔥🔥 DEBUG: User document keys: \(userData.keys.sorted().joined(separator: ", "))")
            #endif
            try await db.collection("users").document(result.user.uid).setData(userData)
            
            // Verify user document was created
            let verifyUserDoc = try await db.collection("users").document(result.user.uid).getDocument()
            if verifyUserDoc.exists {
                print("🔥🔥🔥 DEBUG: ✅ User document created and verified successfully")
                if let verifyData = verifyUserDoc.data() {
                    print("🔥🔥🔥 DEBUG: Verified user document has organizationId: \(verifyData["organizationId"] as? String ?? "MISSING")")
                }
            } else {
                print("🔥🔥🔥 DEBUG: ❌ CRITICAL: User document creation failed - document does not exist after creation!")
                throw NSError(domain: "FirebaseBackend", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to create user document"])
            }
            
            // Create organization object (creator = this user)
            let organization = Organization(
                id: Manager.stableId(forFirestoreDocumentId: organizationId),
                firestoreDocumentId: organizationId,
                name: organizationName,
                settings: OrganizationSettings(),
                countryCode: "GB",
                creatorUserId: result.user.uid
            )
            
            // Store organization locally immediately. The company just created is an explicit choice.
            if let choice = CanonicalBusinessEngine.chooseSessionOrganization(
                explicitOrganizationId: organizationId,
                rememberedOrganizationId: nil,
                documentOrganizationId: organizationId,
                probes: [organizationId: "allowed"]
            ), !choice.organizationId.isEmpty {
                sessionOrganizationId = choice.organizationId
                persistRememberedOrganizationId = !(choice.persistOrganizationId ?? "").isEmpty
            } else {
                sessionOrganizationId = organizationId
                persistRememberedOrganizationId = true
            }
            storeOrganizationLocally(organization)
            
            // Set organization immediately on main thread
            await MainActor.run {
                self.currentOrganization = organization
                self.userRole = .admin
                self.errorMessage = nil // Clear any errors
                print("🔥🔥🔥 DEBUG: Sign-up completed for new organization")
                print("🔥🔥🔥 DEBUG: Organization set in memory: \(organization.name) (ID: \(organizationId))")
                
                // Post notification that organization was loaded
                NotificationCenter.default.post(name: .organizationDidLoad, object: nil)
            }
            
            // Verify organization is still set after a brief delay (to catch any auth state listener issues)
            try? await Task.sleep(nanoseconds: 1_000_000_000) // 1 second
            await MainActor.run {
                if self.currentOrganization == nil {
                    print("🔥🔥🔥 DEBUG: ⚠️ Organization was cleared after signup - restoring it")
                    self.currentOrganization = organization
                    NotificationCenter.default.post(name: .organizationDidLoad, object: nil)
                }
            }
            
            print("🔥🔥🔥 DEBUG: User sign-up completed successfully")
            currentUser = auth.currentUser
            isAuthenticated = currentUser != nil
            isLoading = false
            Task { await self.ensureAuthStateListenerAttached() }
            
        } catch {
            print("🔥🔥🔥 DEBUG: Error during sign-up: \(error.localizedDescription)")
            isLoading = false
            errorMessage = error.localizedDescription
            throw error
        }
    }
    
    /// User-friendly message when session/credential is expired; sign out so they can log in again with current password.
    private static let sessionExpiredMessage = "Your session has expired. Please sign in again with your current email and password."
    
    /// True only for **stale auth session / refresh token** issues — not wrong password at sign-in.
    /// `invalidCredential` (17004) and strings like "credential … expired" are often wrong password or bad email/password;
    /// treating those as "session expired" misleads users (e.g. hotmail sign-in showing session message).
    private func isSessionExpiredOrInvalidCredential(_ error: Error) -> Bool {
        let ns = error as NSError
        guard ns.domain == "FIRAuthErrorDomain" else { return false }
        switch ns.code {
        case 17017: return true // invalidUserToken
        case 17021: return true // userTokenExpired (e.g. password changed elsewhere, refresh invalid)
        case 17014: return true // requiresRecentLogin (sensitive op needs fresh sign-in)
        default: return false
        }
    }
    
    func signIn(email: String, password: String) async throws {
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedEmail.isEmpty else {
            errorMessage = "Please enter your email address."
            throw NSError(domain: "AuthError", code: 400, userInfo: [NSLocalizedDescriptionKey: "Please enter your email address."])
        }

        ensureFirebaseAppConfigured()
        isLoading = true
        errorMessage = nil
        // Never block sign-in on listener attach (can stall the MainActor); attach after session exists.
        guard FirebaseApp.app() != nil else {
            isLoading = false
            let msg = "Firebase did not start (missing or invalid GoogleService-Info.plist in the app). Add the plist from Firebase Console to the app target, then clean build."
            errorMessage = msg
            throw NSError(domain: "FirebaseBackend", code: 500, userInfo: [NSLocalizedDescriptionKey: msg])
        }

        do {
            _ = try await auth.signIn(withEmail: trimmedEmail, password: password)
            try? await auth.currentUser?.reload()
            currentUser = auth.currentUser
            isAuthenticated = currentUser != nil
            if !isAuthenticated {
                let msg = "Sign-in returned without an active user. Try again, or check Keychain access in Settings if using a device profile."
                errorMessage = msg
                isLoading = false
                throw NSError(domain: "FirebaseBackend", code: 501, userInfo: [NSLocalizedDescriptionKey: msg])
            }
            isLoading = false
            Task { await self.ensureAuthStateListenerAttached() }
        } catch {
            isLoading = false
            let nsError = error as NSError
            errorMessage = SignInAuthError.presentedMessage(
                domain: nsError.domain,
                code: nsError.code,
                localizedDescription: error.localizedDescription
            )
            throw error
        }
    }
    
    /// The reason the app signed somebody out, with `waitingChangesKeptText` under it when changes of theirs wait here.
    func forcedSignOutMessage(_ reason: String) -> String {
        guard let kept = CanonicalBusinessEngine.waitingChangesKeptText(count: keptChangesAtLastSignOut) else { return reason }
        return "\(reason)\n\(kept)"
    }

    /// RULEBOOK §13: the one sign-out path. Every sign-out — the Settings button (`AppSignOut`) and every forced one
    /// (expired session, blocked trial) — removes this device's push token from every `users` document it was written
    /// to, then signs out of Firebase Auth. The clean-up wait is bounded (`SignOutSequence`); a failed or slow clean-up
    /// never stops the sign-out. Device queues are cleared only when Firebase Auth actually signed out.
    func signOutRemovingPushToken(reason: SignOutReason) async {
        if reason != .userRequested {
            let pending = OfflineOutboxStore.shared.pendingCount + SiteAuditOfflineStore.shared.pendingCount
            if pending > 0 {
                // A forced sign-out cannot ask: the queued changes are kept for this person and company
                // (RULEBOOK 1.190.0 §2, `waitingChangesPlan`), logged.
                NSLog("FORCED_SIGN_OUT_KEEPS_PENDING reason=%@ count=%d", reason.rawValue as NSString, pending)
            }
        }
        // Captured before sign-out: the token, the account and the open company (same-email copies are found there).
        let target = pushTokenRemovalTarget()
        // Site audit drafts: a sign-out the person chose was warned (`SignOutConfirmation`) and removes their drafts;
        // a forced one keeps them (only they ever list them), so an audit they submitted that had not uploaded yet is
        // offered again when they sign back in.
        let keepDrafts = reason != .userRequested
        // Firebase may have dropped the account already when the app signs somebody out: then it is the last one that was
        // signed in on this phone, so what waits stays theirs, is counted and its 30 days start.
        let signedOutUserId = auth.currentUser?.uid ?? (keepDrafts ? lastSignedInUserId : nil)
        if reason == .userRequested {
            // Still signed in: stop audits uploading and delete the photos they already uploaded (as web).
            await SiteAuditOfflineStore.shared.stopUploadsAndDiscardPhotosForChosenSignOut(firebaseBackend: self)
        }
        await SignOutSequence.run(
            cleanup: { [weak self] in
                guard let self, let target else { return }
                await self.removePushToken(target.token, uid: target.uid, email: target.email, organizationId: target.organizationId)
            },
            signOut: {
                registeredPushToken = nil
                PushRegistrationStatus.shared.resetForSignOut()
                do {
                    try auth.signOut()
                    clearDeviceQueuesOnSignOut(draftsOfUserId: signedOutUserId, keepDrafts: keepDrafts)
                    LiveListenerClock.shared.reset()
                    UnknownBookedPersonRefresh.shared.reset()
                } catch {
                    print("🔥🔥🔥 DEBUG: Sign out error (\(reason.rawValue)): \(error.localizedDescription)")
                }
            }
        )
    }

    /// Sign-out leaves nothing this account queued or cached on the device: the offline outbox (it would
    /// otherwise replay as the next account), every cached timesheet draft, and the SmartCacheService
    /// cache (`clearAllCache`, through `.appDidSignOut`).
    func clearDeviceQueuesOnSignOut() {
        // No account known: every site audit draft on the phone goes.
        clearDeviceQueuesOnSignOut(draftsOfUserId: nil, keepDrafts: false)
    }

    /// `keepDrafts`: the app signed them out, not the person (RULEBOOK 1.190.0 §2, point 46): their waiting changes stay
    /// on this phone for them and that company. A sign-out they chose removes their own. Anybody else's stay either way.
    func clearDeviceQueuesOnSignOut(draftsOfUserId: String?, keepDrafts: Bool) {
        if keepDrafts {
            // Their own personal site audits wait here too (point 64), so they count in what the sign-in page says.
            let ownAudits = SiteAuditOfflineStore.shared.pendingPersonal.filter { $0.ownerUserId == draftsOfUserId }.count
            keptChangesAtLastSignOut = OfflineOutboxStore.shared.signedOutByApp(userId: draftsOfUserId ?? "") + ownAudits
        } else {
            keptChangesAtLastSignOut = 0
            OfflineOutboxStore.shared.signedOutByPerson(userId: draftsOfUserId)
        }
        SiteAuditOfflineStore.shared.clearAll(keepPersonalAudits: keepDrafts, ofUserId: draftsOfUserId)
        // Site audit drafts (and their photos) kept on the phone: the next account never sees them. Saves still
        // running are refused from here on, so none comes back.
        SiteAuditDraftStore.shared.signedOut(userId: draftsOfUserId, keepDrafts: keepDrafts)
        TimesheetDraftStore.clearAll()
        sessionHasNoOrganization = false
        // The next person on this phone may have an account that names no company: theirs is never read from this one.
        sharedUserOrganizationId = nil
        deviceSessionProfile = nil
        endVisit()
        blockedCompany = nil
        NotificationCenter.default.post(name: .appDidSignOut, object: nil)
    }

    
    /// Sends a new verification code (invitation token) so the user can set or reset their password on the Project Planner page.
    /// Creates a fresh invitation document and emails the user with "Verification code" wording.
    /// Sends Firebase Auth’s password-reset email (login screen). Works without Resend or Apple Mail.
    func sendPasswordResetEmailFromLogin(email: String) async throws {
        let trimmed = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw NSError(
                domain: "AuthError",
                code: 400,
                userInfo: [NSLocalizedDescriptionKey: "Please enter your email address."]
            )
        }
        try await auth.sendPasswordReset(withEmail: trimmed)
    }

    func resetPassword(email: String) async throws {
        // Find the user in the open company so we can create a new invitation (verification code) for them.
        // An email-only users query is refused. With no company, do not scan every user.
        let orgId = normalizedOrganizationId(
            currentOrganization?.firestoreDocumentId ?? cachedOrganizationIdString() ?? ""
        )
        guard !orgId.isEmpty else {
            print("🔥🔥🔥 DEBUG: resetPassword has no organisation — not listing users by email")
            try await auth.sendPasswordReset(withEmail: email)
            return
        }
        var usersSnapshot = try await db.collection("users")
            .whereField("email", isEqualTo: email)
            .whereField("organizationId", isEqualTo: orgId)
            .limit(to: 1)
            .getDocuments(source: .server)
        if usersSnapshot.documents.isEmpty, email != email.lowercased() {
            usersSnapshot = try await db.collection("users")
                .whereField("email", isEqualTo: email.lowercased())
                .whereField("organizationId", isEqualTo: orgId)
                .limit(to: 1)
                .getDocuments(source: .server)
        }
        guard let userDoc = usersSnapshot.documents.first else {
            // User not in our system – fall back to Firebase Auth password reset
            try await auth.sendPasswordReset(withEmail: email)
            return
        }
        let data = userDoc.data()
        guard let organizationId = data["organizationId"] as? String,
              let firstName = data["firstName"] as? String,
              let surname = data["surname"] as? String else {
            try await auth.sendPasswordReset(withEmail: email)
            return
        }
        // RULEBOOK 1.31.0 §11 `userPermissionFlag`: the top-level value when stored, else `permissions.{key}` (this read
        // took the nested value first). A flag stored in neither place keeps the invite default.
        let permissionsMap = data["permissions"] as? [String: Any] ?? [:]
        func permissionFlag(_ key: String, default defaultValue: Bool) -> Bool {
            guard firestoreBool(data[key]) != nil || firestoreBool(permissionsMap[key]) != nil else { return defaultValue }
            return CanonicalBusinessEngine.userPermissionFlag((Self.firestoreJSON(data) as? [String: Any]) ?? [:], key: key)
                ?? firestoreBool(data[key]) ?? firestoreBool(permissionsMap[key]) ?? defaultValue
        }
        let permissions = UserPermissions(
            adminAccess: permissionFlag("adminAccess", default: false),
            manager: permissionFlag("manager", default: false),
            operatives: permissionFlag("operatives", default: false),
            skills: permissionFlag("skills", default: false),
            qualifications: permissionFlag("qualifications", default: false),
            materials: permissionFlag("materials", default: false),
            projects: permissionFlag("projects", default: true),
            smallWorks: permissionFlag("smallWorks", default: true),
            operativeMode: permissionFlag("operativeMode", default: false),
            annualLeaveSelfBook: permissionFlag("annualLeaveSelfBook", default: false),
            timesheetSelfSign: permissionFlag("timesheetSelfSign", default: false),
            weeklyReports: permissionFlag("weeklyReports", default: false),
            dailyOverview: permissionFlag("dailyOverview", default: true),
            subContractors: permissionFlag("subContractors", default: false),
            siteAudit: permissionFlag("siteAudit", default: true),
            wholesalersOrderHistory: permissionFlag("wholesalersOrderHistory", default: true)
        )
        let invitedBy = currentUser?.uid ?? ""
        let invitationId = UUID().uuidString
        // The invitation email is stored trimmed and lower case, as Add User stores it
        // (`inviteEmailOrgLookupConstraints` normalises it), so the set-up page finds it whatever was typed.
        let invitationEmail = CanonicalBusinessEngine.inviteEmailOrgLookupConstraints(
            organizationId: organizationId,
            email: email
        )?.email ?? email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var invitationData: [String: Any] = [
            "email": invitationEmail,
            "organizationId": organizationId,
            "invitedBy": invitedBy,
            "firstName": firstName,
            "surname": surname,
            "permissions": [
                "adminAccess": permissions.adminAccess,
                "manager": permissions.manager,
                "operatives": permissions.operatives,
                "skills": false,
                "qualifications": permissions.qualifications,
                "materials": permissions.materials,
                "projects": permissions.projects,
                "smallWorks": permissions.smallWorks,
                "operativeMode": permissions.operativeMode,
                "annualLeaveSelfBook": permissions.annualLeaveSelfBook,
                "timesheetSelfSign": permissions.timesheetSelfSign,
                "weeklyReports": permissions.weeklyReports,
                "dailyOverview": permissions.dailyOverview,
                "subContractors": permissions.subContractors,
                "siteAudit": permissions.siteAudit,
                "wholesalersOrderHistory": permissions.wholesalersOrderHistory
            ],
            "createdAt": Timestamp(date: Date()),
            "isUsed": false
        ]
        if let mobileNumber = data["mobileNumber"] as? String, !mobileNumber.isEmpty {
            invitationData["mobileNumber"] = mobileNumber
        }
        if let employmentType = data["employmentType"] as? String {
            invitationData["employmentType"] = employmentType
        }
        // RULEBOOK 1.9.0 §11: the invitation is created once with `invitationCreateFields`.
        // RULEBOOK 1.23.1 §11 `CanonicalBusinessEngine` `userMissingLevel`: never an invite without a user level.
        try RulebookRosterLists.requireInviteLevel(invitationData)
        try await db.collection("invitations").document(invitationId).setData(InvitationDocument.createFields(from: invitationData))
        if let problem = await sendPasswordResetVerificationEmail(email: invitationEmail, invitationId: invitationId, organizationId: organizationId) {
            throw NSError(
                domain: "FirebaseBackend",
                code: 502,
                userInfo: [NSLocalizedDescriptionKey: "The password reset email was not sent: \(problem)"]
            )
        }
    }
    
    /// Sends the password reset email with a single link (no code): the person clicks it and sets a new password on the
    /// website. Through the authenticated `sendEmail` function, template `password_reset_link` (web
    /// docs/EMAIL_FUNCTION.md): the function renders the body and sends it only to the invitation's own email.
    /// Returns nil when sent, else why not (shown by Manage Users, never a silent "sent").
    private func sendPasswordResetVerificationEmail(email: String, invitationId: String, organizationId: String) async -> String? {
        do {
            let result = try await AppEmailClient.send(
                template: .passwordResetLink,
                organizationId: organizationId,
                to: [email],
                data: AppEmailPayload.invitationData(invitationId: invitationId)
            )
            print("🔥🔥🔥 DEBUG: password reset link email sent (\(result.sentCount))")
            return nil
        } catch {
            let problem = AppEmailClient.message(for: error)
            print("🔥🔥🔥 DEBUG: ❌ password reset link email not sent: \(problem)")
            return problem
        }
    }
    
    func changePassword(currentPassword: String, newPassword: String) async throws {
        guard let user = currentUser else {
            throw NSError(domain: "AuthError", code: 401, userInfo: [NSLocalizedDescriptionKey: "No user signed in"])
        }
        
        do {
            let credential = EmailAuthProvider.credential(withEmail: user.email!, password: currentPassword)
            try await user.reauthenticate(with: credential)
            try await user.updatePassword(to: newPassword)
        } catch {
            if isSessionExpiredOrInvalidCredential(error) {
                await signOutRemovingPushToken(reason: .sessionExpired)
                errorMessage = forcedSignOutMessage(FirebaseBackend.sessionExpiredMessage)
            } else {
                errorMessage = error.localizedDescription
            }
            throw error
        }
    }
    
    // MARK: - User Management
    
    func getCurrentUserData() async throws -> UserData? {
        guard let user = currentUser else { return nil }
        
        let doc = try await db.collection("users").document(user.uid).getDocument()
        guard doc.exists else { return nil }
        
        let data = doc.data()!
        return UserData(
            id: user.uid,
            email: data["email"] as? String ?? "",
            displayName: data["displayName"] as? String ?? "",
            organizationId: data["organizationId"] as? String ?? "",
            role: data["role"] as? String ?? "basic",
            createdAt: (data["createdAt"] as? Timestamp)?.dateValue() ?? Date()
        )
    }
    
    func updateUserData(_ userData: UserData) async throws {
        let data: [String: Any] = [
            "email": userData.email,
            "displayName": userData.displayName,
            "organizationId": userData.organizationId,
            "role": userData.role,
            "updatedAt": Timestamp(date: Date())
        ]
        
        try await db.collection("users").document(userData.id).updateData(data)
    }
    
    // MARK: - Organization Management
    
    // MARK: - Local Storage Helpers
    
    /// Clears cached org id/name so a new sign-in never reuses another account's organization path (avoids permission denied on projects).
    @MainActor
    func clearLocalOrganizationCache() {
        UserDefaults.standard.removeObject(forKey: rememberedOrganizationDefaultsKey)
        UserDefaults.standard.removeObject(forKey: organizationNameKey)
        print("🔥🔥🔥 DEBUG: ✅ Cleared local organization cache (different account)")
    }

    private var rememberedOrganizationDefaultsKey: String {
        CanonicalBusinessEngine.iosSessionOrganizationStorageKey ?? organizationIdKey
    }
    
    /// Store organizationId locally for offline access
    @MainActor
    func storeOrganizationIdLocally(_ organizationId: String) {
        UserDefaults.standard.set(organizationId, forKey: rememberedOrganizationDefaultsKey)
        print("🔥🔥🔥 DEBUG: ✅ Stored organizationId locally: \(organizationId)")
    }
    
    /// Load organizationId from local storage
    @MainActor
    func resolvedOrganizationIdForOfflineWrites() -> String? {
        if let live = currentOrganization?.firestoreDocumentId,
           !live.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return live
        }
        return loadOrganizationIdLocally()
    }

    /// Load organizationId from local storage
    @MainActor
    private func loadOrganizationIdLocally() -> String? {
        return UserDefaults.standard.string(forKey: rememberedOrganizationDefaultsKey)
    }
    
    /// Last organisation stored on this phone. Launch can open with this if Firestore is slow.
    func cachedOrganizationDocumentId() -> String? {
        loadOrganizationFromLocalStorage()?.firestoreDocumentId
    }

    /// Organisation id saved on this phone, even when the cached name is missing.
    func cachedOrganizationIdString() -> String? {
        let raw = loadOrganizationIdLocally()?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return raw.isEmpty ? nil : raw
    }

    /// Cached display name for this id only. Another company's cached name is not reused.
    func cachedOrganizationName(matching organizationId: String) -> String? {
        guard organizationIdsMatch(cachedOrganizationIdString(), organizationId) else { return nil }
        let name = UserDefaults.standard.string(forKey: organizationNameKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? nil : name
    }

    /// Empty string is missing. A saved name on this company stays when the next read is blank.
    func organizationKeepingKnownName(_ organization: Organization) -> Organization {
        var copy = organization
        let kept = organizationIdsMatch(currentOrganization?.firestoreDocumentId, copy.firestoreDocumentId)
            ? currentOrganization?.name
            : nil
        if let name = CanonicalBusinessEngine.coalesceOrganizationName([
            copy.name,
            kept,
            cachedOrganizationName(matching: copy.firestoreDocumentId)
        ]) {
            copy.name = name
        }
        return copy
    }

    /// Company-details field. Empty stays empty so the fallback label is not saved as the name.
    func organizationNameForEditing(_ organization: Organization) -> String {
        let parsed = CanonicalBusinessEngine.parseOrganizationName(["name": organization.name]) ?? ""
        return CanonicalBusinessEngine.coalesceOrganizationName([
            parsed,
            organization.name,
            cachedOrganizationName(matching: organization.firestoreDocumentId)
        ]) ?? parsed
    }

    /// The account that last signed in on this phone (`prepareRememberedOrganizationOwner`); nil when none is known.
    var lastSignedInUserId: String? {
        let id = UserDefaults.standard.string(forKey: organizationOwnerUserIdKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return id.isEmpty ? nil : id
    }

    /// Clears `cached_organizationId` only when a different account is about to use this device.
    @MainActor
    func prepareRememberedOrganizationOwner(for userId: String?) {
        let next = userId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !next.isEmpty else { return }
        let previous = UserDefaults.standard.string(forKey: organizationOwnerUserIdKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let clear = CanonicalBusinessEngine.shouldClearRememberedOrganization(
            signedOutUserId: previous.isEmpty ? nil : previous,
            nextUserId: next
        ) == true
        if clear {
            clearLocalOrganizationCache()
            currentOrganization = nil
            sessionOrganizationId = ""
        }
        if previous != next {
            UserDefaults.standard.set(next, forKey: organizationOwnerUserIdKey)
        }
    }

    /// Opens the session company in memory without writing `cached_organizationId`.
    @MainActor
    func publishSessionOrganizationIfNeeded(_ organizationId: String) {
        let trimmed = normalizedOrganizationId(organizationId)
        guard !trimmed.isEmpty else { return }
        sessionOrganizationId = trimmed
        if organizationIdsMatch(currentOrganization?.firestoreDocumentId, trimmed) { return }
        if let currentId = currentOrganization?.firestoreDocumentId, !currentId.isEmpty {
            stopScheduleLiveListeners()
        }
        if let cached = loadOrganizationFromLocalStorage(),
           organizationIdsMatch(cached.firestoreDocumentId, trimmed) {
            currentOrganization = organizationKeepingKnownName(cached)
            return
        }
        let cachedBilling = cachedBillingJSON(matching: trimmed)
        var stub = Organization(
            id: Manager.stableId(forFirestoreDocumentId: trimmed),
            firestoreDocumentId: trimmed,
            name: cachedOrganizationName(matching: trimmed) ?? "",
            billingJSON: cachedBilling,
            billingResolved: cachedBilling != nil
        )
        // The live organisation listener fills every field; until then the saved company details are shown.
        if let details = Self.cachedCompanyDetailsDocument(matching: trimmed) {
            stub.applyCompanyDetailsCache(details)
        }
        currentOrganization = stub
    }

    /// Company last written on `users/{uid}.organizationId`. Web and iOS can sit in different companies, so this is not the phone's session.
    var sharedUserOrganizationId: String?
    /// Profile this phone is using when that company is not `sharedUserOrganizationId`.
    var deviceSessionProfile: AppUser?
    /// The open company when it is not the person's own, and whether it may be shown (`VisitedCompany.swift`).
    @Published var visit: VisitedCompany?
    /// The open company when it does not open (locked, or a second trial) and the person has another one.
    @Published var blockedCompany: BlockedCompany? {
        didSet { UserDefaults.standard.set(blockedCompany?.organizationId, forKey: Self.blockedCompanyKey) }
    }
    /// Kept until the company was asked again, so that it does not open by starting the app again.
    static let blockedCompanyKey = "blocked_organizationId"
    /// Counts the times it was asked, so an earlier, slower answer never replaces a later one.
    var visitRun = 0
    var visitListener: ListenerRegistration?
    var visitListenerPath = ""
    var visitListenerFailures = 0
    var visitListenerGeneration = UUID()
    var ownMembershipMemo = OwnMembershipMemo()
    /// Works the signed-in person out again (`UserStore.openCompanyAgain`).
    var ownMembershipChanged: (@MainActor () async -> Void)?

    /// Load organization from local storage (for offline access)
    @MainActor
    private func loadOrganizationFromLocalStorage() -> Organization? {
        guard let organizationId = loadOrganizationIdLocally(),
              let organizationName = UserDefaults.standard.string(forKey: organizationNameKey) else {
            return nil
        }
        
        if let uuid = UUID(uuidString: organizationId) {
            var settings = OrganizationSettings()
            if let regionId = UserDefaults.standard.string(forKey: Self.bankHolidayRegionDefaultsKey(organizationId)),
               !regionId.isEmpty {
                settings.bankHolidayRegionId = regionId
            }
            if let currencyCode = UserDefaults.standard.string(forKey: Self.currencyCodeDefaultsKey(organizationId)),
               !currencyCode.isEmpty {
                settings.currencyCode = currencyCode
            }
            let cachedBilling = cachedBillingJSON(matching: organizationId)
            var organization = Organization(
                id: uuid,
                firestoreDocumentId: organizationId,
                name: organizationName,
                settings: settings,
                billingJSON: cachedBilling,
                billingResolved: cachedBilling != nil
            )
            // Every company-details field from the last document read (abbreviation, logo, office address,
            // country, map pin), so an offline or slow start never shows blanks or derived initials.
            if let details = Self.cachedCompanyDetailsDocument(matching: organizationId) {
                organization.applyCompanyDetailsCache(details)
            }
            return organization
        }
        return nil
    }

    private static func companyDetailsDefaultsKey(_ organizationId: String) -> String {
        "org_company_details_\(organizationId)"
    }

    /// The saved company-details fields for this organisation (`Organization.companyDetailsCacheDocument`).
    static func cachedCompanyDetailsDocument(matching organizationId: String) -> [String: Any]? {
        let trimmed = organizationId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = UserDefaults.standard.data(forKey: companyDetailsDefaultsKey(trimmed)),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return object
    }

    /// Saves the company-details fields only when they were read (never a stub's blanks over a good copy).
    private static func cacheCompanyDetails(_ organization: Organization) {
        guard let document = organization.companyDetailsCacheDocument,
              JSONSerialization.isValidJSONObject(document),
              let data = try? JSONSerialization.data(withJSONObject: document) else { return }
        UserDefaults.standard.set(data, forKey: companyDetailsDefaultsKey(organization.firestoreDocumentId))
    }

    private static func bankHolidayRegionDefaultsKey(_ organizationId: String) -> String {
        "org_bank_holiday_region_\(organizationId)"
    }

    private static func currencyCodeDefaultsKey(_ organizationId: String) -> String {
        "org_currency_code_\(organizationId)"
    }
    
    /// Store organization locally. A null `persistOrganizationId` must not copy `users/{uid}.organizationId` into the cache.
    @MainActor
    func storeOrganizationLocally(_ organization: Organization) {
        guard persistRememberedOrganizationId else {
            print("🔥🔥🔥 DEBUG: Leaving cached_organizationId unchanged")
            return
        }
        let previousId = loadOrganizationIdLocally()
        let previousName = UserDefaults.standard.string(forKey: organizationNameKey)
        let keptName = organizationIdsMatch(previousId, organization.firestoreDocumentId) ? previousName : nil
        let name = CanonicalBusinessEngine.coalesceOrganizationName([organization.name, keptName]) ?? organization.name
        storeOrganizationIdLocally(organization.firestoreDocumentId)
        if let uid = currentUser?.uid, !uid.isEmpty {
            UserDefaults.standard.set(uid, forKey: organizationOwnerUserIdKey)
        }
        if !name.isEmpty {
            UserDefaults.standard.set(name, forKey: organizationNameKey)
        } else if !organizationIdsMatch(previousId, organization.firestoreDocumentId) {
            UserDefaults.standard.removeObject(forKey: organizationNameKey)
        }
        if let regionId = organization.settings.bankHolidayRegionId, !regionId.isEmpty {
            UserDefaults.standard.set(regionId, forKey: Self.bankHolidayRegionDefaultsKey(organization.firestoreDocumentId))
        }
        if let currencyCode = organization.settings.currencyCode, !currencyCode.isEmpty {
            UserDefaults.standard.set(currencyCode, forKey: Self.currencyCodeDefaultsKey(organization.firestoreDocumentId))
        }
        cacheBillingJSON(organization)
        Self.cacheCompanyDetails(organization)
        print("🔥🔥🔥 DEBUG: ✅ Stored organization locally: \(organization.name)")
    }

    /// Last nested billing map for this company. This does not write `cached_organizationId`.
    @MainActor
    private func cacheBillingJSON(_ organization: Organization) {
        guard organization.billingResolved else { return }
        let billingKey = Self.billingJSONDefaultsKey(organization.firestoreDocumentId)
        if let billingJSON = organization.billingJSON {
            UserDefaults.standard.set(billingJSON, forKey: billingKey)
        } else {
            UserDefaults.standard.removeObject(forKey: billingKey)
        }
    }

    private static func billingJSONDefaultsKey(_ organizationId: String) -> String {
        "org_billing_json_\(organizationId)"
    }

    private func cachedBillingJSON(matching organizationId: String) -> String? {
        let trimmed = normalizedOrganizationId(organizationId)
        guard !trimmed.isEmpty else { return nil }
        let stored = UserDefaults.standard.string(forKey: Self.billingJSONDefaultsKey(trimmed))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return stored.isEmpty ? nil : stored
    }
    
    /// Builds `OrganizationSettings` from a Firestore `organizations/{id}` document, including `payrollTimePolicy`.
    static func organizationSettingsFromOrgDocument(_ data: [String: Any]) -> OrganizationSettings {
        var settings = OrganizationSettings()
        if let settingsDict = data["settings"] as? [String: Any],
           let uiLabelsDict = settingsDict["uiLabels"] as? [String: Any],
           let navLabels = uiLabelsDict["navigationLabels"] as? [String: Any] {
            let parsed = navLabels.reduce(into: [String: String]()) { out, pair in
                if let value = pair.value as? String {
                    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        out[pair.key] = trimmed
                    }
                }
            }
            if !parsed.isEmpty {
                var merged = OrganizationUILabels.defaultNavigationLabels
                for (k, v) in parsed { merged[k] = v }
                settings.uiLabels = OrganizationUILabels(navigationLabels: merged)
            }
        }
        if let policyDict = data["payrollTimePolicy"] as? [String: Any] {
            let policy = OrgPayrollTimePolicy.fromFirestore(policyDict)
            settings.payrollTimePolicy = policy
            settings.workingHours.startTime = policy.standardDayStart
            settings.workingHours.endTime = policy.standardDayEnd
            settings.workingHours.lunchBreak = policy.unpaidBreakMinutes
        }
        let nestedWarning = (data["settings"] as? [String: Any])?["warningDetection"] as? [String: Any]
        let warningRaw = Self.resolveWarningDetectionRaw(
            topLevel: data["warningDetection"] as? [String: Any],
            nested: nestedWarning
        )
        // Raw value to the script, so `clashLookaheadDaysFallback` keeps the missing/invalid notice (RULEBOOK §5).
        if let detection = OrgWarningDetectionSettings(firestoreRaw: warningRaw) {
            settings.warningDetection = detection
        }
        if let invoicingDict = data["invoicing"] as? [String: Any] {
            settings.invoicing = organizationInvoicingFromFirestore(invoicingDict)
        }
        if let annualLeaveDefaultsDict = data["annualLeaveDefaults"] as? [String: Any] {
            settings.annualLeaveDefaults = organizationAnnualLeaveDefaultsFromFirestore(annualLeaveDefaultsDict)
        }
        if let settingsDict = data["settings"] as? [String: Any],
           let raw = settingsDict["myScheduleOptions"] as? [String: Any] {
            settings.myScheduleOptions = MyScheduleOptions.fromFirestore(raw)
        }
        if let settingsDict = data["settings"] as? [String: Any],
           let raw = settingsDict["materialCutOff"] as? [String: Any],
           let cutOff = OrgMaterialCutOff.fromFirestore(raw) {
            settings.materialCutOff = cutOff
        }
        // Rulebook: `parseCompanyDetails` (top-level `bankHolidayRegionId`, then `settings.bankHolidayRegionId`)
        // and `resolveOrganizationCurrency` (also honours the legacy literal "settings.currencyCode" key
        // and falls back to `defaultCurrencyForCountry`). Both read the raw document.
        let rawDocument = FirebaseBackend.firestoreJSON(data) as? [String: Any] ?? [:]
        if let details = CanonicalBusinessEngine.parseCompanyDetails(orgDocument: rawDocument),
           let regionId = (details["bankHolidayRegionId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !regionId.isEmpty {
            settings.bankHolidayRegionId = regionId
        }
        if let currency = CanonicalBusinessEngine.resolveOrganizationCurrency(orgDocument: rawDocument),
           !currency.isEmpty {
            settings.currencyCode = currency
        }
        return settings
    }

    /// Reads current/prior/scheduled payroll policy fields with `payrollTimePolicyTimeline` (a due scheduled
    /// change counts from its day on). Day keys are in this document's zone, `organizationTimeZone(countryCode)`.
    static func applyPayrollPolicyFields(from data: [String: Any], to organization: inout Organization) {
        let rawDocument = FirebaseBackend.firestoreJSON(data) as? [String: Any] ?? [:]
        // RULEBOOK 1.19.0: keep the whole stored state (history and revision included) for every pricing call and for
        // the two-admin save guard; the typed fields below are today's view of it.
        organization.payrollPolicyStateJSON = PayrollTimePolicyCatalog.payrollStateJSON(fromOrganizationData: data)
        // RULEBOOK 1.29.0 §4.5: the PAYE payday and its dated history, as stored (read by CanonicalBusinessEngine.payePayrunPeriod).
        organization.payePaydayJSON = OvertimeOrganizationDocument.payePaydayJSON(fromOrganizationData: data)
        // RULEBOOK 1.85.0 §32: the stored fields the Getting started checklist reads.
        organization.onboardingDocumentJSON = OnboardingOrganizationDocument.json(fromOrganizationData: data)
        let zone = CanonicalBusinessEngine.organizationTimeZoneIdentifier(countryCode: data["countryCode"] as? String)
        let todayKey = CanonicalBusinessEngine.organizationDayKey(Date(), timeZoneIdentifier: zone)
        guard let state = CanonicalBusinessEngine.payrollTimePolicyTimeline(
            orgDocument: rawDocument,
            todayKey: todayKey,
            timeZone: zone
        ) else {
            print("🔥🔥🔥 DEBUG: payrollTimePolicyTimeline did not answer — keeping the parsed current policy")
            return
        }
        organization.settings.payrollTimePolicy = state.current
        organization.settings.workingHours.startTime = state.current.standardDayStart
        organization.settings.workingHours.endTime = state.current.standardDayEnd
        organization.settings.workingHours.lunchBreak = state.current.unpaidBreakMinutes
        organization.payrollTimePolicyPrior = state.prior
        organization.payrollTimePolicyEffectiveFrom = state.effectiveFromDayKey.flatMap {
            CanonicalBusinessEngine.organizationDate(fromDayKey: $0, timeZoneIdentifier: zone)
        }
        if let policy = state.scheduledPolicy,
           let key = state.scheduledEffectiveFromDayKey,
           let day = CanonicalBusinessEngine.organizationDate(fromDayKey: key, timeZoneIdentifier: zone) {
            organization.payrollTimePolicyScheduled = OrgPayrollTimePolicyScheduledChange(policy: policy, effectiveFrom: day)
        } else {
            organization.payrollTimePolicyScheduled = nil
        }
    }

    static func organizationHasMyScheduleOptionsInDocument(_ data: [String: Any]) -> Bool {
        guard let settingsDict = data["settings"] as? [String: Any] else { return false }
        return settingsDict["myScheduleOptions"] != nil
    }

    private static func organizationAnnualLeaveDefaultsFromFirestore(_ data: [String: Any]) -> OrganizationAnnualLeaveDefaults {
        let daysPerYear = (data["daysPerYear"] as? NSNumber)?.doubleValue
            ?? (data["daysPerYear"] as? Double)
            ?? OrganizationAnnualLeaveDefaults.default.daysPerYear
        let startMonth = (data["startMonth"] as? NSNumber)?.intValue
            ?? (data["startMonth"] as? Int)
            ?? OrganizationAnnualLeaveDefaults.default.startMonth
        let endMonth = (data["endMonth"] as? NSNumber)?.intValue
            ?? (data["endMonth"] as? Int)
            ?? OrganizationAnnualLeaveDefaults.default.endMonth
        let carriesOver = data["carriesOver"] as? Bool ?? OrganizationAnnualLeaveDefaults.default.carriesOver
        return OrganizationAnnualLeaveDefaults(
            daysPerYear: daysPerYear,
            startMonth: startMonth,
            endMonth: endMonth,
            carriesOver: carriesOver,
            // RULEBOOK 1.13.0 §4.4 `parseMaxCarryOverDays`: null / blank / negative = no cap.
            maxCarryOverDays: CanonicalBusinessEngine.parseMaxCarryOverDays(data["maxCarryOverDays"])
        )
    }

    /// `resolveWarningDetectionRaw(topLevel, nested)` (RULEBOOK §4.6): the top-level `warningDetection` map is the one used;
    /// the older copy under `settings` is read whole only when there is none, else gives only its excluded people when the
    /// top-level map has no such list. Nil when neither is stored (or the script did not answer).
    static func resolveWarningDetectionRaw(topLevel: [String: Any]?, nested: [String: Any]?) -> [String: Any]? {
        guard topLevel != nil || nested != nil else { return nil }
        func argument(_ map: [String: Any]?) -> Any { map.map { jsonReadyDictionary($0) as Any } ?? NSNull() }
        return CanonicalBusinessEngine.callJSON(
            "resolveWarningDetectionRaw", arguments: [argument(topLevel), argument(nested)]
        ) as? [String: Any]
    }

    private static func paymentRunDateRangesFromFirestore(_ data: [String: Any]) -> [PaymentRunDateRange] {
        let rows = (data["paymentRunDateRanges"] as? [Any]) ?? []
        let cleanRows: [[String: Any]] = rows.compactMap { entry in
            guard let row = entry as? [String: Any] else { return nil }
            var out: [String: Any] = [:]
            for key in ["startDay", "endDay", "startDate", "endDate"] {
                if let number = jsonReadyNumber(row[key]) {
                    out[key] = number
                }
            }
            return out
        }
        let parsed = CanonicalBusinessEngine.parsePaymentRunDateRanges(["paymentRunDateRanges": cleanRows]) ?? []
        let ranges = parsed.compactMap { range -> PaymentRunDateRange? in
            guard range.startDay >= 1, range.endDay >= 1 else { return nil }
            return PaymentRunDateRange(startDay: range.startDay, endDay: range.endDay)
        }
        if ranges.isEmpty {
            return OrganizationInvoicingSettings.default.paymentRunDateRanges
        }
        return ranges
    }

    private static func jsonReadyDictionary(_ data: [String: Any]) -> [String: Any] {
        var out: [String: Any] = [:]
        for (key, value) in data {
            if let ready = jsonReadyValue(value) {
                out[key] = ready
            }
        }
        return out
    }

    private static func jsonReadyValue(_ value: Any) -> Any? {
        if value is NSNull { return nil }
        if let flag = value as? Bool { return flag }
        if let number = jsonReadyNumber(value) { return number }
        if let text = value as? String { return text }
        if let rows = value as? [Any] {
            return rows.compactMap(jsonReadyValue)
        }
        if let rows = value as? NSArray {
            return rows.compactMap { jsonReadyValue($0) }
        }
        if let map = value as? [String: Any] {
            return jsonReadyDictionary(map)
        }
        return nil
    }

    private static func jsonReadyNumber(_ value: Any?) -> Int? {
        if let number = value as? Int { return number }
        if let number = value as? Int64 { return Int(number) }
        if let number = value as? Double { return Int(number) }
        if let number = value as? NSNumber { return number.intValue }
        if let text = value as? String, let number = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return number
        }
        return nil
    }

    static func warningDetectionFirestoreMap(_ settings: OrgWarningDetectionSettings) -> [String: Any] {
        let canonical = CanonicalBusinessEngine.CanonicalWarningDetection(
            detectClashes: settings.detectClashes,
            clashLookaheadMode: settings.clashLookaheadMode.rawValue,
            clashLookaheadDays: settings.clashLookaheadDays,
            includeWeekendsForUnbookedLabour: settings.includeWeekendsForUnbookedLabour,
            excludedUserIdsFromUnbookedWarnings: settings.excludedUserIdsFromUnbookedWarnings
        )
        guard var map = CanonicalBusinessEngine.warningDetectionToFirestore(canonical) else {
            return settings.asFirestoreDictionary()
        }
        // RULEBOOK 1.19.0 §4.6 (`warningDetectionToFirestore`): the whole `weekendCoverage` map, one field of the partial
        // update. It is read on every load, so a save of any other warning setting writes it back unchanged.
        if let coverage = settings.weekendCoverage { map["weekendCoverage"] = coverage.asFirestoreDictionary() }
        return map
    }

    static func invoicingFirestoreMap(_ settings: OrganizationInvoicingSettings) -> [String: Any] {
        if let map = CanonicalBusinessEngine.invoicingToFirestore(settings.canonicalInvoicingSettings()) {
            return map
        }
        return [
            "paymentRunMode": settings.paymentRunMode.rawValue,
            "paymentDateMode": settings.paymentDateMode.rawValue,
            "paymentRunDateRanges": settings.paymentRunDateRanges.map { range in
                [
                    "startDay": range.startDay,
                    "endDay": range.endDay,
                    "startDate": range.startDay,
                    "endDate": range.endDay,
                ]
            },
            "paymentDates": settings.paymentDates,
            "noteToUsers": settings.noteToUsers,
            "recurringPaymentRunSummary": settings.recurringPaymentRunSummary,
            "recurringRunStartDay": settings.recurringRunStartDay.rawValue,
            "recurringRunEndDay": settings.recurringRunEndDay.rawValue,
            "recurringPaymentDay": settings.recurringPaymentDay.rawValue,
        ]
    }

    private static func organizationInvoicingFromFirestore(_ data: [String: Any]) -> OrganizationInvoicingSettings {
        // RULEBOOK 1.78.0 §4.5: the line manager sign-off reminder's days (`parseLineManagerReminderDays`).
        let reminderDays = CanonicalBusinessEngine.parseLineManagerReminderDays(data["lineManagerReminderDaysBeforePayday"])
        if let parsed = CanonicalBusinessEngine.parseInvoicing(jsonReadyDictionary(data)),
           var settings = invoicingSettings(from: parsed) {
            settings.timesheetSubmission = parsed.timesheetSubmission
            settings.lineManagerReminderDaysBeforePayday = reminderDays
            return settings
        }
        var settings = invoicingSettingsFallback(data)
        settings.lineManagerReminderDaysBeforePayday = reminderDays
        return settings
    }

    private static func invoicingSettings(from parsed: CanonicalBusinessEngine.CanonicalInvoicingSettings) -> OrganizationInvoicingSettings? {
        guard let paymentRunMode = PaymentRunConfigurationMode(rawValue: parsed.paymentRunMode),
              let paymentDateMode = PaymentDateConfigurationMode(rawValue: parsed.paymentDateMode) else {
            return nil
        }
        let ranges = parsed.paymentRunDateRanges.compactMap { range -> PaymentRunDateRange? in
            guard range.startDay >= 1, range.endDay >= 1 else { return nil }
            return PaymentRunDateRange(startDay: range.startDay, endDay: range.endDay)
        }
        let paymentDates = parsed.paymentDates.compactMap { Int($0) }.filter { (1...31).contains($0) }
        let start = RecurringPaymentDay(rawValue: parsed.recurringRunStartDay) ?? .monday
        let end = RecurringPaymentDay(rawValue: parsed.recurringRunEndDay) ?? .sunday
        let pay = RecurringPaymentDay(rawValue: parsed.recurringPaymentDay) ?? .friday
        var settings = OrganizationInvoicingSettings(
            paymentRunMode: paymentRunMode,
            paymentDateMode: paymentDateMode,
            paymentRunDateRanges: ranges.isEmpty ? OrganizationInvoicingSettings.default.paymentRunDateRanges : ranges,
            paymentDates: paymentDates,
            noteToUsers: parsed.noteToUsers,
            recurringPaymentRunSummary: "In arrears: \(start.title) to \(end.title) (of the previous week)",
            recurringRunStartDay: start,
            recurringRunEndDay: end,
            recurringPaymentDay: pay
        )
        settings.timesheetSubmission = parsed.timesheetSubmission
        settings.paymentRunHistory = parsed.paymentRunHistory
        return settings
    }

    private static func invoicingSettingsFallback(_ data: [String: Any]) -> OrganizationInvoicingSettings {
        let paymentRunMode = PaymentRunConfigurationMode(rawValue: (data["paymentRunMode"] as? String) ?? "")
            ?? .dateRanges
        let paymentDateMode = PaymentDateConfigurationMode(rawValue: (data["paymentDateMode"] as? String) ?? "")
            ?? .specificDates
        let recurringPaymentRunSummary = (data["recurringPaymentRunSummary"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let recurringRunStartDay = RecurringPaymentDay(rawValue: (data["recurringRunStartDay"] as? String) ?? "")
            ?? .monday
        let recurringRunEndDay = RecurringPaymentDay(rawValue: (data["recurringRunEndDay"] as? String) ?? "")
            ?? .sunday
        let recurringPaymentDay = RecurringPaymentDay(rawValue: (data["recurringPaymentDay"] as? String) ?? "")
            ?? .friday
        let noteToUsers = (data["noteToUsers"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let paymentDates = ((data["paymentDates"] as? [NSNumber])?.map(\.intValue))
            ?? (data["paymentDates"] as? [Int])
            ?? OrganizationInvoicingSettings.default.paymentDates

        let ranges = paymentRunDateRangesFromFirestore(data)

        var settings = OrganizationInvoicingSettings(
            paymentRunMode: paymentRunMode,
            paymentDateMode: paymentDateMode,
            paymentRunDateRanges: ranges,
            paymentDates: paymentDates,
            noteToUsers: noteToUsers,
            recurringPaymentRunSummary: recurringPaymentRunSummary?.isEmpty == false
                ? recurringPaymentRunSummary!
                : "In arrears: \(recurringRunStartDay.title) to \(recurringRunEndDay.title) (of the previous week)",
            recurringRunStartDay: recurringRunStartDay,
            recurringRunEndDay: recurringRunEndDay,
            recurringPaymentDay: recurringPaymentDay
        )
        settings.timesheetSubmission = OrganizationInvoicingSettings.timesheetSubmission(from: data)
        return settings
    }

    // Async version for better control
    @MainActor
    func loadUserOrganization(userId: String) async {
        print("🔥🔥🔥 DEBUG: loadUserOrganization (async) called for userId: \(userId)")
        if organizationLoadInProgress {
            print("🔥🔥🔥 DEBUG: ⏳ Organization load already in progress, skipping duplicate request")
            return
        }
        organizationLoadInProgress = true
        defer { organizationLoadInProgress = false }
        
            // Optionally keep cached name for offline display only AFTER Firebase fails —
            // assigning currentOrganization here used to trigger ContentView bootstrap
            // before the server org was verified, stacking with auth/bootstrap loads.
            if let cachedOrganization = loadOrganizationFromLocalStorage() {
                print("🔥🔥🔥 DEBUG: ✅ Found organization in local storage: \(cachedOrganization.name) (will verify against users/\(userId) in Firebase)")
                _ = cachedOrganization
            }
            
            await loadUserOrganizationFromFirebase(userId: userId)
            organizationLoadInProgress = false
            if visit?.opening == .wait { await ownMembershipChanged?() }
    }

    private nonisolated enum ServerReadTimeoutError: Error {
        case timedOut
    }

    func getDocumentWithServerTimeoutAndCacheFallback(
        _ ref: DocumentReference,
        timeoutSeconds: Double = 8.0
    ) async throws -> DocumentSnapshot {
        let path = ref.path
        do {
            return try await Self.readDocumentFromServer(ref, timeoutSeconds: timeoutSeconds)
        } catch {
            if error is ServerReadTimeoutError {
                print("🔥🔥🔥 DEBUG: ⏱️ Firestore server read timed out for \(path) - trying cache")
            } else if isOfflineNetworkError(error) {
                print("🔥🔥🔥 DEBUG: 🌐 Offline while reading \(path) from server - trying cache")
            } else {
                let nsError = error as NSError
                print("🔥🔥🔥 DEBUG: ⚠️ Server read failed for \(path) [\(nsError.domain):\(nsError.code)] - trying cache")
            }

            do {
                return try await ref.getDocument(source: .cache)
            } catch let notOnThisPhone {
                // No copy on this phone to go on with: a slow answer is still waited for, as it always was.
                guard error is ServerReadTimeoutError else { throw notOnThisPhone }
                return try await ref.getDocument(source: .server)
            }
        }
    }

    /// Off the main actor. A server read that never returns must not freeze the splash or Home.
    nonisolated static func readDocumentFromServer(
        _ ref: DocumentReference,
        timeoutSeconds: Double
    ) async throws -> DocumentSnapshot {
        try await FirestoreWriteAck.answer(timeoutSeconds: timeoutSeconds, timeoutError: ServerReadTimeoutError.timedOut) {
            try await ref.getDocument(source: .server)
        }
    }

    /// Off the main actor. Loading every project on the main actor left the Projects
    /// spinner up until the system killed the app.
    nonisolated static func readCollectionFromServer(
        _ collection: Query,
        timeoutSeconds: Double
    ) async throws -> QuerySnapshot {
        try await FirestoreWriteAck.answer(timeoutSeconds: timeoutSeconds, timeoutError: ServerReadTimeoutError.timedOut) {
            try await collection.getDocuments(source: .server)
        }
    }
    
    /// Load organization from Firebase
    @MainActor
    private func loadUserOrganizationFromFirebase(userId: String) async {
        print("🔥🔥🔥 DEBUG: ========== LOADING ORGANIZATION FROM FIREBASE ==========")
        print("🔥🔥🔥 DEBUG: User ID: \(userId)")
        print("🔥🔥🔥 DEBUG: Current user email: \(currentUser?.email ?? "N/A")")
        var failingReadStep = "starting organization bootstrap"
        var discoveredOrganizationId: String?
        var discoveredUserRoleRaw: String?
        
        do {
            failingReadStep = "reading users/\(userId)"
            print("🔥🔥🔥 DEBUG: Attempting to read user document: users/\(userId)")
            let userDoc = try await getDocumentWithServerTimeoutAndCacheFallback(
                db.collection("users").document(userId)
            )
            
            print("🔥🔥🔥 DEBUG: User document exists: \(userDoc.exists)")
            
            let userData: [String: Any]
            if userDoc.exists, let data = userDoc.data() {
                userData = data
                await syncSignedInEmailToProfileIfNeeded(userId: userId, storedData: data)
            } else {
                print("🔥🔥🔥 DEBUG: ❌ User document missing or empty at users/\(userId) — keeping this device's company")
                errorMessage = userDoc.exists
                    ? "User data is empty. Please contact support."
                    : "Your profile could not be found. Trying again…"
                userData = [:]
            }
            
            if let rawOrg = userData["organizationId"] {
                print("🔥🔥🔥 DEBUG: Raw organizationId field type: \(type(of: rawOrg)), value: \(rawOrg)")
            }
            
            let sharedOrg = organizationIdFromFirestore(userData["organizationId"])
            if let sharedOrg, !sharedOrg.isEmpty {
                sharedUserOrganizationId = normalizedOrganizationId(sharedOrg)
            }
            // Explicit switch, then this phone's cached_organizationId, then users/{uid}.organizationId.
            let choice = await applySessionOrganizationChoice(
                userId: userId,
                documentOrganizationId: sharedOrg,
                explicitOrganizationId: nil
            )
            guard let choice, !choice.organizationId.isEmpty else {
                print("🔥🔥🔥 DEBUG: Session chooser returned no company — not inventing one")
                print("🔥🔥🔥 DEBUG: User data keys: \(userData.keys.joined(separator: ", "))")
                if choice != nil {
                    currentOrganization = nil
                    sessionOrganizationId = ""
                }
                errorMessage = "Organization not linked. Attempting recovery..."
                await attemptToFixMissingOrganization(userId: userId, userData: userData)
                // Only a definite answer (the chooser ran and found none) shows the no-organisation screen; a
                // failed read never does.
                if choice != nil && currentOrganization == nil { sessionHasNoOrganization = true }
                return
            }
            let organizationId = choice.organizationId
            discoveredOrganizationId = organizationId
            discoveredUserRoleRaw = userData["role"] as? String
            
            print("🔥🔥🔥 DEBUG: ✅ Session organisation: \(organizationId) (shared users.organizationId: \(sharedOrg ?? "nil"))")
            
            // Migrate a DocumentReference to a string only for the company already stored on the user document.
            // Do not overwrite a different company — that is another platform's session.
            if organizationIdsMatch(sharedOrg, organizationId), !(userData["organizationId"] is String) {
                do {
                    try await ensureUserDocumentLinked(organizationId: organizationId)
                } catch {
                    print("🔥🔥🔥 DEBUG: ⚠️ organizationId → string migration failed (non-fatal): \(error.localizedDescription)")
                }
            }
            
            failingReadStep = "reading organizations/\(organizationId)"
            print("🔥🔥🔥 DEBUG: Attempting to read organization document: organizations/\(organizationId)")
            let orgDoc = try await getDocumentWithServerTimeoutAndCacheFallback(
                db.collection("organizations").document(organizationId)
            )
            
            print("🔥🔥🔥 DEBUG: Organization document exists: \(orgDoc.exists)")
            
            guard orgDoc.exists, let data = orgDoc.data() else {
                print("🔥🔥🔥 DEBUG: Organization document unread for \(organizationId) — keeping the session company")
                errorMessage = orgDoc.exists
                    ? "Organization data is empty. Please contact support."
                    : "Organization not found. Please contact support."
                publishSessionOrganizationIfNeeded(organizationId)
                return
            }

            if await rejectTrialBlockedOrganizationIfNeeded(organizationId: organizationId, orgData: data) {
                print("🔥🔥🔥 DEBUG: ❌ Trial access blocked for organisation: \(organizationId)")
                return
            }
            
            let organizationName = data["name"] as? String ?? "Unknown Organization"
            let creatorUserId = data["creatorUserId"] as? String
            print("🔥🔥🔥 DEBUG: ✅ Organization name: \(organizationName), creatorUserId: \(creatorUserId ?? "nil")")
            
            let orgSettings = Self.organizationSettingsFromOrgDocument(data)
            organizationHasFirestoreMyScheduleOptions = Self.organizationHasMyScheduleOptionsInDocument(data)
            var organization = organizationKeepingKnownName(Organization.make(
                fromFirestoreId: organizationId,
                data: data,
                settings: orgSettings,
                fallbackName: "Unknown Organization"
            ))
            Self.applyPayrollPolicyFields(from: data, to: &organization)
            
            self.sessionOrganizationId = normalizedOrganizationId(organizationId)
            self.currentOrganization = organization
            self.userRole = roleInOpenCompany(accountRole: userData["role"] as? String, organizationId: organizationId)
            self.errorMessage = nil // Clear any previous errors
            // RULEBOOK 1.133.0 §35 (P155): menu words come from the rulebook (`menuItemLabel`); stored
            // `settings.uiLabels.navigationLabels` are never read for the menu and never written (rulebook §1).
            
            // Store organization locally for offline access
            storeOrganizationLocally(organization)
            
            print("🔥🔥🔥 DEBUG: ✅✅✅ Organization loaded successfully - Name: \(organizationName), ID: \(organizationId)")
        } catch {
            if isSessionExpiredOrInvalidCredential(error) {
                await signOutRemovingPushToken(reason: .sessionExpired)
                errorMessage = forcedSignOutMessage(FirebaseBackend.sessionExpiredMessage)
                print("🔥🔥🔥 DEBUG: Session/credential expired – signed out so user can sign in again")
                return
            }
            if isOfflineNetworkError(error) {
                print("🔥🔥🔥 DEBUG: 🌐 Network offline while loading organization")
                errorMessage = "This phone appears to be offline. Reconnect and try again."
                return
            }
            let nsError = error as NSError
            if nsError.domain == "FIRFirestoreErrorDomain" && nsError.code == 7 {
                print("🔥🔥🔥 DEBUG: ❌ Firestore permission error - security rules need to be updated")
                print("🔥🔥🔥 DEBUG: Error: Missing or insufficient permissions")
                print("🔥🔥🔥 DEBUG: Error code: \(nsError.code), domain: \(nsError.domain)")
                print("🔥🔥🔥 DEBUG: Failing read step: \(failingReadStep)")
                print("🔥🔥🔥 DEBUG: Firebase projectID (must match rules deployment): \(FirebaseApp.app()?.options.projectID ?? "nil")")
                print("🔥🔥🔥 DEBUG: Please ensure Firestore security rules are published in Firebase Console")
                print("🔥🔥🔥 DEBUG: Rules should allow authenticated users to read their user document and organization")

                // If only the organization root read is denied, continue with a lightweight org context.
                if failingReadStep.hasPrefix("reading organizations/"),
                   let organizationId = discoveredOrganizationId {
                    let cachedName = loadOrganizationFromLocalStorage()?.name
                    let fallbackOrganization = Organization(
                        id: Manager.stableId(forFirestoreDocumentId: organizationId),
                        firestoreDocumentId: organizationId,
                        name: (cachedName?.isEmpty == false) ? cachedName! : "Recovered Organization",
                        settings: OrganizationSettings(),
                        officeAddressLine1: nil,
                        officeCity: nil,
                        officePostcode: nil,
                        countryCode: "GB",
                        defaultLatitude: nil,
                        defaultLongitude: nil,
                        creatorUserId: nil
                    )
                    self.sessionOrganizationId = normalizedOrganizationId(organizationId)
                    self.currentOrganization = fallbackOrganization
                    self.userRole = roleInOpenCompany(accountRole: discoveredUserRoleRaw, organizationId: organizationId)
                    self.errorMessage = nil
                    storeOrganizationLocally(fallbackOrganization)
                    print("🔥🔥🔥 DEBUG: ✅ Using fallback organization context despite org-root read denial: \(organizationId)")
                    NotificationCenter.default.post(name: .organizationDidLoad, object: nil)
                    return
                }
                
                if let userEmail = currentUser?.email, !suppressOrganizationReadPermissionRecovery {
                    print("🔥🔥🔥 DEBUG: Attempting recovery after permission error (one attempt)...")
                    suppressOrganizationReadPermissionRecovery = true
                    defer { suppressOrganizationReadPermissionRecovery = false }
                    let recovered = await recoverMissingOrganizationLink(userId: userId, userEmail: userEmail)
                    if recovered, currentOrganization != nil {
                        print("🔥🔥🔥 DEBUG: ✅ Recovery finished — organization loaded")
                        NotificationCenter.default.post(name: .organizationDidLoad, object: nil)
                        return
                    }
                }
                
                errorMessage = Self.companyNotOpenedMessage
            } else {
                print("🔥🔥🔥 DEBUG: ❌ Error loading organization: \(error.localizedDescription)")
                print("🔥🔥🔥 DEBUG: Full error: \(error)")
                errorMessage = "Failed to load organization: \(error.localizedDescription)"
            }
        }
    }
    
    // Helper function to attempt fixing missing organization
    @MainActor
    private func attemptToFixMissingOrganization(userId: String, userData: [String: Any]) async {
        let email = currentUser?.email ?? (userData["email"] as? String) ?? ""
        guard !email.isEmpty else { return }
        _ = await recoverMissingOrganizationLink(userId: userId, userEmail: email)
    }
    
    func getOrganizationData(organizationId: String) async throws -> OrganizationData? {
        let doc = try await db.collection("organizations").document(organizationId).getDocument()
        guard doc.exists else { return nil }
        
        let data = doc.data()!
        return OrganizationData(
            id: organizationId,
            name: CanonicalBusinessEngine.parseOrganizationName(Organization.nameParsePayload(from: data)) ?? "",
            members: data["members"] as? [String: String] ?? [:],
            settings: data["settings"] as? [String: Any] ?? [:],
            createdAt: (data["createdAt"] as? Timestamp)?.dateValue() ?? Date()
        )
    }
    
    func updateOrganizationData(_ orgData: OrganizationData) async throws {
        guard let nameFields = CanonicalBusinessEngine.organizationNameWriteFields(orgData.name, existingName: nil) else {
            throw NSError(
                domain: "FirebaseBackend",
                code: 0,
                userInfo: [NSLocalizedDescriptionKey: "Could not save the organisation name."]
            )
        }
        var data: [String: Any] = nameFields
        data["members"] = orgData.members
        data["settings"] = orgData.settings
        data["updatedAt"] = Timestamp(date: Date())
        
        try await db.collection("organizations").document(orgData.id).updateData(data)
    }
    
    // MARK: - Project Management
    
    private static func parseJobType(from rawValue: Any?, defaultValue: JobType) -> JobType {
        if let stringValue = rawValue as? String {
            if let exact = JobType(rawValue: stringValue) {
                return exact
            }
            let normalized = stringValue
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
                .replacingOccurrences(of: "_", with: " ")
                .replacingOccurrences(of: "-", with: " ")
            switch normalized {
            case "cat a", "cata", "cata project", "project", "projects", "regular", "main":
                return .catA
            case "cat b", "catb":
                return .catB
            case "small works", "smallworks", "small work":
                return .smallWorks
            case "maintenance":
                return .maintenance
            default:
                break
            }
        }
        return defaultValue
    }
    
    private static func parseManagerLegacy(from rawValue: Any?) -> ManagerLegacy {
        if let stringValue = rawValue as? String {
            if let exact = ManagerLegacy(rawValue: stringValue) {
                return exact
            }
            let normalized = stringValue
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            switch normalized {
            case "n/a", "na", "none", "other", "":
                return .na
            case "adam":
                return .adam
            case "billey":
                return .billey
            case "charley":
                return .charley
            case "farnie":
                return .farnie
            case "fin":
                return .fin
            case "greg":
                return .greg
            case "morgan":
                return .morgan
            case "ross":
                return .ross
            case "custom":
                return .custom
            default:
                break
            }
        }
        return .na
    }
    
    /// Repairs membership/link if a user can authenticate but org writes fail with permission denied.
    func repairCurrentUserOrganizationAccess(organizationId: String) async {
        guard currentUser != nil else { return }
        let orgIdStr = normalizedOrganizationId(organizationId)
        guard !orgIdStr.isEmpty else { return }
        // A signed-in user cannot write their own organizationId, and a normal member
        // cannot add themselves to organizations/{orgId}.members as admin.
        print("🔥🔥🔥 DEBUG: repairCurrentUserOrganizationAccess skipped Firestore writes for \(orgIdStr)")
    }

    func saveProject(_ project: Project, organizationId: String, mode: RecordSaveMode, previous: Project? = nil) async throws {
        print("🔥🔥🔥 DEBUG: [SAVE] Saving project \(project.siteName) at projects/\(project.documentId)")
        // CRITICAL: Ensure user document is linked before validation
        // This prevents "user is not linked to organization" errors
        do {
            try await ensureUserDocumentLinked(organizationId: organizationId)
        } catch {
            print("🔥🔥🔥 DEBUG: [SAVE] ⚠️ Could not ensure user document is linked: \(error.localizedDescription)")
            // Continue anyway - validation might still pass if user is in organization members
        }
        try await validateDataIntegrity(organizationId: organizationId)
        try await saveJobDocument(project, collection: "projects", organizationId: organizationId, mode: mode, previous: previous)
    }

    /// RULEBOOK 1.7.0 §1 "Partial writes only": a job save writes the fields `jobWriteFields` names (the manager
    /// ids, the address and the map pin each as a group; `id`, `createdAt` and `organizationId` on create only). A
    /// new job is created whole. Never a full `setData` over the stored job, which deleted fields this app does
    /// not hold. The path is the stored document id (`Project.documentId`).
    private func saveJobDocument(
        _ job: Project,
        collection: String,
        organizationId: String,
        mode: RecordSaveMode,
        previous: Project?
    ) async throws {
        let ref = db.collection("organizations").document(organizationId).collection(collection).document(job.documentId)
        let fields = Self.jobSaveFields(job, previous: previous, organizationId: organizationId, viewer: JobAccessContext.readViewer)
        do {
            // The copy the user edited is the baseline, so only the fields they changed are written.
            try await writeChangedRosterRow(
                ref,
                payload: fields.payload,
                previousPayload: fields.previous,
                writeFields: "jobWriteFields",
                mode: mode
            )
        } catch {
            let nsError = error as NSError
            print("🔥🔥🔥 DEBUG: [SAVE JOB] ❌ \(collection)/\(job.documentId): \(nsError.domain) \(nsError.code) \(error.localizedDescription)")
            throw error
        }
    }

    /// RULEBOOK 1.10.0 §16: a job save writes `managerUserIds = jobManagerUserIds(job, managers, accounts)` beside
    /// `managerIds` (the previous copy carries the stored list, so a change is written), and someone who may not change
    /// the manager list (`canChangeJobManagers` false: a manager without the toggle editing a job they manage) sends
    /// none of `JOB_MANAGER_LIST_FIELDS` (`jobWriteWithoutManagerList`) — the rules refuse such a write otherwise.
    static func jobSaveFields(
        _ job: Project,
        previous: Project?,
        organizationId: String,
        viewer: JobAccessViewer?
    ) -> (payload: [String: Any], previous: [String: Any]?) {
        var payload = jobDocumentPayload(job, organizationId: organizationId)
        var previousPayload = previous.map { jobDocumentPayload($0, organizationId: organizationId) }
        if let ids = JobAccessContext.managerUserIds(for: job) {
            payload["managerUserIds"] = ids.isEmpty ? FieldValue.delete() as Any : ids as Any
        }
        if let previous, !previous.storedManagerUserIds.isEmpty {
            previousPayload?["managerUserIds"] = previous.storedManagerUserIds
        }
        if let viewer, !CanonicalBusinessEngine.canChangeJobManagers(viewer, kind: job.jobKind) {
            let keep = CanonicalBusinessEngine.jobWriteKeysWithoutManagerList(Array(payload.keys))
                ?? Set(payload.keys).subtracting(CanonicalBusinessEngine.jobManagerListFields)
            payload = payload.filter { keep.contains($0.key) }
            previousPayload = previousPayload?.filter { keep.contains($0.key) }
        }
        return (payload, previousPayload)
    }

    /// The fields a job save would write, as native Firestore values. "No value" is `FieldValue.delete()`, which
    /// `jobWriteFields` turns into a removal only when the stored job has that field. Ids are the stored ids.
    static func jobDocumentPayload(_ job: Project, organizationId: String) -> [String: Any] {
        func orDelete(_ value: Any?) -> Any { value ?? FieldValue.delete() }
        let managerIds = job.allAssignedManagerIds.map { job.storedManagerId(for: $0) }
        let primaryManager = (job.managerId ?? job.allAssignedManagerIds.first).map { job.storedManagerId(for: $0) }
        return [
            "jobNumber": job.jobNumber,
            "siteName": job.siteName,
            "addressLine1": job.addressLine1,
            "addressLine2": job.addressLine2 ?? "",
            "townCity": job.townCity,
            "postcode": job.postcode,
            // Keep siteAddress for backward compatibility
            "siteAddress": job.siteAddress,
            "client": [
                "id": job.client.documentId,
                "name": job.client.name,
                "email": job.client.email ?? "",
                "phone": job.client.phone ?? ""
            ],
            "startDate": Timestamp(date: job.startDate),
            "endDate": Timestamp(date: job.endDate),
            "jobType": job.jobType.rawValue,
            "customJobType": orDelete(job.customJobType),
            // The primary manager's name (web `managerLegacy`), else the legacy label as read; never "Custom"
            // (`parseJobDocument` reads "Custom" as no name).
            "manager": JobManagerLabel.storedValue(job),
            "managerId": orDelete(primaryManager),
            "managerIds": managerIds.isEmpty ? FieldValue.delete() as Any : managerIds as Any,
            "isLive": job.isLive,
            "description": job.description ?? "",
            // RULEBOOK 1.33.0: only the operatives' hide list is written; `hiddenManagerUserIds` is never written (a
            // stored value stays as it is — saves write changed fields only).
            "hiddenOperativeUserIds": Array(job.hiddenOperativeUserIds).sorted(),
            "usesMapPinForLocation": job.usesMapPinForLocation,
            "latitude": orDelete(job.latitude),
            "longitude": orDelete(job.longitude),
            "organizationId": organizationId,
            "createdAt": Timestamp(date: job.createdAt),
            "updatedAt": Timestamp(date: job.updatedAt)
        ]
    }

    /// RULEBOOK 1.7.0 §1 "Document readers": `projects/{id}` and `smallWorks/{id}` are read only through
    /// `parseJobDocument` (web uses the same reader). The job id is the document id in stored case and the client
    /// and manager ids are kept as stored (a non-UUID id is kept with a stable in-app UUID, never random or
    /// dropped). A job with no start date starts on its creation day; no end date ends on its start day. The
    /// placeholder document is skipped. Tests call this with raw documents.
    static func jobs(fromDocuments documents: [(id: String, data: [String: Any])], smallWorks: Bool) -> [Project] {
        documents.compactMap { doc -> Project? in
            guard let row = CanonicalBusinessEngine.parseJobDocument(documentId: doc.id, data: doc.data, smallWorks: smallWorks) else {
                NSLog(
                    "JOB_DOCUMENT_REFUSED collection=%@ id=%@ reason=%@",
                    smallWorks ? "smallWorks" : "projects",
                    doc.id,
                    jobRefusalReason(documentId: doc.id)
                )
                return nil
            }
            return job(fromCanonical: row, smallWorks: smallWorks, storedManagerName: doc.data["manager"])
        }
    }

    /// Why `parseJobDocument` returned nothing for a document, for the `JOB_DOCUMENT_REFUSED` log line. The reader
    /// refuses only a blank id and the legacy placeholder (`workDocuments` drops the same); anything else means the
    /// packed script did not answer, which is a device fault, not the document.
    nonisolated static func jobRefusalReason(documentId: String) -> String {
        if documentId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "blank document id" }
        if let kept = CanonicalBusinessEngine.workDocuments(projects: [["id": documentId]], smallWorks: []), kept.isEmpty {
            return "legacy placeholder document (workDocuments)"
        }
        return ReaderDiagnostics.scriptAnswers()
            ? "parseJobDocument returned nothing"
            : "rulebook script did not answer"
    }

    /// One `parseJobDocument` row as a `Project`. `storedManagerName` is the legacy `manager` label (the reader
    /// drops "Custom"; the legacy picker still shows it).
    static func job(fromCanonical row: CanonicalDocumentRow, smallWorks: Bool, storedManagerName: Any? = nil) -> Project {
        // RULEBOOK 1.8.0: `client.id` is the stored id (`client.id`, else `clientId`), else `jobClientId` when the job
        // names a client — the same derived id on web; the next job save writes it.
        let clientRow = CanonicalDocumentRow(row.map("client"))
        let clientId = clientRow?.text("id") ?? ""
        let client = Client(
            id: WorkDocumentKeys.inAppId(for: clientId.isEmpty ? "job-client.\(row.id)" : clientId),
            name: clientRow?.optionalText("name") ?? "Unknown Client",
            email: clientRow?.optionalText("email"),
            phone: clientRow?.optionalText("phone"),
            firestoreDocumentId: clientId.isEmpty ? nil : clientId
        )
        let startDate = row.date("startMs") ?? Date()
        let endDate = row.date("endMs") ?? startDate
        // A `smallWorks` document is a small works job whatever its stored `jobType` says (web writes "CAT A" when
        // the field was missing). `jobType` routes the in-app list and the save collection, so a small works
        // document typed "CAT A" was dropped by the small works listener and, before that, shown and saved as a
        // project. The stored `jobType` field is not rewritten: saves diff against this same read copy.
        //
        // The same holds the other way: a `projects` document is a project whatever its stored `jobType` says. Web
        // project forms offer "Small Works" from the job type catalogue, so older web projects are stored in
        // `projects` typed "Small Works". iOS read those as small works, the projects load and listener then left
        // them out and the small works listener (another collection) never had them: the job vanished from iOS while
        // web still showed it. It is listed under Projects as CAT A (web `collectionJobTypeForName`), saved back to
        // `projects`, and its stored `jobType` is not rewritten (a save diffs against this read copy).
        let storedJobType = parseJobType(from: row.optionalText("jobType"), defaultValue: .catA)
        let jobType: JobType = smallWorks
            ? .smallWorks
            : (storedJobType == .smallWorks ? .catA : storedJobType)
        let manager = parseManagerLegacy(from: row.optionalText("managerName") ?? storedManagerName)
        let storedManagerIds = row.strings("managerIds")
        let storedPrimary = row.optionalText("managerId")
        let managerIds = storedManagerIds.map { WorkDocumentKeys.inAppId(for: $0) }
        let managerId = storedPrimary.map { WorkDocumentKeys.inAppId(for: $0) }
        let hiddenOperativeUserIds = Set(row.strings("hiddenOperativeUserIds"))
        let siteName = row.optionalText("siteName") ?? (smallWorks ? "Unnamed Small Works" : "Unnamed Project")
        let addressLine1 = row.text("addressLine1")
        let townCity = row.text("townCity")
        let postcode = row.text("postcode")
        let siteAddress = row.text("siteAddress")
        var job: Project
        if addressLine1.isEmpty && townCity.isEmpty && postcode.isEmpty && !siteAddress.isEmpty {
            // Legacy one-line address only.
            job = Project(
                id: WorkDocumentKeys.inAppId(for: row.id),
                jobNumber: row.text("jobNumber"),
                siteName: siteName,
                siteAddress: siteAddress,
                client: client,
                startDate: startDate,
                endDate: endDate,
                jobType: jobType,
                manager: manager,
                isLive: row.bool("isLive", default: true),
                description: row.optionalText("description"),
                notes: row.optionalText("notes"),
                hiddenOperativeUserIds: hiddenOperativeUserIds
            )
            job.managerId = managerId
            job.managerIds = managerIds
            job.customJobType = row.optionalText("customJobType")
        } else {
            job = Project(
                id: WorkDocumentKeys.inAppId(for: row.id),
                jobNumber: row.text("jobNumber"),
                siteName: siteName,
                addressLine1: addressLine1,
                addressLine2: row.optionalText("addressLine2"),
                townCity: townCity,
                postcode: postcode,
                client: client,
                startDate: startDate,
                endDate: endDate,
                jobType: jobType,
                customJobType: row.optionalText("customJobType"),
                manager: manager,
                managerId: managerId,
                managerIds: managerIds,
                isLive: row.bool("isLive", default: true),
                description: row.optionalText("description"),
                notes: row.optionalText("notes"),
                hiddenOperativeUserIds: hiddenOperativeUserIds
            )
        }
        // `parseJobDocument` `managerName`: the stored label as a name ("Custom" reads as none).
        job.managerName = row.optionalText("managerName") ?? (storedManagerName as? String).flatMap { name in
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty || trimmed.lowercased() == "custom" ? nil : trimmed
        }
        job.usesMapPinForLocation = row.bool("usesMapPinForLocation")
        job.latitude = row.number("latitude")
        job.longitude = row.number("longitude")
        if let createdAt = row.date("createdAtMs") { job.createdAt = createdAt }
        if let updatedAt = row.date("updatedAtMs") { job.updatedAt = updatedAt }
        job.firestoreDocumentId = row.id
        // The collection this document was read from: the kind for every list, picker, slice and write.
        job.sourceCollection = smallWorks ? .smallWorks : .projects
        job.storedManagerIds = storedManagerIds + (storedPrimary.map { primary in
            storedManagerIds.contains(primary) ? [] : [primary]
        } ?? [])
        job.storedManagerUserIds = row.strings("managerUserIds")
        // RULEBOOK 1.122.0 §21: the job list cards read these as `parseJobDocument` returns them (`worksCardJSON`).
        job.storedJobType = row.text("jobType")
        job.storedSiteAddress = row.text("siteAddress")
        job.storedClientName = clientRow?.text("name") ?? ""
        return job
    }
    
    /// Server-first collection read. An empty Firestore persistence cache is NOT treated as
    /// "this organisation has zero documents" — that is what made TestFlight lists vanish.
    /// The server attempt is off the main actor and gives up after 8 seconds.
    private func getDocumentsPreferringServer(_ collection: CollectionReference) async throws -> QuerySnapshot {
        do {
            return try await Self.readCollectionFromServer(collection, timeoutSeconds: 8)
        } catch {
            let timedOut = error is ServerReadTimeoutError
            guard timedOut || isFirestorePermissionDenied(error) || isOfflineNetworkError(error) else { throw error }
            if timedOut {
                print("🔥🔥🔥 DEBUG: ⏱️ Firestore collection read timed out for \(collection.path) — trying cache")
            }
            let cached: QuerySnapshot
            do {
                cached = try await collection.getDocuments(source: .cache)
            } catch {
                throw error
            }
            if cached.documents.isEmpty {
                print("🔥🔥🔥 DEBUG: Empty Firestore cache after server failure — not treating as a successful empty list")
                // No copy on this phone to show meanwhile: a slow answer is still waited for, as it always was.
                if timedOut { return try await collection.getDocuments(source: .server) }
                throw error
            }
            return cached
        }
    }

    /// The job documents of `collection` this viewer may read (`jobQueryPlan`), as `(id, data)` rows. The whole
    /// collection keeps the server-first read with its cache rule (`getDocumentsPreferringServer`).
    func readPlannedJobRows(organizationId orgId: String, collection: String) async throws -> LiveDocumentRows {
        let plan = jobReadSources(organizationId: orgId, collection: collection)
        if plan.sources.count == 1, case let .query(query, _) = plan.sources[0].kind, let whole = query as? CollectionReference {
            let snapshot = try await getDocumentsPreferringServer(whole)
            // A read the store stopped waiting for says nothing about the read that came after it.
            if Task.isCancelled {
                print("🔥🔥🔥 DEBUG: [LOAD] \(collection) answered after its limit; not noted")
            } else if snapshot.metadata.isFromCache {
                jobCollectionsReadFromCache.insert(collection)
            } else {
                jobCollectionsReadFromCache.remove(collection)
            }
            return snapshot.documents.map { (id: $0.documentID, data: $0.data()) }
        }
        return try await readPlannedRows(plan.sources)
    }

    func loadProjects(organizationId: String) async throws -> [Project] {
        let orgId = try await ensureReadableOrganization(organizationId)
        // RULEBOOK 1.10.0 §17 / 1.33.0: the job queries `jobQueryPlan` names (whole collection for admins and every
        // manager, single documents for operatives).
        let rows = try await readPlannedJobRows(organizationId: orgId, collection: "projects")
        let jobs = Self.jobs(fromDocuments: rows, smallWorks: false)
        print("🔥🔥🔥 DEBUG: [LOAD] ✅ Loaded \(jobs.count) of \(rows.count) projects documents")
        // Documents arrived but none could be read: a failed read, not an empty company (the store keeps its list).
        if LiveSnapshotMerge.loadYieldedNothing(collection: "projects", documentIds: rows.map(\.id), parsedCount: jobs.count) {
            throw RulebookReaderYieldedNothingError(collection: "projects", rowCount: rows.count)
        }
        return jobs
    }
    
    func saveClient(_ client: Client, organizationId: String, mode: RecordSaveMode, previous: Client? = nil) async throws {
        print("🔥🔥🔥 DEBUG: saveClient called with organizationId: \(organizationId)")
        guard currentUser != nil else {
            throw NSError(
                domain: "FirebaseBackend",
                code: 401,
                userInfo: [NSLocalizedDescriptionKey: "You must be signed in to save a client."]
            )
        }
        let resolved = await resolveOrganizationIdForFirebaseWrites(preferredFallback: organizationId)
            ?? normalizedOrganizationId(organizationId)
        guard !resolved.isEmpty else {
            throw NSError(
                domain: "FirebaseBackend",
                code: 400,
                userInfo: [NSLocalizedDescriptionKey: Self.companyNotOpenedMessage]
            )
        }
        let orgId = try await ensureReadableOrganization(resolved)
        do {
            try await ensureUserDocumentLinked(organizationId: orgId)
        } catch {
            print("🔥🔥🔥 DEBUG: [saveClient] ensureUserDocumentLinked: \(error.localizedDescription)")
        }
        await repairCurrentUserOrganizationAccess(organizationId: orgId)
        
        try await validateDataIntegrity(organizationId: orgId)
        
        // RULEBOOK 1.6.0 §1, §11: a partial update of the fields `clientWriteFields` names (a new client is
        // created whole). `id`, `createdAt` and `organizationId` are written on create only.
        // RULEBOOK 1.158.0 §1 `clientCreateDocument`: a new client's fields, the same eight as before.
        let data: [String: Any]
        if mode == .create {
            guard var created = CanonicalBusinessEngine.clientCreateFields(client, organizationId: orgId) else {
                throw CanonicalWriteUnavailableError(function: "clientCreateDocument")
            }
            created["createdAt"] = Timestamp(date: client.createdAt)
            data = created
        } else {
            data = Self.clientDocumentPayload(client, organizationId: orgId)
        }
        
        print("🔥🔥🔥 DEBUG: Saving client to organizations/\(orgId)/clients/\(client.documentId)")
        
        let ref = db.collection("organizations").document(orgId).collection("clients").document(client.documentId)
        if mode == .update, let previous {
            try await writeClientEdit(client, opened: previous, to: ref)
        } else {
            let previousData = previous.map { Self.clientDocumentPayload($0, organizationId: orgId) }
            try await writeChangedRosterRow(ref, payload: data, previousPayload: previousData, writeFields: "clientWriteFields", mode: mode)
        }
        
        print("🔥🔥🔥 DEBUG: Client saved successfully to Firebase")
    }

    /// RULEBOOK 1.158.0 §1 `clientEditFields(opened, form)`: a partial update of only what this person changed from the
    /// client as the form opened it. A client deleted on another device is refused, never re-created.
    private func writeClientEdit(_ client: Client, opened: Client, to ref: DocumentReference) async throws {
        let snapshot = try await ref.getDocument(source: .server)
        guard RecordWritePlan.action(mode: .update, documentExists: snapshot.exists) == .update else {
            throw RecordDeletedElsewhereError(collection: ref.parent.collectionID, documentId: ref.documentID)
        }
        guard let edit = CanonicalBusinessEngine.clientEditFields(opened: opened, form: client) else {
            throw CanonicalWriteUnavailableError(function: "clientEditFields")
        }
        guard edit.changed else { return }
        var fields: [String: Any] = edit.set
        for key in edit.removeKeys { fields[key] = FieldValue.delete() }
        try await ref.updateData(WriteMetadata.stamped(fields, userId: auth.currentUser?.uid))
    }
    
    static func clientDocumentPayload(_ client: Client, organizationId: String) -> [String: Any] {
        [
            "id": client.documentId,
            "name": client.name,
            "contactPerson": client.contactPerson ?? "",
            "email": client.email ?? "",
            "phone": client.phone ?? "",
            "address": client.address ?? "",
            "organizationId": organizationId,
            "createdAt": Timestamp(date: client.createdAt)
        ]
    }

    /// The clients, and whether the server answered (not this phone's own copy).
    func loadClients(organizationId: String) async throws -> (clients: [Client], fromServer: Bool) {
        let orgId = try await ensureReadableOrganization(organizationId)
        print("🔥🔥🔥 DEBUG: loadClients called for organization: \(orgId)")
        let snapshot: QuerySnapshot
        do {
            snapshot = try await db.collection("organizations").document(orgId).collection("clients").getDocuments(source: .server)
        } catch {
            if isFirestorePermissionDenied(error) || isOfflineNetworkError(error) {
                print("🔥🔥🔥 DEBUG: [LOAD CLIENTS] Server clients read failed for \(orgId) - trying cache fallback")
                snapshot = try await db.collection("organizations").document(orgId).collection("clients").getDocuments(source: .cache)
            } else {
                throw error
            }
        }
        
        let clients = Self.clients(fromDocuments: snapshot.documents.map { (id: $0.documentID, data: $0.data()) })
        
        print("🔥🔥🔥 DEBUG: Loaded \(clients.count) of \(snapshot.documents.count) clients from Firebase")
        // Recorded only: an empty result keeps the clients on screen (`ProjectStore.loadData`); an error there
        // would replace them with the clients named on jobs.
        _ = LiveSnapshotMerge.loadYieldedNothing(collection: "clients", documentIds: snapshot.documents.map(\.documentID), parsedCount: clients.count)
        return (clients, !snapshot.metadata.isFromCache)
    }
    
    /// RULEBOOK 1.6.0 §1 "Document readers": `clients/{id}` are read only through the rulebook's
    /// `parseClientDocument`. The record id is the document id in stored case (a non-UUID id is kept; a stored
    /// `id` field never replaces it). Tests call this with raw documents.
    static func clients(fromDocuments documents: [(id: String, data: [String: Any])]) -> [Client] {
        documents.compactMap { doc -> Client? in
            guard let row = CanonicalBusinessEngine.parseClientDocument(documentId: doc.id, data: doc.data) else { return nil }
            var client = Client(
                id: WorkDocumentKeys.inAppId(for: row.id),
                name: row.text("name"),
                contactPerson: row.optionalText("contactPerson"),
                email: row.optionalText("email"),
                phone: row.optionalText("phone"),
                address: row.optionalText("address"),
                firestoreDocumentId: row.id
            )
            if let createdAt = row.date("createdAtMs") { client.createdAt = createdAt }
            if let updatedAt = row.date("updatedAtMs") { client.updatedAt = updatedAt }
            return client
        }
    }
    
    func deleteClient(_ client: Client, organizationId: String) async throws {
        print("🔥🔥🔥 DEBUG: deleteClient called for client: \(client.name), organization: \(organizationId)")
        try await db.collection("organizations").document(organizationId).collection("clients").document(client.documentId).delete()
        print("🔥🔥🔥 DEBUG: Client deleted successfully from Firebase")
    }
    
    func deleteProject(_ project: Project, organizationId: String) async throws {
        print("🔥🔥🔥 DEBUG: deleteProject called for: \(project.siteName), organization: \(organizationId)")
        await removeFutureBookingsOfDeletedJob(project, organizationId: organizationId)
        try await db.collection("organizations").document(organizationId).collection("projects").document(project.documentId).delete()
        print("🔥🔥🔥 DEBUG: Project deleted successfully from Firebase")
    }

    /// RULEBOOK 1.10.0 §2: deleting a job removes its labour, subcontractor and job-linked manager site bookings dated
    /// today or later (`jobDeleteBookingRemovals`), each with its tombstone (`deleteBookingWithTombstone`); past
    /// bookings stay for timesheets and reports. A booking the rules refuse to delete is logged and left in place.
    /// Bookings are found under every spelling of the job id (stored, upper-case UUID older builds wrote, lower
    /// case web wrote); the rulebook then matches ids without case.
    private func removeFutureBookingsOfDeletedJob(_ job: Project, organizationId: String) async {
        var lookup: [String] = []
        for value in JobKeys.queryValues(for: job.id) + [job.documentId, job.documentId.uppercased(), job.documentId.lowercased()]
        where !value.isEmpty && !lookup.contains(value) {
            lookup.append(value)
        }
        let org = db.collection("organizations").document(organizationId)
        func rows(_ collection: String, field: String) async -> [[String: Any]] {
            do {
                let snapshot = try await org.collection(collection).whereField(field, in: lookup).getDocuments()
                return snapshot.documents.map { doc in
                    let data = doc.data()
                    var row: [String: Any] = ["id": doc.documentID]
                    for key in ["projectId", "locationType", "locationId"] {
                        if let value = data[key] as? String { row[key] = value }
                    }
                    // `bookingDateMs` reads every stored date shape (Timestamp, text day, millis).
                    row["dateMs"] = CanonicalBusinessEngine.callJSON("bookingDateMs", arguments: [Self.firestoreJSON(data["date"] ?? NSNull())]) as? Double ?? 0
                    return row
                }
            } catch {
                print("🔥🔥🔥 DEBUG: [DELETE JOB] could not read the job's \(collection): \(error.localizedDescription)")
                return []
            }
        }
        let labour = await rows("bookings", field: "projectId")
        let subcontractor = await rows("subcontractorBookings", field: "projectId")
        let managerSite = await rows("managerSiteBookings", field: "locationId")
        guard !(labour.isEmpty && subcontractor.isEmpty && managerSite.isEmpty),
              let removals = CanonicalBusinessEngine.jobDeleteBookingRemovals(
                projectId: job.documentId,
                bookings: labour,
                subcontractorBookings: subcontractor,
                managerSiteBookings: managerSite,
                now: Date()
              ) else { return }
        for (collection, ids) in [("bookings", removals.bookings), ("subcontractorBookings", removals.subcontractorBookings), ("managerSiteBookings", removals.managerSiteBookings)] {
            for id in ids {
                do {
                    try await deleteBookingWithTombstone(collection: collection, bookingId: id, organizationId: organizationId)
                } catch {
                    print("🔥🔥🔥 DEBUG: [DELETE JOB] \(collection)/\(id) not removed: \(error.localizedDescription)")
                }
            }
        }
    }
    
    // MARK: - Small Works Management (Separate Collection)
    
    func saveSmallWorks(_ smallWork: Project, organizationId: String, mode: RecordSaveMode, previous: Project? = nil) async throws {
        print("🔥🔥🔥 DEBUG: [SAVE SMALL WORKS] Saving small works \(smallWork.siteName) at smallWorks/\(smallWork.documentId)")
        // CRITICAL: Ensure user document is linked before validation
        // This prevents "user is not linked to organization" errors
        do {
            try await ensureUserDocumentLinked(organizationId: organizationId)
        } catch {
            print("🔥🔥🔥 DEBUG: [SAVE SMALL WORKS] ⚠️ Could not ensure user document is linked: \(error.localizedDescription)")
            // Continue anyway - validation might still pass if user is in organization members
        }
        try await validateDataIntegrity(organizationId: organizationId)
        try await saveJobDocument(smallWork, collection: "smallWorks", organizationId: organizationId, mode: mode, previous: previous)
    }
    
    func loadSmallWorks(organizationId: String) async throws -> [Project] {
        let orgId = try await ensureReadableOrganization(organizationId)
        // RULEBOOK 1.10.0 §17: `jobQueryPlan` (see `loadProjects`).
        let rows = try await readPlannedJobRows(organizationId: orgId, collection: "smallWorks")
        let jobs = Self.jobs(fromDocuments: rows, smallWorks: true)
        print("🔥🔥🔥 DEBUG: [LOAD SMALL WORKS] ✅ Loaded \(jobs.count) of \(rows.count) smallWorks documents")
        if LiveSnapshotMerge.loadYieldedNothing(collection: "smallWorks", documentIds: rows.map(\.id), parsedCount: jobs.count) {
            throw RulebookReaderYieldedNothingError(collection: "small works", rowCount: rows.count)
        }
        return jobs
    }
    
    func deleteSmallWorks(_ smallWork: Project, organizationId: String) async throws {
        print("🔥🔥🔥 DEBUG: deleteSmallWorks called for: \(smallWork.siteName), organization: \(organizationId)")
        await removeFutureBookingsOfDeletedJob(smallWork, organizationId: organizationId)
        try await db.collection("organizations").document(organizationId).collection("smallWorks").document(smallWork.documentId).delete()
        print("🔥🔥🔥 DEBUG: Small Works deleted successfully from Firebase")
    }
    
    // MARK: - Job Types Management
    
    func saveJobTypes(organizationId: String, added: [String] = [], removed: [String] = []) async throws {
        print("🔥🔥🔥 DEBUG: saveJobTypes called for organization: \(organizationId)")
        guard currentUser != nil else {
            throw NSError(
                domain: "FirebaseBackend",
                code: 401,
                userInfo: [NSLocalizedDescriptionKey: "You must be signed in to save job types."]
            )
        }
        let resolved = await resolveOrganizationIdForFirebaseWrites(preferredFallback: organizationId)
            ?? normalizedOrganizationId(organizationId)
        guard !resolved.isEmpty else {
            throw NSError(
                domain: "FirebaseBackend",
                code: 400,
                userInfo: [NSLocalizedDescriptionKey: Self.companyNotOpenedMessage]
            )
        }
        let orgId = try await ensureReadableOrganization(resolved)
        do {
            try await ensureUserDocumentLinked(organizationId: orgId)
        } catch {
            print("🔥🔥🔥 DEBUG: [saveJobTypes] ensureUserDocumentLinked: \(error.localizedDescription)")
        }
        await repairCurrentUserOrganizationAccess(organizationId: orgId)
        // RULEBOOK 1.9.0: an empty list is written only when the user removed every stored name (`removed`);
        // `jobTypesWriteFields` decides. RULEBOOK 1.8.0 §1: `jobTypesWriteFields` (canonical names, de-duplicated, sorted; a field update of
        // `jobTypes` only; no write when the list is empty or unchanged). §16: admins and managers only.
        let ref = db.collection("organizations").document(orgId).collection("settings").document("jobTypes")
        let snapshot = try await ref.getDocument(source: .server)
        let stored = snapshot.exists ? CanonicalBusinessEngine.parseJobTypesDocument(snapshot.data()) : nil
        // RULEBOOK 1.10.0: only the user's explicit change (`jobTypesChangeWriteFields`), never the merged display list.
        guard let answer = CanonicalBusinessEngine.jobTypesChangeWriteFields(stored: stored, add: added, remove: removed) else {
            throw CanonicalWriteUnavailableError(function: "jobTypesChangeWriteFields")
        }
        guard let names = answer else { return }
        let patch = WriteMetadata.stamped(["jobTypes": names], userId: currentUser?.uid)
        if snapshot.exists {
            try await ref.updateData(patch)
        } else {
            // First save for this organisation: the document does not exist yet.
            var create = patch
            create["organizationId"] = orgId
            try await ref.setData(create, merge: true)
        }
        print("🔥🔥🔥 DEBUG: Job types saved successfully to Firebase")
    }
    
    /// The stored job types. Empty when the last one was deleted; nil when none were ever saved, or when they could not be
    /// read (the caller keeps what it shows).
    func loadJobTypes(organizationId: String) async throws -> Set<String>? {
        let orgId = try await ensureReadableOrganization(organizationId)
        print("🔥🔥🔥 DEBUG: loadJobTypes called for organization: \(orgId)")
        let docRef = db.collection("organizations").document(orgId).collection("settings").document("jobTypes")
        let doc: DocumentSnapshot
        do {
            doc = try await docRef.getDocument(source: .server)
        } catch {
            if isFirestorePermissionDenied(error) {
                print("🔥🔥🔥 DEBUG: [JOB TYPES LOAD] Server denied settings/jobTypes read for \(orgId) - trying cache fallback")
                doc = try await docRef.getDocument(source: .cache)
            } else if isOfflineNetworkError(error) {
                print("🔥🔥🔥 DEBUG: [JOB TYPES LOAD] Offline while reading settings/jobTypes for \(orgId) - trying cache fallback")
                doc = try await docRef.getDocument(source: .cache)
            } else {
                throw error
            }
        }
        if doc.exists, let data = doc.data() {
            // RULEBOOK 1.8.0 §1: `parseJobTypesDocument` (strings, `{ name }` maps, comma lists; enum spellings read
            // as the canonical names).
            let parsed = CanonicalBusinessEngine.parseJobTypesDocument(data).map(Set.init)
            print("🔥🔥🔥 DEBUG: Loaded \(parsed?.count ?? 0) job types from Firebase")
            return parsed
        }
        print("🔥🔥🔥 DEBUG: No job types document in Firebase")
        return nil
    }

    // MARK: - Project Task Management
    
    func loadProjectTasks(organizationId: String) async throws -> [ProjectTask] {
        let orgId = try await ensureReadableOrganization(organizationId)
        print("🔥🔥🔥 DEBUG: Loading tasks from Firebase for organization: \(orgId)")
        let tasksRef = db.collection("organizations").document(orgId).collection("tasks")
        let snapshot = try await getDocumentsPreferringServer(tasksRef)
        print("🔥🔥🔥 DEBUG: Found \(snapshot.documents.count) task documents in Firebase")
        
        return snapshot.documents.compactMap { Self.projectTask(documentId: $0.documentID, data: $0.data()) }
    }

    /// RULEBOOK 1.8.0 §1: one task through `parseTaskDocument` (document id in stored case, never a random id; a task
    /// with no or a non-UUID job id, an unknown status or items without ids is kept; item ids are derived).
    static func projectTask(documentId: String, data: [String: Any]) -> ProjectTask? {
        guard let row = CanonicalBusinessEngine.parseTaskDocument(documentId: documentId, data: data) else { return nil }
        let projectKey = row.text("projectId")
        let createdAt = row.date("createdAtMs") ?? Date(timeIntervalSince1970: 0)
        var task = ProjectTask(
            id: JobKeys.inAppId(row.id),
            projectId: projectKey.isEmpty ? Manager.stableId(forFirestoreDocumentId: "") : JobKeys.inAppId(projectKey),
            title: row.text("title"),
            details: row.optionalText("details"),
            createdBy: row.text("createdBy"),
            assignedOperativeId: row.optionalText("assignedOperativeId").map { JobKeys.inAppId($0) },
            assignedManagerId: row.optionalText("assignedManagerId").map { JobKeys.inAppId($0) },
            assignedOperativeIds: row.strings("assignedOperativeIds").map { JobKeys.inAppId($0) },
            assignedManagerIds: row.strings("assignedManagerIds").map { JobKeys.inAppId($0) },
            dueDate: row.date("dueDateMs"),
            priority: ProjectTask.Priority(rawValue: row.text("priority")) ?? .normal,
            status: ProjectTask.Status(rawValue: row.text("status")) ?? .todo,
            createdAt: createdAt,
            updatedAt: row.date("updatedAtMs") ?? createdAt,
            attachedFileURL: row.optionalText("attachedFileURL"),
            attachedFileName: row.optionalText("attachedFileName"),
            attachedImageURLs: row.strings("attachedImageURLs"),
            attachedSiteAuditId: row.optionalText("attachedSiteAuditId").map { JobKeys.inAppId($0) },
            attachedSiteAuditTitle: row.optionalText("attachedSiteAuditTitle"),
            completedBy: row.optionalText("completedBy"),
            completedAt: row.date("completedAtMs"),
            completionImages: row.strings("completionImages"),
            completionFiles: row.strings("completionFiles"),
            completionNotes: row.optionalText("completionNotes"),
            items: row.rows("items").map { item in
                ProjectTaskItem(id: JobKeys.inAppId(item.id), title: item.text("title"), description: item.optionalText("description"))
            },
            completedItemIds: row.strings("completedItemIds").map { JobKeys.inAppId($0) }
        )
        task.projectKey = projectKey
        task.createdByUserId = row.optionalText("createdByUserId")
        return task
    }

    /// The `taskFields` input for a task: ids as stored, instants as native Timestamps.
    static func projectTaskFields(_ task: ProjectTask, organizationId: String) -> [String: Any]? {
        let projectId: String
        if let key = task.projectKey?.trimmingCharacters(in: .whitespacesAndNewlines),
           Manager.stableId(forFirestoreDocumentId: key) == task.projectId {
            projectId = key
        } else {
            projectId = JobKeys.storedJobId(for: task.projectId)
        }
        let stored: (UUID) -> String = { WorkDocumentKeys.storedId(for: $0) }
        let input: [String: Any] = [
            "id": stored(task.id),
            "projectId": projectId,
            "title": task.title,
            "details": task.details ?? NSNull(),
            "createdBy": task.createdBy,
            // RULEBOOK 1.10.0 §13: `createdByUserId` (set when the task is created on this device).
            "createdByUserId": task.createdByUserId ?? NSNull(),
            "status": task.status.rawValue,
            "priority": task.priority.rawValue,
            "assignedOperativeId": task.assignedOperativeId.map { stored($0) as Any } ?? NSNull(),
            "assignedManagerId": task.assignedManagerId.map { stored($0) as Any } ?? NSNull(),
            "assignedOperativeIds": task.assignedOperativeIds.map(stored),
            "assignedManagerIds": task.assignedManagerIds.map(stored),
            "dueDate": task.dueDate.map { Timestamp(date: $0) as Any } ?? NSNull(),
            "completedBy": task.completedBy ?? NSNull(),
            "completedAt": task.completedAt.map { Timestamp(date: $0) as Any } ?? NSNull(),
            "completionNotes": task.completionNotes ?? NSNull(),
            "completionImages": task.completionImages,
            "completionFiles": task.completionFiles,
            "attachedImageURLs": task.attachedImageURLs,
            "attachedFileURL": task.attachedFileURL ?? NSNull(),
            "attachedFileName": task.attachedFileName ?? NSNull(),
            "attachedSiteAuditId": task.attachedSiteAuditId.map { stored($0) as Any } ?? NSNull(),
            "attachedSiteAuditTitle": task.attachedSiteAuditTitle ?? NSNull(),
            "items": task.items.map { ["id": stored($0.id), "title": $0.title, "description": $0.description ?? ""] as [String: Any] },
            "completedItemIds": task.completedItemIds.map(stored),
            "createdAt": Timestamp(date: task.createdAt),
            "organizationId": organizationId,
        ]
        guard let fields = CanonicalBusinessEngine.taskFields(input) else { return nil }
        return ScriptFirestoreValue.native(fields) as? [String: Any]
    }
    
    /// RULEBOOK 1.8.0 §1: a task saved with `taskWriteFields` (never a whole-task `setData`): assignee id with list,
    /// completion by with at, and items with completed item ids are each written together; `createdAt`, `createdBy`
    /// and `organizationId` are never rewritten. The task lives at its stored document id.
    /// RULEBOOK 1.9.0 §1 (`editOfMissingDocumentIsRefused`): an edit (`mode` update) of a task deleted on another device is
    /// refused (`RecordDeletedElsewhereError`), never re-created. A new task is created whole.
    /// RULEBOOK 1.174.0 §34 `taskEditFields`: `opened` is the task as this person's screen opened it (nil for a new one);
    /// only what they changed since is written, so what a colleague saved meanwhile stays. Returns the task as it is stored
    /// after the save and the message to show with it (always nil today: this app's edit form has no PDF box).
    func saveProjectTask(
        _ task: ProjectTask,
        opened: ProjectTask?,
        organizationId: String,
        mode: RecordSaveMode
    ) async throws -> (task: ProjectTask, message: String?) {
        guard let data = Self.projectTaskFields(task, organizationId: organizationId) else {
            throw CanonicalWriteUnavailableError(function: "taskFields")
        }
        var openedData: [String: Any]?
        if let opened {
            guard let fields = Self.projectTaskFields(opened, organizationId: organizationId) else {
                throw CanonicalWriteUnavailableError(function: "taskFields")
            }
            openedData = fields
        }
        var saved: (task: ProjectTask, message: String?) = (task, nil)
        let ref = db.collection("organizations").document(organizationId)
            .collection("tasks")
            .document(WorkDocumentKeys.storedId(for: task.id))
        try await writeOperationsDocument(ref, writeFields: "taskWriteFields") { stored in
            guard RecordWritePlan.action(mode: mode, documentExists: stored != nil) != .refuseDeletedElsewhere else {
                throw RecordDeletedElsewhereError(collection: ref.parent.collectionID, documentId: ref.documentID)
            }
            guard let stored, let openedData else { return data }
            guard let edit = CanonicalBusinessEngine.taskEditFields(stored: stored, opened: openedData, next: data) else {
                throw CanonicalWriteUnavailableError(function: "taskEditFields")
            }
            // 1.190.0: completing while a checklist line added meanwhile is still to tick.
            if let refusal = edit.refusal { throw RecordEditRefusedError(message: refusal) }
            saved = (Self.projectTask(documentId: ref.documentID, stored: stored, edit: edit.fields) ?? task, edit.message)
            return edit.fields
        }
        return saved
    }

    /// `form`, opened as `opened`, over the task as it is `now` (`taskEditFields`, as the save does it).
    static func projectTask(_ form: ProjectTask, openedAs opened: ProjectTask, over now: ProjectTask) -> ProjectTask? {
        guard let stored = projectTaskFields(now, organizationId: ""),
              let openedFields = projectTaskFields(opened, organizationId: ""),
              let next = projectTaskFields(form, organizationId: ""),
              let edit = CanonicalBusinessEngine.taskEditFields(stored: stored, opened: openedFields, next: next) else { return nil }
        return projectTask(documentId: WorkDocumentKeys.storedId(for: now.id), stored: stored, edit: edit.fields)
    }

    /// The stored task with an edit's fields on it (`NSNull`: the field goes), as every screen reads it.
    static func projectTask(documentId: String, stored: [String: Any], edit: [String: Any], now: Date = Date()) -> ProjectTask? {
        var document = stored.merging(edit) { _, new in new }.filter { !($0.value is NSNull) }
        if !edit.isEmpty { document["updatedAt"] = Timestamp(date: now) }
        return projectTask(documentId: documentId, data: document)
    }
    
    func deleteProjectTask(taskId: UUID, organizationId: String) async throws {
        try await db.collection("organizations").document(organizationId).collection("tasks").document(WorkDocumentKeys.storedId(for: taskId)).delete()
    }
    
    // MARK: - Firebase Storage
    
    #if canImport(FirebaseStorage)
    func uploadTaskFile(_ fileURL: URL, taskId: UUID, organizationId: String, fileName: String) async throws -> String {
        guard let userId = currentUser?.uid else {
            throw NSError(domain: "FirebaseBackend", code: 401, userInfo: [NSLocalizedDescriptionKey: "User not authenticated"])
        }
        let fileData = try Data(contentsOf: fileURL)
        // RULEBOOK 1.91.0 §34 (hand-off v1.91.0, as web): a HEIC / HEIF photo picked as a file is turned into a JPEG
        // (the photo path: redrawn, location dropped) so every browser can open it.
        let ext = (fileName as NSString).pathExtension.lowercased()
        if ext == "heic" || ext == "heif", let image = UIImage(data: fileData) {
            return try await uploadTaskImage(image, taskId: taskId, organizationId: organizationId)
        }
        let uploadedAtMs = StorageUploadPolicy.unixMillisecondsNow()
        let prepared = try StorageUploadPolicy.prepareFileData(
            fileData,
            originalFileName: fileName,
            declaredContentType: nil,
            family: .workFile,
            uid: userId,
            unixMilliseconds: uploadedAtMs
        )
        // RULEBOOK 1.155.0 §24 `taskFileStoragePath`: the same folder and name as before.
        guard let filePath = CanonicalBusinessEngine.taskFileStoragePath(
            kind: "file", organizationId: organizationId, taskId: taskId.uuidString, uid: userId,
            fileName: prepared.objectName, nowMs: uploadedAtMs
        ) else {
            throw NSError(domain: "FirebaseBackend", code: 400, userInfo: [NSLocalizedDescriptionKey: "This file has no valid place to upload to."])
        }
        return try await putTaskData(prepared.data, path: filePath, contentType: prepared.contentType)
    }

    /// RULEBOOK 1.89.0 §34 issue 1 (review of #299, the same as web `startTrackedUpload`): a task attachment or proof
    /// of work upload that sends nothing for `TASK_ATTACHMENT_RULES.upload.stallTimeoutSeconds` is cancelled and tried
    /// again up to `maxRetries` times, then fails with a real message — never the Storage SDK's silent 10-minute retry.
    /// The same object path each try (this person's own upload, inside the §24 overwrite window).
    private func putTaskData(_ data: Data, path: String, contentType: String) async throws -> String {
        guard let rules = TaskRulebook.uploadRules else {
            throw NSError(domain: "FirebaseBackend", code: 503, userInfo: [NSLocalizedDescriptionKey: TaskRulebook.rulesNotLoadedMessage])
        }
        let storageRef = storage.reference().child(path)
        let metadata = StorageMetadata()
        // RULEBOOK 1.50.0 §24: the one check before every upload (`uploadAllowed`), with the detected type.
        metadata.contentType = try StorageUploadPolicy.checkedUploadContentType(
            storagePath: path, data: data, declaredContentType: contentType
        )
        var attempt = 0
        while true {
            let watch = VariationUploadWatch()
            do {
                let _ = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<StorageMetadata, Error>) in
                    let task = storageRef.putData(data, metadata: metadata) { metadata, error in
                        guard watch.finish() else { return }
                        if watch.timedOut {
                            continuation.resume(throwing: TaskUploadStalled())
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
                            if watch.shouldGiveUp(stallSeconds: rules.upload.stallTimeoutSeconds, totalSeconds: .infinity) {
                                task.cancel()
                                break
                            }
                        }
                    }
                }
                break
            } catch is TaskUploadStalled {
                attempt += 1
                if attempt > rules.upload.maxRetries {
                    throw NSError(
                        domain: "FirebaseBackend",
                        code: 408,
                        userInfo: [NSLocalizedDescriptionKey: "A file stopped uploading. Check your connection and try again."]
                    )
                }
            } catch {
                // A retry refused because the object is already there (an earlier try finished on the server).
                if attempt > 0, let existing = await Self.existingDownloadURLAfterRefusal(error, storageRef: storageRef) { return existing }
                throw error
            }
        }
        return try await storageRef.downloadURL().absoluteString
    }

    func uploadHealthSafetyFile(
        _ localFileURL: URL,
        organizationId: String,
        projectId: UUID,
        category: String,
        fileName: String
    ) async throws -> String {
        guard let userId = currentUser?.uid else {
            throw NSError(domain: "FirebaseBackend", code: 401, userInfo: [NSLocalizedDescriptionKey: "User not authenticated"])
        }

        let safeCategory = category
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: " ", with: "_")
            .replacingOccurrences(of: "/", with: "_")
        let fileData = try Data(contentsOf: localFileURL)
        let uploadedAtMs = StorageUploadPolicy.unixMillisecondsNow()
        let prepared = try StorageUploadPolicy.prepareFileData(
            fileData,
            originalFileName: fileName,
            declaredContentType: nil,
            family: .workFile,
            uid: userId,
            unixMilliseconds: uploadedAtMs
        )
        // RULEBOOK 1.155.0 §24 `healthSafetyFileStoragePath`: the same folder and name as before.
        guard let path = CanonicalBusinessEngine.healthSafetyFileStoragePath(
            organizationId: organizationId, jobId: projectId.uuidString, category: safeCategory, uid: userId,
            fileName: prepared.objectName, nowMs: uploadedAtMs
        ) else {
            throw NSError(domain: "FirebaseBackend", code: 400, userInfo: [NSLocalizedDescriptionKey: "This file has no valid place to upload to."])
        }
        let storageRef = storage.reference().child(path)
        let metadata = StorageMetadata()
        // RULEBOOK 1.50.0 §24: the one check before every upload (`uploadAllowed`), with the detected type.
        metadata.contentType = try StorageUploadPolicy.checkedUploadContentType(
            storagePath: path, data: prepared.data, declaredContentType: prepared.contentType
        )
        // 25 Nov: stall-watched (cancelled only after a minute with nothing sent, no overall limit).
        try await putStallWatched(storageRef: storageRef, data: prepared.data, metadata: metadata)

        // RULEBOOK 1.16.1 (§1 partial writes, health & safety file links): a `gs://` address is never stored as
        // `fileURL` — no app can open it, so the row would lose its View link. Retry the download address, then
        // remove the uploaded object and fail the upload so the screen shows the error and nothing is saved.
        return try await downloadURLOrRemoveUpload(storageRef, path: path, organizationId: organizationId, userId: userId, logTag: "HealthSafety")
    }

    /// RULEBOOK §1 / §24: an upload stores a download URL only, never a `gs://` address (web shows stored links only
    /// through `safeExternalUrl`, https only). Asks Storage for the download address up to
    /// `healthSafetyDownloadURLAttempts` times; when it still fails, removes the uploaded object (the uploader's own
    /// clean-up inside the undo window, `fileDeletePermission`) and throws so the screen shows the error.
    private func downloadURLOrRemoveUpload(
        _ storageRef: StorageReference,
        path: String,
        organizationId: String,
        userId: String,
        logTag: String
    ) async throws -> String {
        var lastError: Error?
        for attempt in 0..<Self.healthSafetyDownloadURLAttempts {
            if attempt > 0 {
                try? await Task.sleep(nanoseconds: UInt64(attempt) * 700_000_000)
            }
            do {
                let downloadURL = try await storageRef.downloadURL()
                return downloadURL.absoluteString
            } catch {
                lastError = error
                logAndReportError("⚠️ [\(logTag)] Uploaded file but could not fetch download URL (attempt \(attempt + 1)): \(error.localizedDescription)")
            }
        }
        // RULEBOOK 1.25.0 §24 (`CanonicalBusinessEngine.fileDeletePermission`): the uploader's own clean-up inside the
        // undo window. A refused or failed delete is logged; the object is then kept (soft delete / an admin restores it).
        let cleanup = CanonicalBusinessEngine.fileDeletePermission(
            storagePath: path,
            organizationId: organizationId,
            viewerUserId: userId,
            viewerRole: CanonicalBusinessEngine.CanonicalStaffAccountRole(isSuperAdmin: false, isAdmin: false, isManager: false, isOperativeMode: false)
        )
        if cleanup.allowed {
            do {
                try await storageRef.delete()
            } catch {
                logAndReportError("⚠️ [\(logTag)] Could not remove the unlinked upload \(path): \(error.localizedDescription)")
            }
        } else {
            print("⚠️ [\(logTag)] Unlinked upload kept (\(cleanup.reason)): \(path)")
        }
        throw NSError(
            domain: "FirebaseBackend",
            code: 502,
            userInfo: [
                NSLocalizedDescriptionKey: Self.healthSafetyDownloadURLFailedMessage,
                NSUnderlyingErrorKey: lastError ?? NSError(domain: "StorageReference", code: -1),
            ]
        )
    }

    /// How many times `uploadHealthSafetyFile` asks Storage for the download address before failing the upload.
    nonisolated static let healthSafetyDownloadURLAttempts = 3
    /// Shown when the file uploaded but no download address could be read (1.16.1: never save a `gs://` link).
    nonisolated static let healthSafetyDownloadURLFailedMessage =
        "The file uploaded but its link could not be created. Check your connection and try again."
    
    func uploadTaskImage(_ image: UIImage, taskId: UUID, organizationId: String) async throws -> String {
        guard let userId = currentUser?.uid else {
            throw NSError(domain: "FirebaseBackend", code: 400, userInfo: [NSLocalizedDescriptionKey: "Failed to process image"])
        }
        let uploadedAtMs = StorageUploadPolicy.unixMillisecondsNow()
        let prepared = try StorageUploadPolicy.prepareImage(
            image,
            family: .taskImage,
            uid: userId,
            unixMilliseconds: uploadedAtMs,
            initialQuality: 0.8,
            encodeFailedMessage: "Failed to process image",
            oversizedMessage: "Image is too large. It must be 10 MB or smaller."
        )
        // RULEBOOK 1.155.0 §24 `taskFileStoragePath`: the same folder and name as before.
        guard let imagePath = CanonicalBusinessEngine.taskFileStoragePath(
            kind: "image", organizationId: organizationId, taskId: taskId.uuidString, uid: userId,
            fileName: prepared.objectName, nowMs: uploadedAtMs
        ) else {
            throw NSError(domain: "FirebaseBackend", code: 400, userInfo: [NSLocalizedDescriptionKey: "This file has no valid place to upload to."])
        }
        // RULEBOOK 1.89.0 §34 issue 1: stall cancel and retry (`putTaskData`).
        return try await putTaskData(prepared.data, path: imagePath, contentType: prepared.contentType)
    }

    /// Site audit photos (not task attachments). Keeps Storage paths aligned with Firestore `siteAudits` for clearer rules later.
    /// `createdAtMs` / `index`: the queued copy's created time and the item's place in the audit — the photo's object
    /// name (`siteAuditPhotoObjectPath`, final review of #389 / #262) is unique per item and the same on every retry.
    func uploadSiteAuditImage(_ image: UIImage, auditId: UUID, organizationId: String, createdAtMs: Int64, index: Int) async throws -> String {
        guard let userId = currentUser?.uid else {
            throw NSError(domain: "FirebaseBackend", code: 401, userInfo: [NSLocalizedDescriptionKey: "User not authenticated"])
        }
        let uploadImage = SiteAuditMediaProcessor.preparedForUpload(image)
        let prepared = try StorageUploadPolicy.prepareImage(
            uploadImage,
            family: .siteAuditPhoto,
            uid: userId,
            unixMilliseconds: StorageUploadPolicy.unixMillisecondsNow(),
            initialQuality: CGFloat(SiteAuditMediaProcessor.stored.quality),
            encodeFailedMessage: "Failed to process image",
            oversizedMessage: "Site audit photo is too large. It must be 10 MB or smaller."
        )
        guard let imagePath = CanonicalBusinessEngine.siteAuditPhotoObjectPath(
            kind: "project",
            organizationId: organizationId,
            userId: userId,
            auditId: auditId.uuidString,
            createdAtMs: createdAtMs,
            index: index,
            fileExtension: "jpg"
        ) else {
            throw NSError(domain: "FirebaseBackend", code: 400, userInfo: [NSLocalizedDescriptionKey: "This photo has no valid place to upload to."])
        }
        let imageData = prepared.data
        let storageRef = storage.reference().child(imagePath)
        let metadata = StorageMetadata()
        // RULEBOOK 1.50.0 §24: the one check before every upload (`uploadAllowed`), with the detected type.
        metadata.contentType = try StorageUploadPolicy.checkedUploadContentType(
            storagePath: imagePath, data: imageData, declaredContentType: prepared.contentType
        )
        // Owner bug 17 Nov (site audit stuck on "Uploading photo 1 of 6"): the Storage SDK retries a dropped
        // connection silently for up to 10 minutes, holding up every queued audit behind this photo. The same watch
        // as variation evidence cancels the task after `siteAuditUploadStallSeconds` without progress or
        // `siteAuditUploadTotalSeconds` in all; the audit stays queued (`SiteAuditOfflineStore`) and the next pass
        // retries it, keeping every photo already uploaded.
        let watch = VariationUploadWatch()
        let stopGeneration = SiteAuditUploadStop.shared.current
        do {
        let _ = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<StorageMetadata, Error>) in
            let task = storageRef.putData(imageData, metadata: metadata) { metadata, error in
                guard watch.finish() else { return }
                if watch.timedOut {
                    continuation.resume(throwing: NSError(
                        domain: "FirebaseBackend",
                        code: 408,
                        userInfo: [NSLocalizedDescriptionKey: "A photo upload stopped and was cancelled. It will be tried again automatically."]
                    ))
                } else if let error = error {
                    continuation.resume(throwing: error)
                } else if let metadata = metadata {
                    continuation.resume(returning: metadata)
                } else {
                    continuation.resume(throwing: NSError(domain: "StorageReference", code: -1, userInfo: [NSLocalizedDescriptionKey: "Unknown error"]))
                }
            }
            task.observe(.progress) { _ in watch.touch() }
            Task {
                while !watch.isFinished {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    if watch.shouldGiveUp(stallSeconds: Self.siteAuditUploadStallSeconds, totalSeconds: Self.siteAuditUploadTotalSeconds)
                        || SiteAuditUploadStop.shared.stopped(since: stopGeneration) {
                        task.cancel()
                        break
                    }
                }
            }
        }
        } catch {
            // A retry refused because this item's object is already there (an earlier attempt finished on the server,
            // past the §24 overwrite window): that photo counts as uploaded instead of being refused for ever.
            if let existing = await Self.existingDownloadURLAfterRefusal(error, storageRef: storageRef) { return existing }
            throw error
        }
        // RULEBOOK §1 / §24: only a download URL is stored, never a Storage bucket address (web shows https links
        // only): retry, else fail the upload visibly.
        return try await downloadURLOrRemoveUpload(storageRef, path: imagePath, organizationId: organizationId, userId: userId, logTag: "SiteAudit")
    }

    /// Whether `organizations/{org}/siteAudits/{id}` exists on the server; nil when that cannot be read (offline).
    func siteAuditDocumentExistsOnServer(id: UUID, organizationId: String) async -> Bool? {
        do {
            let snapshot = try await db.collection("organizations").document(organizationId)
                .collection("siteAudits").document(id.uuidString).getDocument(source: .server)
            return snapshot.exists
        } catch {
            return nil
        }
    }

    /// Deletes uploaded site audit photos by their download URLs. The Storage rules allow it only to the uploader
    /// inside the §24 undo window; a refused or failed delete keeps the file (logged).
    func deleteUploadedSiteAuditPhotos(_ urls: [String]) async {
        for url in urls {
            do {
                try await storage.reference(forURL: url).delete()
            } catch {
                logAndReportError("⚠️ [SiteAudit] photo kept on sign-out, delete refused or failed: \(error.localizedDescription)")
            }
        }
    }

    /// The download URL of the object at `storageRef` when `error` is a Storage refusal and the object exists, else nil.
    static func existingDownloadURLAfterRefusal(_ error: Error, storageRef: StorageReference) async -> String? {
        let nsError = error as NSError
        guard nsError.domain == StorageErrorDomain, nsError.code == StorageErrorCode.unauthorized.rawValue else { return nil }
        return try? await storageRef.downloadURL().absoluteString
    }

    static let siteAuditUploadStallSeconds: TimeInterval = 60
    /// 25 Nov (owner): no overall limit — only a stall cancels an upload.
    static let siteAuditUploadTotalSeconds: TimeInterval = .infinity

    /// Profile photo for a user (managed from Manage Users). Overwrites prior object at this path.
    func uploadUserProfilePhoto(_ image: UIImage, userId: String, organizationId: String) async throws -> String {
        guard currentUser?.uid != nil else {
            throw NSError(domain: "FirebaseBackend", code: 401, userInfo: [NSLocalizedDescriptionKey: "User not authenticated"])
        }
        let prepared = try StorageUploadPolicy.prepareImage(
            image,
            family: .profilePhoto,
            uid: currentUser?.uid ?? userId,
            unixMilliseconds: StorageUploadPolicy.unixMillisecondsNow(),
            initialQuality: 0.82,
            encodeFailedMessage: "Failed to process image",
            oversizedMessage: "Profile photo is too large. It must be 2 MB or smaller."
        )
        let path = "organizations/\(organizationId)/userProfiles/\(userId)/\(StorageUploadPolicy.profileObjectName)"
        let imageData = prepared.data
        let storageRef = storage.reference().child(path)
        let metadata = StorageMetadata()
        // RULEBOOK 1.50.0 §24: the one check before every upload (`uploadAllowed`), with the detected type.
        metadata.contentType = try StorageUploadPolicy.checkedUploadContentType(
            storagePath: path, data: imageData, declaredContentType: prepared.contentType
        )
        // 25 Nov: stall-watched (cancelled only after a minute with nothing sent, no overall limit).
        try await putStallWatched(storageRef: storageRef, data: imageData, metadata: metadata)
        let downloadURL = try await storageRef.downloadURL()
        return downloadURL.absoluteString
    }

    /// RULEBOOK 1.141.0 §33 `companyLogoStoragePath`: a new object for every logo. Throws without a path, so a logo is never
    /// put anywhere else.
    static func companyLogoPath(organizationId: String, uid: String, objectName: String, nowMs: Int64) throws -> String {
        let input: [String: Any] = ["organizationId": organizationId, "uid": uid, "fileName": objectName, "nowMs": nowMs]
        guard let path = CanonicalBusinessEngine.callJSON("companyLogoStoragePath", arguments: [input]) as? String, !path.isEmpty else {
            throw CanonicalWriteUnavailableError(function: "companyLogoStoragePath")
        }
        return path
    }

    func uploadOrganizationLogoFile(_ data: Data, fileName: String, organizationId: String) async throws -> String {
        guard let userId = currentUser?.uid else {
            throw NSError(domain: "FirebaseBackend", code: 401, userInfo: [NSLocalizedDescriptionKey: "User not authenticated"])
        }
        let nowMs = StorageUploadPolicy.unixMillisecondsNow()
        let prepared = try StorageUploadPolicy.prepareFileData(
            data,
            originalFileName: fileName,
            declaredContentType: nil,
            family: .companyLogo,
            uid: userId,
            unixMilliseconds: nowMs
        )
        let path = try Self.companyLogoPath(organizationId: organizationId, uid: userId, objectName: prepared.objectName, nowMs: nowMs)
        return try await putStorageData(prepared.data, path: path, contentType: prepared.contentType)
    }

    func uploadOrganizationLogo(_ image: UIImage, organizationId: String) async throws -> String {
        guard let userId = currentUser?.uid else {
            throw NSError(domain: "FirebaseBackend", code: 401, userInfo: [NSLocalizedDescriptionKey: "User not authenticated"])
        }
        let nowMs = StorageUploadPolicy.unixMillisecondsNow()
        let prepared = try StorageUploadPolicy.prepareImage(
            image,
            family: .companyLogo,
            uid: userId,
            unixMilliseconds: nowMs,
            initialQuality: 0.75,
            encodeFailedMessage: "Failed to process logo image",
            oversizedMessage: "Company logo is too large. It must be 5 MB or smaller."
        )
        let path = try Self.companyLogoPath(organizationId: organizationId, uid: userId, objectName: prepared.objectName, nowMs: nowMs)
        let imageData = prepared.data
        let storageRef = storage.reference().child(path)
        let metadata = StorageMetadata()
        // RULEBOOK 1.50.0 §24: the one check before every upload (`uploadAllowed`); a logo is PNG, never made a JPEG.
        metadata.contentType = try StorageUploadPolicy.checkedUploadContentType(
            storagePath: path, data: imageData, declaredContentType: prepared.contentType
        )
        // 25 Nov: stall-watched (cancelled only after a minute with nothing sent, no overall limit).
        try await putStallWatched(storageRef: storageRef, data: imageData, metadata: metadata)
        let downloadURL = try await storageRef.downloadURL()
        return downloadURL.absoluteString
    }
    
    func uploadQualificationDocument(
        data: Data,
        organizationId: String,
        operativeId: String,
        qualificationId: String,
        fileName: String,
        contentType: String
    ) async throws -> String {
        guard let userId = currentUser?.uid else {
            throw NSError(domain: "FirebaseBackend", code: 401, userInfo: [NSLocalizedDescriptionKey: "User not authenticated"])
        }
        let prepared = try StorageUploadPolicy.prepareFileData(
            data,
            originalFileName: fileName,
            declaredContentType: contentType,
            family: .qualificationCertificate,
            uid: userId,
            unixMilliseconds: StorageUploadPolicy.unixMillisecondsNow()
        )
        guard let path = CanonicalBusinessEngine.qualificationCertificateStoragePath(
            organizationId: organizationId,
            operativeId: operativeId,
            qualificationId: qualificationId,
            fileName: prepared.objectName
        ) else {
            throw NSError(domain: "FirebaseBackend", code: 400, userInfo: [NSLocalizedDescriptionKey: "Could not save the certificate. Organisation or qualification is missing."])
        }
        let storageRef = storage.reference().child(path)
        let metadata = StorageMetadata()
        // RULEBOOK 1.50.0 §24: the one check before every upload (`uploadAllowed`); every allowed photo type or PDF.
        metadata.contentType = try StorageUploadPolicy.checkedUploadContentType(
            storagePath: path, data: prepared.data, declaredContentType: prepared.contentType
        )

        // Stall-watched like every other upload: cancelled only after a minute with nothing sent, never for taking long.
        // Each upload is a new object (`storedFileObjectName`, RULEBOOK §24), so a renewed certificate never overwrites
        // the one it replaces.
        try await putStallWatched(storageRef: storageRef, data: prepared.data, metadata: metadata)
        let downloadURL = try await storageRef.downloadURL()
        return downloadURL.absoluteString
    }

    func uploadTimesheetExportPDF(_ data: Data, fileName: String, organizationId: String) async throws -> String {
        if let message = StorageUploadPolicy.timesheetRefusal(data: data, fileName: fileName) {
            let oversize = data.count > StorageUploadPolicy.standardMaxBytes
            throw StorageUploadPolicy.failure(message, oversize: oversize)
        }
        let sanitized = fileName
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: "\\", with: "-")
        let stamp = Int(Date().timeIntervalSince1970)
        // RULEBOOK 1.54.1 §16 / §24: `timesheetExportStoragePath` with the exporter's uid →
        // `timesheetExports/{uid}_{seconds}_{file}`, the only name the Storage rules let a non-admin create and read.
        guard let uid = currentUser?.uid ?? Auth.auth().currentUser?.uid,
              let path = CanonicalBusinessEngine.timesheetExportStoragePath(
                organizationId: organizationId,
                fileName: sanitized,
                stampSeconds: stamp,
                uploaderUid: uid
              ) else {
            throw NSError(domain: "FirebaseBackend", code: 400, userInfo: [NSLocalizedDescriptionKey: "Could not store the timesheet export."])
        }
        let storageRef = storage.reference().child(path)
        let metadata = StorageMetadata()
        // RULEBOOK 1.50.0 §24: the one check before every upload (`uploadAllowed`), with the detected type.
        metadata.contentType = try StorageUploadPolicy.checkedUploadContentType(
            storagePath: path, data: data, declaredContentType: "application/pdf"
        )
        try await putStallWatched(storageRef: storageRef, data: data, metadata: metadata)
        return try await storageRef.downloadURL().absoluteString
    }

    func updateOrganizationCompanyLogoURL(_ logoURL: String?) async throws {
        guard let orgId = currentOrganization?.firestoreDocumentId else {
            throw NSError(domain: "FirebaseBackend", code: 0, userInfo: [NSLocalizedDescriptionKey: "No organization loaded"])
        }
        var payload: [String: Any] = ["updatedAt": Timestamp(date: Date())]
        if let logoURL, !logoURL.isEmpty {
            payload["companyLogoURL"] = logoURL
        } else {
            payload["companyLogoURL"] = FieldValue.delete()
        }
        try await db.collection("organizations").document(orgId)
            .updateData(WriteMetadata.stamped(payload, userId: auth.currentUser?.uid))
        guard var org = currentOrganization else { return }
        org.companyLogoURL = (logoURL?.isEmpty == false) ? logoURL : nil
        org.updatedAt = Date()
        currentOrganization = org
        storeOrganizationLocally(org)
    }

    private func putStorageData(_ data: Data, path: String, contentType: String) async throws -> String {
        let storageRef = storage.reference().child(path)
        let metadata = StorageMetadata()
        // RULEBOOK 1.50.0 §24: the one check before every upload (`uploadAllowed`), with the detected type.
        metadata.contentType = try StorageUploadPolicy.checkedUploadContentType(
            storagePath: path, data: data, declaredContentType: contentType
        )
        try await putStallWatched(storageRef: storageRef, data: data, metadata: metadata)
        return try await storageRef.downloadURL().absoluteString
    }
    #else
    func uploadTaskFile(_ fileURL: URL, taskId: UUID, organizationId: String, fileName: String) async throws -> String {
        throw NSError(domain: "FirebaseBackend", code: 501, userInfo: [NSLocalizedDescriptionKey: "FirebaseStorage is not available. Please add FirebaseStorage to your project dependencies via Xcode: File > Add Package Dependencies > https://github.com/firebase/firebase-ios-sdk"])
    }

    func uploadHealthSafetyFile(
        _ localFileURL: URL,
        organizationId: String,
        projectId: UUID,
        category: String,
        fileName: String
    ) async throws -> String {
        throw NSError(domain: "FirebaseBackend", code: 501, userInfo: [NSLocalizedDescriptionKey: "FirebaseStorage is not available."])
    }
    
    func uploadTaskImage(_ image: UIImage, taskId: UUID, organizationId: String) async throws -> String {
        throw NSError(domain: "FirebaseBackend", code: 501, userInfo: [NSLocalizedDescriptionKey: "FirebaseStorage is not available. Please add FirebaseStorage to your project dependencies via Xcode: File > Add Package Dependencies > https://github.com/firebase/firebase-ios-sdk"])
    }

    func uploadSiteAuditImage(_ image: UIImage, auditId: UUID, organizationId: String) async throws -> String {
        throw NSError(domain: "FirebaseBackend", code: 501, userInfo: [NSLocalizedDescriptionKey: "FirebaseStorage is not available."])
    }

    func uploadUserProfilePhoto(_ image: UIImage, userId: String, organizationId: String) async throws -> String {
        throw NSError(domain: "FirebaseBackend", code: 501, userInfo: [NSLocalizedDescriptionKey: "FirebaseStorage is not available."])
    }
    
    func uploadQualificationDocument(
        data: Data,
        organizationId: String,
        operativeId: String,
        qualificationId: String,
        fileName: String,
        contentType: String
    ) async throws -> String {
        throw NSError(domain: "FirebaseBackend", code: 501, userInfo: [NSLocalizedDescriptionKey: "FirebaseStorage is not available."])
    }
    #endif
    
    // MARK: - Operative Management

    /// People document write (RULEBOOK 1.6.0 §1, §11): creates the document when the server says it is missing,
    /// otherwise updates only the fields the rulebook's partial-write helper (`writeFields`: `operativeRowWriteFields`,
    /// `managerRowWriteFields`, `clientWriteFields`, `subcontractorWriteFields`) names — against `previousPayload`
    /// when the caller has the copy it edited, else the server copy — with `WriteMetadata`. Never rewrites the
    /// whole document and never deletes a field the copy lacks.
    func writeChangedRosterRow(
        _ ref: DocumentReference,
        payload: [String: Any],
        previousPayload: [String: Any]?,
        writeFields: String = "operativeRowWriteFields",
        mode: RecordSaveMode,
        payProfileSubjectId: String? = nil
    ) async throws {
        let uid = auth.currentUser?.uid
        let snapshot = try await ref.getDocument(source: .server)
        let storedData = snapshot.exists ? snapshot.data() : nil
        // An edit (`mode: .update`) of a document that is gone was deleted on another device: refuse it and never
        // re-create it with setData. Only a genuine create (`.create`) creates.
        switch RecordWritePlan.action(mode: mode, documentExists: storedData != nil) {
        case .refuseDeletedElsewhere:
            throw RecordDeletedElsewhereError(collection: ref.parent.collectionID, documentId: ref.documentID)
        case .create:
            let createPayload = payload.filter { !($0.value is FieldValue) && !($0.value is NSNull) }
            try await ref.setData(WriteMetadata.stamped(Self.sharedRosterRowWrite(createPayload, ref: ref), userId: uid))
            return
        case .update:
            break
        }
        guard let stored = storedData else { return }
        guard let write = CanonicalBusinessEngine.peopleDocumentWrite(writeFields, before: previousPayload ?? stored, next: payload) else {
            throw CanonicalWriteUnavailableError(function: writeFields)
        }
        var changes = write.firestoreFields(from: payload)
        changes.removeValue(forKey: "updatedAt")
        guard !changes.isEmpty else { return }
        let sharedChanges = Self.sharedRosterRowWrite(changes, ref: ref)
        guard let payProfileSubjectId else {
            guard !sharedChanges.isEmpty else { return }
            try await ref.updateData(WriteMetadata.stamped(sharedChanges, userId: uid))
            return
        }
        // RULEBOOK 1.13.0 §8 (Q1 step B): a catalogue row's changed pay goes to `payProfiles/{rowId}` in the same batch.
        let batch = db.batch()
        if !sharedChanges.isEmpty {
            batch.updateData(WriteMetadata.stamped(sharedChanges, userId: uid), forDocument: ref)
        }
        addPayProfileWrite(to: batch, subjectId: payProfileSubjectId, profileWrite: changes)
        try await commitPayBatch(batch)
    }

    /// RULEBOOK 1.26.0 §8 `CanonicalBusinessEngine.sharedDocumentPayWrite`: an `operatives` / `managers` row takes no pay
    /// field while `privatePay` is on for the organisation (web `saveOperative` / `saveManager`); every other write and
    /// every write while the switch is off is unchanged.
    nonisolated static func sharedRosterRowWrite(_ write: [String: Any], ref: DocumentReference) -> [String: Any] {
        guard ["operatives", "managers"].contains(ref.parent.collectionID) else { return write }
        return CanonicalBusinessEngine.sharedDocumentPayWrite(write, privatePay: SecuritySwitchContext.privatePay)
    }

    private static func operativeDocumentPayload(_ operative: Operative, organizationId: String) -> [String: Any] {
        var data: [String: Any] = [
            "firstName": operative.firstName,
            "lastName": operative.lastName,
            "name": operative.name, // Keep for backward compatibility
            "email": operative.email,
            "phone": operative.phone ?? "",
            "startDate": Timestamp(date: operative.startDate),
            "skills": Array(operative.skills),
            "qualifications": operative.qualifications.map { qualification in
                var qualificationData: [String: Any] = [
                    "id": qualification.id,
                    "name": qualification.name,
                    "hasEndDate": qualification.hasEndDate,
                    "createdAt": Timestamp(date: qualification.createdAt),
                    "updatedAt": Timestamp(date: qualification.updatedAt)
                ]
                if let endDate = qualification.endDate {
                    qualificationData["endDate"] = Timestamp(date: endDate)
                }
                return qualificationData
            },
            "isActive": operative.isActive,
            "currencySymbol": operative.currencySymbol ?? OrgMoney.symbol(),
            "notes": operative.notes ?? "",
            "tradeTypePreset": operative.tradeTypePreset ?? "",
            "tradeTypeCustom": operative.tradeTypeCustom ?? "",
            "qualificationExpiryDates": Dictionary(uniqueKeysWithValues: operative.qualificationExpiryDates.map { ($0.key, Timestamp(date: $0.value)) }),
            "qualificationCertificateURLs": Dictionary(uniqueKeysWithValues: operative.qualificationCertificateURLs.map { ($0.key, $0.value) }),
            "organizationId": organizationId,
            "createdAt": Timestamp(date: operative.createdAt)
        ]
        // RULEBOOK §8: `payBasis` plus exactly one amount (`exclusiveRates`); a missing rate is removed, never
        // written as 0 (0 is a real rate). An hourly row stays hourly.
        for (key, value) in exclusivePayFields(payBasis: operative.storedPayBasis, amount: operative.storedPayAmount) {
            data[key] = value
        }
        return data
    }

    /// Partial write of `operatives/{id}`: only the fields that changed (against `previous` when the caller
    /// has the copy it edited, else the server document), plus `WriteMetadata`. A new row is created whole.
    func saveOperative(_ operative: Operative, organizationId: String, mode: RecordSaveMode, previous: Operative? = nil) async throws {
        print("🔥🔥🔥 DEBUG: saveOperative called with organizationId: \(organizationId)")
        print("🔥🔥🔥 DEBUG: Operative details - Name: \(operative.name), document: \(operative.documentId)")
        let data = Self.operativeDocumentPayload(operative, organizationId: organizationId)
        let previousData = previous.map { Self.operativeDocumentPayload($0, organizationId: organizationId) }
        // The stored document id (stored case; a non-UUID id is kept), never the in-memory UUID.
        let ref = db.collection("organizations").document(organizationId).collection("operatives").document(operative.documentId)
        do {
            try await writeChangedRosterRow(
                ref,
                payload: data,
                previousPayload: previousData,
                writeFields: "operativeRowWriteFields",
                mode: mode,
                payProfileSubjectId: operative.documentId
            )
            print("🔥🔥🔥 DEBUG: Operative saved successfully to Firebase")
        } catch {
            print("🔥🔥🔥 DEBUG: ERROR saving operative: \(error.localizedDescription)")
            throw error
        }
    }

    /// Writes one qualifications save onto the operative document. Other fields stay.
    /// `operativeDocumentId` is the stored document id (`Operative.documentId`), never the in-memory UUID.
    ///
    /// `qualifications` is written as what this save adds and removes (`arrayUnion` / `arrayRemove`), never whole, and
    /// not at all when the list did not change: a save made without a signal is sent later, and a whole list would then
    /// undo what somebody else added or removed meanwhile. The two maps are written field by field with only this
    /// editor's changes (`OperativeQualificationPatch.changes`): a set key is set, a removed key is deleted, and every
    /// other key — another device's, another spelling's — is left alone.
    func patchOperativeQualificationMaps(
        operativeDocumentId: String,
        organizationId: String,
        added rows: [CanonicalBusinessEngine.CanonicalAssignedQualificationRow],
        removedKeys: Set<String>,
        changes: OperativeQualificationPatch.MapChanges
    ) async throws {
        let orgId = try await ensureReadableOrganization(organizationId)
        let added: [[String: Any]] = rows.map { row in
            var fields: [String: Any] = [
                "id": row.id,
                "name": row.name,
                "hasEndDate": row.hasEndDate,
                "createdAt": Timestamp(date: CanonicalBusinessEngine.date(fromIso: row.createdAtIso) ?? Date()),
                "updatedAt": Timestamp(date: CanonicalBusinessEngine.date(fromIso: row.updatedAtIso) ?? Date()),
            ]
            if let endDateIso = row.endDateIso, let endDate = CanonicalBusinessEngine.date(fromIso: endDateIso) {
                fields["endDate"] = Timestamp(date: endDate)
            }
            return fields
        }
        let ref = db.collection("organizations").document(orgId).collection("operatives").document(operativeDocumentId)
        // The rows to take away exactly as this phone holds them; its copy answers without a signal too.
        var removedRows: [[String: Any]] = []
        if !removedKeys.isEmpty {
            let known: DocumentSnapshot
            if let cached = try? await ref.getDocument(source: .cache) {
                known = cached
            } else {
                known = try await ref.getDocument()
            }
            removedRows = OperativeQualificationPatch.storedRows(known.data()?["qualifications"], keys: removedKeys)
        }
        var updates = Self.qualificationMapUpdateFields(removedRows: removedRows, addedRows: added, changes: changes)
        let last = updates.removeLast()
        do {
            // One write cannot remove from and add to the same list. Firestore sends writes in the order they are made,
            // so the last one's answer is the save's answer.
            for update in updates { ref.updateData(update, completion: nil) }
            try await ref.updateData(last)
        } catch let error as NSError where error.domain == "FIRFirestoreErrorDomain" && error.code == 5 {
            // 5 = not-found: the operative was deleted elsewhere while this editor was open. RULEBOOK §1
            // (`editOfMissingDocumentIsRefused`): an edit of a missing document is refused, never re-created (a
            // merge-set here brought a deleted operative back as a nameless row). Same message as web.
            if CanonicalBusinessEngine.editOfMissingDocumentIsRefused(isCreate: false, exists: false) ?? true {
                throw NSError(
                    domain: "FIRFirestoreErrorDomain",
                    code: 5,
                    userInfo: [NSLocalizedDescriptionKey: CanonicalBusinessEngine.editOfMissingDocumentMessage]
                )
            }
            throw error
        }
        guard !removedKeys.isEmpty else { return }
        // A list another device saved meanwhile holds the same qualification in another shape (times to another
        // fraction of a second), which `arrayRemove` does not match. The server has answered, so look once more.
        Task {
            guard let now = try? await ref.getDocument(source: .server) else { return }
            let left = OperativeQualificationPatch.storedRows(now.data()?["qualifications"], keys: removedKeys)
            guard !left.isEmpty else { return }
            try? await ref.updateData([
                "qualifications": FieldValue.arrayRemove(left),
                "updatedAt": Timestamp(date: Date()),
            ])
        }
    }

    /// The updates of one qualifications save (`patchOperativeQualificationMaps`), in the order they are sent: one, or
    /// two when the save both removes and adds a qualification. The maps' field paths are in the last.
    static func qualificationMapUpdateFields(
        removedRows: [[String: Any]],
        addedRows: [[String: Any]],
        changes: OperativeQualificationPatch.MapChanges
    ) -> [[AnyHashable: Any]] {
        var earlier: [[AnyHashable: Any]] = []
        var fields: [AnyHashable: Any] = ["updatedAt": Timestamp(date: Date())]
        if !removedRows.isEmpty { fields["qualifications"] = FieldValue.arrayRemove(removedRows) }
        if !addedRows.isEmpty {
            if !removedRows.isEmpty { earlier.append(fields) }
            fields["qualifications"] = FieldValue.arrayUnion(addedRows)
        }
        for (key, value) in changes.setExpiry {
            fields[FieldPath(["qualificationExpiryDates", key])] = Timestamp(date: value)
        }
        for key in changes.removeExpiry where changes.setExpiry[key] == nil {
            fields[FieldPath(["qualificationExpiryDates", key])] = FieldValue.delete()
        }
        for (key, value) in changes.setCertificates {
            fields[FieldPath(["qualificationCertificateURLs", key])] = value
        }
        for key in changes.removeCertificates where changes.setCertificates[key] == nil {
            fields[FieldPath(["qualificationCertificateURLs", key])] = FieldValue.delete()
        }
        return earlier + [fields]
    }

    /// `documentId` is the stored operative document id (`Operative.documentId`, stored case), never the in-memory UUID.
    /// `formerRecordSkipped`: the row needed a former-person record that the security rules refused (RULEBOOK 1.59.0 §11):
    /// the caller tells the deleter `formerPersonRecordSkippedMessage`. `bookingsLeft`: why a future booking of theirs could
    /// not be removed (fault 77); the caller says so.
    @discardableResult
    func deleteOperative(documentId: String, organizationId: String) async throws -> (formerRecordSkipped: Bool, bookingsLeft: Error?) {
        print("🔥🔥🔥 DEBUG: deleteOperative called for operative: \(documentId), organization: \(organizationId)")
        
        // RULEBOOK 1.7.0 §2 (`bookingsToRemoveOnOperativeDelete`): only this person's bookings from today on are
        // removed, each with its tombstone; past bookings stay for timesheets and reports. (Every booking used to
        // be deleted, without tombstones.) A booking the rules refuse to delete is logged and left in place.
        let bookingsSnapshot = try await db.collection("organizations").document(organizationId).collection("bookings")
            .whereField("operativeId", isEqualTo: documentId)
            .getDocuments()
        let bookings = bookingsFromFirestoreDocuments(bookingsSnapshot.documents)
        let removeIds = CanonicalBusinessEngine.bookingsToRemoveOnOperativeDelete(
            bookings.map {
                CanonicalBusinessEngine.CanonicalRemovableBooking(
                    id: $0.documentKey,
                    operativeId: $0.storedOperativeId,
                    dateMs: $0.date.timeIntervalSince1970 * 1000
                )
            },
            operativeIds: [documentId],
            now: Date()
        ) ?? []
        print("🔥🔥🔥 DEBUG: \(removeIds.count) of \(bookings.count) bookings for operative are from today on")
        var bookingsLeft: Error?
        for bookingId in removeIds {
            do {
                try await deleteBookingWithTombstone(collection: "bookings", bookingId: bookingId, organizationId: organizationId)
            } catch {
                print("🔥🔥🔥 DEBUG: booking \(bookingId) not removed: \(error.localizedDescription)")
                bookingsLeft = error
            }
        }
        
        // RULEBOOK 1.59.0 §11 (web `operativeStore.deleteOperative`): a row with past bookings, leave or pay history keeps
        // a former-person record, written in the batch that deletes the row, so old bookings read "Former: <name>".
        let skipped = try await deleteRosterRowKeepingFormerPerson(collection: "operatives", documentId: documentId, organizationId: organizationId)
        print("🔥🔥🔥 DEBUG: Operative deleted from Firebase")
        return (skipped, bookingsLeft)
    }
    
    func loadOperatives(organizationId: String) async throws -> [Operative] {
        let orgId = try await ensureReadableOrganization(organizationId)
        print("🔥🔥🔥 DEBUG: [LOAD OPERATIVES] Starting load for organization: \(orgId)")
        let operativesRef = db.collection("organizations").document(orgId).collection("operatives")
        let snapshot = try await getDocumentsPreferringServer(operativesRef)
        print("🔥🔥🔥 DEBUG: [LOAD OPERATIVES] Found \(snapshot.documents.count) operative documents")
        
        let loaded = Self.operatives(fromDocuments: snapshot.documents.map { (id: $0.documentID, data: $0.data()) })
        print("🔥🔥🔥 DEBUG: [LOAD OPERATIVES] Keeping \(loaded.count) real operatives (placeholders skipped)")
        // Recorded only: an empty result never replaces the operatives on screen (`OperativeStore.keepingKnownPeople`),
        // and throwing here would also stop the managers and qualifications loads.
        _ = LiveSnapshotMerge.loadYieldedNothing(collection: "operatives", documentIds: snapshot.documents.map(\.documentID), parsedCount: loaded.count)
        return loaded
    }

    /// RULEBOOK 1.6.0 §1 "Document readers": `operatives/{id}` rows are read only through the rulebook's
    /// `parseOperativeDocument` (web uses the same reader). The document id is kept in stored case (a non-UUID id
    /// is kept, never randomised), an hourly row stays hourly (`payBasis`), a nameless row with an email is kept,
    /// and legacy placeholder rows (`isPlaceholder`) are skipped. Tests call this with raw documents.
    static func operatives(fromDocuments documents: [(id: String, data: [String: Any])]) -> [Operative] {
        documents.compactMap { doc -> Operative? in
            guard let row = CanonicalBusinessEngine.parseOperativeDocument(documentId: doc.id, data: doc.data) else {
                return nil
            }
            if row.bool("isPlaceholder") { return nil }
            return operative(fromCanonical: row)
        }
    }

    /// One `parseOperativeDocument` row as an `Operative`. `id` is the stable in-app UUID for the stored id
    /// (`Booking.internalOperativeId`, so bookings, history and pickers that name this id agree); `documentId`
    /// is the stored id every write addresses.
    static func operative(fromCanonical row: CanonicalDocumentRow) -> Operative {
        let documentId = row.id
        let id = Booking.internalOperativeId(for: documentId)
        if documentId != id.uuidString {
            // A lower-case UUID (web) keeps its stored case when a booking or history row names this person.
            OperativeKeyRegistry.shared.remember(raw: documentId, as: id)
        }
        let epoch = Date(timeIntervalSince1970: 0)
        let qualifications: [Qualification] = row.rows("qualifications").compactMap { entry in
            guard !entry.id.isEmpty, !entry.text("name").isEmpty else { return nil }
            return Qualification(
                id: entry.id,
                name: entry.text("name"),
                hasEndDate: entry.bool("hasEndDate"),
                endDate: entry.date("endDateMs"),
                createdAt: entry.date("createdAtMs") ?? epoch,
                updatedAt: entry.date("updatedAtMs") ?? entry.date("createdAtMs") ?? epoch
            )
        }
        var expiry: [String: Date] = [:]
        for (key, value) in row.map("qualificationExpiryDates") {
            if let ms = (value as? NSNumber)?.doubleValue { expiry[key] = Date(timeIntervalSince1970: ms / 1000) }
        }
        var certificates: [String: String] = [:]
        for (key, value) in row.map("qualificationCertificateURLs") {
            if let url = value as? String { certificates[key] = url }
        }
        var operative = Operative(
            id: id,
            firstName: row.text("firstName"),
            lastName: row.text("lastName"),
            email: row.text("email"),
            phone: row.optionalText("phone"),
            startDate: row.date("startDateMs") ?? row.date("createdAtMs") ?? Date(),
            skills: Set(row.strings("skills")),
            qualifications: qualifications,
            qualificationExpiryDates: expiry,
            qualificationCertificateURLs: certificates,
            isActive: row.bool("isActive", default: true),
            hourlyRate: row.number("hourlyRate"),
            dayRate: row.number("dayRate"),
            currencySymbol: row.optionalText("currencySymbol"),
            notes: row.optionalText("notes"),
            tradeTypePreset: row.optionalText("tradeTypePreset"),
            tradeTypeCustom: row.optionalText("tradeTypeCustom"),
            createdAt: row.date("createdAtMs") ?? Date(),
            updatedAt: row.date("updatedAtMs") ?? Date()
        )
        operative.firestoreDocumentId = documentId
        operative.payBasis = row.optionalText("payBasis")
        operative.linkedUserId = row.optionalText("linkedUserId")
        return operative
    }
    
    // MARK: - Debug Functions
    
    func debugFirebaseData() async {
        print("🔥🔥🔥 DEBUG: === Firebase Debug Info ===")
        print("🔥🔥🔥 DEBUG: isAuthenticated: \(isAuthenticated)")
        print("🔥🔥🔥 DEBUG: currentUser: \(currentUser?.email ?? "nil")")
        print("🔥🔥🔥 DEBUG: currentOrganization: \(currentOrganization?.name ?? "nil")")
        print("🔥🔥🔥 DEBUG: organizationId: \(currentOrganization?.firestoreDocumentId ?? "nil")")
        
        if let organizationId = currentOrganization?.firestoreDocumentId {
            do {
                let projects = try await loadProjects(organizationId: organizationId)
                print("🔥🔥🔥 DEBUG: Projects in Firebase: \(projects.count)")
                for project in projects {
                    print("🔥🔥🔥 DEBUG: - \(project.siteName) (\(project.jobNumber))")
                }
            } catch {
                print("🔥🔥🔥 DEBUG: Error loading projects: \(error.localizedDescription)")
            }
        }
        print("🔥🔥🔥 DEBUG: === End Debug Info ===")
    }
    
    func testProjectSave() async {
        print("🔥🔥🔥 DEBUG: === Testing Project Save ===")
        
        guard let organizationId = currentOrganization?.firestoreDocumentId else {
            print("🔥🔥🔥 DEBUG: No organization ID available")
            return
        }
        
        // Create a test project
        let testProject = Project(
            jobNumber: "TEST-001",
            siteName: "Test Site",
            siteAddress: "123 Test Street",
            client: Client(
                name: "Test Client",
                email: "test@example.com",
                phone: "123-456-7890"
            ),
            startDate: Date(),
            endDate: Calendar.current.date(byAdding: .day, value: 7, to: Date()) ?? Date(),
            jobType: .catA,
            manager: .na,
            isLive: true,
            description: "Test project for debugging"
        )
        
        do {
            try await saveProject(testProject, organizationId: organizationId, mode: .create)
            print("🔥🔥🔥 DEBUG: Test project saved successfully!")
            
            // Try to load it back
            let projects = try await loadProjects(organizationId: organizationId)
            print("🔥🔥🔥 DEBUG: Projects after test save: \(projects.count)")
            if let foundProject = projects.first(where: { $0.jobNumber == "TEST-001" }) {
                print("🔥🔥🔥 DEBUG: Test project found: \(foundProject.siteName)")
            } else {
                print("🔥🔥🔥 DEBUG: Test project NOT found in loaded projects")
            }
        } catch {
            print("🔥🔥🔥 DEBUG: Error saving test project: \(error.localizedDescription)")
        }
        
        print("🔥🔥🔥 DEBUG: === End Test Project Save ===")
    }
    
    func testDataPersistence() async {
        print("🔥🔥🔥 DEBUG: === Testing Data Persistence ===")
        
        guard let organizationId = currentOrganization?.firestoreDocumentId else {
            print("🔥🔥🔥 DEBUG: No organization ID available for testing")
            return
        }
        
        print("🔥🔥🔥 DEBUG: Testing with organization ID: \(organizationId)")
        
        // Test project save
        let testProject = Project(
            jobNumber: "PERSISTENCE-TEST",
            siteName: "Persistence Test Site",
            siteAddress: "456 Test Avenue",
            client: Client(
                name: "Persistence Test Client",
                email: "persistence@test.com",
                phone: "555-123-4567"
            ),
            startDate: Date(),
            endDate: Calendar.current.date(byAdding: .day, value: 14, to: Date()) ?? Date(),
            jobType: .catB,
            manager: .na,
            isLive: true,
            description: "Testing data persistence to Firebase"
        )
        
        do {
            // Save the test project
            try await saveProject(testProject, organizationId: organizationId, mode: .create)
            print("🔥🔥🔥 DEBUG: Test project saved to Firebase")
            
            // Wait a moment for Firebase to process
            try await Task.sleep(nanoseconds: 1_000_000_000) // 1 second
            
            // Try to load it back
            let loadedProjects = try await loadProjects(organizationId: organizationId)
            print("🔥🔥🔥 DEBUG: Loaded \(loadedProjects.count) projects from Firebase")
            
            if let foundProject = loadedProjects.first(where: { $0.jobNumber == "PERSISTENCE-TEST" }) {
                print("🔥🔥🔥 DEBUG: ✅ SUCCESS: Test project found in Firebase!")
                print("🔥🔥🔥 DEBUG: Project details: \(foundProject.siteName) - \(foundProject.client.name)")
            } else {
                print("🔥🔥🔥 DEBUG: ❌ FAILED: Test project NOT found in Firebase")
                print("🔥🔥🔥 DEBUG: Available projects:")
                for project in loadedProjects {
                    print("🔥🔥🔥 DEBUG: - \(project.jobNumber): \(project.siteName)")
                }
            }
        } catch {
            print("🔥🔥🔥 DEBUG: ❌ ERROR during persistence test: \(error.localizedDescription)")
        }
        
        print("🔥🔥🔥 DEBUG: === End Data Persistence Test ===")
    }
    
    func debugOrganizations() async {
        print("🔥🔥🔥 DEBUG: === Listing Organisations for current user ===")
        guard let userId = currentUser?.uid else {
            print("🔥🔥🔥 DEBUG: No signed-in user")
            return
        }
        do {
            let memberships = try await loadOrganizationMembershipDocuments(userId: userId)
            print("🔥🔥🔥 DEBUG: Found \(memberships.count) organisations for this user")
            for item in memberships {
                print("🔥🔥🔥 DEBUG: Organization ID: \(item.id)")
                print("🔥🔥🔥 DEBUG: Organization Name: \(item.data["name"] ?? "N/A")")
                print("🔥🔥🔥 DEBUG: Role: \(item.role)")
            }
        } catch {
            print("🔥🔥🔥 DEBUG: Error fetching organizations: \(error.localizedDescription)")
        }
        print("🔥🔥🔥 DEBUG: === End Organizations List ===")
    }
    
    func debugUsers() async {
        print("🔥🔥🔥 DEBUG: === Listing Users in current organisation ===")
        guard let orgId = currentOrganization?.firestoreDocumentId else {
            print("🔥🔥🔥 DEBUG: No current organisation")
            return
        }
        do {
            let snapshot = try await db.collection("users")
                .whereField("organizationId", isEqualTo: orgId)
                .limit(to: 100)
                .getDocuments()
            print("🔥🔥🔥 DEBUG: Found \(snapshot.documents.count) users")
            for document in snapshot.documents {
                let data = document.data()
                print("🔥🔥🔥 DEBUG: User ID: \(document.documentID) email: \(data["email"] ?? "N/A")")
            }
        } catch {
            print("🔥🔥🔥 DEBUG: Error fetching users: \(error.localizedDescription)")
        }
        print("🔥🔥🔥 DEBUG: === End Users List ===")
    }
    
        func debugProjects() async {
            print("🔥🔥🔥 DEBUG: === Listing All Projects ===")
            print("🔥🔥🔥 DEBUG: Function called successfully!")
            
            guard let organizationId = currentOrganization?.firestoreDocumentId else {
                print("🔥🔥🔥 DEBUG: No organization ID available")
                return
            }
            
            do {
                print("🔥🔥🔥 DEBUG: Attempting to fetch projects for organization: \(organizationId)")
                let snapshot = try await db.collection("organizations").document(organizationId).collection("projects").getDocuments(source: .server)
                print("🔥🔥🔥 DEBUG: Found \(snapshot.documents.count) projects")
                
                for document in snapshot.documents {
                    let data = document.data()
                    print("🔥🔥🔥 DEBUG: Project ID: \(document.documentID)")
                    print("🔥🔥🔥 DEBUG: Site Name: \(data["siteName"] ?? "N/A")")
                    print("🔥🔥🔥 DEBUG: Job Number: \(data["jobNumber"] ?? "N/A")")
                    print("---")
                }
            } catch {
                print("🔥🔥🔥 DEBUG: Error fetching projects: \(error.localizedDescription)")
            }
            
            print("🔥🔥🔥 DEBUG: === End Projects List ===")
        }
        
        // MARK: - Manager Operations
        
        private static func managerDocumentPayload(_ manager: Manager, organizationId: String) -> [String: Any] {
            [
                "firstName": manager.firstName,
                "lastName": manager.lastName,
                "email": manager.email,
                "mobileNumber": manager.mobileNumber,
                "department": manager.department ?? "",
                "isActive": manager.isActive,
                "notes": manager.notes ?? "",
                "tradeTypePreset": manager.tradeTypePreset ?? "",
                "tradeTypeCustom": manager.tradeTypeCustom ?? "",
                "organizationId": organizationId,
                "createdAt": Timestamp(date: manager.createdAt)
            ]
        }

        /// Partial write of `managers/{id}`: only changed fields plus `WriteMetadata` (a new row is created).
        /// It never replaces the document, so pay fields another platform stored on the row stay.
        func saveManager(_ manager: Manager, organizationId: String, mode: RecordSaveMode, previous: Manager? = nil) async throws {
            print("🔥🔥🔥 DEBUG: saveManager called with organizationId: \(organizationId)")
            let data = Self.managerDocumentPayload(manager, organizationId: organizationId)
            let previousData = previous.map { Self.managerDocumentPayload($0, organizationId: organizationId) }
            let documentId = manager.firestoreDocumentId.trimmingCharacters(in: .whitespacesAndNewlines)
            let storageId = documentId.isEmpty ? manager.id.uuidString : documentId
            print("🔥🔥🔥 DEBUG: Saving manager to organizations/\(organizationId)/managers/\(storageId)")
            let ref = db.collection("organizations").document(organizationId).collection("managers").document(storageId)
            try await writeChangedRosterRow(ref, payload: data, previousPayload: previousData, writeFields: "managerRowWriteFields", mode: mode)
            print("🔥🔥🔥 DEBUG: Manager saved successfully to Firebase")
        }

        /// Updates manager index documents that already use this email. Does not create a document.
        func updateManagerIdentityInPlace(
            organizationId: String,
            rowIds: Set<String>,
            firstName: String,
            lastName: String,
            email: String,
            mobileNumber: String?
        ) async throws {
            let orgId = normalizedOrganizationId(organizationId)
            let next = email.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            guard !orgId.isEmpty, !next.isEmpty else { return }
            let managers = db.collection("organizations").document(orgId).collection("managers")
            for rowId in rowIds.sorted() where !rowId.isEmpty && !rowId.contains("/") {
                var fields: [String: Any] = [
                    "firstName": firstName,
                    "lastName": lastName,
                    "email": next,
                    "updatedAt": Timestamp(date: Date())
                ]
                if let mobileNumber { fields["mobileNumber"] = mobileNumber }
                try await managers.document(rowId).updateData(fields)
            }
            print("🔥🔥🔥 DEBUG: Updated \(rowIds.count) existing manager document(s)")
        }

        /// The Managers rows as stored that have one of these emails, for `UserStore.identityFollowers`. None when they
        /// could not be read: nothing is then written on a row nobody looked at.
        func managerRows(organizationId: String, emails: Set<String>) async -> [(id: String, data: [String: Any])] {
            let orgId = normalizedOrganizationId(organizationId)
            guard !orgId.isEmpty, let snapshot = try? await getDocumentsPreferringServer(
                db.collection("organizations").document(orgId).collection("managers")
            ) else { return [] }
            return snapshot.documents
                .map { (id: $0.documentID, data: $0.data()) }
                .filter { emails.contains(StaffEmailIdentity.emailKey($0.data["email"] as? String)) }
        }
        
        func loadManagers(organizationId: String) async throws -> [Manager] {
            let orgId = try await ensureReadableOrganization(organizationId)
            print("🔥🔥🔥 DEBUG: [LOAD MANAGERS] Starting load for organization: \(orgId)")
            let snapshot = try await getDocumentsPreferringServer(
                db.collection("organizations").document(orgId).collection("managers")
            )
            print("🔥🔥🔥 DEBUG: [LOAD MANAGERS] Found \(snapshot.documents.count) manager documents")
            
            let loaded = Self.managers(fromDocuments: snapshot.documents.map { (id: $0.documentID, data: $0.data()) })
            // Recorded only: an empty result never replaces the managers on screen (`keepingKnownManagers`).
            _ = LiveSnapshotMerge.loadYieldedNothing(collection: "managers", documentIds: snapshot.documents.map(\.documentID), parsedCount: loaded.count)
            return loaded
    }

    /// RULEBOOK 1.6.0 §1 "Document readers": `managers/{id}` rows are read only through the rulebook's
    /// `parseManagerDocument`: stored-case document id, names from either key, mobile from `mobileNumber` /
    /// `mobile` / `phone`, pay basis with one amount; legacy placeholder rows (`isPlaceholder`) are skipped.
    static func managers(fromDocuments documents: [(id: String, data: [String: Any])]) -> [Manager] {
        documents.compactMap { doc -> Manager? in
            guard let row = CanonicalBusinessEngine.parseManagerDocument(documentId: doc.id, data: doc.data) else {
                print("🔥🔥🔥 DEBUG: Failed to parse manager data for document: \(doc.id)")
                return nil
            }
            if row.bool("isPlaceholder") { return nil }
            let documentId = row.id
            var manager = Manager(
                // RULEBOOK 1.7.0: remembered so a job save writes this manager's stored id back.
                id: WorkDocumentKeys.inAppId(for: documentId),
                firstName: row.text("firstName"),
                lastName: row.text("lastName"),
                email: row.text("email"),
                mobileNumber: row.text("mobile"),
                department: row.optionalText("department"),
                isActive: row.bool("isActive", default: true),
                notes: row.optionalText("notes"),
                tradeTypePreset: row.optionalText("tradeTypePreset"),
                tradeTypeCustom: row.optionalText("tradeTypeCustom"),
                createdAt: row.date("createdAtMs") ?? Date(),
                updatedAt: row.date("updatedAtMs") ?? Date(),
                firestoreDocumentId: documentId
            )
            manager.payBasis = row.optionalText("payBasis")
            manager.dayRate = row.number("dayRate")
            manager.hourlyRate = row.number("hourlyRate")
            manager.linkedUserId = row.optionalText("linkedUserId")
            return manager
        }
    }
    
    /// RULEBOOK 1.59.0 §11: a managers row with manager site bookings, leave or pay history keeps a former-person record
    /// (admins only; the rules refuse anyone else's, and the row is then deleted on its own). Returns true when the record
    /// was needed but could not be kept.
    @discardableResult
    func deleteManager(_ manager: Manager, organizationId: String) async throws -> Bool {
        print("🔥🔥🔥 DEBUG: deleteManager called for manager: \(manager.fullName), organization: \(organizationId)")
        let documentId = manager.firestoreDocumentId.trimmingCharacters(in: .whitespacesAndNewlines)
        let storageId = documentId.isEmpty ? manager.id.uuidString : documentId
        let skipped = try await deleteRosterRowKeepingFormerPerson(collection: "managers", documentId: storageId, organizationId: organizationId)
        print("🔥🔥🔥 DEBUG: Manager deleted successfully from Firebase")
        return skipped
    }
    
    /// Template document fields. Always writes name, hasEndDate, createdAt, and updatedAt.
    /// Library extras are added when the template has them. A merge write does not delete assignments.
    static func qualificationTemplateFirestoreFields(_ qualification: Qualification, updatedAt: Date? = nil) -> [String: Any] {
        var fields: [String: Any] = [
            "name": qualification.name.trimmingCharacters(in: .whitespacesAndNewlines),
            "hasEndDate": qualification.hasEndDate,
            "createdAt": Timestamp(date: qualification.createdAt),
            "updatedAt": Timestamp(date: updatedAt ?? qualification.updatedAt),
        ]
        if let endDate = qualification.endDate {
            fields["endDate"] = Timestamp(date: endDate)
        }
        if let code = optionalQualificationText(qualification.code) { fields["code"] = code }
        if let section = optionalQualificationText(qualification.section) { fields["section"] = section }
        if let subsection = optionalQualificationText(qualification.subsection) { fields["subsection"] = subsection }
        if let awardingBody = optionalQualificationText(qualification.awardingBody) { fields["awardingBody"] = awardingBody }
        if let level = qualification.level { fields["level"] = level }
        if let renewYears = qualification.renewYears { fields["renewYears"] = renewYears }
        if let renewalType = optionalQualificationText(qualification.renewalType) { fields["renewalType"] = renewalType }
        if let status = optionalQualificationText(qualification.status) { fields["status"] = status }
        if let notes = optionalQualificationText(qualification.notes) { fields["notes"] = notes }
        return fields
    }

    static func optionalQualificationText(_ value: Any?) -> String? {
        let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? nil : text
    }

    static func optionalQualificationNumber(_ value: Any?) -> Double? {
        if value == nil || value is NSNull { return nil }
        if let number = value as? Double { return number }
        if let number = value as? Int { return Double(number) }
        if let number = value as? NSNumber { return number.doubleValue }
        return nil
    }

    static func optionalQualificationInt(_ value: Any?) -> Int? {
        if value == nil || value is NSNull { return nil }
        if let number = value as? Int { return number }
        if let number = value as? NSNumber { return number.intValue }
        return nil
    }

    /// Writes starter library codes that are not already document ids.
    /// A guided-setup or custom row does not block the rest. Never deletes the collection.
    /// A failure must not undo organisation create.
    func seedStarterQualificationLibraryIfEmpty(organizationId: String) async {
        let items = StarterQualificationLibrary.qualifications()
        guard !items.isEmpty else {
            print("🔥🔥🔥 DEBUG: Starter qualification library is missing from the app bundle")
            return
        }
        let collection = db.collection("organizations").document(organizationId).collection("qualifications")
        do {
            let existing = try await collection.getDocuments()
            guard let missingCodes = CanonicalBusinessEngine.missingStarterQualificationCodes(
                existingDocumentIds: existing.documents.map(\.documentID),
                libraryCodes: items.map(\.id)
            ) else {
                print("🔥🔥🔥 DEBUG: Starter qualification seed skipped: the shared script did not return missing codes")
                return
            }
            let missingIds = Set(missingCodes)
            let missing = items.filter { missingIds.contains($0.id) }
            if missing.isEmpty { return }
            let batchSize = 400
            var index = 0
            while index < missing.count {
                let end = min(index + batchSize, missing.count)
                let batch = db.batch()
                for item in missing[index..<end] {
                    batch.setData(
                        Self.qualificationTemplateFirestoreFields(item),
                        forDocument: collection.document(item.id),
                        merge: true
                    )
                }
                try await batch.commit()
                index = end
            }
            try await db.collection("organizations").document(organizationId).updateData([
                "starterQualificationLibraryVersion": StarterQualificationLibrary.version,
                "updatedAt": Timestamp(date: Date()),
            ])
            print("🔥🔥🔥 DEBUG: Seeded \(missing.count) starter qualifications for \(organizationId)")
        } catch {
            print("🔥🔥🔥 DEBUG: Starter qualification seed skipped: \(error.localizedDescription)")
        }
    }

    func saveQualifications(organizationId: String, qualifications: [Qualification]) async throws {
        let orgId = try await ensureReadableOrganization(organizationId)
        let qualsRef = db.collection("organizations").document(orgId).collection("qualifications")
        let existingSnapshot: QuerySnapshot
        do {
            existingSnapshot = try await qualsRef.getDocuments(source: .server)
        } catch {
            existingSnapshot = try await qualsRef.getDocuments(source: .cache)
        }

        if qualifications.isEmpty && !existingSnapshot.documents.isEmpty {
            print("🔥🔥🔥 DEBUG: Refusing to overwrite qualifications with an empty list")
            return
        }

        let batch = db.batch()
        for qualification in qualifications {
            let docRef = qualsRef.document(qualification.id)
            batch.setData(Self.qualificationTemplateFirestoreFields(qualification), forDocument: docRef, merge: true)
        }
        try await batch.commit()
        print("🔥🔥🔥 DEBUG: Successfully saved \(qualifications.count) qualifications to Firebase")
    }

    func saveQualification(_ qualification: Qualification, organizationId: String) async throws {
        let orgId = try await ensureReadableOrganization(organizationId)
        let docRef = db.collection("organizations").document(orgId).collection("qualifications").document(qualification.id)
        var fields = Self.qualificationTemplateFirestoreFields(qualification)
        fields["updatedAt"] = Timestamp(date: Date())
        try await docRef.setData(fields, merge: true)
    }

    /// RULEBOOK 1.188.0 (131) `qualificationLibraryDelete`: a ready-made entry leaves a mark in its place, so it does not come
    /// back the next time the list loads; any other entry is deleted.
    func deleteQualification(_ qualification: Qualification, organizationId: String) async throws {
        let orgId = try await ensureReadableOrganization(organizationId)
        let ref = db.collection("organizations").document(orgId).collection("qualifications").document(qualification.id)
        guard let mark = CanonicalBusinessEngine.qualificationLibraryMark(id: qualification.id, name: qualification.name, now: Date()) else {
            throw CanonicalWriteUnavailableError(function: "qualificationLibraryDelete")
        }
        if let fields = mark.fields {
            try await ref.setData(fields)
        } else {
            try await ref.delete()
        }
    }
    
    /// RULEBOOK 1.6.0 §1, §11: the skills catalogue is saved with the rulebook's `skillsCatalogueWrites` — a partial
    /// write of the name / trade that changed per skill, and a delete only for a skill missing from a list that came
    /// from a successful load (`loaded`) and is not empty. Never delete-all and rewrite.
    func saveSkills(organizationId: String, skills: [OrganizationSkill], loaded: Bool) async throws {
        let skillsRef = db.collection("organizations").document(organizationId).collection("skills")
        let existingSnapshot = try await skillsRef.getDocuments(source: .server)
        let stored: [(id: String, name: String, trade: String)] = existingSnapshot.documents.map { doc in
            guard let row = CanonicalBusinessEngine.parseSkillDocument(documentId: doc.documentID, data: doc.data()) else {
                return (id: doc.documentID, name: "", trade: "")
            }
            return (id: row.id, name: row.text("name"), trade: row.text("trade"))
        }
        let next = skills.map { (id: $0.id, name: $0.name, trade: $0.trade) }
        guard let plan = CanonicalBusinessEngine.skillsCatalogueWrites(stored: stored, next: next, loaded: loaded) else {
            throw CanonicalWriteUnavailableError(function: "skillsCatalogueWrites")
        }
        guard !plan.write.isEmpty || !plan.remove.isEmpty else { return }
        let storedIds = Set(existingSnapshot.documents.map(\.documentID))
        let uid = auth.currentUser?.uid
        let batch = db.batch()
        for id in plan.remove {
            batch.deleteDocument(skillsRef.document(id))
        }
        for write in plan.write {
            let docRef = skillsRef.document(write.id)
            if storedIds.contains(write.id) {
                batch.updateData(WriteMetadata.stamped(write.set, userId: uid), forDocument: docRef)
            } else {
                var created = write.set
                created["createdAt"] = Timestamp(date: Date())
                batch.setData(WriteMetadata.stamped(created, userId: uid), forDocument: docRef)
            }
        }
        try await batch.commit()
        print("🔥🔥🔥 DEBUG: Saved organisation skills: \(plan.write.count) written, \(plan.remove.count) removed")
    }
    
    func loadQualifications(organizationId: String) async throws -> [Qualification] {
        let orgId = try await ensureReadableOrganization(organizationId)
        await seedStarterQualificationLibraryIfEmpty(organizationId: orgId)
        let snapshot = try await getDocumentsPreferringServer(
            db.collection("organizations").document(orgId).collection("qualifications")
        )
        
        return Self.qualifications(fromDocuments: snapshot.documents.map { (id: $0.documentID, data: $0.data()) })
    }

    /// The organisation qualification library from `qualifications` documents (the one-off load and the live
    /// listener read the same way), sorted by name.
    static func qualifications(fromDocuments documents: [(id: String, data: [String: Any])]) -> [Qualification] {
        var qualifications: [Qualification] = []
        
        for doc in documents {
            let data = doc.data
            let name = (data["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !name.isEmpty else {
                print("🔥🔥🔥 DEBUG: Failed to parse qualification data for document: \(doc.id)")
                continue
            }
            
            let hasEndDate = data["hasEndDate"] as? Bool ?? false
            let createdAt = (data["createdAt"] as? Timestamp)?.dateValue() ?? Date()
            let updatedAt = (data["updatedAt"] as? Timestamp)?.dateValue() ?? createdAt
            let endDate = (data["endDate"] as? Timestamp)?.dateValue()

            let qualification = Qualification(
                id: doc.id,
                name: name,
                hasEndDate: hasEndDate,
                endDate: endDate,
                createdAt: createdAt,
                updatedAt: updatedAt,
                code: Self.optionalQualificationText(data["code"]),
                section: Self.optionalQualificationText(data["section"]),
                subsection: Self.optionalQualificationText(data["subsection"]),
                awardingBody: Self.optionalQualificationText(data["awardingBody"]),
                level: Self.optionalQualificationInt(data["level"]),
                renewYears: Self.optionalQualificationNumber(data["renewYears"]),
                renewalType: Self.optionalQualificationText(data["renewalType"]),
                status: Self.optionalQualificationText(data["status"]),
                notes: Self.optionalQualificationText(data["notes"])
            )
            
            qualifications.append(qualification)
        }
        
        return qualifications.sorted { $0.name < $1.name }
    }
    
    func loadSkills(organizationId: String) async throws -> [OrganizationSkill] {
        let orgId = try await ensureReadableOrganization(organizationId)
        let snapshot = try await db.collection("organizations").document(orgId).collection("skills").getDocuments(source: .server)
        
        // RULEBOOK 1.6.0 §1 "Document readers": `parseSkillDocument` (a missing trade stays '').
        var skills: [OrganizationSkill] = snapshot.documents.compactMap { doc in
            guard let row = CanonicalBusinessEngine.parseSkillDocument(documentId: doc.documentID, data: doc.data()) else { return nil }
            let createdAt = row.date("createdAtMs") ?? Date()
            return OrganizationSkill(
                id: row.id,
                name: row.text("name"),
                trade: row.text("trade"),
                createdAt: createdAt,
                updatedAt: row.date("updatedAtMs") ?? createdAt
            )
        }
        skills.sort {
            if $0.trade.localizedCaseInsensitiveCompare($1.trade) != .orderedSame {
                return $0.trade.localizedCaseInsensitiveCompare($1.trade) == .orderedAscending
            }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        print("🔥🔥🔥 DEBUG: Loaded \(skills.count) organisation skills from Firebase")
        return skills
    }
    
    func deleteOperative(operativeId: UUID) async {
        guard let organizationId = currentOrganization?.firestoreDocumentId else {
            print("🔥🔥🔥 DEBUG: No organization ID available for deleting operative")
            return
        }
        
        do {
            guard let documentId = Booking.storedOperativeId(for: operativeId) else {
                print("🔥🔥🔥 DEBUG: Not deleting operative \(operativeId): its stored id is not known on this phone")
                return
            }
            try await db.collection("organizations").document(organizationId).collection("operatives").document(documentId).delete()
            print("🔥🔥🔥 DEBUG: Successfully deleted operative \(operativeId) from Firebase")
        } catch {
            print("🔥🔥🔥 DEBUG: Error deleting operative from Firebase: \(error)")
        }
    }
    
    // MARK: - User Management Methods
    
    func getUserData(userId: String) async throws -> AppUser? {
        let doc = try await getDocumentWithServerTimeoutAndCacheFallback(
            db.collection("users").document(userId)
        )
        
        if !doc.exists {
            // Invited users often have users/{randomUUID} until first sign-in; merge onto Auth UID.
            if let auth = Auth.auth().currentUser, auth.uid == userId, let authEmail = auth.email, !authEmail.isEmpty {
                try await mergePlaceholderUserDocOntoAuthUidIfNeeded(authUid: userId, email: authEmail)
                let retry = try await getDocumentWithServerTimeoutAndCacheFallback(
                    db.collection("users").document(userId)
                )
                guard retry.exists, let data = retry.data() else { return nil }
                var parsed = Self.parseAppUserDocument(userId: userId, data: data)
                parsed.readFromLocalCache = retry.metadata.isFromCache
                return parsed
            }
            return nil
        }
        
        guard let data = doc.data() else {
            return nil
        }
        
        var parsed = Self.parseAppUserDocument(userId: userId, data: data)
        // A server read that timed out falls back to the cache, which can predate the server copy.
        parsed.readFromLocalCache = doc.metadata.isFromCache
        return parsed
    }

    /// Live `users/{uid}`. Metadata changes are included so the switch from a cached first snapshot to the server
    /// copy is delivered even when the data is identical (the legal gate waits for it while online,
    /// `AppUser.legalGateState`); a snapshot whose data and source are both unchanged is skipped.
    func observeCurrentUserDocument(
        userId: String,
        onChange: @escaping @MainActor (AppUser?) -> Void
    ) -> ListenerRegistration {
        let memo = CurrentUserSnapshotMemo()
        return db.collection("users").document(userId).addSnapshotListener(includeMetadataChanges: true) { [weak self] snapshot, error in
            if let error {
                print("🔥🔥🔥 DEBUG: current user listen error: \(error.localizedDescription)")
                return
            }
            guard let snapshot, snapshot.exists, let data = snapshot.data() else {
                memo.reset()
                Task { @MainActor in onChange(nil) }
                return
            }
            let fromCache = snapshot.metadata.isFromCache
            guard memo.shouldForward(data: data, fromCache: fromCache) else { return }
            var parsed = Self.parseAppUserDocument(userId: userId, data: data)
            parsed.readFromLocalCache = fromCache
            Task { @MainActor [weak self] in
                if !fromCache { self?.takeLiveNotificationSwitches(data["notificationPreferences"] as? [String: Any], userId: userId) }
                onChange(parsed)
            }
        }
    }
    
    /// Copies profile fields from an older `users/*` row in the known company onto `users/{authUid}`.
    /// Does not list every user, and does not copy organisation or privilege fields onto the signed-in document.
    /// Invited user signing in before the invitation's set-password step created users/{authUid}.
    private func mergePlaceholderUserDocOntoAuthUidIfNeeded(authUid: String, email rawEmail: String) async throws {
        let orgId = normalizedOrganizationId(
            currentOrganization?.firestoreDocumentId ?? cachedOrganizationIdString() ?? ""
        )
        guard !orgId.isEmpty else {
            print("🔥🔥🔥 DEBUG: Skipping placeholder merge — no company to scope the email lookup")
            return
        }
        let variants = Array(Set([
            rawEmail,
            rawEmail.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        ].filter { !$0.isEmpty }))
        
        for variant in variants {
            var documents: [DocumentSnapshot] = []
            if let mappedId = await userIdFromUserEmailsDocument(organizationId: orgId, email: variant),
               mappedId != authUid {
                let mapped = try await db.collection("users").document(mappedId).getDocument(source: .server)
                if mapped.exists {
                    documents.append(mapped)
                }
            }
            let scoped = try await db.collection("users")
                .whereField("email", isEqualTo: variant)
                .whereField("organizationId", isEqualTo: orgId)
                .limit(to: 8)
                .getDocuments(source: .server)
            documents.append(contentsOf: scoped.documents)

            var seen = Set<String>()
            for placeholder in documents where placeholder.documentID != authUid && seen.insert(placeholder.documentID).inserted {
                guard let data = placeholder.data(), firestoreBool(data["passwordSet"]) != true else { continue }
                // users/{authUid} is created by the invitation's set-password step (web
                // `completeInviteSetup`), which records the 16-or-over confirmation, moves the tax ids,
                // and writes `formerUserIds`. The app never asks for that confirmation, and the rules
                // (Path 1) refuse a self-create without it, so the app does not create the profile here.
                NSLog("INVITE_SETUP_INCOMPLETE placeholder=%@ authUid=%@ — users/{authUid} is created by the invitation link", placeholder.documentID, authUid)
                throw NSError(
                    domain: "FirebaseBackend",
                    code: 412,
                    userInfo: [NSLocalizedDescriptionKey: "Finish setting up your account from the invitation email (set your password and confirm you are 16 or over), then sign in here."]
                )
            }
        }
    }
    
    /// RULEBOOK 1.6.0 §1 "Document readers", §8: `users/{uid}` is read only through the rulebook's
    /// `parseUserDocument` (web reads it with the same function). Names and legacy keys, role token, permission
    /// defaults, operative mode (a stray flag on an admin is ignored on lists; `operativeModeStored` keeps the
    /// stored flag for the approval rules), line managers (`hasNoLineManager` clears them), pay basis, employment
    /// transition, missing leave fields (the organisation `annualLeaveDefaults`) and missing `timesheetsEnabled`
    /// (`defaultTimesheetsEnabled`) all come from the script. Only the stored `name` / `displayName` strings and the
    /// legacy tax ids (moved to `users/{uid}/private/taxIds`) are read here as stored.
    /// RULEBOOK 1.34.0 §11 (review fix): `users/{uid}.ghost` counts only when it is stored as the Bool `true` — the same
    /// test as the rulebook's `isGhostUser` and the security rules. A number 1 or the text "true" is not a ghost.
    nonisolated static func storedGhostFlag(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber else { return false }
        return CFGetTypeID(number) == CFBooleanGetTypeID() && number.boolValue
    }

    /// RULEBOOK 1.34.0 §11 (review fix): the ghost markers the signed-in person never writes on their own users
    /// document (the rules refuse it). Only `ghostCreateWrites` / `ghostUpgradeWrites` (another person's document) do.
    nonisolated static let ownProfileForbiddenFields = ["ghost", "inviteEmailHint"]

    /// Mass-assignment audit 17 Nov: the keys a person may write when their OWN users document is created from this
    /// device and they are not the open organisation's creator — identity and acceptance only. Role, privilege flags,
    /// `permissions`, `passwordSet`, `isActive`, pay, employment type, line manager, `organizationId` and alias ids
    /// are never self-written (RULEBOOK §16: a person never sets their own privileges, pay or line manager).
    nonisolated static let ownProfileCreateAllowedFields: Set<String> = [
        "email", "firstName", "surname", "lastName", "name", "displayName", "mobileNumber",
        "profilePhotoURL", "createdAt", "policyAccepted", "policyAcceptedAt", "legalPackVersion",
    ]

    /// The fields of a new `users/{id}` document this device may write (`saveUser` create branch):
    /// - the signed-in person's own document: everything (but the ghost markers) only for the open organisation's
    ///   creator re-creating their own Super Admin profile; anyone else only `ownProfileCreateAllowedFields`;
    /// - someone else's document (an invite placeholder): `isSuperAdmin` is never sent on a placeholder
    ///   (`passwordSet` false) or when it is false (RULEBOOK 1.34.0 note: an operatives manager's create carrying it
    ///   is refused / crashed the emulator); the rest as built (the rules check the writer).
    /// Delete sentinels are dropped: a create has nothing to delete.
    nonisolated static func userCreatePayload(
        _ payload: [String: Any],
        userId: String,
        signedInUid: String?,
        isOrganizationCreator: Bool,
        passwordSet: Bool
    ) -> [String: Any] {
        let own = signedInUid != nil && userId == signedInUid
        return payload.filter { key, value in
            if value is FieldValue { return false }
            if own {
                if isOrganizationCreator { return !ownProfileForbiddenFields.contains(key) }
                return ownProfileCreateAllowedFields.contains(key)
            }
            if key == "isSuperAdmin" { return passwordSet && (value as? Bool) == true }
            return true
        }
    }

    /// The signed-in account is the creator of the open organisation, and the profile being written is for it.
    /// Mass-assignment review of #263: whether `uid` is an admin of `organizationId`, read for THAT organisation
    /// (`organizationLevelFor`: their users document when it names this organisation, else their membership here, else
    /// the `members` role; the creator is the Super Admin) — never a home company's flags. Nil when a document could
    /// not be read or the script did not answer; callers then refuse (fail closed).
    func inviterIsAdmin(uid: String, organizationId: String) async -> Bool? {
        let userRef = db.collection("users").document(uid)
        let membershipRef = userRef.collection("orgMemberships").document(organizationId)
        let orgRef = db.collection("organizations").document(organizationId)
        do {
            let org = try await orgRef.getDocument()
            let user = try await userRef.getDocument()
            let membership = try await membershipRef.getDocument()
            guard org.exists else { return nil }
            let orgData = org.data() ?? [:]
            let membersRole = (orgData["members"] as? [String: Any])?[uid] as? String
            guard let level = CanonicalBusinessEngine.organizationLevelFor(
                organizationId: organizationId,
                userId: uid,
                user: user.data().map { CanonicalBusinessEngine.peopleDocumentJSON($0) },
                membership: membership.data().map { CanonicalBusinessEngine.peopleDocumentJSON($0) },
                membersRole: membersRole,
                creatorUserId: orgData["creatorUserId"] as? String
            ) else { return nil }
            return level.level == .admin
        } catch {
            NSLog("INVITER_LEVEL_UNREAD org=%@ — %@", organizationId, String(describing: error))
            return nil
        }
    }

    func isOpenOrganizationCreator(uid: String?, organizationId: String) -> Bool {
        guard let uid, let org = currentOrganization else { return false }
        guard organizationIdsMatch(org.firestoreDocumentId, organizationId) else { return false }
        return UserStore.mayRecreateOwnProfileAsSuperAdmin(uid: uid, organizationId: org.firestoreDocumentId, organizationCreatorUserId: org.creatorUserId)
    }

    static func parseAppUserDocument(
        userId: String,
        data: [String: Any],
        annualLeaveDefaults: OrganizationAnnualLeaveDefaults? = OrganizationRulebookContext.annualLeaveDefaults
    ) -> AppUser {
        func storedText(_ key: String) -> String? {
            let text = (data[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return text.isEmpty ? nil : text
        }
        guard let row = CanonicalBusinessEngine.parseUserDocument(
            documentId: userId,
            data: data,
            annualLeaveDefaults: annualLeaveDefaults
        ) else {
            // The script did not answer. No Swift copy of the reader: identity only, no privileges, until it does.
            NSLog("USER_PARSE_FAILED id=%@ — parseUserDocument did not answer", userId)
            var fallback = AppUser(
                id: userId,
                email: storedText("email") ?? "",
                organizationId: organizationIdFromFirestore(data["organizationId"]) ?? "",
                role: .viewer,
                firstName: storedText("firstName") ?? "",
                surname: storedText("surname") ?? storedText("lastName") ?? "",
                isActive: firestoreUserIsActive(from: data),
                // RULEBOOK 1.34.0 §11: a ghost has no login.
                passwordSet: Self.storedGhostFlag(data["ghost"]) ? (firestoreBool(data["passwordSet"]) ?? false) : true
            )
            fallback.documentName = data["name"] as? String ?? ""
            fallback.documentDisplayName = data["displayName"] as? String ?? ""
            // Stores never let this identity-only copy replace a profile the rulebook did read.
            fallback.parsedWithoutRulebook = true
            fallback.storedOrganizationId = organizationIdFromFirestore(data["organizationId"])
            ReaderDiagnostics.shared.record(collection: "users", rowCount: 1, parsedCount: 0, keptCount: 0, source: "user \(userId)")
            return fallback
        }
        let flags = row.map("permissions")
        func permission(_ key: String) -> Bool { (flags[key] as? Bool) ?? false }
        let permissions = UserPermissions(
            adminAccess: permission("adminAccess"),
            manager: permission("manager"),
            operatives: permission("operatives"),
            skills: permission("skills"),
            qualifications: permission("qualifications"),
            materials: permission("materials"),
            projects: permission("projects"),
            smallWorks: permission("smallWorks"),
            operativeMode: row.bool("operativeMode"),
            annualLeaveSelfBook: permission("annualLeaveSelfBook"),
            timesheetSelfSign: permission("timesheetSelfSign"),
            weeklyReports: permission("weeklyReports"),
            dailyOverview: permission("dailyOverview"),
            subContractors: permission("subContractors"),
            siteAudit: permission("siteAudit"),
            wholesalersOrderHistory: permission("wholesalersOrderHistory")
        )
        let managerIds = row.strings("assignedManagerUserIds")
        var parsed = AppUser(
            id: userId,
            email: row.text("email"),
            organizationId: organizationIdFromFirestore(row.optionalText("organizationId")) ?? "",
            role: UserRole(rawValue: row.text("role")) ?? .viewer,
            createdAt: row.date("createdAtMs") ?? Date(),
            firstName: row.text("firstName"),
            surname: row.text("surname"),
            mobileNumber: row.optionalText("mobileNumber"),
            isActive: row.bool("isActive", default: true),
            // RULEBOOK 1.34.0 §11: a ghost has no login, so a missing `passwordSet` never reads as signed up for one.
            passwordSet: Self.storedGhostFlag(data["ghost"]) ? (firestoreBool(data["passwordSet"]) ?? false) : row.bool("passwordSet", default: true),
            permissions: permissions,
            isSuperAdmin: row.bool("isSuperAdmin"),
            policyAccepted: row.bool("policyAccepted"),
            policyAcceptedAt: row.date("policyAcceptedAtMs"),
            legalPackVersion: row.optionalText("legalPackVersion"),
            assignedManagerUserId: managerIds.first ?? row.optionalText("assignedManagerUserId"),
            assignedManagerUserIds: managerIds,
            hasNoLineManager: row.bool("hasNoLineManager"),
            dayRate: row.number("dayRate"),
            hourlyRate: row.number("hourlyRate"),
            tradeTypePreset: row.optionalText("tradeTypePreset"),
            tradeTypeCustom: row.optionalText("tradeTypeCustom"),
            profilePhotoURL: row.optionalText("profilePhotoURL"),
            lastSeenAt: row.date("lastSeenAtMs"),
            employmentType: EmploymentType.fromCanonical(row.optionalText("employmentType")),
            employmentTypeTransitionFrom: row.optionalText("employmentTypeTransitionFrom").map { EmploymentType.fromCanonical($0) },
            employmentTypeEffectiveAt: row.date("employmentTypeEffectiveAtMs"),
            annualLeaveEnabled: row.bool("annualLeaveEnabled", default: true),
            annualLeaveDaysPerYear: row.number("annualLeaveDaysPerYear") ?? AnnualLeavePolicy.defaultDaysPerYear,
            annualLeaveYearStartMonth: row.number("annualLeaveYearStartMonth").map { Int($0) } ?? AnnualLeavePolicy.defaultStartMonth,
            annualLeaveYearEndMonth: row.number("annualLeaveYearEndMonth").map { Int($0) } ?? AnnualLeavePolicy.defaultEndMonth,
            annualLeaveCarriesOver: row.bool("annualLeaveCarriesOver"),
            annualLeaveYearAllowance: row.number("annualLeaveYearAllowance"),
            annualLeaveYearAllowanceKey: row.optionalText("annualLeaveYearAllowanceKey"),
            timesheetsEnabled: row.bool("timesheetsEnabled"),
            vatNumber: storedText("vatNumber"),
            utrNumber: storedText("utrNumber")
        )
        parsed.documentName = data["name"] as? String ?? ""
        parsed.documentDisplayName = data["displayName"] as? String ?? ""
        parsed.formerUserIds = row.strings("formerUserIds")
        parsed.documentUpdatedAt = row.date("updatedAtMs")
        parsed.status = row.optionalText("status")
        parsed.payBasis = row.optionalText("payBasis")
        parsed.employmentStartDate = row.optionalText("employmentStartDayKey")
        parsed.profilePhotoUpdatedAt = row.date("profilePhotoUpdatedAtMs")
        parsed.operativeModeStored = row.bool("operativeModeStored")
        // RULEBOOK 1.23.1 §11 (`CanonicalBusinessEngine.userMissingLevel`): the level fields exactly as stored.
        parsed.storedLevelFlags = RulebookRosterLists.storedLevelFlags(data)
        parsed.storedRoleText = (data["role"] as? String).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        parsed.annualLeaveDefaultsPending = row.bool("annualLeaveDefaultsPending")
        parsed.annualLeaveStoredKeys = row.map("annualLeaveStored").filter { !($0.value is NSNull) }.map(\.key).sorted()
        // RULEBOOK 1.30.0 §26 (web `homeOrganizationId`): the organisation the users document stores, before any
        // reader fills `organizationId` with the open organisation. The price work approver check reads this.
        parsed.storedOrganizationId = organizationIdFromFirestore(data["organizationId"])
        parsed.accountNamesNoCompany = parsed.storedOrganizationId == nil
        // RULEBOOK 1.34.0 §11: a ghost operative (`email: ''`, no login) and a converted row's kept-aside email.
        // RULEBOOK 1.34.0 review fix: `isGhostUser` is the stored Bool `true` only (as the rules), never 1 / "true".
        parsed.isGhost = row.bool("ghost") && Self.storedGhostFlag(data["ghost"])
        parsed.inviteEmailHint = row.optionalText("inviteEmailHint")
        return parsed
    }

    /// Server read of one user document.
    /// `confirmedMissing` is only a successful server snapshot that does not exist.
    /// Permission-denied is not proof the document is still there — the roster drops that row.
    /// A timeout or an offline failure is `unconfirmed`, and that row stays.
    func probeOrganizationUser(userId: String, organizationId: String) async -> OrganizationUserProbe {
        // `organizationId` is the roster being shown. It is not used to delete someone whose
        // user document points at another company: that field is the company they last opened.
        // A denied read does not clear `organizationId` on a document this phone can still read.
        _ = organizationId
        let trimmedId = userId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedId.isEmpty else { return .unconfirmed }
        do {
            let doc = try await Self.readDocumentFromServer(
                db.collection("users").document(trimmedId),
                timeoutSeconds: 4
            )
            guard doc.exists, let data = doc.data() else { return .confirmedMissing }
            return .present(Self.parseAppUserDocument(userId: trimmedId, data: data))
        } catch {
            let nsError = error as NSError
            if LaunchStartupPolicy.isPermissionDenied(
                domain: nsError.domain,
                code: nsError.code,
                description: nsError.localizedDescription
            ) {
                return .permissionDenied
            }
            return .unconfirmed
        }
    }

    /// This company's own list of its people and who made it, read now (web `companyListNow`). Nil when it cannot be read.
    func companyMemberListNow(organizationId: String) async -> (members: [String: String], creatorUserId: String)? {
        guard let doc = try? await Self.readDocumentFromServer(
            db.collection("organizations").document(organizationId), timeoutSeconds: 4
        ), let data = doc.data() else { return nil }
        let members = (data["members"] as? [String: Any] ?? [:]).compactMapValues { $0 as? String }
        return (members, (data["creatorUserId"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Writes only `isSuperAdmin`. A full `saveUser` from a roster refresh rewrote role flags and could hide that person.
    func clearMistakenSuperAdminFlag(userId: String) async throws {
        let trimmed = userId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        try await db.collection("users").document(trimmed).updateData([
            "isSuperAdmin": false,
            "updatedAt": Timestamp(date: Date())
        ])
    }

    /// Equality on `users.organizationId` misses documents stored as a reference, a path, or a different UUID casing.
    /// Those still belong to the org. This does not scan the whole `users` collection.
    private func userDocuments(whereOrganizationIdEquals value: Any, required: Bool) async throws -> [QueryDocumentSnapshot] {
        let query = db.collection("users").whereField("organizationId", isEqualTo: value)
        do {
            return try await query.getDocuments(source: .server).documents
        } catch {
            let denied = isFirestorePermissionDenied(error)
            if !LaunchStartupPolicy.shouldRetryOrganizationUserQuery(permissionDenied: denied) {
                if required { throw error }
                return []
            }
            if required {
                return try await query.getDocuments().documents
            }
            return (try? await query.getDocuments().documents) ?? []
        }
    }

    private struct OrgMemberIndex {
        /// Keys of `organizations/{orgId}.members`. Only these may receive an `organizationId` patch.
        var memberIds = Set<String>()
        /// Member keys plus `userEmails.userId`.
        var indexedUserIds = Set<String>()
        /// `userEmails/{email}` document id → `userId`.
        var userIdByEmail: [String: String] = [:]
        /// False only when both the server read and the cache read of `userEmails` failed.
        var emailClaimsLoaded = false
        /// `organizations/{orgId}.creatorUserId`. The creator belongs to the organisation they made.
        var creatorUserId: String?
        /// `members.{uid}` role values, by member id (RULEBOOK 1.11.0 `organizationLevelFor`).
        var memberRoles: [String: String] = [:]
    }

    private func loadOrgMemberIndex(organizationId: String) async -> OrgMemberIndex {
        var index = OrgMemberIndex()
        let orgRef = db.collection("organizations").document(organizationId)
        let orgSnap: DocumentSnapshot?
        do {
            orgSnap = try await orgRef.getDocument(source: .server)
        } catch {
            orgSnap = try? await orgRef.getDocument(source: .cache)
        }
        if let members = orgSnap?.data()?["members"] as? [String: Any] {
            for (userId, _) in members {
                let trimmed = userId.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                index.memberIds.insert(trimmed)
                index.indexedUserIds.insert(trimmed)
            }
            for (userId, role) in members {
                if let role = role as? String { index.memberRoles[userId.trimmingCharacters(in: .whitespacesAndNewlines)] = role }
            }
        }
        if let creator = (orgSnap?.data()?["creatorUserId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !creator.isEmpty {
            index.creatorUserId = creator
            index.indexedUserIds.insert(creator)
        }
        let emailQuery = orgRef.collection("userEmails")
        let emailSnap: QuerySnapshot?
        if let server = try? await emailQuery.getDocuments(source: .server) {
            emailSnap = server
        } else {
            emailSnap = try? await emailQuery.getDocuments()
        }
        if let emailSnap {
            index.emailClaimsLoaded = true
            for doc in emailSnap.documents {
                guard let userId = Self.firestoreLinkedUserId(doc.data()["userId"]) else { continue }
                index.indexedUserIds.insert(userId)
                let emailKey = doc.documentID.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
                if !emailKey.isEmpty {
                    index.userIdByEmail[emailKey] = userId
                }
            }
        }
        return index
    }

    /// `userId`, `userID`, `uid`, `linkedUserId`, or a `users/{id}` reference / path.
    private static func firestoreLinkedUserId(_ value: Any?) -> String? {
        if let ref = value as? DocumentReference {
            let id = ref.documentID.trimmingCharacters(in: .whitespacesAndNewlines)
            return id.isEmpty ? nil : id
        }
        if let s = value as? String {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty { return nil }
            if t.contains("/") {
                let last = String(t.split(separator: "/").last ?? Substring(t))
                return last.isEmpty ? nil : last
            }
            return t
        }
        return nil
    }

    private struct StaffDirectoryLink {
        /// `userId` / `uid` / `linkedUserId` on the catalogue row. Not the catalogue document id.
        var candidateIds: [String]
        var documentId: String
        var email: String
        var rawEmail: String
        var fromManagers: Bool
        /// The entry as `CompanyStaffHere` holds it.
        var entry: [String: Any]
    }

    /// Operative and manager documents are indexes. They are not user rows.
    private func loadStaffDirectoryLinks(organizationId: String) async -> [StaffDirectoryLink] {
        var links: [StaffDirectoryLink] = []
        for name in ["operatives", "managers"] {
            let fromManagers = name == "managers"
            let ref = db.collection("organizations").document(organizationId).collection(name)
            let snap: QuerySnapshot?
            if let server = try? await ref.getDocuments(source: .server) {
                snap = server
            } else {
                snap = try? await ref.getDocuments()
            }
            guard let snap else { continue }
            for doc in snap.documents {
                let data = doc.data()
                var ids: [String] = []
                for key in ["userId", "userID", "uid", "linkedUserId"] {
                    if let linked = Self.firestoreLinkedUserId(data[key]), !ids.contains(linked) {
                        ids.append(linked)
                    }
                }
                let docId = doc.documentID.trimmingCharacters(in: .whitespacesAndNewlines)
                let rawEmail = ((data["email"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let email = rawEmail.lowercased()
                links.append(StaffDirectoryLink(
                    candidateIds: ids,
                    documentId: docId,
                    email: email,
                    rawEmail: rawEmail,
                    fromManagers: fromManagers,
                    entry: ["collection": name, "id": doc.documentID, "data": CompanyStaffHere.identity(data)]
                ))
            }
        }
        return links
    }

    /// The open company's own Operatives and Managers entries and email claims as the server has them now, with `users` as the
    /// list of people holds them. Throws when one cannot be read.
    func companyStaffNow(organizationId: String, users: [[String: Any]]) async throws -> CompanyStaffHere {
        let organization = db.collection("organizations").document(organizationId)
        func read(_ name: String) async throws -> [QueryDocumentSnapshot] {
            try await Self.readCollectionFromServer(organization.collection(name), timeoutSeconds: 8).documents
        }
        var staff = CompanyStaffHere(users: users)
        for name in ["operatives", "managers"] {
            let entries = try await read(name)
            staff.rows += entries.map { ["collection": name, "id": $0.documentID, "data": Self.firestoreJSON($0.data())] }
        }
        var claims: [String: String] = [:]
        for doc in try await read("userEmails") {
            let email = doc.documentID.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            if let userId = Self.firestoreLinkedUserId(doc.data()["userId"]), !email.isEmpty { claims[email] = userId }
        }
        staff.emailClaims = claims
        return staff
    }

    private enum LinkedUserLookup {
        case missing
        case usable([String: Any])
    }

    /// `missing` is a snapshot that is not there, or a permission-denied read.
    /// Denial does not fall through to a cached copy and re-insert the row.
    /// A user document whose organizationId is another company is still usable when the read succeeds:
    /// that field is the company they last opened, and this organisation can also list them.
    private func lookupLinkedUser(userId: String, organizationId: String) async -> LinkedUserLookup {
        let trimmed = userId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .missing }
        _ = organizationId
        let ref = db.collection("users").document(trimmed)
        do {
            let server = try await ref.getDocument(source: .server)
            guard server.exists, let data = server.data() else { return .missing }
            return .usable(data)
        } catch {
            let nsError = error as NSError
            if LaunchStartupPolicy.isPermissionDenied(
                domain: nsError.domain,
                code: nsError.code,
                description: nsError.localizedDescription
            ) || LaunchStartupPolicy.isNotFound(domain: nsError.domain, code: nsError.code) {
                return .missing
            }
            if let cache = try? await ref.getDocument(source: .cache), cache.exists, let data = cache.data() {
                return .usable(data)
            }
            return .missing
        }
    }

    private func userIdFromUserEmailsDocument(organizationId: String, email: String) async -> String? {
        let trimmed = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let key = "\(normalizedOrganizationId(organizationId))|\(trimmed.lowercased())"
        if userEmailClaimMisses.contains(key) { return nil }
        let ref = db.collection("organizations").document(organizationId).collection("userEmails").document(trimmed)
        let outcome: LaunchStartupPolicy.UserEmailsPointRead
        do {
            let server = try await ref.getDocument(source: .server)
            outcome = LaunchStartupPolicy.classifyUserEmailsPointRead(
                exists: server.exists,
                userId: Self.firestoreLinkedUserId(server.data()?["userId"]),
                errorDomain: nil,
                errorCode: nil
            )
        } catch {
            let nsError = error as NSError
            outcome = LaunchStartupPolicy.classifyUserEmailsPointRead(
                exists: nil,
                userId: nil,
                errorDomain: nsError.domain,
                errorCode: nsError.code
            )
        }
        switch outcome {
        case .linked(let userId):
            return userId
        case .notFound:
            userEmailClaimMisses.insert(key)
            print("🔥🔥🔥 DEBUG: userEmails document missing — not a startup error")
            return nil
        case .failed:
            // A failed claims read stays failed. It does not hide live pending invites.
            return nil
        }
    }

    /// Email match inside one company. An empty organisation id does not list every user.
    private func userDocuments(whereEmailEquals email: String, organizationId: String) async -> [QueryDocumentSnapshot] {
        let trimmed = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let orgId = normalizedOrganizationId(organizationId)
        guard !trimmed.isEmpty, !orgId.isEmpty else { return [] }
        let query = db.collection("users")
            .whereField("email", isEqualTo: trimmed)
            .whereField("organizationId", isEqualTo: orgId)
            .limit(to: 5)
        if let docs = try? await query.getDocuments(source: .server).documents {
            return docs
        }
        return (try? await query.getDocuments().documents) ?? []
    }


    /// Live `users where organizationId == orgId`, the query `getOrganizationUsers` starts from (RULEBOOK §1:
    /// the Manage Users roster is live). `onChange` gets the parsed added / modified documents and the ids that
    /// left the query. Nil when the organisation id is blank.
    func observeOrganizationUsers(
        organizationId: String,
        onChange: @escaping @MainActor (_ changed: [AppUser], _ removedIds: [String]) -> Void,
        onError: @escaping @MainActor (Error) -> Void
    ) -> ListenerRegistration? {
        let orgId = normalizedOrganizationId(organizationId)
        guard !orgId.isEmpty else { return nil }
        // Metadata changes on only so a server confirmation of the cached roster is recorded
        // (`LiveListenerClock`, the stale-cache watchdog); a snapshot with no document change stops there.
        return db.collection("users")
            .whereField("organizationId", isEqualTo: orgId)
            .addSnapshotListener(includeMetadataChanges: true) { snapshot, error in
                if let error {
                    Task { @MainActor in onError(error) }
                    return
                }
                guard let snapshot else { return }
                if !snapshot.metadata.isFromCache {
                    LiveListenerClock.shared.markServerSnapshot(key: "users", organizationId: orgId)
                }
                guard !snapshot.documentChanges.isEmpty else { return }
                var changed: [AppUser] = []
                var removed: [String] = []
                for change in snapshot.documentChanges {
                    switch change.type {
                    case .added, .modified:
                        var user = Self.parseAppUserDocument(
                            userId: change.document.documentID,
                            data: change.document.data()
                        )
                        if user.organizationId.isEmpty { user.organizationId = orgId }
                        changed.append(user)
                    case .removed:
                        removed.append(change.document.documentID)
                    @unknown default:
                        break
                    }
                }
                guard !changed.isEmpty || !removed.isEmpty else { return }
                Task { @MainActor in onChange(changed, removed) }
            }
    }

    /// The organisation's people. `signedInUserId` is the account using this phone: when the members map, their
    /// own `orgMemberships/{orgId}` document or `creatorUserId` says they belong, their `users` document is read
    /// whatever `organizationId` it holds (the company they last opened), so they are never missing from their own
    /// roster or from line-manager pickers.
    func getOrganizationUsers(organizationId: String, signedInUserId: String? = nil) async throws -> OrganizationUserRoster {
        let orgId = normalizedOrganizationId(organizationId)
        print("🔥🔥🔥 DEBUG: getOrganizationUsers called with organizationId: \(orgId)")
        guard !orgId.isEmpty else { return OrganizationUserRoster(users: [], claimedEmails: nil) }

        struct CollectedUserDocument {
            var data: [String: Any]
            /// True when an organisation-id query already selected this document.
            /// The parser must not then drop it because `organizationId` was stored in a shape it cannot read.
            var matchedOrganizationQuery: Bool
        }

        var documentsById: [String: CollectedUserDocument] = [:]
        func absorb(_ documents: [QueryDocumentSnapshot], matchedOrganizationQuery: Bool) {
            for doc in documents {
                if var existing = documentsById[doc.documentID] {
                    if matchedOrganizationQuery { existing.matchedOrganizationQuery = true }
                    documentsById[doc.documentID] = existing
                } else {
                    documentsById[doc.documentID] = CollectedUserDocument(
                        data: doc.data(),
                        matchedOrganizationQuery: matchedOrganizationQuery
                    )
                }
            }
        }

        absorb(try await userDocuments(whereOrganizationIdEquals: orgId, required: true), matchedOrganizationQuery: true)
        // The exact organisation id succeeded. Lowercase, `organizations/{id}`, and a document
        // reference are different rules queries and are not issued.

        let memberIndex = await loadOrgMemberIndex(organizationId: orgId)
        let staffLinks = await loadStaffDirectoryLinks(organizationId: orgId)
        var explicitLinkUserIds = Set<String>()
        var directoryDocumentIds = Set<String>()
        for link in staffLinks {
            explicitLinkUserIds.formUnion(link.candidateIds)
            if !link.documentId.isEmpty {
                directoryDocumentIds.insert(link.documentId)
            }
        }
        var anchorIds = Set<String>()
        if let creator = memberIndex.creatorUserId { anchorIds.insert(creator) }
        let signedIn = signedInUserId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !signedIn.isEmpty {
            if memberIndex.memberIds.contains(signedIn) || memberIndex.creatorUserId == signedIn {
                anchorIds.insert(signedIn)
            } else if await signedInMembershipExists(userId: signedIn, organizationId: orgId) {
                anchorIds.insert(signedIn)
            }
        }
        let pointIds = LaunchStartupPolicy.pointReadUserIds(
            alreadyLoaded: Set(documentsById.keys),
            memberUserIds: memberIndex.memberIds,
            claimUserIds: Set(memberIndex.userIdByEmail.values),
            explicitLinkUserIds: explicitLinkUserIds,
            directoryDocumentIds: directoryDocumentIds,
            anchorUserIds: anchorIds
        )
        var fetched = 0
        for userId in pointIds {
            fetched += 1
            if fetched % 20 == 0 {
                await Task.yield()
            }
            switch await lookupLinkedUser(userId: userId, organizationId: orgId) {
            case .usable(let data):
                documentsById[userId] = CollectedUserDocument(data: data, matchedOrganizationQuery: false)
            case .missing:
                break
            }
        }

        var staffResolvedUserIds = Set<String>()
        for link in staffLinks {
            if let matchedId = link.candidateIds.first(where: { documentsById[$0] != nil }) {
                staffResolvedUserIds.insert(matchedId)
                continue
            }
            guard !link.email.isEmpty else { continue }
            var resolvedIds: [String] = []
            var emailIndexUserId = memberIndex.userIdByEmail[link.email]
            if emailIndexUserId == nil {
                emailIndexUserId = await userIdFromUserEmailsDocument(organizationId: orgId, email: link.email)
            }
            if let mappedId = emailIndexUserId {
                if documentsById[mappedId] == nil {
                    switch await lookupLinkedUser(userId: mappedId, organizationId: orgId) {
                    case .usable(let data):
                        documentsById[mappedId] = CollectedUserDocument(data: data, matchedOrganizationQuery: false)
                    case .missing:
                        break
                    }
                }
                if documentsById[mappedId] != nil {
                    resolvedIds.append(mappedId)
                }
            }
            if resolvedIds.isEmpty {
                var emailDocs = await userDocuments(whereEmailEquals: link.email, organizationId: orgId)
                if !link.rawEmail.isEmpty, link.rawEmail != link.email {
                    emailDocs.append(contentsOf: await userDocuments(whereEmailEquals: link.rawEmail, organizationId: orgId))
                }
                absorb(emailDocs, matchedOrganizationQuery: false)
                resolvedIds = Array(Set(emailDocs.map(\.documentID).filter { documentsById[$0] != nil }))
            }
            staffResolvedUserIds.formUnion(resolvedIds)
        }

        print("🔥🔥🔥 DEBUG: Found \(documentsById.count) user documents for organisation \(orgId)")

        var users: [AppUser] = []
        // Nobody of this company costs a read here: only whose own company is another one.
        let memberships = await membershipsHere(
            of: documentsById.filter { row in
                !row.value.matchedOrganizationQuery && CanonicalBusinessEngine.ownCompanyIsAnother(
                    organizationId: orgId, homeOrganizationId: organizationIdFromFirestore(row.value.data["organizationId"])
                )
            }.map(\.key),
            organizationId: orgId
        )
        let staff = CompanyStaffHere(
            rows: staffLinks.map(\.entry),
            users: documentsById.filter(\.value.matchedOrganizationQuery).map { ["id": $0.key, "data": CompanyStaffHere.identity($0.value.data)] },
            emailClaims: memberIndex.emailClaimsLoaded ? memberIndex.userIdByEmail : nil
        )

        for (userId, collected) in documentsById {
            let data = collected.data
            let email = data["email"] as? String ?? ""
            let storedOrganizationId = organizationIdFromFirestore(data["organizationId"])
            let docOrganizationId = storedOrganizationId ?? ""
            let queryAlreadyMatched = collected.matchedOrganizationQuery
            let fieldMissing = storedOrganizationId == nil && !queryAlreadyMatched
            let belongsByField = organizationIdsMatch(docOrganizationId, orgId)
            // members, userEmails, operatives, and managers are this company's list.
            // organizationId on the user document is only the company they last opened.
            let linkedToThisOrganisation = memberIndex.indexedUserIds.contains(userId)
                || staffResolvedUserIds.contains(userId)
                || anchorIds.contains(userId)

            print("🔥🔥🔥 DEBUG: Processing user - DocumentID: \(userId), Email: \(email), DocOrgId: \(docOrganizationId), RequestedOrgId: \(orgId)")

            guard belongsByField || fieldMissing || queryAlreadyMatched || linkedToThisOrganisation else {
                print("🔥🔥🔥 DEBUG: Skipping user \(email) - not linked to this organisation")
                continue
            }

            var user = Self.parseAppUserDocument(userId: userId, data: data)
            if fieldMissing {
                user.organizationId = orgId
            }
            // RULEBOOK 1.11.0 §11 `organizationLevelFor`: a profile whose `organizationId` is another company is shown
            // at its level and with its switches here (membership, else `members` role; the creator is super admin) —
            // never with that company's. The document is not rewritten from this. 1.191.0 (point 97): an account that names
            // no company has the level of this company's list too: this company's list is where it is changed.
            if fieldMissing,
               memberIndex.memberRoles[userId] != nil || memberIndex.creatorUserId == userId,
               let level = CanonicalBusinessEngine.organizationLevelFor(
                   organizationId: orgId,
                   userId: userId,
                   user: ["organizationId": docOrganizationId],
                   membership: nil,
                   membersRole: memberIndex.memberRoles[userId],
                   creatorUserId: memberIndex.creatorUserId
               ),
               level.source != "users" {
                user = user.atOrganizationLevel(level)
            } else if !queryAlreadyMatched {
                user = user.asOpenCompanyHasThem(
                    organizationId: orgId,
                    homeOrganizationId: storedOrganizationId,
                    membership: memberships[userId],
                    membersRole: memberIndex.memberRoles[userId],
                    creatorUserId: memberIndex.creatorUserId,
                    staffRows: memberships[userId] == nil ? staffRowsHere(of: user, organizationId: orgId, staff: staff) : []
                )
            }

            users.append(user)
            print("🔥🔥🔥 DEBUG: Added user to list: \(user.email) (\(user.firstName) \(user.surname)) role=\(user.role.rawValue) admin=\(user.appearsOnAdminsList) manager=\(user.appearsOnManagersList) operative=\(user.appearsOnOperativesList) passwordSet=\(user.passwordSet) active=\(user.isActive)")
        }

        // Same email, two documents: one person. `rosterPeople` decides which document is kept
        // (admin, signed in, newer, active, rank, lower id) and lists the folded ids, as web does.
        let (uniqueUsers, userIdAliases) = Self.foldRosterBySameEmail(users)

        print("🔥🔥🔥 DEBUG: Returning \(uniqueUsers.count) unique users")
        let claimedEmails: Set<String>? = memberIndex.emailClaimsLoaded ? Set(memberIndex.userIdByEmail.keys) : nil
        let anchoredUserIds = memberIndex.memberIds.union(anchorIds).filter { documentsById[$0] != nil }
        return OrganizationUserRoster(
            users: uniqueUsers,
            claimedEmails: claimedEmails,
            userIdAliases: userIdAliases,
            anchoredUserIds: Set(anchoredUserIds),
            documents: users,
            memberships: memberships,
            staff: staff
        )
    }

    /// The open company's own entries for somebody whose own company is another one (`ownStaffRows`); none for everybody else.
    private func staffRowsHere(of user: AppUser, organizationId: String, staff: CompanyStaffHere) -> [[String: Any]] {
        guard CanonicalBusinessEngine.ownCompanyIsAnother(organizationId: organizationId, homeOrganizationId: user.storedOrganizationId) else { return [] }
        return CanonicalBusinessEngine.ownStaffRows(
            organizationId: organizationId, user: LinkedRosterRowContext.profileDocument(user), staff: staff
        ).compactMap { $0["data"] as? [String: Any] }
    }

    /// Hears one membership of the open company (web `watchMembershipHere`). Refused: nothing more is heard.
    func observeMembershipHere(
        userId: String,
        organizationId: String,
        onChange: @escaping @MainActor ([String: Any]) -> Void
    ) -> ListenerRegistration {
        db.collection("users").document(userId).collection("orgMemberships").document(normalizedOrganizationId(organizationId))
            .addSnapshotListener { snapshot, _ in
                guard let snapshot, snapshot.exists || !snapshot.metadata.isFromCache else { return }
                let data = snapshot.data() ?? [:]
                Task { @MainActor in onChange(data) }
            }
    }

    /// The memberships of the open company of these people (`users/{uid}/orgMemberships/{orgId}`), as they are stored. One
    /// that does not exist, or that this person may not read (only admins may read somebody else's), is left out.
    private func membershipsHere(of userIds: [String], organizationId: String) async -> [String: [String: Any]] {
        guard !userIds.isEmpty else { return [:] }
        let snapshots = await withTaskGroup(of: (String, DocumentSnapshot?).self) { group -> [(String, DocumentSnapshot?)] in
            for userId in userIds {
                let ref = db.collection("users").document(userId).collection("orgMemberships").document(organizationId)
                group.addTask { (userId, await Self.membershipSnapshot(ref)) }
            }
            var found: [(String, DocumentSnapshot?)] = []
            for await row in group { found.append(row) }
            return found
        }
        var memberships: [String: [String: Any]] = [:]
        for (userId, snapshot) in snapshots {
            if let data = snapshot?.data() { memberships[userId] = data }
        }
        return memberships
    }

    /// The switches somebody's membership of this company holds, read from the server now: empty when it holds none or they
    /// have no membership, nil when it cannot be read.
    func membershipSwitchesNow(userId: String, organizationId: String) async -> [String: Bool]? {
        let ref = db.collection("users").document(userId).collection("orgMemberships").document(normalizedOrganizationId(organizationId))
        guard let snapshot = try? await Self.readDocumentFromServer(ref, timeoutSeconds: 4) else { return nil }
        return OrgMembershipSwitches.held(snapshot.data())
    }

    private nonisolated static func membershipSnapshot(_ ref: DocumentReference) async -> DocumentSnapshot? {
        do {
            return try await readDocumentFromServer(ref, timeoutSeconds: 4)
        } catch {
            if let copy = try? await ref.getDocument(source: .cache) { return copy }
            // As `getDocumentWithServerTimeoutAndCacheFallback`: a slow answer is still waited for.
            return error is ServerReadTimeoutError ? try? await ref.getDocument(source: .server) : nil
        }
    }

    /// Somebody's own document, read by itself, as the open company has them (`asOpenCompanyHasThem`). `staff` is what the
    /// list of people read of this company's own entries.
    func asOpenCompanyHasThem(_ user: AppUser, organizationId: String, staff: CompanyStaffHere) async -> AppUser {
        let orgId = normalizedOrganizationId(organizationId)
        guard CanonicalBusinessEngine.ownCompanyIsAnother(organizationId: orgId, homeOrganizationId: user.storedOrganizationId) else { return user }
        let memberships = await membershipsHere(of: [user.id], organizationId: orgId)
        let list = await companyMemberListNow(organizationId: orgId)
        return user.asOpenCompanyHasThem(
            organizationId: orgId,
            homeOrganizationId: user.storedOrganizationId,
            membership: memberships[user.id],
            membersRole: list?.members[user.id],
            creatorUserId: list?.creatorUserId,
            staffRows: memberships[user.id] == nil ? staffRowsHere(of: user, organizationId: orgId, staff: staff) : []
        )
    }

    /// The signed-in account's own `users/{uid}/orgMemberships/{orgId}` exists (readable by its owner).
    private func signedInMembershipExists(userId: String, organizationId: String) async -> Bool {
        let ref = db.collection("users").document(userId).collection("orgMemberships").document(organizationId)
        if let server = try? await ref.getDocument(source: .server) { return server.exists }
        if let cached = try? await ref.getDocument(source: .cache) { return cached.exists }
        return false
    }

    /// `rosterPeople` over the parsed documents (`rosterPeopleFold`). Falls back to `collapsedRosterUser` when the
    /// script did not answer, so the roster is never empty for that reason.
    static func foldRosterBySameEmail(_ users: [AppUser]) -> (users: [AppUser], aliases: [String: String]) {
        if let folded = rosterPeopleFold(users) { return folded }
        var byKey: [String: AppUser] = [:]
        var order: [String] = []
        for user in users {
            let emailKey = user.email.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            let key = emailKey.isEmpty ? "id:\(user.id)" : emailKey
            if let existing = byKey[key] {
                byKey[key] = collapsedRosterUser(existing, user)
            } else {
                byKey[key] = user
                order.append(key)
            }
        }
        let kept = order.compactMap { byKey[$0] }
        var aliases: [String: String] = [:]
        for person in kept {
            for folded in person.sameEmailUserIds { aliases[folded] = person.id }
        }
        return (kept, aliases)
    }

    /// `rosterPeople` over the given accounts: the one kept for each email, with the other accounts' ids on it. Swift
    /// only carries the other document's readable trade onto the kept one. Nil when the script did not answer.
    static func rosterPeopleFold(_ users: [AppUser]) -> (users: [AppUser], aliases: [String: String])? {
        let documents: [[String: Any]] = users.map { user in
            [
                "id": user.id,
                "email": user.email,
                "passwordSet": user.passwordSet,
                "isActive": user.isActive,
                "firstName": user.firstName,
                "surname": user.surname,
                "admin": user.isSuperAdmin || user.permissions.adminAccess || user.role == .admin,
                "listed": user.appearsOnAdminsList || user.appearsOnManagersList || user.appearsOnOperativesList,
                "updatedAtMs": user.documentUpdatedAt.map { ($0.timeIntervalSince1970 * 1000).rounded() } ?? NSNull(),
                "formerUserIds": user.formerUserIds,
                "sameEmailUserIds": user.sameEmailUserIds
            ]
        }
        guard let result = CanonicalBusinessEngine.rosterPeople(documents) else { return nil }
        var byId: [String: AppUser] = [:]
        for user in users where byId[user.id] == nil { byId[user.id] = user }
        var kept: [AppUser] = []
        for row in result.people {
            guard let id = row["id"] as? String, var person = byId[id] else { continue }
            person.sameEmailUserIds = row["sameEmailUserIds"] as? [String] ?? person.sameEmailUserIds
            person.formerUserIds = row["formerUserIds"] as? [String] ?? person.formerUserIds
            for folded in person.sameEmailUserIds {
                guard let other = byId[folded] else { continue }
                if StaffEmailIdentity.reportTrade(for: person) == "General",
                   StaffEmailIdentity.reportTrade(for: other) != "General" {
                    person.tradeTypePreset = other.tradeTypePreset
                    person.tradeTypeCustom = other.tradeTypeCustom
                }
            }
            kept.append(person)
        }
        return (kept, result.userIdAliases)
    }

    /// One email stays one roster row. The signed-in account stays the id. A readable
    /// trade on the other document is kept, so the weekly report does not fall back to General.
    static func collapsedRosterUser(_ existing: AppUser, _ incoming: AppUser) -> AppUser {
        let incomingWins = rosterDocumentRank(incoming) > rosterDocumentRank(existing)
        var chosen = incomingWins ? incoming : existing
        let other = incomingWins ? existing : incoming
        var aliases = Set(chosen.sameEmailUserIds)
        aliases.formUnion(other.sameEmailUserIds)
        aliases.insert(other.id)
        aliases.remove(chosen.id)
        chosen.sameEmailUserIds = aliases.sorted()
        chosen.formerUserIds = Array(Set(chosen.formerUserIds).union(other.formerUserIds)).sorted()
        let chosenTrade = StaffEmailIdentity.reportTrade(for: chosen)
        let otherTrade = StaffEmailIdentity.reportTrade(for: other)
        if chosenTrade == "General", otherTrade != "General" {
            chosen.tradeTypePreset = other.tradeTypePreset
            chosen.tradeTypeCustom = other.tradeTypeCustom
        }
        return chosen
    }

    /// Higher wins when two documents share an email. A classified, named, signed-in account beats a stub.
    private static func rosterDocumentRank(_ user: AppUser) -> Int {
        var rank = 0
        if user.passwordSet { rank += 4 }
        if user.appearsOnManagersList || user.appearsOnOperativesList || user.appearsOnAdminsList { rank += 2 }
        if !user.firstName.isEmpty || !user.surname.isEmpty { rank += 1 }
        if user.isActive { rank += 1 }
        return rank
    }
    
    /// Admin: update company-wide warning detection settings (`organizations/{orgId}.warningDetection`).
    /// `opened`, here and in the settings saves below: what the page showed before anything was changed on it (RULEBOOK
    /// 1.190.0 §1, `settingsWithMyChanges`); nil saves the settings given as they are.
    func updateOrganizationWarningDetectionSettings(
        _ settings: OrgWarningDetectionSettings,
        opened: OrgWarningDetectionSettings? = nil
    ) async throws {
        guard let orgId = currentOrganization?.firestoreDocumentId else {
            throw NSError(
                domain: "FirebaseBackend",
                code: 0,
                userInfo: [NSLocalizedDescriptionKey: "No organization loaded"]
            )
        }
        var saved = settings
        try await saveOrganizationFields(organizationId: orgId) { data in
            guard let merged = CanonicalBusinessEngine.settingsWithMyChanges(
                opened: opened,
                stored: Self.organizationSettingsFromOrgDocument(data).warningDetection,
                draft: settings,
                sets: ["excludedUserIdsFromUnbookedWarnings"]
            ) else { throw Self.settingsNotWorkedOutError }
            saved = merged
            // Top-level map only. Nested settings.warningDetection is not the live document.
            var payload: [String: Any] = [:]
            for (key, value) in Self.warningDetectionFirestoreMap(merged) {
                payload["warningDetection.\(key)"] = value
            }
            return payload
        }
        guard var org = currentOrganization, organizationIdsMatch(org.firestoreDocumentId, orgId) else { return }
        org.settings.warningDetection = saved
        org.updatedAt = Date()
        currentOrganization = org
        storeOrganizationLocally(org)
    }

    /// The server always wins (§4): the detection settings read from the document replace the in-memory
    /// copy, even when they equal the factory defaults. `current` is kept only for the call signature.
    static func detectionForWarningScan(
        current: OrgWarningDetectionSettings,
        loaded: OrgWarningDetectionSettings
    ) -> OrgWarningDetectionSettings {
        _ = current
        return loaded
    }

    /// Re-reads the organisation document. Payment runs and warning detection always come from this live read.
    @discardableResult
    func refreshWarningDetectionFromServer() async -> Bool {
        guard let orgId = currentOrganization?.firestoreDocumentId else { return false }
        let snapshot: DocumentSnapshot
        let readToken = warningOrganizationRead.start(organizationId: orgId, at: Date())
        do {
            // 1.33.1: bounded (`WarningsFirstOpenPolicy`): an unanswered read held the first Warnings scan.
            snapshot = try await Self.boundedServerRead(
                db.collection("organizations").document(orgId),
                timeoutSeconds: WarningsFirstOpenPolicy.organizationReadSeconds
            )
            warningOrganizationRead.finish(
                token: readToken,
                currentOrganizationId: currentOrganization?.firestoreDocumentId,
                error: nil
            )
        } catch {
            print("🔥🔥🔥 DEBUG: warningDetection server read failed: \(error.localizedDescription)")
            // Only no answer counts (`WarningOrganizationReadState.meansNoAnswer`); a cancelled scan says nothing.
            warningOrganizationRead.finish(
                token: readToken,
                currentOrganizationId: currentOrganization?.firestoreDocumentId,
                error: Task.isCancelled ? CancellationError() : error
            )
            // The live organisation listener keeps these settings current once it has delivered them.
            return WarningsFirstOpenPolicy.settingsUsable(
                serverReadAnswered: false,
                listenerLoadedThisOrganization: organizationIdsMatch(warningSettingsLoadedOrganizationId, orgId)
            )
        }
        guard let data = snapshot.data(), var org = currentOrganization,
              organizationIdsMatch(org.firestoreDocumentId, orgId) else { return false }
        let loaded = Self.organizationSettingsFromOrgDocument(data)
        org.settings.invoicing = loaded.invoicing
        org.settings.warningDetection = Self.detectionForWarningScan(
            current: org.settings.warningDetection,
            loaded: loaded.warningDetection
        )
        currentOrganization = org
        storeOrganizationLocally(org)
        warningSettingsLoadedOrganizationId = orgId
        print("🔥🔥🔥 DEBUG: warning scan org refreshed mode=\(org.settings.warningDetection.clashLookaheadMode.rawValue) runs=\(org.settings.invoicing.paymentRunDateRanges.map { "\($0.startDay)-\($0.endDay)" }.joined(separator: ","))")
        return true
    }

    /// Date-aware payroll policy for bookings / timesheets on `day`.
    func payrollPolicy(for day: Date) -> OrgPayrollTimePolicy {
        PayrollTimePolicyCatalog.policy(for: day, organization: currentOrganization)
    }

    /// RULEBOOK 1.19.0 §4.3 (two admins): the working-hours document the screen loaded — the base of
    /// `payrollTimePolicySaveConflict`. `baseStateJSON` is what the screen captured
    /// (`Organization.payrollPolicyStateJSON`); nil uses the open organisation's state now.
    private func payrollSaveBaseDocument(_ baseStateJSON: String?) -> [String: Any] {
        if let base = PayrollTimePolicyCatalog.payrollStateDocument(json: baseStateJSON) { return base }
        guard let org = currentOrganization else { return [:] }
        return PayrollTimePolicyCatalog.payrollPolicyDocument(for: org)
    }

    /// RULEBOOK 1.19.0 §4.3: every working-hours save runs in a Firestore transaction that reads the organisation
    /// document, refuses the save when the working hours changed since the screen loaded them
    /// (`payrollTimePolicySaveConflict(base, live)` → `PAYROLL_POLICY_STALE_SAVE_MESSAGE`), computes the write fields from
    /// the FRESH document (`build`: `payrollTimePolicyApplyNowWriteFields` / `…ScheduleWriteFields` /
    /// `…CancelScheduleWriteFields`, which append to `payrollTimePolicyHistory` and bump `payrollTimePolicyRevision`) and
    /// writes them as a partial update of the working-hours fields only (+ write metadata). Returns the live document
    /// with the fields applied. `nonisolated` so the transaction block never runs on the main actor.
    nonisolated private static func runPayrollPolicyTransaction(
        db: Firestore,
        orgId: String,
        baseDocument: [String: Any],
        userId: String?,
        build: @escaping @Sendable (_ liveDocument: [String: Any], _ todayKey: String, _ zone: String) -> Result<[String: Any], Error>
    ) async throws -> [String: Any] {
        let ref = db.collection("organizations").document(orgId)
        let base = RulebookJSONBox(object: baseDocument)
        let answer = try await db.runTransaction { transaction, errorPointer -> Any? in
            let snapshot: DocumentSnapshot
            do {
                snapshot = try transaction.getDocument(ref)
            } catch {
                errorPointer?.pointee = error as NSError
                return nil
            }
            guard let data = snapshot.data() else {
                errorPointer?.pointee = NSError(domain: "FirebaseBackend", code: 404, userInfo: [NSLocalizedDescriptionKey: "Organisation not found."])
                return nil
            }
            let zone = CanonicalBusinessEngine.organizationTimeZoneIdentifier(countryCode: data["countryCode"] as? String)
            let todayKey = CanonicalBusinessEngine.organizationDayKey(Date(), timeZoneIdentifier: zone)
            let live = PayrollTimePolicyCatalog.payrollStateDocument(fromOrganizationData: data)
            if let stale = CanonicalBusinessEngine.payrollTimePolicySaveConflict(
                baseOrgDocument: base.object,
                liveOrgDocument: live,
                timeZone: zone
            ) {
                errorPointer?.pointee = NSError(domain: "FirebaseBackend", code: 409, userInfo: [NSLocalizedDescriptionKey: stale])
                return nil
            }
            let raw = FirebaseBackend.firestoreJSON(data) as? [String: Any] ?? [:]
            switch build(raw, todayKey, zone) {
            case .failure(let error):
                errorPointer?.pointee = error as NSError
                return nil
            case .success(let fields):
                transaction.updateData(WriteMetadata.stamped(fields, userId: userId), forDocument: ref)
                var merged = data
                for (key, value) in fields { merged[key] = value }
                return merged as NSDictionary
            }
        }
        return (answer as? [String: Any]) ?? [:]
    }

    /// Re-reads the payroll state locally (`applyPayrollPolicyFields`) from the document the transaction wrote.
    private func adoptWrittenPayrollDocument(_ merged: [String: Any], orgId: String) {
        guard var org = currentOrganization, organizationIdsMatch(org.firestoreDocumentId, orgId), !merged.isEmpty else { return }
        Self.applyPayrollPolicyFields(from: merged, to: &org)
        org.updatedAt = Date()
        currentOrganization = org
        storeOrganizationLocally(org)
    }

    nonisolated private static func payrollWriteError(_ message: String) -> NSError {
        NSError(domain: "FirebaseBackend", code: 400, userInfo: [NSLocalizedDescriptionKey: message])
    }

    /// Admin: apply working-hours changes from today (`payrollTimePolicyApplyNowWriteFields`). The prior
    /// policy is the one in force yesterday; a future scheduled change is kept, a due one is consumed.
    /// 1.19.0: appends today's entry to `payrollTimePolicyHistory`, bumps `payrollTimePolicyRevision`, and is refused
    /// with `PAYROLL_POLICY_STALE_SAVE_MESSAGE` when the working hours changed since `baseStateJSON` was loaded.
    /// 1.20.2: `previous` is the policy the screen loaded (else the open organisation's), so a time saved off the
    /// 30-minute step passes until it is changed (`validatePayrollTimePolicy(policy, previous)`).
    func applyOrganizationPayrollTimePolicyImmediately(
        _ policy: OrgPayrollTimePolicy,
        baseStateJSON: String? = nil,
        previous: OrgPayrollTimePolicy? = nil
    ) async throws {
        guard let orgId = currentOrganization?.firestoreDocumentId else {
            throw NSError(domain: "FirebaseBackend", code: 0, userInfo: [NSLocalizedDescriptionKey: "No organization loaded"])
        }
        // RULEBOOK 1.20.0 §4.3: the policy is checked as it will be saved (`withDerivedWeekdayPaidHours`); the write
        // fields derive it themselves.
        if let message = CanonicalBusinessEngine.validateDerivedPayrollTimePolicy(
            policy,
            previous: previous ?? currentOrganization?.settings.payrollTimePolicy
        ) {
            throw Self.payrollWriteError(message)
        }
        let merged = try await Self.runPayrollPolicyTransaction(
            db: db,
            orgId: orgId,
            baseDocument: payrollSaveBaseDocument(baseStateJSON),
            userId: auth.currentUser?.uid
        ) { live, todayKey, zone in
            guard let fields = CanonicalBusinessEngine.payrollTimePolicyApplyNowWriteFields(
                orgDocument: live,
                policy: policy,
                todayKey: todayKey,
                timeZone: zone
            ) else {
                return .failure(FirebaseBackend.payrollWriteError("Could not save these working hours."))
            }
            return .success(fields)
        }
        adoptWrittenPayrollDocument(merged, orgId: orgId)
    }

    /// Admin: queue a future working-hours change (`payrollTimePolicyScheduleWriteFields`; replaces any
    /// pending change, promotes a due one first). `effectiveFrom` comes from a date picker that shows the company's
    /// days, so its day is read in the company's zone (`OrganizationRulebookContext.dayKey`).
    /// 1.19.0: in a transaction with the two-admin guard; history and revision as Apply from today.
    func scheduleOrganizationPayrollTimePolicyChange(
        _ policy: OrgPayrollTimePolicy,
        effectiveFrom: Date,
        baseStateJSON: String? = nil,
        previous: OrgPayrollTimePolicy? = nil
    ) async throws {
        guard let orgId = currentOrganization?.firestoreDocumentId else {
            throw NSError(domain: "FirebaseBackend", code: 0, userInfo: [NSLocalizedDescriptionKey: "No organization loaded"])
        }
        // RULEBOOK 1.20.0 §4.3: the policy is checked as it will be saved (`withDerivedWeekdayPaidHours`); the write
        // fields derive it themselves.
        if let message = CanonicalBusinessEngine.validateDerivedPayrollTimePolicy(
            policy,
            previous: previous ?? currentOrganization?.settings.payrollTimePolicy
        ) {
            throw Self.payrollWriteError(message)
        }
        let effectiveKey = OrganizationRulebookContext.dayKey(effectiveFrom)
        let merged = try await Self.runPayrollPolicyTransaction(
            db: db,
            orgId: orgId,
            baseDocument: payrollSaveBaseDocument(baseStateJSON),
            userId: auth.currentUser?.uid
        ) { live, todayKey, zone in
            if let message = CanonicalBusinessEngine.payrollTimePolicyScheduleDateError(
                effectiveFrom: effectiveKey,
                todayKey: todayKey
            ) {
                return .failure(FirebaseBackend.payrollWriteError(message))
            }
            guard let fields = CanonicalBusinessEngine.payrollTimePolicyScheduleWriteFields(
                orgDocument: live,
                policy: policy,
                effectiveFrom: effectiveKey,
                todayKey: todayKey,
                timeZone: zone
            ) else {
                return .failure(FirebaseBackend.payrollWriteError("Could not schedule these working hours."))
            }
            return .success(fields)
        }
        adoptWrittenPayrollDocument(merged, orgId: orgId)
    }

    /// Admin: cancel the pending working-hours change (`payrollTimePolicyCancelScheduleWriteFields`).
    /// A change that is already due is promoted first, never lost; no history entry is removed (1.19.0). Refused
    /// when the working hours changed since `baseStateJSON` (the screen that showed the pending change).
    func cancelScheduledOrganizationPayrollTimePolicyChange(baseStateJSON: String? = nil) async throws {
        guard let orgId = currentOrganization?.firestoreDocumentId else {
            throw NSError(domain: "FirebaseBackend", code: 0, userInfo: [NSLocalizedDescriptionKey: "No organization loaded"])
        }
        let merged = try await Self.runPayrollPolicyTransaction(
            db: db,
            orgId: orgId,
            baseDocument: payrollSaveBaseDocument(baseStateJSON),
            userId: auth.currentUser?.uid
        ) { live, todayKey, zone in
            guard let fields = CanonicalBusinessEngine.payrollTimePolicyCancelScheduleWriteFields(
                orgDocument: live,
                todayKey: todayKey,
                timeZone: zone
            ) else {
                return .failure(FirebaseBackend.payrollWriteError("Could not cancel the scheduled change."))
            }
            return .success(fields)
        }
        adoptWrittenPayrollDocument(merged, orgId: orgId)
    }

    /// Admin: update organisation-wide payroll / working time defaults (`organizations/{orgId}.payrollTimePolicy`).
    /// Prefer `applyOrganizationPayrollTimePolicyImmediately` or `scheduleOrganizationPayrollTimePolicyChange`.
    func updateOrganizationPayrollTimePolicy(_ policy: OrgPayrollTimePolicy) async throws {
        try await applyOrganizationPayrollTimePolicyImmediately(policy)
    }

    /// Admin: update organisation invoicing settings (`organizations/{orgId}.invoicing`).
    /// RULEBOOK 1.32.0 §4.5: `payePayday` is the PAYE payday picked on the same screen, saved by the same Save in the same
    /// partial update (`payePaydayWriteFields` against the server copy, append-only history); nil leaves it unchanged.
    func updateOrganizationInvoicingSettings(
        _ settings: OrganizationInvoicingSettings,
        payePayday: Int? = nil,
        opened: OrganizationInvoicingSettings? = nil
    ) async throws {
        guard let orgId = currentOrganization?.firestoreDocumentId else {
            throw NSError(
                domain: "FirebaseBackend",
                code: 0,
                userInfo: [NSLocalizedDescriptionKey: "No organization loaded"]
            )
        }
        var settingsToSave = settings
        var paydayFields: [String: Any] = [:]
        try await saveOrganizationFields(organizationId: orgId) { data in
            // Payment-run history is built from the server document, not the in-memory copy (§4).
            let serverInvoicing = data["invoicing"] as? [String: Any]
            let previous = serverInvoicing.map { Self.organizationInvoicingFromFirestore($0) }
                ?? OrganizationInvoicingSettings.default
            guard let merged = CanonicalBusinessEngine.settingsWithMyChanges(opened: opened, stored: previous, draft: settings) else {
                throw Self.settingsNotWorkedOutError
            }
            settingsToSave = merged
            // The reminders of the payment runs as they now stand, as the page works them out for its own.
            if opened != nil, let rows = CanonicalBusinessEngine.parseTimesheetSubmissionList(merged.timesheetSubmissionListInput()) {
                settingsToSave.timesheetSubmission = rows
            }
            if let recordedAtDayKey = CanonicalBusinessEngine.dayKeyInOrganizationZone(Date()),
               let history = CanonicalBusinessEngine.paymentRunHistoryAfterChange(
                previous: previous.paymentRunWindow(),
                next: merged.paymentRunWindow(),
                existingHistory: previous.paymentRunHistory,
                recordedAtDayKey: recordedAtDayKey
               ) {
                settingsToSave.paymentRunHistory = history
            } else {
                settingsToSave.paymentRunHistory = previous.paymentRunHistory
            }
            let canonical = settingsToSave.canonicalInvoicingSettings()
            if let message = CanonicalBusinessEngine.validateInvoicingSettings(canonical) {
                throw NSError(
                    domain: "FirebaseBackend",
                    code: 400,
                    userInfo: [NSLocalizedDescriptionKey: message]
                )
            }
            guard let written = CanonicalBusinessEngine.invoicingToFirestore(canonical) else {
                throw NSError(
                    domain: "FirebaseBackend",
                    code: 400,
                    userInfo: [NSLocalizedDescriptionKey: "Could not save these payment run settings."]
                )
            }
            // Partial update of the keys `invoicingToFirestore` writes; other `invoicing` keys stay as stored.
            var patch: [String: Any] = [:]
            if serverInvoicing == nil {
                patch["invoicing"] = written
            } else {
                for (key, value) in written {
                    patch["invoicing.\(key)"] = value
                }
            }
            // RULEBOOK 1.78.0 §4.5: the line manager sign-off reminder's days, in the same partial update (nothing when
            // unchanged). `invoicingToFirestore` never writes it from Swift settings (they do not carry it).
            if let days = merged.lineManagerReminderDaysBeforePayday {
                let reminderFields = CanonicalBusinessEngine.lineManagerReminderWriteFields(
                    storedInvoicing: serverInvoicing.map { FirebaseBackend.firestoreJSON($0) as? [String: Any] ?? [:] },
                    days: days
                ) ?? [:]
                for (key, value) in reminderFields {
                    if var map = patch["invoicing"] as? [String: Any], key.hasPrefix("invoicing.") {
                        map[String(key.dropFirst("invoicing.".count))] = value
                        patch["invoicing"] = map
                    } else {
                        patch[key] = value
                    }
                }
            }
            paydayFields = [:]
            if let payePayday {
                if let message = CanonicalBusinessEngine.payePaydayValidationError(payePayday) {
                    throw NSError(domain: "FirebaseBackend", code: 400, userInfo: [NSLocalizedDescriptionKey: message])
                }
                // 26 Nov (owner: the payday did not save): only the stored `invoicing` map goes to the rule — the whole
                // organisation document could hold a value that is not JSON, and the rule then gave no answer, so nothing
                // was written. The rule reads only `invoicing` (`payePaydayHistory`, `payePayrunPeriod`).
                let storedInvoicing = data["invoicing"].flatMap { FirebaseBackend.firestoreJSON($0) as? [String: Any] } ?? [:]
                let today = OrganizationRulebookContext.dayKey(Date())
                if let fields = CanonicalBusinessEngine.payePaydayWriteFields(["invoicing": storedInvoicing], day: payePayday, todayKey: today) {
                    paydayFields = fields
                } else if CanonicalBusinessEngine.payePayday(["invoicing": storedInvoicing]) != payePayday {
                    // Nil also means "already this payday"; anything else is a rule that did not answer.
                    throw NSError(domain: "FirebaseBackend", code: 500, userInfo: [NSLocalizedDescriptionKey: "The PAYE payday could not be worked out. Nothing was saved — try again."])
                }
            }
            for (key, value) in paydayFields {
                // A brand-new `invoicing` map is written whole: its PAYE keys go inside it, not as dotted paths beside it.
                if var map = patch["invoicing"] as? [String: Any], key.hasPrefix("invoicing.") {
                    map[String(key.dropFirst("invoicing.".count))] = value
                    patch["invoicing"] = map
                } else {
                    patch[key] = value
                }
            }
            return patch
        }
        guard var org = currentOrganization, organizationIdsMatch(org.firestoreDocumentId, orgId) else { return }
        if !paydayFields.isEmpty {
            var invoicing = OvertimeOrganizationDocument.invoicing(json: org.payePaydayJSON)
            if let payday = paydayFields["invoicing.payePayday"] { invoicing["payePayday"] = payday }
            if let history = paydayFields["invoicing.payePaydayHistory"] { invoicing["payePaydayHistory"] = history }
            if JSONSerialization.isValidJSONObject(invoicing),
               let bytes = try? JSONSerialization.data(withJSONObject: invoicing, options: [.sortedKeys]) {
                org.payePaydayJSON = String(data: bytes, encoding: .utf8)
            }
        }
        org.settings.invoicing = settingsToSave
        org.updatedAt = Date()
        currentOrganization = org
        storeOrganizationLocally(org)
    }

    /// Admin: update organisation annual-leave defaults used only for newly invited manager/operative users.
    func updateOrganizationAnnualLeaveDefaults(_ defaults: OrganizationAnnualLeaveDefaults) async throws {
        guard let orgId = currentOrganization?.firestoreDocumentId else {
            throw NSError(
                domain: "FirebaseBackend",
                code: 0,
                userInfo: [NSLocalizedDescriptionKey: "No organization loaded"]
            )
        }
        let payload = defaults.firestoreMap
        try await db.collection("organizations").document(orgId).updateData(
            WriteMetadata.stamped(["annualLeaveDefaults": payload], userId: auth.currentUser?.uid)
        )
        guard var org = currentOrganization else { return }
        org.settings.annualLeaveDefaults = defaults
        org.updatedAt = Date()
        currentOrganization = org
        storeOrganizationLocally(org)
    }

    /// Admin: bank holiday region for annual leave calendars.
    func updateOrganizationBankHolidayRegion(_ regionId: String) async throws {
        guard let orgId = currentOrganization?.firestoreDocumentId else {
            throw NSError(
                domain: "FirebaseBackend",
                code: 0,
                userInfo: [NSLocalizedDescriptionKey: "No organization loaded"]
            )
        }
        let trimmed = regionId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw NSError(
                domain: "FirebaseBackend",
                code: 400,
                userInfo: [NSLocalizedDescriptionKey: "Select an annual leave / bank holiday region."]
            )
        }
        // Dotted `settings.bankHolidayRegionId` is a path only in updateData (never setData(merge:)).
        try await db.collection("organizations").document(orgId).updateData(
            WriteMetadata.stamped(
                ["bankHolidayRegionId": trimmed, "settings.bankHolidayRegionId": trimmed],
                userId: auth.currentUser?.uid
            )
        )
        guard var org = currentOrganization else { return }
        org.settings.bankHolidayRegionId = trimmed
        org.updatedAt = Date()
        currentOrganization = org
        storeOrganizationLocally(org)
    }

    /// Admin: save annual-leave defaults and bank-holiday region in one write so settings dismiss immediately.
    func updateOrganizationAnnualLeaveSettings(
        defaults: OrganizationAnnualLeaveDefaults,
        bankHolidayRegionId: String,
        opened: (defaults: OrganizationAnnualLeaveDefaults, bankHolidayRegionId: String)? = nil
    ) async throws {
        guard let orgId = currentOrganization?.firestoreDocumentId else {
            throw NSError(
                domain: "FirebaseBackend",
                code: 0,
                userInfo: [NSLocalizedDescriptionKey: "No organization loaded"]
            )
        }
        // A region this page did not change is the stored one.
        let trimmed = opened?.bankHolidayRegionId == bankHolidayRegionId
            ? "" : bankHolidayRegionId.trimmingCharacters(in: .whitespacesAndNewlines)
        // Rulebook 1.4.0 §4.4: a country with no listed region (`bankHolidayRegionsForCountry` empty) has nothing
        // to choose, so the leave defaults still save and the stored region is left alone.
        // RULEBOOK 1.13.0 §4.4: the whole map, `maxCarryOverDays` included, so the cap is never dropped.
        var saved = defaults
        try await saveOrganizationFields(organizationId: orgId) { data in
            guard let merged = CanonicalBusinessEngine.settingsWithMyChanges(
                opened: opened?.defaults,
                stored: Self.organizationSettingsFromOrgDocument(data).annualLeaveDefaults,
                draft: defaults
            ) else { throw Self.settingsNotWorkedOutError }
            if let message = CanonicalBusinessEngine.annualLeaveDefaultsError(startMonth: merged.startMonth, endMonth: merged.endMonth) {
                throw NSError(domain: "FirebaseBackend", code: 400, userInfo: [NSLocalizedDescriptionKey: message])
            }
            saved = merged
            var fields: [String: Any] = ["annualLeaveDefaults": merged.firestoreMap]
            if !trimmed.isEmpty {
                // Dotted `settings.bankHolidayRegionId` is a path only in updateData (never setData(merge:)).
                fields["bankHolidayRegionId"] = trimmed
                fields["settings.bankHolidayRegionId"] = trimmed
            }
            return fields
        }
        guard var org = currentOrganization, organizationIdsMatch(org.firestoreDocumentId, orgId) else { return }
        org.settings.annualLeaveDefaults = saved
        if !trimmed.isEmpty {
            org.settings.bankHolidayRegionId = trimmed
        }
        org.updatedAt = Date()
        currentOrganization = org
        storeOrganizationLocally(org)
    }

    /// Admin: organisation currency for rates, reports, and invoicing.
    func updateOrganizationCurrencyCode(_ code: String) async throws {
        guard let orgId = currentOrganization?.firestoreDocumentId else {
            throw NSError(
                domain: "FirebaseBackend",
                code: 0,
                userInfo: [NSLocalizedDescriptionKey: "No organization loaded"]
            )
        }
        // `organizationCurrencyWriteFields`: currencyCode, currency and the dotted `settings.currencyCode`
        // path, as a partial update (a dotted key in setData(merge:) would be a literal field name).
        guard let fields = CanonicalBusinessEngine.organizationCurrencyWriteFields(code),
              let saved = fields["currencyCode"] as? String else {
            throw NSError(
                domain: "FirebaseBackend",
                code: 400,
                userInfo: [NSLocalizedDescriptionKey: "Select a supported currency."]
            )
        }
        try await db.collection("organizations").document(orgId).updateData(
            WriteMetadata.stamped(fields, userId: auth.currentUser?.uid)
        )
        guard var org = currentOrganization, organizationIdsMatch(org.firestoreDocumentId, orgId) else { return }
        org.settings.currencyCode = saved
        org.updatedAt = Date()
        currentOrganization = org
        storeOrganizationLocally(org)
    }

    /// Company-wide material cut-off. Dotted `settings.materialCutOff` leaves the other settings keys in place.
    func updateOrganizationMaterialCutOff(_ cutOff: OrgMaterialCutOff, opened: OrgMaterialCutOff? = nil) async throws {
        guard let orgId = currentOrganization?.firestoreDocumentId else {
            throw NSError(
                domain: "FirebaseBackend",
                code: 0,
                userInfo: [NSLocalizedDescriptionKey: "No organization loaded"]
            )
        }
        var saved = cutOff
        try await saveOrganizationFields(organizationId: orgId) { data in
            guard let stored = Self.storedMaterialCutOff(data),
                  let merged = CanonicalBusinessEngine.settingsWithMyChanges(opened: opened, stored: stored, draft: cutOff),
                  let payload = merged.asFirestoreDictionary() else {
                throw NSError(
                    domain: "FirebaseBackend",
                    code: 400,
                    userInfo: [NSLocalizedDescriptionKey: "Could not save the material cut-off."]
                )
            }
            saved = merged
            return ["settings.materialCutOff": payload]
        }
        guard var org = currentOrganization, organizationIdsMatch(org.firestoreDocumentId, orgId) else { return }
        org.settings.materialCutOff = saved
        org.updatedAt = Date()
        currentOrganization = org
        storeOrganizationLocally(org)
        NotificationCenter.default.post(name: .organizationMaterialCutOffDidChange, object: nil)
    }

    /// Admin: org-wide My Schedule booking options (`organizations/{orgId}.settings.myScheduleOptions`).
    func updateOrganizationMyScheduleOptions(_ options: MyScheduleOptions, opened: MyScheduleOptions? = nil) async throws {
        guard let orgId = currentOrganization?.firestoreDocumentId else {
            throw NSError(
                domain: "FirebaseBackend",
                code: 0,
                userInfo: [NSLocalizedDescriptionKey: "No organization loaded"]
            )
        }
        // The list as this page has it, with what somebody else added or took off meanwhile; a deleted item stays deleted.
        // `scheduleOptionsWriteFields`: trimmed, case-insensitive de-dupe.
        var written: [String: Any] = [:]
        try await saveOrganizationFields(organizationId: orgId) { data in
            guard let merged = CanonicalBusinessEngine.settingsWithMyChanges(
                opened: opened,
                stored: Self.organizationSettingsFromOrgDocument(data).myScheduleOptions,
                draft: options,
                sets: ["customItems"]
            ) else { throw Self.settingsNotWorkedOutError }
            written = CanonicalBusinessEngine.scheduleOptionsWriteFields(merged) ?? merged.asFirestoreDictionary()
            return ["settings.myScheduleOptions": written]
        }
        guard var org = currentOrganization, organizationIdsMatch(org.firestoreDocumentId, orgId) else { return }
        org.settings.myScheduleOptions = MyScheduleOptions.fromFirestore(written)
        org.updatedAt = Date()
        organizationHasFirestoreMyScheduleOptions = true
        currentOrganization = org
        storeOrganizationLocally(org)
    }

    /// Loads per-user notification preferences from `users/{userId}.notificationPreferences`.
    func loadUserNotificationPreferences(userId: String) async throws -> NotificationSettings? {
        let doc = try await db.collection("users").document(userId).getDocument(source: .server)
        noteStoredNotificationSwitches(of: doc, userId: userId)
        guard doc.exists, let data = doc.data(),
              let raw = data["notificationPreferences"] as? [String: Any] else {
            return nil
        }
        return notificationSettingsFromFirestore(raw)
    }

    /// Dotted updates for toggles. The cut-off clock stays on the organisation map.
    func saveUserNotificationPreferences(_ settings: NotificationSettings, userId: String) async throws {
        try await saveUserNotificationPreferenceKeys(settings.preferenceValues ?? [:], userId: userId)
    }

    /// Dotted `notificationPreferences.{key}` writes for the keys passed in. Does not replace the map.
    func saveUserNotificationPreferenceKeys(_ keys: [String: Bool], userId: String) async throws {
        var data: [String: Any] = [
            "updatedAt": Timestamp(date: Date()),
        ]
        if !keys.isEmpty, let patch = CanonicalBusinessEngine.userNotificationPreferenceFieldPatch(keys) {
            for (key, value) in patch {
                data[key] = value
            }
        }
        try await db.collection("users").document(userId).updateData(data)
        noteNotificationSwitchesWritten(keys, userId: userId)
    }

    /// No signal: the switches as this phone last read them.
    func readStoredNotificationSwitchesFromCache(userId: String) async {
        guard storedNotificationSwitches?.userId != userId,
              let doc = try? await db.collection("users").document(userId).getDocument(source: .cache) else { return }
        noteStoredNotificationSwitches(of: doc, userId: userId)
    }

    private func noteStoredNotificationSwitches(of doc: DocumentSnapshot, userId: String) {
        guard doc.exists, let data = doc.data() else { return }
        storedNotificationSwitches = (userId: userId, stored: data["notificationPreferences"] as? [String: Any] ?? [:])
    }

    /// The switches as the live document has them, also when they were changed on the website or on another phone. Not
    /// while this phone still has switches of its own waiting to be sent: those stand until they are.
    private func takeLiveNotificationSwitches(_ raw: [String: Any]?, userId: String) {
        guard let raw, currentUser?.uid == userId,
              !OfflineOutboxStore.shared.hasPendingSync(entityId: "notifications_\(userId)") else { return }
        if let known = storedNotificationSwitches, known.userId == userId,
           NSDictionary(dictionary: known.stored).isEqual(NSDictionary(dictionary: raw)) { return }
        storedNotificationSwitches = (userId: userId, stored: raw)
        NotificationCenter.default.post(name: .ownNotificationSwitchesRead, object: notificationSettingsFromFirestore(raw))
    }

    /// Switches this phone saved or queued are what the next change of them starts from.
    func noteNotificationSwitchesWritten(_ keys: [String: Bool], userId: String) {
        guard let known = storedNotificationSwitches, known.userId == userId else { return }
        var stored = known.stored
        for (key, value) in keys { stored[key] = value }
        storedNotificationSwitches = (userId: userId, stored: stored)
    }

    private func notificationSettingsFromFirestore(_ data: [String: Any]) -> NotificationSettings {
        var settings = NotificationSettings(
            bookingConflicts: data["bookingConflicts"] as? Bool ?? true,
            projectDeadlines: data["projectDeadlines"] as? Bool ?? true,
            operativeAvailability: data["operativeAvailability"] as? Bool ?? false,
            dailyReports: data["dailyReports"] as? Bool ?? false,
            materialOrderCutOff: data["materialOrderCutOff"] as? Bool ?? true,
            materialCutOffHour: (data["materialCutOffHour"] as? NSNumber)?.intValue ?? (data["materialCutOffHour"] as? Int) ?? 16,
            materialCutOffMinute: (data["materialCutOffMinute"] as? NSNumber)?.intValue ?? (data["materialCutOffMinute"] as? Int) ?? 0,
            materialCutOffOnSaturday: data["materialCutOffOnSaturday"] as? Bool ?? false,
            materialCutOffOnSunday: data["materialCutOffOnSunday"] as? Bool ?? false,
            annualLeaveRequests: data["annualLeaveRequests"] as? Bool ?? true,
            annualLeaveDecisions: data["annualLeaveDecisions"] as? Bool ?? true,
            projectCreated: data["projectCreated"] as? Bool ?? true,
            smallWorksCreated: data["smallWorksCreated"] as? Bool ?? true,
            materialAdded: data["materialAdded"] as? Bool ?? true,
            bookingCreated: data["bookingCreated"] as? Bool ?? true,
            operativeCreated: data["operativeCreated"] as? Bool ?? true,
            managerCreated: data["managerCreated"] as? Bool ?? true,
            clientCreated: data["clientCreated"] as? Bool ?? true,
            warningRemoved: data["warningRemoved"] as? Bool ?? true,
            taskAssigned: data["taskAssigned"] as? Bool ?? true,
            toolboxTalkIssued: data["toolboxTalkIssued"] as? Bool ?? true,
            timesheetSignoff: data["timesheetSignoff"] as? Bool ?? true,
            qualificationExpiry: data["qualificationExpiry"] as? Bool ?? true,
            lineManagerPeerUpdate: data["lineManagerPeerUpdate"] as? Bool ?? true
        )
        if let parsed = CanonicalBusinessEngine.parseUserNotificationPreferences(data) {
            settings.applyCanonicalPreferences(parsed)
        }
        return settings
    }

    /// Super admin: update organisation display name, office location, country, and optional cached map center.
    func updateOrganizationCompanyDetails(
        name: String,
        hasOfficeAddress: Bool,
        officeAddressLine1: String?,
        officeAddressLine2: String? = nil,
        officeCity: String?,
        officeCounty: String? = nil,
        officePostcode: String?,
        countryCode: String,
        defaultLatitude: Double?,
        defaultLongitude: Double?,
        documentAbbreviation: String?,
        bankHolidayRegionId: String? = nil,
        opened: CompanyDetailsForm? = nil
    ) async throws {
        guard let orgId = currentOrganization?.firestoreDocumentId else {
            throw NSError(
                domain: "FirebaseBackend",
                code: 0,
                userInfo: [NSLocalizedDescriptionKey: "No organization loaded"]
            )
        }
        // Rulebook: `companyDetailsValidationError` then `companyDetailsWriteFields` → `{ set, remove }`.
        // A blank name is never written (`organizationNameWriteFields` inside it); blank optional fields and
        // the legacy nested `officeAddress` map are removed with `FieldValue.delete()`.
        // Rulebook 1.4.0 §4.1: `previous` is the saved country and region, so a country change needs a region from
        // the new country (`companyDetailsRegionPrompt`) and country + region go in this one partial update.
        let mine = CompanyDetailsForm(
            fields: CompanyDetailsForm.Fields(
                name: name, hasOfficeAddress: hasOfficeAddress, documentAbbreviation: documentAbbreviation ?? "",
                officeAddressLine1: officeAddressLine1 ?? "", officeAddressLine2: officeAddressLine2 ?? "",
                officeCity: officeCity ?? "", officeCounty: officeCounty ?? "", officePostcode: officePostcode ?? ""
            ),
            countryCode: countryCode,
            bankHolidayRegionId: bankHolidayRegionId
        )
        let previousCountryCode = currentOrganization?.countryCode
        let previousRegionId = currentOrganization?.settings.bankHolidayRegionId
        var write = (set: [String: Any](), remove: [String]())
        try await saveOrganizationFields(organizationId: orgId) { data in
            var form = mine
            var placeChanged = true
            var mapMoves = true
            if let opened {
                guard let stored = CompanyDetailsForm(stored: data), let laid = mine.laid(over: stored, opened: opened) else {
                    throw Self.settingsNotWorkedOutError
                }
                form = laid.form
                placeChanged = laid.placeChanged
                mapMoves = laid.addressChanged || laid.placeChanged
            }
            var input = CanonicalBusinessEngine.companyDetailsInput(
                name: form.fields.name,
                hasOfficeAddress: form.fields.hasOfficeAddress,
                officeAddressLine1: form.fields.officeAddressLine1,
                officeAddressLine2: form.fields.officeAddressLine2,
                officeCity: form.fields.officeCity,
                officeCounty: form.fields.officeCounty,
                officePostcode: form.fields.officePostcode,
                countryCode: form.countryCode,
                documentAbbreviation: form.fields.documentAbbreviation,
                defaultLatitude: mapMoves ? defaultLatitude : nil,
                defaultLongitude: mapMoves ? defaultLongitude : nil,
                bankHolidayRegionId: form.bankHolidayRegionId,
                previousCountryCode: previousCountryCode,
                previousBankHolidayRegionId: previousRegionId
            )
            if !placeChanged { input.removeValue(forKey: "previous") }
            if let message = CanonicalBusinessEngine.companyDetailsValidationError(input) {
                throw NSError(domain: "FirebaseBackend", code: 400, userInfo: [NSLocalizedDescriptionKey: message])
            }
            guard let answer = CanonicalBusinessEngine.companyDetailsWriteFields(input) else {
                throw NSError(
                    domain: "FirebaseBackend",
                    code: 0,
                    userInfo: [NSLocalizedDescriptionKey: "Could not save the company details."]
                )
            }
            write = (set: answer.set, remove: answer.remove)
            var payload: [String: Any] = answer.set
            for path in answer.remove where payload[path] == nil {
                payload[path] = FieldValue.delete()
            }
            return payload
        }

        guard var org = currentOrganization, organizationIdsMatch(org.firestoreDocumentId, orgId) else { return }
        func written(_ key: String) -> String? {
            let value = (write.set[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return value.isEmpty ? nil : value
        }
        if let writtenName = written("name") {
            org.name = writtenName
        }
        if let country = written("countryCode") {
            org.countryCode = country
        }
        if let region = written("bankHolidayRegionId") {
            org.settings.bankHolidayRegionId = region
        } else if write.remove.contains("bankHolidayRegionId") {
            org.settings.bankHolidayRegionId = nil
        }
        org.documentAbbreviation = OrganizationDocumentAbbreviation.normalized(written("documentAbbreviation"))
        org.officeAddressLine1 = written("officeAddressLine1")
        org.officeAddressLine2 = written("officeAddressLine2")
        org.officeCity = written("officeCity")
        org.officeCounty = written("officeCounty")
        org.officePostcode = written("officePostcode")
        if let lat = (write.set["defaultLatitude"] as? NSNumber)?.doubleValue,
           let lon = (write.set["defaultLongitude"] as? NSNumber)?.doubleValue {
            org.defaultLatitude = lat
            org.defaultLongitude = lon
        }
        org.updatedAt = Date()
        currentOrganization = org
        storeOrganizationLocally(org)
    }
    
    /// Every `users/{uid}` field a profile save manages, as it is stored. `saveUser` diffs two of these
    /// (the copy the caller edited and the edited copy) so only changed fields are written (RULEBOOK §1).
    static func userDocumentPayload(_ user: AppUser, editedLeaveFields: [String] = []) -> [String: Any] {
        // Operative mode does not demote an admin. Tab order is admin, then operativeMode, then manager.
        let keepAdmin = user.isSuperAdmin || user.permissions.adminAccess || user.role == .admin
        let operativeOnly = user.permissions.operativeMode && !keepAdmin
        // RULEBOOK 1.6.0 §8: `parseUserDocument` ignores a stray `operativeMode` flag on an admin for lists, but the
        // stored flag is what the approval and security rules read. A save writes the stored flag back unchanged
        // unless the editor turned operative mode on.
        let operativeModeToSave = user.permissions.operativeMode || (keepAdmin && user.operativeModeStored)
        let isSuperAdminToSave = operativeOnly ? false : user.isSuperAdmin
        let roleToSave: UserRole = operativeOnly ? .operative : user.role
        var userData: [String: Any] = [
            "email": user.email,
            "organizationId": user.organizationId,
            "role": roleToSave.rawValue,
            "createdAt": Timestamp(date: user.createdAt),
            "firstName": user.firstName,
            "surname": user.surname,
            "isActive": user.isActive,
            "passwordSet": user.passwordSet,
            "adminAccess": operativeOnly ? false : user.permissions.adminAccess,
            "manager": operativeOnly ? false : user.permissions.manager,
            "operatives": operativeOnly ? false : user.permissions.operatives,
            "skills": false,
            "qualifications": operativeOnly ? false : user.permissions.qualifications,
            "materials": operativeOnly ? user.permissions.materials : true,
            "projects": user.permissions.projects,
            "smallWorks": user.permissions.smallWorks,
            "operativeMode": operativeModeToSave,
            "annualLeaveSelfBook": user.permissions.annualLeaveSelfBook,
            // RULEBOOK 1.28.0: the stored value as it is (admins only in effect); never a derived one.
            "timesheetSelfSign": user.permissions.timesheetSelfSign,
            "weeklyReports": user.permissions.weeklyReports,
            "dailyOverview": user.permissions.dailyOverview,
            "subContractors": user.permissions.subContractors,
            "siteAudit": operativeOnly ? user.permissions.siteAudit : true,
            "wholesalersOrderHistory": user.permissions.wholesalersOrderHistory,
            "permissions": [
                "adminAccess": operativeOnly ? false : user.permissions.adminAccess,
                "manager": operativeOnly ? false : user.permissions.manager,
                "operatives": operativeOnly ? false : user.permissions.operatives,
                "skills": false,
                "qualifications": operativeOnly ? false : user.permissions.qualifications,
                "materials": operativeOnly ? user.permissions.materials : true,
                "projects": user.permissions.projects,
                "smallWorks": user.permissions.smallWorks,
                "operativeMode": operativeModeToSave,
                "siteAudit": operativeOnly ? user.permissions.siteAudit : true,
                "subContractors": user.permissions.subContractors,
                "wholesalersOrderHistory": user.permissions.wholesalersOrderHistory,
                "annualLeaveSelfBook": user.permissions.annualLeaveSelfBook,
                "timesheetSelfSign": user.permissions.timesheetSelfSign,
                "weeklyReports": user.permissions.weeklyReports,
                "dailyOverview": user.permissions.dailyOverview,
            ] as [String: Bool],
            "isSuperAdmin": isSuperAdminToSave,
            "policyAccepted": user.policyAccepted,
            "employmentType": user.employmentType.rawValue
        ]
        // 1.189.0 `employmentTypeNotChosen`: a type nobody chose in the open company is never written.
        if user.otherCompanyPay?.typeNotChosen == true { userData["employmentType"] = nil }

        if let transitionFrom = user.employmentTypeTransitionFrom {
            userData["employmentTypeTransitionFrom"] = transitionFrom.rawValue
        } else {
            userData["employmentTypeTransitionFrom"] = FieldValue.delete()
        }
        if let effectiveAt = user.employmentTypeEffectiveAt {
            userData["employmentTypeEffectiveAt"] = Timestamp(date: effectiveAt)
        } else {
            userData["employmentTypeEffectiveAt"] = FieldValue.delete()
        }
        
        let trimmedMobile = user.mobileNumber?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedMobile.isEmpty {
            userData["mobileNumber"] = trimmedMobile
        } else {
            userData["mobileNumber"] = FieldValue.delete()
        }
        
        if let policyAcceptedAt = user.policyAcceptedAt {
            userData["policyAcceptedAt"] = Timestamp(date: policyAcceptedAt)
        } else {
            userData["policyAcceptedAt"] = FieldValue.delete()
        }
        if let legalPackVersion = user.legalPackVersion, !legalPackVersion.isEmpty {
            userData["legalPackVersion"] = legalPackVersion
        }
        
        let lineManagerIds = user.lineManagerUserIds
        if lineManagerIds.isEmpty {
            userData["assignedManagerUserId"] = FieldValue.delete()
            userData["assignedManagerUserIds"] = FieldValue.delete()
        } else {
            userData["assignedManagerUserId"] = lineManagerIds[0]
            userData["assignedManagerUserIds"] = lineManagerIds
        }
        
        // RULEBOOK §8: `payBasis` plus exactly one amount (`readStoredRates` → `exclusiveRates`).
        let storedPay = CanonicalBusinessEngine.readStoredRates(
            payBasis: user.payBasis,
            dayRate: user.dayRate,
            hourlyRate: user.hourlyRate
        )
        let storedBasis = storedPay?.payBasis
        let storedAmount = storedBasis == "hourly" ? storedPay?.hourlyRate : storedPay?.dayRate
        for (key, value) in exclusivePayFields(payBasis: storedBasis, amount: storedBasis == nil ? nil : storedAmount) {
            userData[key] = value
        }
        if let p = user.tradeTypePreset?.trimmingCharacters(in: .whitespacesAndNewlines), !p.isEmpty {
            userData["tradeTypePreset"] = p
        }
        if let c = user.tradeTypeCustom?.trimmingCharacters(in: .whitespacesAndNewlines), !c.isEmpty {
            userData["tradeTypeCustom"] = c
        }
        
        if let photo = user.profilePhotoURL?.trimmingCharacters(in: .whitespacesAndNewlines), !photo.isEmpty {
            userData["profilePhotoURL"] = photo
        } else {
            userData["profilePhotoURL"] = FieldValue.delete()
        }
        
        // RULEBOOK 1.9.0: figures read before the organisation's leave defaults loaded are not the person's own and
        // are left out (`annualLeavePendingOmitFields`), unless the user document stores them or the editor changed them.
        let omitLeave = Set(CanonicalBusinessEngine.annualLeavePendingOmitFields(
            pending: user.annualLeaveDefaultsPending,
            storedKeys: user.annualLeaveStoredKeys,
            edited: editedLeaveFields
        ) ?? (user.annualLeaveDefaultsPending ? CanonicalBusinessEngine.userAnnualLeaveFigureFields : []))
        if !omitLeave.contains("annualLeaveDaysPerYear") {
            userData["annualLeaveDaysPerYear"] = AnnualLeavePolicy.clampDaysPerYear(user.annualLeaveDaysPerYear)
        }
        if !omitLeave.contains("annualLeaveYearStartMonth") {
            userData["annualLeaveYearStartMonth"] = AnnualLeavePolicy.clampMonth(user.annualLeaveYearStartMonth)
        }
        if !omitLeave.contains("annualLeaveYearEndMonth") {
            userData["annualLeaveYearEndMonth"] = AnnualLeavePolicy.clampMonth(user.annualLeaveYearEndMonth)
        }
        if !omitLeave.contains("annualLeaveCarriesOver") {
            userData["annualLeaveCarriesOver"] = user.annualLeaveCarriesOver
        }
        userData["annualLeaveEnabled"] = user.annualLeaveEnabled
        if let pot = user.annualLeaveYearAllowance {
            userData["annualLeaveYearAllowance"] = pot
        }
        if let key = user.annualLeaveYearAllowanceKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            userData["annualLeaveYearAllowanceKey"] = key
        }
        userData["hasNoLineManager"] = user.hasNoLineManager
        userData["timesheetsEnabled"] = user.timesheetsEnabled
        // UTR and VAT number live in users/{uid}/private/taxIds. See `saveSensitiveProfile`.
        return userData
    }

    /// Writes a profile (RULEBOOK §1, §11, §12).
    /// - An existing document gets `updateData` of the fields the rulebook's `userProfileWriteFields` names between
    ///   `previous` (the copy the caller edited) and `user`, plus `WriteMetadata`. Without `previous`, the server
    ///   document is read through `parseUserDocument` and used as that copy. Never a full merge-set. Line manager
    ///   ids with `hasNoLineManager`, pay basis with both rates, employment type with its transition and the name
    ///   fields are written as groups; a field the copy lacks is never deleted.
    /// - Never `organizationId` or `createdAt` (`userProfileWriteFields` create-only), and never a `profilePhotoURL`
    ///   delete (a stale copy without the photo must not remove it; the photo upload path writes it).
    /// - A document the server confirms missing is created once with the full profile.
    /// RULEBOOK 1.81.0 §11: this organisation's `memberNames` entries (lower-case users ids), kept by `UserStore`
    /// from its live listener. (1.82.0: an edit never removes an entry; kept for diagnostics.)
    var memberNameEntryIds: Set<String> = []

    /// One name edit routed by `memberNameEditTarget` (RULEBOOK 1.81.0 §11 "Names per organisation"): the names the
    /// users document write carries (outside the home organisation: the users document's own, so it never takes the
    /// company's name) and the `memberNames` write to make with it (`set` / `delete`), if any.
    struct NameEditPlan {
        var accountFirstName: String
        var accountSurname: String
        var entryRef: DocumentReference?
        var entryFields: [String: Any]?
        var deleteEntry: Bool
        var target: String
    }

    /// The plan for one name edit (RULEBOOK 1.82.0 §11 `memberNameEditPlan`, owner 24 Nov: a name belongs to each
    /// organisation separately). The open organisation's entry is always written (`memberNameWriteFields`), so no
    /// other company ever reads this edit; only in the person's home organisation (the one their users document names)
    /// does the users document take the name as well. An entry is never removed by an edit. Without `previous` (a
    /// profile being created) the users document takes the name as before.
    func nameEditPlan(
        subjectUserId: String,
        firstName: String,
        surname: String,
        previous: AppUser?,
        homeOrganizationId: String?
    ) throws -> NameEditPlan {
        try checkPersonSaveCompany()
        let trimmedFirst = firstName.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSurname = surname.trimmingCharacters(in: .whitespacesAndNewlines)
        let asBefore = NameEditPlan(accountFirstName: trimmedFirst, accountSurname: trimmedSurname, entryRef: nil, entryFields: nil, deleteEntry: false, target: "account")
        let organizationId = currentOrganization?.firestoreDocumentId ?? ""
        guard let previous else { return asBefore }
        let changed = previous.firstName != trimmedFirst || previous.surname != trimmedSurname
        let account = MemberNameOverlay.accountName(previous)
        let keepAccount = NameEditPlan(accountFirstName: account.firstName, accountSurname: account.surname, entryRef: nil, entryFields: nil, deleteEntry: false, target: "organization")
        // Review of #442 (fail closed): a name belongs to an organisation. With none open, or when the script does not
        // answer, the users document keeps its name and a changed name is refused — never written to the account alone.
        guard !organizationId.isEmpty else {
            if changed { throw NSError(domain: "MemberNames", code: 3, userInfo: [NSLocalizedDescriptionKey: "Open the company first, then change the name there."]) }
            return keepAccount
        }
        guard let edit = CanonicalBusinessEngine.memberNameEditPlan(organizationId: organizationId, homeOrganizationId: homeOrganizationId) else {
            if changed { throw CanonicalWriteUnavailableError(function: "memberNameEditPlan") }
            return keepAccount
        }
        var plan = edit.writeAccount ? asBefore : keepAccount
        guard changed, edit.writeEntry else { return plan }
        if let message = CanonicalBusinessEngine.memberNameValidationError(firstName: trimmedFirst, surname: trimmedSurname) {
            throw NSError(domain: "MemberNames", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
        guard var fields = CanonicalBusinessEngine.memberNameWriteFields(firstName: trimmedFirst, surname: trimmedSurname, writerUserId: auth.currentUser?.uid) else {
            throw CanonicalWriteUnavailableError(function: "memberNameWriteFields")
        }
        fields["updatedAt"] = FieldValue.serverTimestamp()
        plan.entryRef = db.collection("organizations").document(organizationId)
            .collection(CanonicalBusinessEngine.memberNamesCollection).document(subjectUserId)
        plan.entryFields = fields
        return plan
    }

    /// The home organisation a name edit is judged against (review of #442, fail closed): the one this device holds,
    /// else the stored users document's (read now). Nil when unknown — `memberNameEditPlan` then writes this
    /// organisation's entry only, never the account's name.
    func homeOrganizationForNameEdit(userId: String, known: String?) async -> String? {
        if let known, !known.trimmingCharacters(in: .whitespaces).isEmpty { return known }
        if userId == auth.currentUser?.uid, let shared = sharedUserOrganizationId, !shared.isEmpty { return shared }
        guard let snap = try? await db.collection("users").document(userId).getDocument(), snap.exists,
              let data = snap.data() else { return nil }
        if let text = data["organizationId"] as? String { return text }
        if let ref = data["organizationId"] as? DocumentReference { return ref.documentID }
        return nil
    }

    /// A refused `memberNames` write reads as the rulebook's message; any other error (offline, network) is kept.
    static func memberNameWriteError(_ error: Error) -> Error {
        let ns = error as NSError
        if ns.domain == FirestoreErrorDomain, ns.code == FirestoreErrorCode.permissionDenied.rawValue {
            return NSError(domain: "MemberNames", code: 2, userInfo: [NSLocalizedDescriptionKey: CanonicalBusinessEngine.memberNameRefusedMessage])
        }
        return error
    }

    /// Commits a plan's entry write on its own (`saveUser`, whose users write is its own batch with the pay profile):
    /// after the users write, which never carries the company's name, so a refusal leaves both as they were.
    func commitNameEntry(_ plan: NameEditPlan) async throws {
        guard let ref = plan.entryRef else { return }
        do {
            if let fields = plan.entryFields {
                try await ref.setData(fields)
            } else if plan.deleteEntry {
                try await ref.delete()
            }
        } catch {
            // A home edit's entry removal by someone the rules refuse leaves the company's entry in place.
            if plan.deleteEntry { return }
            throw Self.memberNameWriteError(error)
        }
    }

    func saveUser(_ user: AppUser, previous: AppUser? = nil) async throws {
        // RULEBOOK 1.81.0 §11: outside the home organisation the name goes to this company's entry; the users document
        // write below keeps the users document's own name.
        var user = user
        let home: String? = previous == nil ? nil : await homeOrganizationForNameEdit(userId: user.id, known: user.storedOrganizationId)
        let namePlan = try nameEditPlan(
            subjectUserId: user.id,
            firstName: user.firstName,
            surname: user.surname,
            previous: previous,
            homeOrganizationId: home
        )
        user.firstName = namePlan.accountFirstName
        user.surname = namePlan.accountSurname
        let previousAccount: AppUser? = previous.map { row in
            var copy = row
            let base = MemberNameOverlay.accountName(row)
            copy.firstName = base.firstName
            copy.surname = base.surname
            return copy
        }
        try await saveUserDocument(user, previous: previousAccount)
        // The users document write never carries this company's name, so writing the entry after it is safe on its
        // own (its batch holds the pay profile; the entry cannot join it).
        try await commitNameEntry(namePlan)
    }

    private func saveUserDocument(_ user: AppUser, previous: AppUser?) async throws {
        // 1.189.0 §8: this company's pay is never compared with the pay on the account of somebody of another company.
        let bothHere = user.otherCompanyPay != nil && previous?.otherCompanyPay != nil
        let user = bothHere ? user : user.withAccountPay
        let previous = bothHere ? previous : previous?.withAccountPay
        // The leave figures this editor changed are the person's own even while the defaults were pending.
        var editedLeave: [String] = []
        if let previous, previous.id == user.id {
            if previous.annualLeaveDaysPerYear != user.annualLeaveDaysPerYear { editedLeave.append("annualLeaveDaysPerYear") }
            if previous.annualLeaveYearStartMonth != user.annualLeaveYearStartMonth { editedLeave.append("annualLeaveYearStartMonth") }
            if previous.annualLeaveYearEndMonth != user.annualLeaveYearEndMonth { editedLeave.append("annualLeaveYearEndMonth") }
            if previous.annualLeaveCarriesOver != user.annualLeaveCarriesOver { editedLeave.append("annualLeaveCarriesOver") }
        }
        let payload = Self.userDocumentPayload(user, editedLeaveFields: editedLeave)
        if sessionsAreSeparate(for: user) {
            var membershipPayload = payload
            membershipPayload["updatedAt"] = Timestamp(date: Date())
            try await saveSeparateDeviceSession(user, payload: membershipPayload)
            return
        }
        let ref = db.collection("users").document(user.id)
        let uid = auth.currentUser?.uid
        let baseline: [String: Any]
        if let previous, previous.id == user.id {
            baseline = Self.userDocumentPayload(previous, editedLeaveFields: editedLeave)
        } else {
            let snapshot = try await ref.getDocument(source: .server)
            guard snapshot.exists, let stored = snapshot.data() else {
                let create = Self.userCreatePayload(
                    payload,
                    userId: user.id,
                    signedInUid: uid,
                    isOrganizationCreator: isOpenOrganizationCreator(uid: uid, organizationId: user.organizationId),
                    passwordSet: user.passwordSet
                )
                // RULEBOOK 1.26.0 §8 `CanonicalBusinessEngine.sharedDocumentPayWrite`: with `privatePay` on the new
                // users document carries no pay; the pay goes to `payProfiles/{uid}` once the document exists.
                let privatePay = SecuritySwitchContext.privatePay
                try await ref.setData(WriteMetadata.stamped(
                    CanonicalBusinessEngine.sharedDocumentPayWrite(create, privatePay: privatePay),
                    userId: uid
                ))
                if privatePay { try await writePayProfileOnly(subjectId: user.id, profileWrite: create) }
                return
            }
            baseline = Self.userDocumentPayload(Self.parseAppUserDocument(userId: user.id, data: stored))
        }
        guard let write = CanonicalBusinessEngine.peopleDocumentWrite("userProfileWriteFields", before: baseline, next: payload) else {
            throw CanonicalWriteUnavailableError(function: "userProfileWriteFields")
        }
        var changes = write.firestoreFields(from: payload)
        changes.removeValue(forKey: "organizationId")
        changes.removeValue(forKey: "createdAt")
        if user.id == uid {
            for key in Self.ownProfileForbiddenFields { changes.removeValue(forKey: key) }
        }
        if changes["profilePhotoURL"] is FieldValue {
            changes.removeValue(forKey: "profilePhotoURL")
        }
        guard !changes.isEmpty else { return }
        // RULEBOOK 1.13.0 §8 (Q1 step B): changed pay / employment fields go to the pay profile in the same batch.
        try await updateUserDocumentWithPayProfile(userId: user.id, payload: WriteMetadata.stamped(changes, userId: uid))
    }

    /// True when this phone is in a different company from `users/{uid}.organizationId`.
    private func sessionsAreSeparate(for user: AppUser) -> Bool {
        guard user.id == auth.currentUser?.uid,
              let shared = sharedUserOrganizationId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !shared.isEmpty else { return false }
        return !organizationIdsMatch(shared, user.organizationId)
    }

    /// Writes the phone's profile onto `orgMemberships/{org}` and leaves the shared user document's company alone.
    /// Name, email, and phone still update on `users/{uid}` so a profile save sticks.
    private func saveSeparateDeviceSession(_ user: AppUser, payload: [String: Any]) async throws {
        try await patchUserIdentity(
            userId: user.id,
            firstName: user.firstName,
            surname: user.surname,
            email: user.email,
            mobileNumber: user.mobileNumber,
            nameAlreadyRouted: true
        )
        // RULEBOOK 1.10.0 §14: the person never rewrites their own membership (role and permissions are an admin's,
        // `orgMembershipWriteFields`); only the identity fields above are saved.
        _ = payload
        deviceSessionProfile = user
    }

    /// The identity fields a profile save writes, as native Firestore values ("no phone" is `FieldValue.delete()`).
    static func userIdentityPayload(firstName: String, surname: String, email: String, mobileNumber: String?) -> [String: Any] {
        let trimmedFirst = firstName.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSurname = surname.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let display = [trimmedFirst, trimmedSurname].filter { !$0.isEmpty }.joined(separator: " ")
        var payload: [String: Any] = [
            "firstName": trimmedFirst,
            "surname": trimmedSurname,
            "lastName": trimmedSurname,
            "email": trimmedEmail,
        ]
        if !display.isEmpty {
            payload["name"] = display
            payload["displayName"] = display
        }
        let trimmedMobile = mobileNumber?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        payload["mobileNumber"] = trimmedMobile.isEmpty ? FieldValue.delete() as Any : trimmedMobile as Any
        return payload
    }

    /// The identity fields of a profile save that changed against the copy the editor loaded (`previous`):
    /// `userProfileWriteFields` (RULEBOOK §1 partial writes; the name fields travel together as its name group). With
    /// no loaded copy, every identity field. Nil when the script did not answer.
    static func userIdentityChanges(
        firstName: String,
        surname: String,
        email: String,
        mobileNumber: String?,
        previous: AppUser?
    ) -> [String: Any]? {
        let next = userIdentityPayload(firstName: firstName, surname: surname, email: email, mobileNumber: mobileNumber)
        guard let previous else { return next }
        let before = userIdentityPayload(
            firstName: previous.firstName,
            surname: previous.surname,
            email: previous.email,
            mobileNumber: previous.mobileNumber
        ).filter { !($0.value is FieldValue) }
        guard let write = CanonicalBusinessEngine.peopleDocumentWrite("userProfileWriteFields", before: before, next: next) else {
            return nil
        }
        return write.firestoreFields(from: next)
    }

    /// Name, email, and phone only. Does not touch organisation, role, or permission flags. Sends only the fields that
    /// changed against `previous` (the profile the editor loaded), never all of them (RULEBOOK §1; a full identity
    /// write cost the rules evaluation on every save).
    func patchUserIdentity(
        userId: String,
        firstName: String,
        surname: String,
        email: String,
        mobileNumber: String?,
        previous: AppUser? = nil,
        nameAlreadyRouted: Bool = false
    ) async throws {
        // RULEBOOK 1.81.0 §11 (`nameEditPlan`): outside the home organisation the users document keeps its name and
        // this company's entry is written in the same batch.
        var plan: NameEditPlan? = nil
        var names = (firstName: firstName, surname: surname)
        if !nameAlreadyRouted {
            let home: String? = previous == nil ? nil : await homeOrganizationForNameEdit(userId: userId, known: previous?.storedOrganizationId)
            let routed = try nameEditPlan(
                subjectUserId: userId,
                firstName: firstName,
                surname: surname,
                previous: previous,
                homeOrganizationId: home
            )
            plan = routed
            names = (routed.accountFirstName, routed.accountSurname)
        }
        let previous: AppUser? = previous.map { row in
            var copy = row
            let base = MemberNameOverlay.accountName(row)
            copy.firstName = base.firstName
            copy.surname = base.surname
            return copy
        }
        guard let changes = Self.userIdentityChanges(
            firstName: names.firstName,
            surname: names.surname,
            email: email,
            mobileNumber: mobileNumber,
            previous: previous
        ) else {
            throw CanonicalWriteUnavailableError(function: "userProfileWriteFields")
        }
        let batch = db.batch()
        var writes = 0
        // RULEBOOK 1.195.0 §11: in a company that is not their own the mobile number is that company's, on its record.
        let details = changes.isEmpty ? nil : try await memberDetailsRoute(
            userId: userId, payload: WriteMetadata.stamped(changes, userId: auth.currentUser?.uid)
        )
        if let details {
            if addMemberDetails(details, to: batch, userId: userId) { writes += 1 }
        } else if !changes.isEmpty {
            batch.updateData(WriteMetadata.stamped(changes, userId: auth.currentUser?.uid), forDocument: db.collection("users").document(userId))
            writes += 1
        }
        if let plan, let ref = plan.entryRef {
            if let fields = plan.entryFields {
                batch.setData(fields, forDocument: ref)
                writes += 1
            } else if plan.deleteEntry {
                batch.deleteDocument(ref)
                writes += 1
            }
        }
        guard writes > 0 else { return }
        do {
            try await batch.commit()
        } catch {
            // A refused home-company entry removal must not lose the users document edit: retry without it.
            if let plan, plan.deleteEntry, details == nil, !changes.isEmpty {
                try await db.collection("users").document(userId)
                    .updateData(WriteMetadata.stamped(changes, userId: auth.currentUser?.uid))
                return
            }
            throw plan?.entryFields != nil ? Self.memberNameWriteError(error) : error
        }
    }

    // MARK: - Sensitive profile (users/{uid}/private/taxIds)

    private func sensitiveProfileRef(userId: String) -> DocumentReference? {
        let trimmed = userId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let path = CanonicalBusinessEngine.sensitiveProfileDocPath(userId: trimmed) else { return nil }
        return db.document(path)
    }

    /// UTR and VAT number through `resolveSensitiveProfile`: the private document once it exists, else the legacy
    /// fields still on users/{uid}. Callers check `canViewSensitiveProfile` first; the rules refuse anyone else.
    func loadSensitiveProfile(userId: String, legacyUser: [String: Any]?) async throws -> CanonicalBusinessEngine.CanonicalSensitiveProfile? {
        guard let ref = sensitiveProfileRef(userId: userId) else { return nil }
        let snapshot = try await ref.getDocument()
        let privateDoc: [String: Any]? = snapshot.exists ? (snapshot.data() ?? [:]) : nil
        return CanonicalBusinessEngine.resolveSensitiveProfile(privateDoc: privateDoc, legacyUser: legacyUser)
    }

    /// Writes users/{uid}/private/taxIds from `sensitiveProfileWriteFields` (blank clears), then removes the legacy
    /// fields from users/{uid}. Does not send role, permissions, or organizationId. A number that is nil was not touched and
    /// stays as it is stored now (`TaxIdsSave`). Returns the numbers as they then stand.
    @discardableResult
    func saveSensitiveProfile(userId: String, utrNumber: String?, vatNumber: String?) async throws -> CanonicalBusinessEngine.CanonicalSensitiveProfile {
        guard let ref = sensitiveProfileRef(userId: userId),
              let signedIn = auth.currentUser?.uid,
              let write = CanonicalBusinessEngine.sensitiveProfileWriteFields(
                utrNumber: utrNumber,
                vatNumber: vatNumber,
                updatedByUserId: signedIn
              ) else {
            throw NSError(
                domain: "FirebaseBackend",
                code: 400,
                userInfo: [NSLocalizedDescriptionKey: "Could not save UTR and VAT number. Try again."]
            )
        }
        guard write.ok, let fields = write.fields else {
            let limit = CanonicalBusinessEngine.sensitiveValueMax ?? 20
            let message = write.error == "too_long"
                ? "UTR and VAT number can be up to \(limit) characters each."
                : "Could not save UTR and VAT number. Try again."
            throw NSError(domain: "FirebaseBackend", code: 400, userInfo: [NSLocalizedDescriptionKey: message])
        }
        let userRef = db.collection("users").document(userId.trimmingCharacters(in: .whitespacesAndNewlines))
        var saved = ["utrNumber": fields.utrNumber, "vatNumber": fields.vatNumber]
        if utrNumber == nil || vatNumber == nil {
            saved = try await TaxIdsSave.write(
                db: db, ref: ref, userRef: userRef, utrNumber: utrNumber, vatNumber: vatNumber, updatedByUserId: signedIn
            )
        } else {
            // RULEBOOK 1.9.0 §12: the whole private document is `taxIdsDocumentFields` (its only fields), written with a
            // set without merge plus the server `updatedAt`.
            var document = CanonicalBusinessEngine.taxIdsDocumentFields(
                utrNumber: utrNumber,
                vatNumber: vatNumber,
                updatedByUserId: signedIn
            ) ?? [
                "utrNumber": fields.utrNumber,
                "vatNumber": fields.vatNumber,
                "updatedByUserId": fields.updatedByUserId
            ]
            document["updatedAt"] = FieldValue.serverTimestamp()
            try await ref.setData(document)
        }
        do {
            try await userRef.updateData([
                "utrNumber": FieldValue.delete(),
                "vatNumber": FieldValue.delete()
            ])
        } catch {
            // The private document already wins on read; the legacy copy is cleared on the next save.
            print("🔥🔥🔥 DEBUG: Could not clear legacy tax fields: \((error as NSError).code)")
        }
        return .init(utrNumber: saved["utrNumber"] ?? "", vatNumber: saved["vatNumber"] ?? "", source: "private")
    }

    /// Timesheets toggle only. Does not send role, permissions, or organizationId.
    func patchOwnUserTimesheetsEnabled(userId: String, enabled: Bool) async throws {
        let trimmed = userId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw NSError(
                domain: "FirebaseBackend",
                code: 400,
                userInfo: [NSLocalizedDescriptionKey: "Timesheets setting needs a user id."]
            )
        }
        try await updateUserFields(userId: trimmed, [
            "timesheetsEnabled": enabled,
            "updatedAt": Timestamp(date: Date())
        ])
    }

    /// The acceptance write web `LegalPackGate` makes (`updateDoc` on `users/{uid}`): `policyAccepted: true`,
    /// `policyAcceptedAt`, `legalPackVersion`, `legalPackAcceptedAt`, `legalAcceptances`, plus `WriteMetadata`
    /// (`updatedAt`, `updatedBy`, `updatedFrom: "ios"`). `legalPackNeedsAcceptance` reads `policyAccepted` first, so a
    /// write without it brings the gate back on the next launch. Top-level keys only (no dotted keys).
    /// RULEBOOK 1.32.0: the acceptance fields and `updatedBy` / `updatedFrom` come from `legalPackAcceptanceWriteFields`
    /// (`CustomerLegalPack.acceptanceWriteFields`); nil when it gives none (blank user id, script not loaded).
    static func legalPackAcceptanceWrite(
        userId: String,
        email: String,
        organizationName: String,
        authorisedToBind: Bool,
        acceptedAt: Date,
        signedInUserId: String?
    ) -> [String: Any]? {
        guard var fields = CustomerLegalPack.acceptanceWriteFields(userId: userId, acceptedAt: Timestamp(date: acceptedAt)) else {
            return nil
        }
        fields["legalAcceptances"] = [
            "saas": true,
            "dpa": true,
            "aup": true,
            "privacy": true,
            "authorisedToBind": authorisedToBind,
            "organizationName": organizationName,
            "email": email,
            "userId": userId,
        ] as [String: Any]
        return WriteMetadata.stamped(fields, userId: signedInUserId)
    }

    /// Partial update of `users/{uid}` only (never the membership row, never a full profile save), so a phone open in
    /// a company other than `users/{uid}.organizationId` stores the acceptance too.
    func recordLegalPackAcceptance(
        userId: String,
        email: String,
        organizationName: String,
        authorisedToBind: Bool,
        acceptedAt: Date = Date()
    ) async throws {
        guard let write = Self.legalPackAcceptanceWrite(
            userId: userId,
            email: email,
            organizationName: organizationName,
            authorisedToBind: authorisedToBind,
            acceptedAt: acceptedAt,
            signedInUserId: auth.currentUser?.uid
        ) else {
            throw NSError(
                domain: "FirebaseBackend",
                code: 400,
                userInfo: [NSLocalizedDescriptionKey: "Could not record your acceptance."]
            )
        }
        try await db.collection("users").document(userId).updateData(write)
    }

    /// Permission flags that differ, plus `updatedAt`. Never writes `organizationId` or `isSuperAdmin`.
    /// A save of the signed-in user also omits `role`, `adminAccess`, and `permissions.adminAccess`.
    func patchChangedUserPermissions(
        userId: String,
        previous: UserPermissions,
        updated: UserPermissions,
        previousRole: UserRole,
        nextRole: UserRole?
    ) async throws {
        let trimmed = userId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw NSError(
                domain: "FirebaseBackend",
                code: 400,
                userInfo: [NSLocalizedDescriptionKey: "Permissions need a user id."]
            )
        }
        let isSelf = auth.currentUser?.uid == trimmed
        var payload: [String: Any] = [:]
        let flags: [(String, Bool, Bool)] = [
            ("adminAccess", previous.adminAccess, updated.adminAccess),
            ("manager", previous.manager, updated.manager),
            ("operatives", previous.operatives, updated.operatives),
            ("skills", previous.skills, updated.skills),
            ("qualifications", previous.qualifications, updated.qualifications),
            ("materials", previous.materials, updated.materials),
            ("projects", previous.projects, updated.projects),
            ("smallWorks", previous.smallWorks, updated.smallWorks),
            ("operativeMode", previous.operativeMode, updated.operativeMode),
            ("annualLeaveSelfBook", previous.annualLeaveSelfBook, updated.annualLeaveSelfBook),
            ("timesheetSelfSign", previous.timesheetSelfSign, updated.timesheetSelfSign),
            ("weeklyReports", previous.weeklyReports, updated.weeklyReports),
            ("dailyOverview", previous.dailyOverview, updated.dailyOverview),
            ("subContractors", previous.subContractors, updated.subContractors),
            ("siteAudit", previous.siteAudit, updated.siteAudit),
            ("wholesalersOrderHistory", previous.wholesalersOrderHistory, updated.wholesalersOrderHistory),
        ]
        for (key, oldValue, newValue) in flags where oldValue != newValue {
            if isSelf && key == "adminAccess" { continue }
            payload[key] = newValue
            payload["permissions.\(key)"] = newValue
        }
        if !isSelf, let nextRole, nextRole != previousRole {
            payload["role"] = nextRole.rawValue
        }
        // RULEBOOK 1.28.0 §11 `keepStoredLockedPermissions`: a toggle locked for the stored level is never written, and
        // a change away from admin never writes Timesheet self-sign (the stored value stays underneath). The script only
        // drops keys from a flat payload, so the keys it kept are sent with their original Swift values.
        if !payload.isEmpty,
           let kept = CanonicalBusinessEngine.keepStoredLockedPermissions(
               before: CanonicalBusinessEngine.permissionSubject(
                   permissions: previous,
                   role: previousRole.rawValue,
                   isSuperAdmin: false
               ),
               next: payload
           ) {
            payload = payload.filter { kept[$0.key] != nil }
        }
        guard !payload.isEmpty else { return }
        payload["updatedAt"] = Timestamp(date: Date())
        try await db.collection("users").document(trimmed).updateData(payload)
    }

    /// Patch-only annual leave entitlement. Does not write organizationId.
    func updateAnnualLeaveEntitlement(
        userId: String,
        daysPerYear: Double,
        startMonth: Int,
        endMonth: Int,
        carriesOver: Bool,
        yearAllowance: Double? = nil,
        yearAllowanceKey: String? = nil,
        writeYearAllowance: Bool = false,
        fields: Set<String>? = nil
    ) async throws {
        var payload: [String: Any] = [
            "annualLeaveDaysPerYear": AnnualLeavePolicy.clampDaysPerYear(daysPerYear),
            "annualLeaveYearStartMonth": AnnualLeavePolicy.clampMonth(startMonth),
            "annualLeaveYearEndMonth": AnnualLeavePolicy.clampMonth(endMonth),
            "annualLeaveCarriesOver": carriesOver,
            "updatedAt": Timestamp(date: Date()),
        ]
        // Review of #258: only the figures the editor changed (rulebook §1; `fields` nil = all four, as before).
        if let fields {
            for key in ["annualLeaveDaysPerYear", "annualLeaveYearStartMonth", "annualLeaveYearEndMonth", "annualLeaveCarriesOver"]
            where !fields.contains(key) {
                payload.removeValue(forKey: key)
            }
        }
        if writeYearAllowance, let yearAllowance, let yearAllowanceKey, !yearAllowanceKey.isEmpty {
            payload["annualLeaveYearAllowance"] = yearAllowance
            payload["annualLeaveYearAllowanceKey"] = yearAllowanceKey
        }
        guard payload.keys.contains(where: { $0 != "updatedAt" }) else { return }
        try await updateUserFields(userId: userId, payload)
    }

    /// Patch-only: show or hide annual leave in the app. Does not write organizationId.
    /// RULEBOOK 1.13.0 §4.4: `users/{uid}.employmentStartDate` (`YYYY-MM-DD`), or deleted when blank.
    func updateEmploymentStartDate(userId: String, dayKey: String?) async throws {
        let value: Any = dayKey.map { $0 as Any } ?? FieldValue.delete()
        try await updateUserFields(
            userId: userId, WriteMetadata.stamped(["employmentStartDate": value], userId: auth.currentUser?.uid)
        )
    }

    func updateAnnualLeaveEnabled(userId: String, enabled: Bool) async throws {
        let payload: [String: Any] = [
            "annualLeaveEnabled": enabled,
            "updatedAt": Timestamp(date: Date()),
        ]
        try await updateUserFields(userId: userId, payload)
    }

    /// Employment fields only, plus `updatedAt`. Does not write organizationId.
    /// `timesheetsEnabled` is included only when the caller passes it (admin saves). Manager patches omit it so the operative allow-list still matches.
    func updateUserEmploymentType(
        userId: String,
        employmentType: EmploymentType,
        transitionFrom: EmploymentType? = nil,
        effectiveAt: Date? = nil,
        timesheetsEnabled: Bool? = nil
    ) async throws {
        var payload: [String: Any] = [
            "employmentType": employmentType.rawValue,
            "updatedAt": Timestamp(date: Date()),
        ]
        if let transitionFrom {
            payload["employmentTypeTransitionFrom"] = transitionFrom.rawValue
        } else {
            payload["employmentTypeTransitionFrom"] = FieldValue.delete()
        }
        if let effectiveAt {
            payload["employmentTypeEffectiveAt"] = Timestamp(date: effectiveAt)
        } else {
            payload["employmentTypeEffectiveAt"] = FieldValue.delete()
        }
        if let timesheetsEnabled {
            payload["timesheetsEnabled"] = timesheetsEnabled
        }
        // RULEBOOK 1.13.0 §8 (Q1 step B): employment type goes to the pay profile in the same batch.
        try await updateUserDocumentWithPayProfile(userId: userId, payload: payload)
    }

    /// Keeps `organizations/{orgId}/userEmails/{email}` aligned when a member’s profile email changes.
    func reconcileUserEmailIndex(organizationId: String, userId: String, oldEmailNormalized: String, newEmail: String, oldClaimIsTheirs: Bool) async throws {
        let orgId = try await ensureReadableOrganization(organizationId)
        let newNorm = newEmail.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let oldNorm = oldEmailNormalized.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newNorm.isEmpty else { return }
        let orgRef = db.collection("organizations").document(orgId)
        // RULEBOOK 1.186.0 §11: a colleague's claim on the address they shared stays.
        if oldNorm != newNorm, !oldNorm.isEmpty, oldClaimIsTheirs {
            try? await orgRef.collection("userEmails").document(oldNorm).delete()
        }
        try await orgRef.collection("userEmails").document(newNorm).setData(["userId": userId], merge: true)
    }

    /// Sends a verification link to `newEmail`. After the user completes it, Firebase Authentication updates the **sign-in** email. Only valid for `auth.currentUser`.
    func sendVerifyBeforeUpdateEmail(to newEmail: String) async throws {
        let trimmed = newEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let user = auth.currentUser else {
            throw NSError(
                domain: "FirebaseBackend",
                code: 401,
                userInfo: [NSLocalizedDescriptionKey: "You must be signed in to update the sign-in email."]
            )
        }
        try await user.sendEmailVerification(beforeUpdatingEmail: trimmed, actionCodeSettings: nil)
        // Remembered on this device only, so the profile follows once Auth has changed (never an admin's edit).
        UserDefaults.standard.set(trimmed.lowercased(), forKey: Self.pendingSignInEmailKey(uid: user.uid))
    }

    nonisolated static func pendingSignInEmailKey(uid: String) -> String {
        "pending_signin_email_\(uid)"
    }

    /// RULEBOOK 1.12.0 §14, §16: the person's own `users/{uid}.email` changes only to their signed-in Auth email,
    /// after Firebase Auth has changed it (verify-before-update, then the next sign-in). When this device asked for
    /// that change and the Auth email is now the requested one, the profile (and the organisation `userEmails`
    /// claim) take it. Anything else — an admin's edit in Manage Users, a request from another device — is left alone.
    func syncSignedInEmailToProfileIfNeeded(userId: String, storedData: [String: Any]) async {
        let key = Self.pendingSignInEmailKey(uid: userId)
        guard let pending = UserDefaults.standard.string(forKey: key), !pending.isEmpty,
              let authUser = auth.currentUser, authUser.uid == userId,
              let authEmail = authUser.email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              authEmail == pending else { return }
        let stored = (storedData["email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        guard !stored.isEmpty else { return }
        guard stored != authEmail else {
            UserDefaults.standard.removeObject(forKey: key)
            return
        }
        // RULEBOOK 1.13.0 §14 `signInEmailSyncWrites`: the users email follows the verified token email, and the
        // organisation `userEmails` claim moves with it (the rules let the person delete their own old claim).
        let orgId = organizationIdFromFirestore(storedData["organizationId"])
        guard let plan = CanonicalBusinessEngine.signInEmailSyncWrites(
            userId: userId,
            organizationId: orgId,
            tokenEmail: authEmail,
            tokenEmailVerified: authUser.isEmailVerified,
            storedEmail: stored
        ) else { return }
        do {
            try await db.collection("users").document(userId)
                .updateData(WriteMetadata.stamped(["email": plan.email], userId: userId))
            UserDefaults.standard.removeObject(forKey: key)
            if let path = plan.claimSetPath, let claimUser = plan.claimSetUserId {
                try? await db.document(path).setData(["userId": claimUser], merge: true)
            }
            if let path = plan.claimDeletePath, path != plan.claimSetPath {
                try? await db.document(path).delete()
            }
        } catch {
            NSLog("SIGN_IN_EMAIL_SYNC_SKIPPED %@", error.localizedDescription)
        }
    }
    
    /// A photo upload stores the fresh download URL and `profilePhotoUpdatedAt`, which tells every screen
    /// and web the picture changed (RULEBOOK §12, as web `SettingsScreen` writes it).
    func updateUserProfilePhotoURL(userId: String, url: String?) async throws {
        var payload: [String: Any] = [:]
        if let url = url?.trimmingCharacters(in: .whitespacesAndNewlines), !url.isEmpty {
            payload["profilePhotoURL"] = url
        } else {
            payload["profilePhotoURL"] = FieldValue.delete()
        }
        payload["profilePhotoUpdatedAt"] = FieldValue.serverTimestamp()
        try await updateUserFields(userId: userId, WriteMetadata.stamped(payload, userId: auth.currentUser?.uid))
    }

    func updateUserStaffTradeMetadata(userId: String, tradeTypePreset: String?, tradeTypeCustom: String?) async throws {
        var payload: [String: Any] = [
            "updatedAt": Timestamp(date: Date())
        ]
        let p = tradeTypePreset?.trimmingCharacters(in: .whitespacesAndNewlines)
        let c = tradeTypeCustom?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let p, !p.isEmpty {
            payload["tradeTypePreset"] = p
        } else {
            payload["tradeTypePreset"] = FieldValue.delete()
        }
        if let c, !c.isEmpty {
            payload["tradeTypeCustom"] = c
        } else {
            payload["tradeTypeCustom"] = FieldValue.delete()
        }
        try await updateUserFields(userId: userId, payload)
    }

    /// `payBasis` plus exactly one of `dayRate` / `hourlyRate`, the other deleted (RULEBOOK §8, `exclusiveRates`).
    /// `amount` nil clears the rate: all three fields are deleted, as web `applyExclusiveRateFields` does.
    static func exclusivePayFields(payBasis: String?, amount: Double?) -> [String: Any] {
        guard let amount, amount.isFinite else {
            return ["payBasis": FieldValue.delete(), "dayRate": FieldValue.delete(), "hourlyRate": FieldValue.delete()]
        }
        let requested = payBasis == "hourly" ? "hourly" : "day"
        let pay = CanonicalBusinessEngine.exclusiveRates(
            payBasis: requested,
            dayRate: requested == "day" ? amount : nil,
            hourlyRate: requested == "hourly" ? amount : nil
        )
        if (pay?.payBasis ?? requested) == "hourly" {
            return ["payBasis": "hourly", "hourlyRate": pay?.hourlyRate ?? amount, "dayRate": FieldValue.delete()]
        }
        return ["payBasis": "day", "dayRate": pay?.dayRate ?? amount, "hourlyRate": FieldValue.delete()]
    }

    /// Patch-only update for operative profile metadata managed from Manage Users.
    /// Writes only targeted fields (line manager, and the rate when `updateDayRate`) plus `WriteMetadata`.
    /// `dayRate` is the amount for `payBasis` (`day` when nil).
    func updateOperativeProfileMetadata(
        userId: String,
        assignedManagerUserId: String?,
        assignedManagerUserIds: [String]? = nil,
        hasNoLineManager: Bool? = nil,
        dayRate: Double?,
        updateDayRate: Bool = true,
        writeLineManager: Bool = true,
        payBasis: String? = nil,
        historyRows: [CanonicalBusinessEngine.CanonicalPayRateHistoryWrite] = [],
        memberLineManagerRecord: (organizationId: String, fields: [String: Any])? = nil
    ) async throws {
        var payload: [String: Any] = [:]
        if writeLineManager {
            let ids: [String] = {
                if hasNoLineManager == true { return [] }
                if let assignedManagerUserIds {
                    return assignedManagerUserIds
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                }
                if let managerId = assignedManagerUserId?.trimmingCharacters(in: .whitespacesAndNewlines), !managerId.isEmpty {
                    return [managerId]
                }
                return []
            }()
            if ids.isEmpty {
                payload["assignedManagerUserId"] = FieldValue.delete()
                payload["assignedManagerUserIds"] = FieldValue.delete()
            } else {
                payload["assignedManagerUserId"] = ids[0]
                payload["assignedManagerUserIds"] = ids
            }
        }
        if updateDayRate {
            for (key, value) in Self.exclusivePayFields(payBasis: payBasis, amount: dayRate) {
                payload[key] = value
            }
        }
        try await commitProfileWithPayHistory(
            userId: userId,
            payload: payload,
            historyRows: historyRows,
            memberLineManagerRecord: memberLineManagerRecord
        )
    }

    /// Rate-only patch on `users/{uid}`: `payBasis` plus one amount (`exclusivePayFields`) and `WriteMetadata`.
    func updateUserDayRateMetadata(
        userId: String,
        dayRate: Double?,
        payBasis: String? = nil,
        historyRows: [CanonicalBusinessEngine.CanonicalPayRateHistoryWrite] = []
    ) async throws {
        let payload = Self.exclusivePayFields(payBasis: payBasis, amount: dayRate)
        try await commitProfileWithPayHistory(userId: userId, payload: payload, historyRows: historyRows)
    }

    /// RULEBOOK 1.10.0 §8: the profile update and its `payRateChangeWrites` history rows in one batch, so a refused
    /// profile write leaves no history row (and a refused history row no profile change).
    /// RULEBOOK 1.88.0 §8, §11: `memberLineManagerRecord` (this company's line manager for a member whose home is
    /// another company, `memberLineManagerWriteFields`) is set whole on `organizations/{orgId}/memberLineManagers/{uid}`
    /// in the SAME batch, with the server `updatedAt`, so the profile, its pay history and the record land together.
    private func commitProfileWithPayHistory(
        userId: String,
        payload: [String: Any],
        historyRows: [CanonicalBusinessEngine.CanonicalPayRateHistoryWrite],
        memberLineManagerRecord: (organizationId: String, fields: [String: Any])? = nil
    ) async throws {
        try checkPersonSaveCompany()
        let uid = auth.currentUser?.uid
        let userRef = db.collection("users").document(userId)
        let batch = db.batch()
        if let record = memberLineManagerRecord {
            var fields = record.fields
            fields["updatedAt"] = FieldValue.serverTimestamp()
            let recordRef = db.collection("organizations").document(record.organizationId)
                .collection(CanonicalBusinessEngine.memberLineManagersCollection).document(userId)
            batch.setData(fields, forDocument: recordRef)
        }
        // RULEBOOK 1.26.0 §8 `CanonicalBusinessEngine.sharedDocumentPayWrite`: pay stays off `users/{uid}` while
        // `privatePay` is on for the organisation (unchanged while it is off).
        // 1.189.0 `payKeptInCompanyProfile`: nor is it ever put on the account of somebody whose own company is another one.
        let shared = CanonicalBusinessEngine.sharedDocumentPayWrite(payload, privatePay: payKeptInCompanyProfile(userId: userId))
        if Self.hasFieldsBesidesMetadata(shared) {
            batch.updateData(WriteMetadata.stamped(shared, userId: uid), forDocument: userRef)
        }
        // RULEBOOK 1.13.0 §8 (Q1 step B): the pay fields go to `payProfiles/{uid}` in the same batch
        // (`payProfileWriteFieldsFromProfileWrite`).
        addPayProfileWrite(to: batch, subjectId: userId, profileWrite: payload)
        guard !historyRows.isEmpty, let orgId = currentOrganization?.firestoreDocumentId else {
            try await commitPayBatch(batch)
            return
        }
        for row in historyRows {
            let fields: [String: Any] = [
                "dayRate": row.dayRate.map { $0 as Any } ?? NSNull(),
                "payBasis": row.payBasis.map { $0 as Any } ?? NSNull(),
                "effectiveAt": Timestamp(date: row.effectiveAt),
                "userId": row.userId,
                "operativeId": row.operativeId,
                "createdAt": FieldValue.serverTimestamp()
            ]
            let ref = db.collection("organizations").document(orgId)
                .collection("operativeDayRateHistory").document(UUID().uuidString)
            batch.setData(WriteMetadata.stamped(fields, userId: uid), forDocument: ref)
        }
        try await commitPayBatch(batch)
    }

    /// Client heartbeat for “last seen”; merge-only so other writes are not replaced.
    func updateUserLastSeenAt(userId: String) async throws {
        try await db.collection("users").document(userId).setData(
            [
                "lastSeenAt": Timestamp(date: Date()),
                "updatedAt": Timestamp(date: Date()),
            ],
            merge: true
        )
    }

    /// Mirror of the person's pay and line manager at organizations/{orgId}/operativeProfiles/{userId}
    /// (web `saveUser` writes the same mirror). It is never read over `users/{uid}` and is never a
    /// fallback for a refused users write. Only someone who may change this person's pay writes it
    /// (`canChangePersonPay`, checked by the caller; firestore.rules `canChangePayOf`).
    func saveOperativeProfileMetadataFallback(
        organizationId: String,
        userId: String,
        assignedManagerUserId: String?,
        dayRate: Double?,
        payBasis: String? = nil
    ) async throws {
        let orgId = try await ensureReadableOrganization(organizationId)
        let ref = db.collection("organizations")
            .document(orgId)
            .collection("operativeProfiles")
            .document(userId)

        // RULEBOOK 1.8.0 §1: `operativeProfileWriteFields` (pay basis with both rates, manager id with the list,
        // each written together; `userId` / `createdAt` create-only), against the server copy.
        var payload: [String: Any] = ["userId": userId]
        if let managerId = assignedManagerUserId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !managerId.isEmpty {
            payload["assignedManagerUserId"] = managerId
            payload["assignedManagerUserIds"] = [managerId]
        } else {
            payload["assignedManagerUserId"] = FieldValue.delete()
            payload["assignedManagerUserIds"] = FieldValue.delete()
        }
        for (key, value) in Self.exclusivePayFields(payBasis: payBasis, amount: dayRate) {
            payload[key] = value
        }
        try await writeOperationsDocument(ref, writeFields: "operativeProfileWriteFields") { _ in payload }
    }

    func loadOperativeProfileMetadataFallback(organizationId: String) async throws -> [String: OperativeProfileMetadata] {
        let orgId = try await ensureReadableOrganization(organizationId)
        let query = db.collection("organizations")
            .document(orgId)
            .collection("operativeProfiles")
        let snapshot: QuerySnapshot
        do {
            snapshot = try await query.getDocuments(source: .server)
        } catch {
            snapshot = try await query.getDocuments()
        }

        var mapped: [String: OperativeProfileMetadata] = [:]
        // RULEBOOK 1.8.0 §1: `parseOperativeProfileDocument` (rates via `readStoredRates`; iOS read `dayRate` only).
        for doc in snapshot.documents {
            guard let row = CanonicalBusinessEngine.parseOperativeProfileDocument(documentId: doc.documentID, data: doc.data()) else { continue }
            let userId = row.text("userId")
            mapped[userId] = OperativeProfileMetadata(
                userId: userId,
                assignedManagerUserId: row.optionalText("assignedManagerUserId"),
                dayRate: row.number("dayRate"),
                payBasis: row.optionalText("payBasis"),
                hourlyRate: row.number("hourlyRate"),
                assignedManagerUserIds: row.strings("assignedManagerUserIds")
            )
        }
        return mapped
    }
    
    // Placeholder cleanup no longer needed - placeholders are no longer created
    
    func verifyOrganizationStructure() async {
        print("🔥🔥🔥 DEBUG: === Verifying Organization Structure ===")
        
        guard let organizationId = currentOrganization?.firestoreDocumentId else {
            print("🔥🔥🔥 DEBUG: No organization ID available")
            return
        }
        
        do {
            // Check if organization document exists
            let orgDoc = try await db.collection("organizations").document(organizationId).getDocument()
            if orgDoc.exists {
                print("🔥🔥🔥 DEBUG: Organization document exists: \(orgDoc.documentID)")
            } else {
                print("🔥🔥🔥 DEBUG: Organization document does not exist!")
            }
            
            // Check projects subcollection
            let projectsSnapshot = try await db.collection("organizations").document(organizationId).collection("projects").getDocuments()
            print("🔥🔥🔥 DEBUG: Projects subcollection has \(projectsSnapshot.documents.count) documents")
            
            // Check operatives subcollection
            let operativesSnapshot = try await db.collection("organizations").document(organizationId).collection("operatives").getDocuments()
            print("🔥🔥🔥 DEBUG: Operatives subcollection has \(operativesSnapshot.documents.count) documents")
            
            // Check clients subcollection
            let clientsSnapshot = try await db.collection("organizations").document(organizationId).collection("clients").getDocuments()
            print("🔥🔥🔥 DEBUG: Clients subcollection has \(clientsSnapshot.documents.count) documents")
            
                // Check bookings subcollection
                let bookingsSnapshot = try await db.collection("organizations").document(organizationId).collection("bookings").getDocuments()
                print("🔥🔥🔥 DEBUG: Bookings subcollection has \(bookingsSnapshot.documents.count) documents")
                
                // Check managers subcollection
                let managersSnapshot = try await db.collection("organizations").document(organizationId).collection("managers").getDocuments()
                print("🔥🔥🔥 DEBUG: Managers subcollection has \(managersSnapshot.documents.count) documents")
                
            } catch {
                print("🔥🔥🔥 DEBUG: Error verifying organization structure: \(error.localizedDescription)")
            }
        
        print("🔥🔥🔥 DEBUG: === End Organization Structure Verification ===")
    }
    
    // MARK: - Notifications

    /// RULEBOOK §13: a device push token belongs to the signed-in account only. It is written to
    /// `users/{uid}.pushTokens` of that account and never copied to other `users` documents on the same email.
    func registerPushToken(_ token: String) async {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        // Kept even before sign-in: `reregisterPushTokenIfAvailable` saves it once an account is signed in.
        PushRegistrationStatus.shared.recordFCMToken(trimmed)
        guard let authUser = currentUser ?? auth.currentUser else {
            print("🔥🔥🔥 DEBUG: [PUSH] FCM token held until sign-in \(PushRegistrationStatus.tokenSuffix(trimmed))")
            return
        }
        let uid = authUser.uid
        do {
            try await writePushTokens(userId: uid, currentDeviceToken: trimmed)
            registeredPushToken = trimmed
            PushRegistrationStatus.shared.recordSaved()
            print("🔥🔥🔥 DEBUG: [PUSH] Saved push token \(PushRegistrationStatus.tokenSuffix(trimmed)) on own users document")
        } catch {
            PushRegistrationStatus.shared.recordSaveFailure(error.localizedDescription)
            print("🔥🔥🔥 DEBUG: [PUSH] Failed to save push token: \(error.localizedDescription)")
            NSLog("PUSH_TOKEN_SAVE_FAILED %@", error.localizedDescription as NSString)
        }
    }

    /// RULEBOOK §1 / §13: this device's token is a field the device owns, so it is (re)written on sign-in and when the
    /// user or organisation loads — not only when Firebase happens to call back with a new token (that callback can
    /// fire at launch before anyone is signed in, and was then lost). A write that changes nothing is skipped by
    /// `writePushTokens`.
    func reregisterPushTokenIfAvailable() async {
        guard (currentUser ?? auth.currentUser) != nil else { return }
        var token = PushRegistrationStatus.shared.latestFCMToken ?? ""
#if canImport(FirebaseMessaging)
        if token.isEmpty {
            token = Messaging.messaging().fcmToken?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
#endif
        guard !token.isEmpty else {
            print("🔥🔥🔥 DEBUG: [PUSH] No FCM token on this device yet; nothing to save")
            return
        }
        await registerPushToken(token)
    }

    /// Whether this device's FCM token is in `pushTokens` on the signed-in account's own users document, read from
    /// the server. Nil when it cannot be told (not signed in, no token, offline or the read failed).
    func pushTokenSavedOnOwnAccount() async -> Bool? {
        guard let uid = auth.currentUser?.uid, !uid.isEmpty else { return nil }
        var token = PushRegistrationStatus.shared.latestFCMToken ?? ""
#if canImport(FirebaseMessaging)
        if token.isEmpty {
            token = Messaging.messaging().fcmToken?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
#endif
        guard !token.isEmpty else { return nil }
        do {
            let snap = try await db.collection("users").document(uid).getDocument(source: .server)
            let stored = (snap.data()?["pushTokens"] as? [String]) ?? []
            return stored.contains { $0.trimmingCharacters(in: .whitespacesAndNewlines) == token }
        } catch {
            print("🔥🔥🔥 DEBUG: [PUSH] Could not read own users document: \(error.localizedDescription)")
            return nil
        }
    }

    /// RULEBOOK §13: what sign-out removes — this device's token, the signed-in account, and the open company (same-email
    /// `users` documents older builds copied the token to). Nil when nobody is signed in or the device has no token.
    private func pushTokenRemovalTarget() -> (token: String, uid: String, email: String, organizationId: String)? {
        guard let authUser = auth.currentUser else { return nil }
        var token = registeredPushToken?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
#if canImport(FirebaseMessaging)
        if token.isEmpty {
            token = Messaging.messaging().fcmToken?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
#endif
        guard !token.isEmpty else { return nil }
        let email = authUser.email?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let openOrg = currentOrganization?.firestoreDocumentId ?? ""
        let orgId = openOrg.isEmpty ? sessionOrganizationId : openOrg
        return (token, authUser.uid, email, orgId)
    }

    private func removePushToken(_ token: String, uid: String, email: String, organizationId: String) async {
        var docIds: [String] = [uid]
        if !email.isEmpty, !organizationId.isEmpty {
            // Same company only, as the old mirror wrote it. Users are never listed by email alone. Asked by the address, so
            // it finds them however many people the company has.
            do {
                for spelling in PersonRosterRows.emailQueryValues([email]) {
                    let sameEmail = try await db.collection("users")
                        .whereField("email", isEqualTo: spelling)
                        .whereField("organizationId", isEqualTo: organizationId)
                        .getDocuments()
                    docIds.append(contentsOf: sameEmail.documents.map(\.documentID).filter { !docIds.contains($0) })
                }
            } catch {
                print("🔥🔥🔥 DEBUG: Sign-out token cleanup could not list same-email users: \(error.localizedDescription)")
            }
        }
        // This device's previous token for the account too, when it is still remembered and differs.
        let tokens = PushTokenDeviceMemory.tokensToRemoveOnSignOut(
            current: token,
            previous: PushTokenDeviceMemory.shared.lastWrittenToken(uid: uid)
        )
        for docId in docIds {
            do {
                try await db.collection("users").document(docId).updateData([
                    "pushTokens": FieldValue.arrayRemove(tokens)
                ])
            } catch {
                print("🔥🔥🔥 DEBUG: Sign-out token cleanup failed for a users document: \(error.localizedDescription)")
            }
        }
        print("🔥🔥🔥 DEBUG: Removed this device's push token from \(docIds.count) users document(s) before sign-out")
    }

    private func writePushTokens(userId: String, currentDeviceToken: String) async throws {
        // RULEBOOK 1.17.0 §13 (`pushTokenOwnerWrites`): `pushTokens` is written only to the signed-in Auth uid's users
        // document — never a same-email copy, an invite placeholder (`isPushTokenPlaceholderUserId`) or another company's.
        guard let authUid = auth.currentUser?.uid, !authUid.isEmpty, authUid == userId else { return }
        let ref = db.collection("users").document(userId)
        // The token this device wrote before for this account (FCM refresh, reinstall) is replaced, never kept beside
        // the new one: two live tokens for one phone delivered every push twice (owner report 23 Nov).
        let memory = PushTokenDeviceMemory.shared
        let replaced = PushTokenDeviceMemory.tokensReplacedBy(
            current: currentDeviceToken,
            previous: memory.lastWrittenToken(uid: userId)
        )
        // A transaction (server read, then write): a token the push function pruned between the read and the write is
        // never written back, and a failed read is never taken for an empty list.
        _ = try await db.runTransaction { transaction, errorPointer -> Any? in
            let snap: DocumentSnapshot
            do {
                snap = try transaction.getDocument(ref)
            } catch {
                errorPointer?.pointee = error as NSError
                return nil
            }
            let existing = (snap.data()?["pushTokens"] as? [String]) ?? []
            let next = LaunchStartupPolicy.nextStoredPushTokens(
                existing: existing,
                currentDeviceToken: currentDeviceToken,
                // The phone never sees send results; the push Cloud Function prunes dead tokens (prunePushTokens.js).
                // What it does know is its own previous token, dropped here.
                failedTokens: replaced
            )
            guard next != existing else { return nil }
            transaction.setData([
                "pushTokens": next,
                "pushTokenUpdatedAt": Timestamp(date: Date())
            ], forDocument: ref, merge: true)
            return nil
        }
        memory.recordWritten(token: currentDeviceToken, uid: userId)
    }

    func forceRefreshAndRegisterPushToken() async -> String {
        guard currentUser != nil else { return "❌ Not signed in." }
#if canImport(UIKit)
        await MainActor.run {
            UIApplication.shared.registerForRemoteNotifications()
        }
#endif
#if canImport(FirebaseMessaging)
        return await withCheckedContinuation { continuation in
            Messaging.messaging().token { [weak self] token, error in
                if let error {
                    continuation.resume(returning: "❌ Failed to fetch FCM token: \(error.localizedDescription)")
                    return
                }
                guard let self, let token, !token.isEmpty else {
                    continuation.resume(returning: "❌ FCM token unavailable.")
                    return
                }
                Task {
                    await self.registerPushToken(token)
                    continuation.resume(returning: "✅ Refreshed and registered FCM token.")
                }
            }
        }
#else
        return "❌ FirebaseMessaging not available in this build."
#endif
    }
    
    /// RULEBOOK 1.54.1 §13 (hand-off): every inbox row a person causes carries `actorUserId` = the signed-in uid,
    /// whether or not the caller passed it; a scheduled type nobody caused (`SCHEDULED_NOTIFICATION_TYPES`:
    /// `timesheet_submission_reminder`, `deadline_reminder`, `deadline_due`) never carries one.
    static func notificationActorUserId(type: String, passed: String?, signedInUid: String?) -> String? {
        let scheduled = CanonicalBusinessEngine.constant("SCHEDULED_NOTIFICATION_TYPES", as: [String].self)
            ?? ["deadline_reminder", "deadline_due", "timesheet_submission_reminder"]
        if scheduled.contains(type.trimmingCharacters(in: .whitespacesAndNewlines)) { return nil }
        let given = passed?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !given.isEmpty { return given }
        let uid = signedInUid?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return uid.isEmpty ? nil : uid
    }

    /// How long one notice waits for the server's answer (`saveNotification`).
    nonisolated static func noticeAckSeconds(online: Bool) -> Double { online ? 10 : 1 }

    /// True when this call created the row; false when it stood already (or nothing was to be written).
    @discardableResult
    func saveNotification(
        _ notification: AppNotification,
        organizationId: String,
        preserveExistingReadState: Bool = false,
        onlyIfMissing: Bool = false,
        actorUserId: String? = nil,
        // A row of a scheduled type that is due now: the server's time, never this phone's clock.
        dueNow: Bool = false,
        // Only the test notification says "Sent": a row Firestore still holds then counts as not sent yet.
        waitsForServer: Bool = false
    ) async throws -> Bool {
        let idKey = notification.id.uuidString
        guard LaunchStartupPolicy.shouldStartInboxWrite(
            onlyIfMissing: onlyIfMissing,
            alreadyAcceptedIds: acceptedMissingNotificationIds,
            notificationId: idKey
        ) else { return false }
        if onlyIfMissing {
            acceptedMissingNotificationIds.insert(idKey)
        }
        let ref = db.collection("organizations").document(organizationId).collection("notifications").document(WorkDocumentKeys.storedId(for: notification.id))
        // RULEBOOK 1.9.0 §13: an inbox row is created once (`notificationCreateFields`): a row whose id is already
        // stored (a dedupe hit) is left alone, so its read state is never reset. A failed read is treated as missing
        // (the write is a create of the same deterministic id). `preserveExistingReadState` is kept for callers; the
        // rule now always keeps the stored row.
        _ = preserveExistingReadState
        // Bounded as the write below: on a signal that is there only in name, one read could take ten seconds. The copy on
        // this phone answers when the server does not.
        let ackSeconds = Self.noticeAckSeconds(online: SmartCacheService.lastKnownOnline)
        var stored = try? await Self.boundedServerRead(ref, timeoutSeconds: ackSeconds)
        if stored == nil { stored = try? await ref.getDocument(source: .cache) }
        let storedExists = stored?.exists == true
        if storedExists { return false }
        guard let data = CanonicalBusinessEngine.notificationCreateFields(
            organizationId: notification.organizationId,
            type: notification.typeText,
            title: notification.title,
            message: notification.message,
            detail: notification.detail,
            userId: notification.userId,
            actorUserId: Self.notificationActorUserId(
                type: notification.typeText,
                passed: actorUserId,
                signedInUid: currentUser?.uid ?? Auth.auth().currentUser?.uid
            ),
            relatedId: Self.notificationRelatedId(for: notification),
            requiresPermission: notification.requiresPermission,
            deepLinkUserId: notification.deepLinkUserId,
            deepLinkWeekStart: notification.deepLinkWeekStart.map(Timestamp.init(date:)),
            dayKey: notification.dayKey,
            catalogue: notification.catalogue,
            createdAt: dueNow ? nil : Timestamp(date: notification.createdAt),
            serverTimestamp: FieldValue.serverTimestamp(),
            storedExists: storedExists
        ) else {
            // No `userId` (not an inbox row), no type, or the script did not answer: nothing is written.
            if onlyIfMissing { acceptedMissingNotificationIds.remove(idKey) }
            return false
        }

        do {
            // Firestore holds the row from here on and sends it when the signal is back, also after the app was closed. The
            // wait is bounded: without a signal it held up the next person's notice, and any page that waited for it.
            do {
                try await FirestoreWriteAck.run(timeoutSeconds: ackSeconds) {
                    try await ref.setData(data)
                }
            } catch where !waitsForServer && FirestoreWriteAck.isPendingInSDK(error) {
                print("🔥🔥🔥 DEBUG: [FIREBASE SAVE NOTIFICATION] kept by Firestore until the server answers, id=\(notification.id.uuidString)")
            }
        } catch {
            if onlyIfMissing {
                acceptedMissingNotificationIds.remove(idKey)
            }
            throw error
        }
        print("🔥🔥🔥 DEBUG: [FIREBASE SAVE NOTIFICATION OK] org=\(organizationId) id=\(notification.id.uuidString) type=\(notification.type.rawValue) target=\(notification.userId ?? "broadcast")")
        return true
    }
    
    /// `notificationRelatedId(type, ids)` (RULEBOOK 1.9.0 §13): the id the type names, never a random one. The row's
    /// related key is offered as the id of the kind `NOTIFICATION_RELATED_ID[type]` names (a job id in its stored
    /// spelling); the timesheet submission reminder carries its payment day key.
    static func notificationRelatedId(for notification: AppNotification) -> String? {
        let type = notification.typeText
        var ids: [String: String] = [:]
        if let key = notification.relatedKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            let kind = CanonicalBusinessEngine.notificationRelatedIdKind(type)
            let stored: String
            if kind == "job", let uuid = UUID(uuidString: key) {
                stored = WorkDocumentKeys.storedId(for: uuid)
            } else {
                stored = key
            }
            // RULEBOOK 1.29.0: `overtimeRequest` and `booking` related ids (`NOTIFICATION_RELATED_ID`).
            for field in ["holidayBookingId", "jobId", "variationId", "clientId", "userId", "taskId", "deadlineId",
                          "issueId", "warningKey", "ideaId", "overtimeRequestId", "bookingId"] {
                ids[field] = stored
            }
        }
        if let dayKey = notification.dayKey, AppNotification.isInboxDayKey(dayKey) {
            ids["paymentDayKey"] = dayKey
        }
        return CanonicalBusinessEngine.notificationRelatedId(type: type, ids: ids)
    }

    /// The inbox rows, and whether the server answered (not this phone's own copy).
    func loadNotifications(organizationId: String, userId: String, limit: Int = 50) async throws -> (rows: [AppNotification], fromServer: Bool) {
        let owner = userId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !owner.isEmpty else { return ([], true) }
        let notificationsRef = db.collection("organizations").document(organizationId).collection("notifications")
            .whereField("userId", isEqualTo: owner)
        // Newest first (RULEBOOK §1 bounded downloads); the userId + createdAt index ships in web firestore.indexes.json.
        // The fallbacks below keep the unordered query if the index is missing.
        let boundedQuery = notificationsRef.order(by: "createdAt", descending: true).limit(to: max(1, limit))
        let snapshot: QuerySnapshot
        do {
            snapshot = try await boundedQuery.getDocuments(source: .server)
        } catch {
            let nsError = error as NSError
            if (nsError.domain == "FIRFirestoreErrorDomain" && nsError.code == 7) || isOfflineNetworkError(error) {
                snapshot = try await boundedQuery.getDocuments(source: .cache)
            } else {
                // Fallback without order if the index is missing — still keep a hard limit.
                do {
                    snapshot = try await notificationsRef.limit(to: max(1, limit)).getDocuments(source: .server)
                } catch {
                    let fallbackError = error as NSError
                    if (fallbackError.domain == "FIRFirestoreErrorDomain" && fallbackError.code == 7) || isOfflineNetworkError(error) {
                        snapshot = try await notificationsRef.limit(to: max(1, limit)).getDocuments(source: .cache)
                    } else {
                        throw error
                    }
                }
            }
        }
        
        // RULEBOOK 1.8.0 §13: `parseNotificationDocument` (never a random id; unknown types kept).
        let rows = snapshot.documents.compactMap {
            Self.appNotification(documentId: $0.documentID, data: $0.data(with: .estimate), organizationId: organizationId)
        }
        return (rows, !snapshot.metadata.isFromCache)
    }

    /// One inbox row through `parseNotificationDocument`. Nil only without a document id or a type.
    static func appNotification(documentId: String, data: [String: Any], organizationId: String?) -> AppNotification? {
        guard let row = CanonicalBusinessEngine.parseNotificationDocument(
            documentId: documentId,
            data: data,
            organizationId: organizationId
        ) else { return nil }
        let storedType = row.text("type")
        var notification = AppNotification(
            id: JobKeys.inAppId(row.id),
            organizationId: row.optionalText("organizationId") ?? organizationId ?? "",
            type: AppNotification.NotificationType(stored: storedType),
            title: row.text("title"),
            message: row.text("message"),
            userId: row.optionalText("userId"),
            relatedKey: row.optionalText("relatedId"),
            isRead: row.bool("isRead"),
            createdAt: row.date("createdAtMs") ?? Date(timeIntervalSince1970: 0),
            requiresPermission: row.optionalText("requiresPermission"),
            deepLinkUserId: row.optionalText("deepLinkUserId"),
            deepLinkWeekStart: row.date("deepLinkWeekStartMs"),
            dayKey: row.optionalText("dayKey"),
            catalogue: row.optionalText("catalogue")
        )
        notification.storedType = storedType
        notification.detail = row.optionalText("detail")
        return notification
    }

    /// RULEBOOK 1.8.0 §13: marking a row read is `notificationReadWriteFields` — `{ isRead: true }` only.
    func markNotificationRead(_ notification: AppNotification, wasRead: Bool, organizationId: String) async throws {
        guard let answer = CanonicalBusinessEngine.callJSON("notificationReadWriteFields", arguments: [["isRead": wasRead]]) else {
            throw CanonicalWriteUnavailableError(function: "notificationReadWriteFields")
        }
        guard let set = (answer as? [String: Any])?["set"] as? [String: Any], !set.isEmpty else { return }
        try await db.collection("organizations").document(organizationId)
            .collection("notifications")
            .document(WorkDocumentKeys.storedId(for: notification.id))
            .updateData(set)
    }

    /// Applies `resolveInviteEmailClaim`. A non-empty `reuseUserId` is the leftover placeholder.
    /// An allow with no reuse id is a new document. This does not decide who is blocked.
    static func invitedUserDocumentId(
        decision: CanonicalBusinessEngine.CanonicalInviteEmailClaimDecision,
        generatedId: String
    ) -> String {
        let reuse = decision.reuseUserId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if decision.action == "allow", !reuse.isEmpty { return reuse }
        return generatedId
    }

    /// The two fields the in-org Add User `users` query uses. Nil when either side is empty, so the query is not run.
    struct InviteEmailUsersQuery: Equatable {
        var organizationId: String
        var email: String
    }

    static func inviteEmailUsersQuery(organizationId: String, email: String) -> InviteEmailUsersQuery? {
        guard let lookup = CanonicalBusinessEngine.inviteEmailOrgLookupConstraints(
            organizationId: organizationId,
            email: email
        ) else { return nil }
        guard !lookup.organizationId.isEmpty, !lookup.email.isEmpty else { return nil }
        return InviteEmailUsersQuery(organizationId: lookup.organizationId, email: lookup.email)
    }

    /// Collections `createUserInvitation` may write. Nil when the script did not run.
    /// `operativeProfiles` is present only when `inviteWritesOperativeProfile` is true.
    static func inviteWriteCollectionNames() -> [String]? {
        guard let writesProfile = CanonicalBusinessEngine.inviteWritesOperativeProfile() else { return nil }
        var names = ["invitations", "users", "userEmails"]
        if writesProfile {
            names.append("operativeProfiles")
        }
        return names
    }

    /// A typed Add User day rate, stored on `users/{uid}`. `hourlyRate` stays nil.
    /// Nil when no rate was entered, or when the script did not allow that user-document write.
    struct InviteUserRateFields: Equatable {
        var payBasis: String
        var dayRate: Double
        var hourlyRate: Double?
    }

    static func inviteUserRateFields(dayRate: Double?) -> InviteUserRateFields? {
        guard let dayRate else { return nil }
        guard let collections = inviteWriteCollectionNames(),
              collections.contains("users"),
              collections.contains("operativeProfiles") == false else { return nil }
        return InviteUserRateFields(payBasis: "day", dayRate: dayRate, hourlyRate: nil)
    }

    /// Owner list point 171: a typed Add User hourly rate, as the website stores it: `payBasis` and `hourlyRate`, no day rate.
    static func inviteHourlyRateFields(_ hourlyRate: Double?) -> [String: Any]? {
        guard let hourlyRate, let collections = inviteWriteCollectionNames(),
              collections.contains("users"), !collections.contains("operativeProfiles") else { return nil }
        return ["payBasis": "hourly", "hourlyRate": hourlyRate]
    }

    /// Loads `users` rows for this email and `organizations/{orgId}/userEmails/{email}`. A read that did not answer throws
    /// `InviteEmailCheckFailure`, so nobody is invited unchecked (fault 76, owner 24 Dec). The account the email points to
    /// may be gone, and then the rules refuse its read: that is not a failure, as before.
    func inviteEmailClaimInput(
        email: String,
        organizationId: String
    ) async throws -> CanonicalBusinessEngine.CanonicalInviteEmailClaimInput {
        guard let lookup = Self.inviteEmailUsersQuery(organizationId: organizationId, email: email) else {
            throw NSError(
                domain: "UserCreationError",
                code: 400,
                userInfo: [NSLocalizedDescriptionKey: "Organisation and email are required to invite a user."]
            )
        }
        let emailLower = lookup.email
        let orgId = lookup.organizationId
        let existingDocs: QuerySnapshot
        do {
            existingDocs = try await db.collection("users")
                .whereField("email", isEqualTo: emailLower)
                .whereField("organizationId", isEqualTo: orgId)
                .getDocuments(source: .server)
        } catch {
            throw InviteEmailCheckFailure(error)
        }
        var existingUsers = existingDocs.documents.map { doc in
            Self.inviteClaimUser(userId: doc.documentID, data: doc.data())
        }
        let pointerRef = db.collection("organizations").document(orgId).collection("userEmails").document(emailLower)
        let pointerSnap: DocumentSnapshot
        do {
            pointerSnap = try await pointerRef.getDocument(source: .server)
        } catch {
            throw InviteEmailCheckFailure(error)
        }
        let pointedId = (pointerSnap.data()?["userId"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var pointedUser: CanonicalBusinessEngine.CanonicalInviteEmailClaimUser?
        if pointerSnap.exists, !pointedId.isEmpty {
            do {
                let userSnap = try await db.collection("users").document(pointedId).getDocument(source: .server)
                if userSnap.exists, let data = userSnap.data() {
                    pointedUser = Self.inviteClaimUser(userId: pointedId, data: data)
                }
            } catch {
                if let failure = InviteEmailCheckFailure.readingPointedAccount(error) { throw failure }
            }
        }
        if let pointedUser, existingUsers.contains(where: { $0.userId == pointedUser.userId }) == false {
            existingUsers.append(pointedUser)
        }
        let pointer = CanonicalBusinessEngine.CanonicalInviteEmailPointer(
            exists: pointerSnap.exists,
            pointedUserId: pointedId.isEmpty ? nil : pointedId,
            pointedUser: pointedUser
        )
        return CanonicalBusinessEngine.CanonicalInviteEmailClaimInput(
            inviteEmail: emailLower,
            existingUsers: existingUsers,
            emailPointer: pointer
        )
    }

    /// Raw claim fields. Missing `passwordSet` stays nil; `parseAppUserDocument` still defaults that flag for the roster.
    private static func inviteClaimUser(
        userId: String,
        data: [String: Any]
    ) -> CanonicalBusinessEngine.CanonicalInviteEmailClaimUser {
        func text(_ key: String) -> String {
            (data[key] as? String) ?? ""
        }
        let mobile = text("mobileNumber")
        return CanonicalBusinessEngine.CanonicalInviteEmailClaimUser(
            userId: userId,
            email: text("email"),
            firstName: text("firstName"),
            surname: text("surname"),
            lastName: text("lastName").isEmpty ? nil : text("lastName"),
            name: text("name"),
            displayName: text("displayName"),
            passwordSet: firestoreBool(data["passwordSet"]),
            isActive: firestoreBool(data["isActive"]),
            mobileNumber: mobile.isEmpty ? nil : mobile
        )
    }
    
    // MARK: - User Invitation

    /// The leave fields of a new invitation, as the website's Add User sends them to `invitationCreateFields`: the figures
    /// only while the allowance is on.
    static func inviteLeaveFields(
        enabled: Bool,
        daysPerYear: Double,
        startMonth: Int,
        endMonth: Int,
        carriesOver: Bool
    ) -> [String: Any] {
        guard enabled else { return ["annualLeaveEnabled": false] }
        return [
            "annualLeaveEnabled": true,
            "annualLeaveDaysPerYear": daysPerYear,
            "annualLeaveYearStartMonth": startMonth,
            "annualLeaveYearEndMonth": endMonth,
            "annualLeaveCarriesOver": carriesOver,
        ]
    }
    
    func createUserInvitation(email: String, organizationId: String, invitedBy: String, firstName: String, surname: String, mobileNumber: String?, permissions: UserPermissions, employmentType: EmploymentType = .selfEmployed, assignedManagerUserId: String? = nil, assignedManagerUserIds: [String]? = nil, hasNoLineManager: Bool = false, invitedOperativeDayRate: Double? = nil, invitedManagerDayRate: Double? = nil, invitedHourlyRate: Double? = nil, invitedTradeTypePreset: String? = nil, invitedTradeTypeCustom: String? = nil, annualLeaveDaysPerYear: Double? = nil, annualLeaveYearStartMonth: Int? = nil, annualLeaveYearEndMonth: Int? = nil, annualLeaveCarriesOver: Bool? = nil, annualLeaveEnabled: Bool? = nil, annualLeaveYearAllowance: Double? = nil, annualLeaveYearAllowanceKey: String? = nil, timesheetsEnabled: Bool? = nil, vatNumber: String? = nil, utrNumber: String? = nil, inviterIsAdmin: Bool, afterPersonSaved: ((String) async -> Void)? = nil) async throws {
        print("🔥🔥🔥 DEBUG: createUserInvitation called with email: \(email), organizationId: \(organizationId), invitedBy: \(invitedBy)")
        // RULEBOOK 1.23.1 §11 (`CanonicalBusinessEngine` `userMissingLevel`): Add User never writes a profile or an
        // invitation without a user level (admin, manager or operative).
        if RulebookRosterLists.inviteHasNoLevel(permissions) {
            throw NSError(domain: "UserCreationError", code: 400, userInfo: [NSLocalizedDescriptionKey: RulebookRosterLists.inviteMissingLevelMessage])
        }
        guard let lookup = Self.inviteEmailUsersQuery(organizationId: organizationId, email: email) else {
            throw NSError(
                domain: "UserCreationError",
                code: 400,
                userInfo: [NSLocalizedDescriptionKey: "Organisation and email are required to invite a user."]
            )
        }
        let organizationId = lookup.organizationId
        // Trimmed and lower case (`inviteEmailOrgLookupConstraints`): the invitation, placeholder and claim all store this.
        let email = lookup.email

        let claimInput = try await inviteEmailClaimInput(email: email, organizationId: organizationId)
        let emailLower = claimInput.inviteEmail
        guard let decision = CanonicalBusinessEngine.resolveInviteEmailClaim(claimInput) else {
            throw NSError(
                domain: "UserCreationError",
                code: 503,
                userInfo: [
                    NSLocalizedDescriptionKey: "Could not check whether \(email) is already in this organisation. Try again."
                ]
            )
        }
        guard decision.action == "allow" else {
            print("🔥🔥🔥 DEBUG: ❌ ERROR: Live email claim blocks \(email) action=\(decision.action)")
            throw NSError(
                domain: "UserCreationError",
                code: decision.action == "block" ? 409 : 503,
                userInfo: [
                    NSLocalizedDescriptionKey: decision.action == "block"
                        ? InviteEmailCheckFailure.alreadyUsedMessage
                        : "Could not check whether \(email) is already in this organisation. Try again."
                ]
            )
        }
        guard let inviteCollections = Self.inviteWriteCollectionNames() else {
            throw NSError(
                domain: "UserCreationError",
                code: 503,
                userInfo: [NSLocalizedDescriptionKey: "Could not check the invite placeholder. Try again."]
            )
        }
        guard inviteCollections.contains("operativeProfiles") == false else {
            throw NSError(
                domain: "UserCreationError",
                code: 500,
                userInfo: [NSLocalizedDescriptionKey: "Invite rates belong on the user document."]
            )
        }

        // Create invitation document
        let invitationId = UUID().uuidString
        print("🔥🔥🔥 DEBUG: Generated invitation ID: \(invitationId)")
        
        var invitationData: [String: Any] = [
            "email": email,
            "organizationId": organizationId,
            "invitedBy": invitedBy,
            "firstName": firstName,
            "surname": surname,
            "employmentType": employmentType.rawValue,
            "permissions": [
                "adminAccess": permissions.adminAccess,
                "manager": permissions.manager,
                "operatives": permissions.operatives,
                "skills": false,
                "qualifications": permissions.qualifications,
                    "materials": permissions.materials,
                "projects": permissions.projects,
                "smallWorks": permissions.smallWorks,
                "operativeMode": permissions.operativeMode,
                "annualLeaveSelfBook": permissions.annualLeaveSelfBook,
                "timesheetSelfSign": permissions.timesheetSelfSign,
                "weeklyReports": permissions.weeklyReports,
                "dailyOverview": permissions.dailyOverview,
                "subContractors": permissions.subContractors,
                "siteAudit": permissions.siteAudit,
                "wholesalersOrderHistory": permissions.wholesalersOrderHistory
            ],
            "createdAt": Timestamp(date: Date()),
            "isUsed": false
        ]
        
        let resolvedManagerIds: [String] = {
            if hasNoLineManager { return [] }
            if let assignedManagerUserIds {
                return assignedManagerUserIds
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
            }
            if let mid = assignedManagerUserId?.trimmingCharacters(in: .whitespacesAndNewlines), !mid.isEmpty {
                return [mid]
            }
            return []
        }()

        if (permissions.operativeMode || permissions.manager || permissions.adminAccess), !resolvedManagerIds.isEmpty {
            invitationData["assignedManagerUserId"] = resolvedManagerIds[0]
            invitationData["assignedManagerUserIds"] = resolvedManagerIds
        }
        if hasNoLineManager {
            invitationData["hasNoLineManager"] = true
        }
        if permissions.operativeMode, let fields = Self.inviteUserRateFields(dayRate: invitedOperativeDayRate) {
            invitationData["payBasis"] = fields.payBasis
            invitationData["dayRate"] = fields.dayRate
        }
        if permissions.manager, let fields = Self.inviteUserRateFields(dayRate: invitedManagerDayRate) {
            invitationData["payBasis"] = fields.payBasis
            invitationData["dayRate"] = fields.dayRate
        }
        let hourlyFields = Self.inviteHourlyRateFields(invitedHourlyRate)
        if let hourlyFields {
            invitationData.merge(hourlyFields) { _, hourly in hourly }
        }
        if permissions.operativeMode || permissions.manager {
            let tp = invitedTradeTypePreset?.trimmingCharacters(in: .whitespacesAndNewlines)
            let tc = invitedTradeTypeCustom?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let tp, !tp.isEmpty {
                invitationData["tradeTypePreset"] = tp
            }
            if let tc, !tc.isEmpty {
                invitationData["tradeTypeCustom"] = tc
            }
        }
        
        if let mobileNumber = mobileNumber, !mobileNumber.isEmpty {
            invitationData["mobileNumber"] = mobileNumber
        }
        
        let orgDefaults = currentOrganization?.settings.annualLeaveDefaults ?? .default
        let resolvedAnnualLeaveDays = annualLeaveDaysPerYear.map { AnnualLeavePolicy.clampDaysPerYear($0) } ?? orgDefaults.daysPerYear
        let resolvedAnnualLeaveStart = annualLeaveYearStartMonth.map { AnnualLeavePolicy.clampMonth($0) } ?? orgDefaults.startMonth
        let resolvedAnnualLeaveEnd = annualLeaveYearEndMonth.map { AnnualLeavePolicy.clampMonth($0) } ?? orgDefaults.endMonth
        let resolvedAnnualLeaveCarry = annualLeaveCarriesOver ?? orgDefaults.carriesOver
        let resolvedAnnualLeaveEnabled = annualLeaveEnabled ?? true
        invitationData.merge(Self.inviteLeaveFields(
            enabled: resolvedAnnualLeaveEnabled,
            daysPerYear: resolvedAnnualLeaveDays,
            startMonth: resolvedAnnualLeaveStart,
            endMonth: resolvedAnnualLeaveEnd,
            carriesOver: resolvedAnnualLeaveCarry
        )) { _, new in new }
        if let annualLeaveYearAllowance, let annualLeaveYearAllowanceKey, !annualLeaveYearAllowanceKey.isEmpty {
            invitationData["annualLeaveYearAllowance"] = annualLeaveYearAllowance
            invitationData["annualLeaveYearAllowanceKey"] = annualLeaveYearAllowanceKey
        }

        let resolvedTimesheetsEnabled = timesheetsEnabled ?? AppUser.defaultTimesheetsEnabled(for: permissions, employmentType: employmentType)
        invitationData["timesheetsEnabled"] = resolvedTimesheetsEnabled
        // UTR and VAT number go on the placeholder's private/taxIds document, never on the invitation.

        #if DEBUG
        print("🔥🔥🔥 DEBUG: Invitation keys: \(invitationData.keys.sorted().joined(separator: ", "))")
        #endif
        
        // RULEBOOK 1.9.0 §11: the invitation is created once with `invitationCreateFields`. 1.12.0 §11: a manager with
        // operatives access (not an admin) may write only an operative-only invitation (`invitationIsOperativeOnly`);
        // anything else is refused here, before any write, instead of as a permission error.
        let invitationFields = try InvitationDocument.createFields(from: invitationData)
        try InvitationDocument.requireAllowed(invitationFields, inviterIsAdmin: inviterIsAdmin)
        try await db.collection("invitations").document(invitationId).setData(invitationFields)
        
        print("🔥🔥🔥 DEBUG: Invitation document created successfully")
        
        // Create user document immediately so they appear in manage users list
            // User will have passwordSet: false until they accept invitation
            let userId = Self.invitedUserDocumentId(decision: decision, generatedId: UUID().uuidString)
            guard let requiresAge = CanonicalBusinessEngine.userCreateRequiresAgeConfirmation(
                creatorUserId: invitedBy,
                targetUserId: userId
            ) else {
                throw NSError(
                    domain: "UserCreationError",
                    code: 503,
                    userInfo: [NSLocalizedDescriptionKey: "Could not check the invite placeholder. Try again."]
                )
            }
            if requiresAge {
                throw NSError(
                    domain: "UserCreationError",
                    code: 400,
                    userInfo: [NSLocalizedDescriptionKey: "Invite placeholders must not use the self-create path."]
                )
            }
            guard let placeholder = CanonicalBusinessEngine.invitePlaceholderUserWriteFields() else {
                throw NSError(
                    domain: "UserCreationError",
                    code: 503,
                    userInfo: [NSLocalizedDescriptionKey: "Could not check the invite placeholder. Try again."]
                )
            }
            // Determine role based on permissions
            var userRole: UserRole = .basic
            if permissions.adminAccess {
                userRole = .admin
            } else if permissions.manager {
                userRole = .manager
            } else if permissions.operativeMode {
                userRole = .operative
            }
            
            let operativeManagerId: String? = {
                guard !hasNoLineManager else { return nil }
                guard (permissions.operativeMode || permissions.manager || permissions.adminAccess), let m = resolvedManagerIds.first else { return nil }
                return m
            }()
            
            let inviteTp = invitedTradeTypePreset?.trimmingCharacters(in: .whitespacesAndNewlines)
            let inviteTc = invitedTradeTypeCustom?.trimmingCharacters(in: .whitespacesAndNewlines)
            var newUser = AppUser(
                id: userId,
                email: emailLower, // store lowercase for Firestore rule (userEmails claim)
                organizationId: organizationId,
                role: userRole,
                createdAt: Date(),
                firstName: firstName,
                surname: surname,
                mobileNumber: mobileNumber,
                isActive: placeholder.isActive,
                passwordSet: placeholder.passwordSet,
                permissions: permissions, // Use the permissions from the invitation
                isSuperAdmin: placeholder.isSuperAdmin,
                policyAccepted: placeholder.policyAccepted,
                assignedManagerUserId: operativeManagerId,
                assignedManagerUserIds: resolvedManagerIds,
                hasNoLineManager: hasNoLineManager,
                dayRate: permissions.operativeMode ? invitedOperativeDayRate : (permissions.manager ? invitedManagerDayRate : nil),
                tradeTypePreset: (permissions.operativeMode || permissions.manager) && inviteTp?.isEmpty == false ? inviteTp : nil,
                tradeTypeCustom: (permissions.operativeMode || permissions.manager) && inviteTc?.isEmpty == false ? inviteTc : nil,
                employmentType: employmentType,
                annualLeaveEnabled: resolvedAnnualLeaveEnabled,
                annualLeaveDaysPerYear: resolvedAnnualLeaveDays,
                annualLeaveYearStartMonth: resolvedAnnualLeaveStart,
                annualLeaveYearEndMonth: resolvedAnnualLeaveEnd,
                annualLeaveCarriesOver: resolvedAnnualLeaveCarry,
                annualLeaveYearAllowance: annualLeaveYearAllowance,
                annualLeaveYearAllowanceKey: annualLeaveYearAllowanceKey,
                timesheetsEnabled: resolvedTimesheetsEnabled
            )
            // Leave off: the company's figures are not theirs, so none is stored (`annualLeavePendingOmitFields`); switched
            // on later, they start from the company's figures of that day (`parseUserDocument`).
            newUser.annualLeaveDefaultsPending = !resolvedAnnualLeaveEnabled
            
            do {
                // Check current user's permissions before saving
                let currentUserId = currentUser?.uid
                
                if let currentUserId = currentUserId {
                    print("🔥🔥🔥 DEBUG: ========================================")
                    print("🔥🔥🔥 DEBUG: PERMISSION CHECK BEFORE CREATING USER")
                    print("🔥🔥🔥 DEBUG: Current user ID: \(currentUserId)")
                    print("🔥🔥🔥 DEBUG: This ID will be checked by Firestore rules")
                    print("🔥🔥🔥 DEBUG: ========================================")
                    
                    let currentUserDoc = try? await db.collection("users").document(currentUserId).getDocument()
                    if let currentUserData = currentUserDoc?.data() {
                        print("🔥🔥🔥 DEBUG: ========================================")
                        print("🔥🔥🔥 DEBUG: PERMISSION CHECK BEFORE CREATING USER")
                        print("🔥🔥🔥 DEBUG: Current user (inviter) Firebase document data:")
                        print("🔥🔥🔥 DEBUG: - Document exists: \(currentUserDoc?.exists ?? false)")
                        print("🔥🔥🔥 DEBUG: - Document ID: \(currentUserDoc?.documentID ?? "N/A")")
                        print("🔥🔥🔥 DEBUG: - User ID (auth.uid): \(currentUserId)")
                        print("🔥🔥🔥 DEBUG: - isSuperAdmin: \(currentUserData["isSuperAdmin"] ?? "N/A") (type: \(type(of: currentUserData["isSuperAdmin"])))")
                        print("🔥🔥🔥 DEBUG: - adminAccess: \(currentUserData["adminAccess"] ?? "N/A") (type: \(type(of: currentUserData["adminAccess"])))")
                        print("🔥🔥🔥 DEBUG: - role: \(currentUserData["role"] ?? "N/A") (type: \(type(of: currentUserData["role"])))")
                        print("🔥🔥🔥 DEBUG: - organizationId: \(currentUserData["organizationId"] ?? "N/A")")
                        print("🔥🔥🔥 DEBUG: ========================================")
                        
                        // Check exact values and types
                        let isSuperAdmin = currentUserData["isSuperAdmin"] as? Bool ?? false
                        let adminAccess = currentUserData["adminAccess"] as? Bool ?? false
                        let role = currentUserData["role"] as? String ?? ""
                        
                        print("🔥🔥🔥 DEBUG: Parsed values:")
                        print("🔥🔥🔥 DEBUG: - isSuperAdmin (bool): \(isSuperAdmin)")
                        print("🔥🔥🔥 DEBUG: - adminAccess (bool): \(adminAccess)")
                        print("🔥🔥🔥 DEBUG: - role (string): '\(role)'")
                        
                        let hasAdmin = isSuperAdmin || adminAccess || role == "admin"
                        print("🔥🔥🔥 DEBUG: Has admin permissions: \(hasAdmin)")
                        
                        if !hasAdmin {
                            print("🔥🔥🔥 DEBUG: ⚠️ WARNING: Current user does not have admin permissions!")
                            print("🔥🔥🔥 DEBUG: This user should have isSuperAdmin=true or adminAccess=true or role='admin'")
                            print("🔥🔥🔥 DEBUG: Please check the user document in Firebase Console and update it manually")
                            print("🔥🔥🔥 DEBUG: Make sure the fields are BOOLEAN (true/false) not STRING ('true'/'false')")
                            print("🔥🔥🔥 DEBUG: User document path: users/\(currentUserId)")
                        } else {
                            print("🔥🔥🔥 DEBUG: ✅ User HAS admin permissions - rules should allow create")
                            print("🔥🔥🔥 DEBUG: Firestore rules will check: isAdminOrSuperAdmin() function")
                            print("🔥🔥🔥 DEBUG: This function checks: isSuperAdmin==true OR adminAccess==true OR role=='admin'")
                            print("🔥🔥🔥 DEBUG: ========================================")
                            print("🔥🔥🔥 DEBUG: CRITICAL: If you still get permission denied:")
                            print("🔥🔥🔥 DEBUG: 1. Verify rules are deployed in Firebase Console")
                            print("🔥🔥🔥 DEBUG: 2. Check that isSuperAdmin/adminAccess are BOOLEAN (not string)")
                            print("🔥🔥🔥 DEBUG: 3. Wait 2-3 minutes after deploying rules")
                            print("🔥🔥🔥 DEBUG: 4. Try logging out and back in")
                            print("🔥🔥🔥 DEBUG: ========================================")
                        }
                    } else {
                        print("🔥🔥🔥 DEBUG: ⚠️ WARNING: Could not load current user document!")
                        print("🔥🔥🔥 DEBUG: Document may not exist at path: users/\(currentUserId)")
                        print("🔥🔥🔥 DEBUG: This means the user document needs to be created first")
                    }
                } else {
                    print("🔥🔥🔥 DEBUG: ⚠️ WARNING: No current user ID available!")
                }
                
                print("🔥🔥🔥 DEBUG: ========================================")
                print("🔥🔥🔥 DEBUG: ATTEMPTING TO CREATE NEW USER DOCUMENT")
                print("🔥🔥🔥 DEBUG: ========================================")
                print("🔥🔥🔥 DEBUG: New user document ID: \(userId)")
                print("🔥🔥🔥 DEBUG: New user email: \(email)")
                print("🔥🔥🔥 DEBUG: Organization ID: \(organizationId)")
                print("🔥🔥🔥 DEBUG: Current authenticated user UID: \(currentUserId ?? "N/A")")
                print("🔥🔥🔥 DEBUG: Since userId (\(userId)) != currentUserId (\(currentUserId ?? "N/A")), rules will check isAdminOrSuperAdmin()")
                print("🔥🔥🔥 DEBUG: Rules check: isAdminOrSuperAdmin() must return true")
                print("🔥🔥🔥 DEBUG: ========================================")
                
                // Verify current user's permissions one more time right before create
                if let currentUserId = currentUserId {
                    let verifyDoc = try? await db.collection("users").document(currentUserId).getDocument()
                    if let verifyData = verifyDoc?.data() {
                        let verifyIsSuperAdmin = verifyData["isSuperAdmin"] as? Bool ?? false
                        let verifyAdminAccess = verifyData["adminAccess"] as? Bool ?? false
                        let verifyRole = verifyData["role"] as? String ?? ""
                        print("🔥🔥🔥 DEBUG: Final verification before create:")
                        print("🔥🔥🔥 DEBUG: - isSuperAdmin: \(verifyIsSuperAdmin) (type: \(type(of: verifyData["isSuperAdmin"])))")
                        print("🔥🔥🔥 DEBUG: - adminAccess: \(verifyAdminAccess) (type: \(type(of: verifyData["adminAccess"])))")
                        print("🔥🔥🔥 DEBUG: - role: '\(verifyRole)' (type: \(type(of: verifyData["role"])))")
                        print("🔥🔥🔥 DEBUG: - Has admin: \(verifyIsSuperAdmin || verifyAdminAccess || verifyRole == "admin")")
                    }
                }
                
                // Log what we're about to save
                var userData: [String: Any] = [
                    "email": newUser.email,
                    "organizationId": newUser.organizationId,
                    "role": newUser.role.rawValue,
                    "createdAt": Timestamp(date: newUser.createdAt),
                    "firstName": newUser.firstName,
                    "surname": newUser.surname,
                    "isActive": newUser.isActive,
                    "passwordSet": newUser.passwordSet,
                    "adminAccess": newUser.permissions.adminAccess,
                    "manager": newUser.permissions.manager,
                    "operatives": newUser.permissions.operatives,
                    "skills": false,
                    "qualifications": newUser.permissions.qualifications,
                    "materials": newUser.permissions.materials,
                    "operativeMode": newUser.permissions.operativeMode,
                    "annualLeaveSelfBook": newUser.permissions.annualLeaveSelfBook,
                    "timesheetSelfSign": newUser.permissions.timesheetSelfSign,
                    "weeklyReports": newUser.permissions.weeklyReports,
                    "dailyOverview": newUser.permissions.dailyOverview,
                    "subContractors": newUser.permissions.subContractors,
                    "siteAudit": newUser.permissions.siteAudit,
                    "wholesalersOrderHistory": newUser.permissions.wholesalersOrderHistory
                ]
                if let mobileNumber = newUser.mobileNumber {
                    userData["mobileNumber"] = mobileNumber
                }
                print("🔥🔥🔥 DEBUG: Data to be saved:")
                for (key, value) in userData {
                    print("🔥🔥🔥 DEBUG:   \(key): \(value) (type: \(type(of: value)))")
                }
                
                // Use saveUser function (it does the same thing but with proper error handling)
                print("🔥🔥🔥 DEBUG: Attempting to save user document to users/\(userId)...")
                print("🔥🔥🔥 DEBUG: Current auth UID: \(currentUserId ?? "N/A")")
                print("🔥🔥🔥 DEBUG: Rules will check: isAdminOrSuperAdmin() for UID \(currentUserId ?? "N/A")")
                print("🔥🔥🔥 DEBUG: Document path: users/\(userId)")
                print("🔥🔥🔥 DEBUG: This is a CREATE operation (document doesn't exist yet)")
                
                // Claim this email in the org so only one user doc per email can exist (Firestore rule)
                let userEmailsRef = db.collection("organizations").document(organizationId).collection("userEmails").document(emailLower)
                try await userEmailsRef.setData(["userId": userId])
                print("🔥🔥🔥 DEBUG: Set userEmails claim for \(emailLower) -> \(userId)")
                
                try await saveUser(newUser)
                let dayFields: [String: Any]? = Self.inviteUserRateFields(dayRate: newUser.dayRate).map {
                    ["payBasis": $0.payBasis, "dayRate": $0.dayRate]
                }
                if let rate = hourlyFields ?? dayFields {
                    if SecuritySwitchContext.privatePay {
                        // RULEBOOK 1.26.0 §8 (web `inviteUserCore`): the invited pay goes to `payProfiles/{placeholderId}`
                        // after the placeholder exists, never onto the shared users document.
                        try await writePayProfileOnly(subjectId: userId, profileWrite: rate)
                    } else {
                        try await db.collection("users").document(userId).setData(rate, merge: true)
                    }
                }
                let inviteVAT = vatNumber?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let inviteUTR = utrNumber?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !inviteVAT.isEmpty || !inviteUTR.isEmpty {
                    try await saveSensitiveProfile(userId: userId, utrNumber: inviteUTR, vatNumber: inviteVAT)
                }
                print("🔥🔥🔥 DEBUG: ✅ saveUser succeeded!")
                print("🔥🔥🔥 DEBUG: ✅ User document saved successfully for invited user: \(email)")
                print("🔥🔥🔥 DEBUG: User ID: \(userId)")
                print("🔥🔥🔥 DEBUG: Organization ID: \(organizationId)")
                print("🔥🔥🔥 DEBUG: User firstName: \(firstName), surname: \(surname)")
                print("🔥🔥🔥 DEBUG: User email: \(email)")
                
                // Verify the user was saved by reading it back
                let savedUser = try? await db.collection("users").document(userId).getDocument()
                if let savedData = savedUser?.data() {
                    print("🔥🔥🔥 DEBUG: ✅ Verified saved user - Email: \(savedData["email"] ?? "N/A"), OrgId: \(savedData["organizationId"] ?? "N/A")")
                } else {
                    print("🔥🔥🔥 DEBUG: ⚠️ Could not verify saved user - document may not exist")
                }
            } catch {
                print("🔥🔥🔥 DEBUG: ❌ Error saving user: \(error)")
                print("🔥🔥🔥 DEBUG: Error type: \(type(of: error))")
                if let nsError = error as NSError? {
                    print("🔥🔥🔥 DEBUG: Error domain: \(nsError.domain), code: \(nsError.code)")
                    print("🔥🔥🔥 DEBUG: Error userInfo: \(nsError.userInfo)")
                }
                throw error
            }
        
        // Point 172, the website's order: a former person's old records are linked once the person is saved, before the email.
        await afterPersonSaved?(userId)

        // Send invitation email. The invitation is created either way; a failed send is kept for Add User to show.
        lastInviteEmailProblem = await sendInvitationEmail(email: email, firstName: firstName, surname: surname, invitationId: invitationId, organizationId: organizationId)
    }
    
    /// The set-up email for an invitation, through the authenticated `sendEmail` function, template `invite_setup`
    /// (web docs/EMAIL_FUNCTION.md): the function renders the welcome pack and sends it only to the email stored on
    /// `invitations/{invitationId}` of `organizationId` (the open organisation when not given). There is no fallback
    /// sender: a failed send is reported, and the admin can resend from Manage Users. Returns nil when sent, else why
    /// not (Manage Users shows it instead of "sent").
    @discardableResult
    func sendInvitationEmail(email: String, firstName: String, surname: String, invitationId: String, organizationId: String? = nil) async -> String? {
        print("🔥🔥🔥 DEBUG: Sending invitation email to: \(email)")
        guard let orgId = Self.openOrganizationIdForWrites(
            requested: organizationId,
            openOrganizationId: currentOrganization?.firestoreDocumentId
        ) else {
            print("🔥🔥🔥 DEBUG: ❌ Invitation email not sent: no organisation is open")
            return "no organisation is open"
        }
        do {
            let result = try await AppEmailClient.send(
                template: .inviteSetup,
                organizationId: orgId,
                to: [email],
                data: AppEmailPayload.invitationData(invitationId: invitationId)
            )
            print("🔥🔥🔥 DEBUG: ✅ Invitation email sent (\(result.sentCount)) to: \(email)")
            return nil
        } catch {
            // Don't throw: the invitation is still created and the admin can resend it.
            let problem = AppEmailClient.message(for: error)
            print("🔥🔥🔥 DEBUG: ❌ Failed to send invitation email to \(email): \(problem)")
            return problem
        }
    }
    
    // MARK: - Admin Functions
    
    func getAllUsers() async throws -> [UserData] {
        guard let orgId = currentOrganization?.firestoreDocumentId else { return [] }
        let snapshot = try await db.collection("users")
            .whereField("organizationId", isEqualTo: orgId)
            .limit(to: 200)
            .getDocuments()
        
        return snapshot.documents.compactMap { doc in
            let data = doc.data()
            
            return UserData(
                id: doc.documentID,
                email: data["email"] as? String ?? "",
                displayName: data["displayName"] as? String ?? "",
                organizationId: data["organizationId"] as? String ?? "",
                role: data["role"] as? String ?? "basic",
                createdAt: (data["createdAt"] as? Timestamp)?.dateValue() ?? Date()
            )
        }
    }
    
    /// Firebase Authentication's built-in password-reset email (OOB link). Use when the email is **already registered** in Auth
    /// (e.g. invited user tried setup before, or same email was used in dev) — distinct from invitation / Resend setup links.
    func resetUserPassword(email: String) async throws {
        try await auth.sendPasswordReset(withEmail: email)
    }
    
    // MARK: - Booking Methods

    private func resolveWritableOrganizationId(preferred organizationId: String) async throws -> String {
        let preferredOrgId = normalizedOrganizationId(organizationId)
        do {
            let orgId = try await ensureReadableOrganization(preferredOrgId)
            await repairCurrentUserOrganizationAccess(organizationId: orgId)
            return orgId
        } catch {
            print("🔥🔥🔥 DEBUG: Preferred booking org \(preferredOrgId) was not readable: \(error.localizedDescription)")
        }

        // Never fall back to another company (the user's linked organisation): the write is for this one or
        // not at all (AGENTS rule 2, organisation context).
        throw NSError(
            domain: "FirebaseBackend",
            code: 403,
            userInfo: [NSLocalizedDescriptionKey: "Could not resolve a writable organization for bookings."]
        )
    }

    /// 1.33.1 review item 1: with a save's `BookingWriteSession`, the organisation is checked once for the whole save
    /// (never once per booking), with a bounded server read; a check that timed out makes the rest of the save wait
    /// briefly. The outcome of the check is the same as `resolveWritableOrganizationId(preferred:)`: a slow, offline or
    /// permission-refused read of the organisation document still writes to this organisation, never another.
    private func resolveWritableOrganizationId(preferred organizationId: String, session: BookingWriteSession?) async throws -> String {
        guard let session else { return try await resolveWritableOrganizationId(preferred: organizationId) }
        return try await session.organization(organizationId) { seconds in
            try await self.checkWritableOrganization(organizationId, timeoutSeconds: seconds)
        }
    }

    private func checkWritableOrganization(_ organizationId: String, timeoutSeconds: Double) async throws -> (id: String, timedOut: Bool) {
        let orgId = normalizedOrganizationId(organizationId)
        let refused = NSError(
            domain: "FirebaseBackend",
            code: 403,
            userInfo: [NSLocalizedDescriptionKey: "Could not resolve a writable organization for bookings."]
        )
        guard !orgId.isEmpty else { throw refused }
        let ref = db.collection("organizations").document(orgId)
        do {
            _ = try await Self.boundedServerRead(ref, timeoutSeconds: timeoutSeconds)
            return (orgId, false)
        } catch is FirestoreWriteAck.ReadTimedOut {
            print("🔥🔥🔥 DEBUG: ⏱️ Organisation check for \(orgId) timed out; the rest of this save waits briefly")
            return (orgId, true)
        } catch {
            if isFirestorePermissionDenied(error) || isOfflineNetworkError(error) { return (orgId, false) }
            do {
                _ = try await ref.getDocument(source: .cache)
                return (orgId, false)
            } catch {
                if isFirestorePermissionDenied(error) || isOfflineNetworkError(error) { return (orgId, false) }
                throw refused
            }
        }
    }
    
    /// RULEBOOK §1 partial writes. `changedFields` nil is a create: every field plus `id` and `createdAt`.
    /// Otherwise (1.7.0) the edited fields (`BookingWritePatch.labourFieldNames`, with the slot group
    /// `BOOKING_SLOT_WRITE_GROUP` sent together) go through `bookingUpdateWriteFields` against the stored booking and
    /// only what differs is written with `updateData`; `bookedBy` is never rewritten. An edit of a booking that is
    /// gone is refused as not-found (`bookingReplayRefusedIsFinal`), never turned into a create.
    /// Both carry `WriteMetadata`. A tombstoned or (for non-managers) cancelled booking is refused by the rules.
    /// 1.33.1: `ackTimeoutSeconds` bounds the wait for the server's confirmation (`FirestoreWriteAck`).
    func saveBooking(
        _ booking: Booking,
        organizationId: String,
        changedFields: Set<String>? = nil,
        ackTimeoutSeconds: Double = FirestoreWriteAck.defaultTimeoutSeconds,
        session: BookingWriteSession? = nil
    ) async throws {
        print("🔥🔥🔥 DEBUG: saveBooking called with organizationId: \(organizationId), bookingId: \(booking.id.uuidString)")
        // Never a booking under an id no person resolves to (`BookingPersonResolution`): a create always writes the
        // person, an edit only when it changes them.
        if booking.writableOperativeId == nil, changedFields == nil || changedFields?.contains("operativeId") == true {
            throw UnresolvedBookingPersonError()
        }
        // 1.33.1 review item 1: once per save with `session`.
        let orgId = try await resolveWritableOrganizationId(preferred: organizationId, session: session)
        let ref = db.collection("organizations").document(orgId).collection("bookings").document(booking.documentKey)
        let uid = currentUser?.uid

        if let changedFields {
            var fields = BookingWritePatch.labourWriteFields(changedFields)
            // RULEBOOK 1.11.0: `jobCollection` rides on every edit (`BOOKING_JOB_WRITE_GROUP`); unchanged it writes nothing.
            fields.insert("jobCollection")
            let next = BookingWritePatch.patch(
                BookingWritePatch.labourValues(booking, deletesClearedFields: true),
                fields: fields
            )
            guard !next.isEmpty else { return }
            // 1.33.1: the read before an edit is bounded, and reads the local cache when this device has a write to this
            // booking Firestore has not delivered yet (`readBeforeEdit`). Only a server answer of "not there" refuses
            // the edit (`editOfMissingDocumentIsRefused` / `bookingReplayRefusedIsFinal`, code 5); never a create.
            let read = try await Self.readBeforeEdit(ref, session: session)
            if let snapshot = read.snapshot, snapshot.exists, let stored = snapshot.data() {
                guard let write = CanonicalBusinessEngine.bookingUpdateWrite(before: stored, next: next) else {
                    throw CanonicalWriteUnavailableError(function: "bookingUpdateWriteFields")
                }
                let patch = write.firestoreFields(from: next)
                guard !patch.isEmpty else { return }
                print("🔥🔥🔥 DEBUG: Updating booking fields \(patch.keys.sorted()) at organizations/\(orgId)/bookings/\(booking.documentKey)")
                // 1.33.1: bounded wait for the server's confirmation (`FirestoreWriteAck`); the write itself is unchanged.
                let stamped = WriteMetadata.stamped(patch, userId: uid)
                try await FirestoreWriteAck.run(timeoutSeconds: ackTimeoutSeconds, pendingKey: ref.path) { try await ref.updateData(stamped) }
                return
            }
            switch FirestoreWriteAck.editReadOutcome(answeredByServer: read.answeredByServer, exists: false) {
            case .refuseMissing:
                throw NSError(
                    domain: "FIRFirestoreErrorDomain",
                    code: 5,
                    userInfo: [NSLocalizedDescriptionKey: CanonicalBusinessEngine.bookingReplayRefusedMessage]
                )
            case .writeUnchecked, .diffAgainstStored:
                // Only the edited fields, with `updateData` (fails on the server if the booking is really gone).
                let stamped = WriteMetadata.stamped(next, userId: uid)
                try await FirestoreWriteAck.run(timeoutSeconds: ackTimeoutSeconds, pendingKey: ref.path) { try await ref.updateData(stamped) }
                return
            }
        }

        var bookingData = BookingWritePatch.labourValues(booking, deletesClearedFields: false)
        bookingData["id"] = booking.documentKey
        bookingData["createdAt"] = Timestamp(date: booking.createdAt)

        print("🔥🔥🔥 DEBUG: Creating booking at organizations/\(orgId)/bookings/\(booking.documentKey)")

        // 1.33.1: bounded wait for the server's confirmation (`FirestoreWriteAck`); the write itself is unchanged.
        let stampedCreate = WriteMetadata.stamped(bookingData, userId: uid)
        try await FirestoreWriteAck.run(timeoutSeconds: ackTimeoutSeconds, pendingKey: ref.path) { try await ref.setData(stampedCreate, merge: true) }
        print("🔥🔥🔥 DEBUG: Booking saved successfully to Firebase")
    }
    
    /// RULEBOOK 1.41.0 §5 (`CanonicalBusinessEngine.bookingReplaceWrites`): the new booking and each replaced
    /// booking's delete with its tombstone, in ONE Firestore transaction that first re-reads every replaced booking and
    /// its tombstone (review 1.41 #3): one gone or tombstoned refuses with `BookingReplaceMessages.alreadyGone`, one
    /// whose `bookingDeleteFingerprint` differs from the copy the person was shown with `BookingReplaceMessages.changed`.
    /// The transaction waits at most `FirestoreWriteAck.defaultTimeoutSeconds` (review 1.41 #4): a transaction is never
    /// queued for a later replay, and one that did not confirm in time says `BookingReplaceMessages.notConfirmed`.
    /// Nothing is written when it throws.
    func createBookingReplacing(
        labour: Booking? = nil,
        manager: ManagerSiteBooking? = nil,
        replacing targets: [BookingReplaceTarget],
        organizationId: String,
        onLateApply: (@MainActor () -> Void)? = nil
    ) async throws {
        let orgId = try await resolveWritableOrganizationId(preferred: organizationId)
        guard let uid = currentUser?.uid, !uid.isEmpty else {
            throw NSError(domain: "FirebaseBackend", code: 401, userInfo: [NSLocalizedDescriptionKey: "Not signed in."])
        }
        let collection: String
        let documentKey: String
        var data: [String: Any]
        if let labour {
            guard labour.writableOperativeId != nil else { throw UnresolvedBookingPersonError() }
            collection = "bookings"
            documentKey = labour.documentKey
            data = BookingWritePatch.labourValues(labour, deletesClearedFields: false)
            data["createdAt"] = Timestamp(date: labour.createdAt)
        } else if let manager {
            collection = "managerSiteBookings"
            documentKey = manager.documentKey
            data = BookingWritePatch.managerValues(manager, deletesClearedFields: false)
            data["organizationId"] = orgId
            data["createdAt"] = Timestamp(date: manager.createdAt)
        } else {
            return
        }
        data["id"] = documentKey
        guard let plan = CanonicalBusinessEngine.bookingReplaceWrites(
            organizationId: orgId,
            bookingCollection: collection,
            bookingId: documentKey,
            replaced: targets.map(\.ref),
            deletedBy: uid
        ) else {
            throw Self.bookingReplaceError(BookingReplaceMessages.notSaved)
        }
        let expected = Dictionary(
            targets.map { ("\($0.ref.collection)/\($0.ref.bookingId.lowercased())", $0.fingerprint) },
            uniquingKeysWith: { first, _ in first }
        )
        var rows: [ReplaceDeleteRow] = []
        for row in plan.deletes {
            guard let fingerprint = expected["\(row.collection)/\(row.bookingId.lowercased())"] else {
                throw Self.bookingReplaceError(BookingReplaceMessages.notSaved)
            }
            var tombstone = row.tombstone
            tombstone["deletedAt"] = FieldValue.serverTimestamp()
            rows.append(ReplaceDeleteRow(
                collection: row.collection,
                ref: db.document(row.path),
                tombstoneRef: db.document(row.tombstonePath),
                tombstone: RulebookJSONBox(object: tombstone),
                expected: fingerprint
            ))
        }
        // A plain create (never a merge onto an existing document, RULEBOOK 1.20.2).
        let create = RulebookJSONBox(object: WriteMetadata.stamped(data, userId: uid))
        let createRef = db.document(plan.bookingPath)
        let database = db
        let outcome = ReplaceOutcomeBox()
        NSLog("BOOKING_REPLACE collection=%@ id=%@ replaces=%ld", collection, documentKey, rows.count)
        do {
            // Re-review 1.41 #5: a transaction that commits after the wait timed out still sends the delete's
            // follow-ups (`onLateApply`: the overtime reopen notices, after `CanonicalBusinessEngine.bookingReplaceWrites`).
            try await FirestoreWriteAck.run(
                timeoutSeconds: FirestoreWriteAck.defaultTimeoutSeconds,
                onSettledAfterTimeout: { error in
                    guard error == nil, outcome.value == "apply" else { return }
                    NSLog("BOOKING_REPLACE_CONFIRMED_LATE id=%@", documentKey)
                    onLateApply?()
                }
            ) {
                outcome.value = try await Self.runReplaceTransaction(db: database, deletes: rows, createRef: createRef, create: create)
            }
        } catch let error as NSError where error.domain == "BookingReplace" {
            throw error
        } catch is FirestoreWriteAck.TimedOut {
            NSLog("BOOKING_REPLACE_NOT_CONFIRMED id=%@", documentKey)
            throw Self.bookingReplaceError(BookingReplaceMessages.notConfirmed)
        } catch {
            NSLog("BOOKING_REPLACE_FAILED id=%@ error=%@", documentKey, error.localizedDescription)
            throw Self.bookingReplaceError(BookingReplaceMessages.serverFailure(code: BookingWritePatch.firestoreErrorCode(error)))
        }
        switch outcome.value {
        case "apply": return
        case "alreadyGone": throw Self.bookingReplaceError(BookingReplaceMessages.alreadyGone)
        default: throw Self.bookingReplaceError(BookingReplaceMessages.changed)
        }
    }

    nonisolated static func bookingReplaceError(_ message: String) -> NSError {
        NSError(domain: "BookingReplace", code: 409, userInfo: [NSLocalizedDescriptionKey: message])
    }

    /// One replaced booking for `runReplaceTransaction`: its refs, tombstone and the fingerprint the person was shown.
    nonisolated struct ReplaceDeleteRow: @unchecked Sendable {
        let collection: String
        let ref: DocumentReference
        let tombstoneRef: DocumentReference
        let tombstone: RulebookJSONBox
        let expected: String
    }

    nonisolated final class ReplaceOutcomeBox: @unchecked Sendable {
        var value = "apply"
    }

    /// The Replace transaction: every read first (each replaced booking and its tombstone), then — only when every one
    /// is still there and unchanged — the create and each delete with its tombstone. Returns `apply`, `alreadyGone` or
    /// `changed` (nothing written for the last two). `nonisolated` so the block never runs on the main actor.
    nonisolated private static func runReplaceTransaction(
        db: Firestore,
        deletes: [ReplaceDeleteRow],
        createRef: DocumentReference,
        create: RulebookJSONBox
    ) async throws -> String {
        let answer = try await db.runTransaction { transaction, errorPointer -> Any? in
            for row in deletes {
                let live: DocumentSnapshot
                let tombstone: DocumentSnapshot
                do {
                    live = try transaction.getDocument(row.ref)
                    tombstone = try transaction.getDocument(row.tombstoneRef)
                } catch {
                    errorPointer?.pointee = error as NSError
                    return nil
                }
                guard live.exists, !tombstone.exists, let data = live.data() else { return "alreadyGone" as NSString }
                // Re-review 1.41 #4: fail closed — an empty `CanonicalBusinessEngine.bookingDeleteFingerprint` on either side
                // never counts as unchanged.
                let liveFingerprint = BookingWritePatch.stored(data, collection: row.collection)
                if row.expected.isEmpty || liveFingerprint.isEmpty || liveFingerprint != row.expected {
                    return "changed" as NSString
                }
            }
            transaction.setData(create.object, forDocument: createRef)
            for row in deletes {
                transaction.deleteDocument(row.ref)
                transaction.setData(row.tombstone.object, forDocument: row.tombstoneRef)
            }
            return "apply" as NSString
        }
        return (answer as? String) ?? "apply"
    }

    /// 1.33.1: `getDocument(source: .server)` that gives up after `FirestoreWriteAck.defaultTimeoutSeconds` with
    /// `FirestoreWriteAck.ReadTimedOut` (nothing was written; `readBeforeEdit` then reads the local cache).
    static func boundedServerRead(
        _ ref: DocumentReference,
        timeoutSeconds: Double = FirestoreWriteAck.defaultTimeoutSeconds
    ) async throws -> DocumentSnapshot {
        let box = ServerReadBox()
        try await FirestoreWriteAck.run(timeoutSeconds: timeoutSeconds, timeoutError: FirestoreWriteAck.ReadTimedOut()) {
            box.snapshot = try await ref.getDocument(source: .server)
        }
        guard let snapshot = box.snapshot else { throw FirestoreWriteAck.ReadTimedOut() }
        return snapshot
    }

    /// 1.33.1: the stored copy an edit is compared with. When this device has a write to the document Firestore has
    /// not delivered yet (`SDKPendingWrites`), the local cache (which includes it); otherwise a bounded server read, and
    /// the local cache when that read times out. `answeredByServer` is true only for a server answer.
    /// Review item 1: with a save's `session`, the read is bounded by what is left of that save's waits, a timeout is
    /// noted on it, and once any wait of the save has timed out the cache is read straight away.
    static func readBeforeEdit(
        _ ref: DocumentReference,
        session: BookingWriteSession? = nil
    ) async throws -> (snapshot: DocumentSnapshot?, answeredByServer: Bool) {
        switch FirestoreWriteAck.editReadSource(
            pendingOnThisDevice: SDKPendingWrites.shared.contains(path: ref.path),
            afterTimeout: session?.timedOut ?? false
        ) {
        case .localCache:
            return (try? await ref.getDocument(source: .cache), false)
        case .server:
            do {
                return (try await boundedServerRead(ref, timeoutSeconds: session?.editReadSeconds ?? FirestoreWriteAck.defaultTimeoutSeconds), true)
            } catch is FirestoreWriteAck.ReadTimedOut {
                session?.noteTimeout()
                return (try? await ref.getDocument(source: .cache), false)
            }
        }
    }

    /// Earlier of the warning-scan start and the current week. Launch does not subscribe to older bookings.
    func launchScheduleLowerBound(now: Date = Date()) -> Date {
        let detection = currentOrganization?.settings.warningDetection ?? .default
        let invoicing = currentOrganization?.settings.invoicing ?? .default
        let bounds = CanonicalBusinessEngine.warningBounds(
            detection: detection,
            invoicing: invoicing,
            reference: now
        )
        // `bookingLoadStart`: the earlier of the warning window and this week, as web loads. This week's Monday is the
        // organisation's (`organizationWeekDayKeys`), never the phone's calendar or zone (RULEBOOK §1, guardrail 2).
        if let warningKey = CanonicalBusinessEngine.dayKeyInOrganizationZone(bounds.start),
           let weekKey = CanonicalBusinessEngine.organizationWeekStartDayKey(containing: now),
           let start = CanonicalBusinessEngine.bookingLoadStart(loadedFromDayKey: nil, neededDayKeys: [weekKey, warningKey]),
           let startKey = start.startDayKey,
           let day = CanonicalBusinessEngine.date(fromDayKey: startKey) {
            return day
        }
        // The script did not answer: the earlier of the warning start and the company's week.
        return LaunchStartupPolicy.launchBookingLowerBound(warningStart: bounds.start, weekStart: WeekRange.from(start: now).start)
    }

    func prepareLaunchScheduleQueryIfNeeded(now: Date = Date()) {
        guard !scheduleHistoryIsFull, scheduleHistoryStart == nil else { return }
        scheduleHistoryStart = launchScheduleLowerBound(now: now)
    }

    /// True when the listener bound moved earlier and stores should reload.
    @discardableResult
    func noteScheduleNeedsDate(_ date: Date) -> Bool {
        if scheduleHistoryIsFull { return false }
        prepareLaunchScheduleQueryIfNeeded()
        guard let current = scheduleHistoryStart else { return false }
        // `bookingLoadStart` decides whether this day is outside the download and where it now starts.
        if let loadedKey = CanonicalBusinessEngine.dayKeyInOrganizationZone(current),
           let neededKey = CanonicalBusinessEngine.dayKeyInOrganizationZone(date),
           let start = CanonicalBusinessEngine.bookingLoadStart(loadedFromDayKey: loadedKey, neededDayKeys: [neededKey]) {
            guard start.reload, let key = start.startDayKey,
                  let day = CanonicalBusinessEngine.date(fromDayKey: key) else { return false }
            scheduleHistoryStart = day
            return true
        }
        // The script did not answer: the download is left as it is (no Swift copy of `bookingLoadStart`).
        return false
    }

    /// Weekly report, invoicing, and a project week outside the launch window ask for the archive.
    @discardableResult
    func noteScheduleNeedsFullHistory() -> Bool {
        guard !scheduleHistoryIsFull else { return false }
        scheduleHistoryIsFull = true
        scheduleHistoryStart = nil
        return true
    }

    func scheduleBookingQueryStart() -> Date? {
        scheduleHistoryIsFull ? nil : scheduleHistoryStart
    }

    func loadBookings(organizationId: String, startingOn start: Date? = nil) async throws -> [Booking] {
        try await loadBookingsReportingAuthority(organizationId: organizationId, startingOn: start).bookings
    }

    /// `loadBookings`, and whether every query of the plan answered from the server (RULEBOOK 1.43.0 §8: sign-off
    /// waits for an authoritative read of the period's bookings, never cache or a partial plan).
    func loadBookingsReportingAuthority(
        organizationId: String,
        startingOn start: Date? = nil
    ) async throws -> (bookings: [Booking], authoritative: Bool) {
        let orgId = try await resolveWritableOrganizationId(preferred: organizationId)
        // RULEBOOK 1.10.0 §17: the booking queries `bookingQueryPlan` names (with `date >= start`), merged by id.
        let plan = bookingReadSources(organizationId: orgId, collection: "bookings", startingOn: start)
        let read = try await readPlannedQueryDocumentsReportingAuthority(plan.sources)
        let bookings = bookingsFromFirestoreDocuments(read.documents, wholeListOf: orgId)
        if bookings.isEmpty {
            NSLog("BOOKINGS_EMPTY org=%@ start=%@ plan=%@ — no booking documents in range", orgId, start.map { CanonicalBusinessEngine.isoString(from: $0) } ?? "all", plan.signature)
        }
        // Documents came but none could be read: not the server's "none" (the store then keeps its list).
        return (bookings, read.authoritative && (!bookings.isEmpty || read.documents.isEmpty))
    }

    func getQueryPreferringServer(_ query: Query) async throws -> QuerySnapshot {
        do {
            return try await Self.readCollectionFromServer(query, timeoutSeconds: 8)
        } catch {
            let timedOut = error is ServerReadTimeoutError
            guard timedOut || isFirestorePermissionDenied(error) || isOfflineNetworkError(error) else { throw error }
            let cached = try await query.getDocuments(source: .cache)
            if cached.documents.isEmpty {
                // No copy on this phone to show meanwhile: a slow answer is still waited for, as it always was.
                if timedOut { return try await query.getDocuments(source: .server) }
                throw error
            }
            return cached
        }
    }

    /// Firestore values as JSON for the rulebook. Timestamps become `{ seconds, nanoseconds }`, which
    /// `bookingDateMs` reads; references become their path. Other non-JSON values become null.
    nonisolated static func firestoreJSON(_ value: Any) -> Any {
        switch value {
        case let timestamp as Timestamp:
            return ["seconds": timestamp.seconds, "nanoseconds": timestamp.nanoseconds]
        case let date as Date:
            return date.timeIntervalSince1970 * 1000
        case let reference as DocumentReference:
            return reference.path
        case let map as [String: Any]:
            return map.mapValues { firestoreJSON($0) }
        case let list as [Any]:
            return list.map { firestoreJSON($0) }
        case let number as NSNumber where CFGetTypeID(number) != CFBooleanGetTypeID() && !number.doubleValue.isFinite:
            // A stored NaN or Infinity is not JSON: `JSONSerialization` would refuse the whole call, so one such
            // field made the reader return nothing for that document (and a batch reader for every document).
            return NSNull()
        case is String, is NSNumber, is NSNull:
            return value
        default:
            return NSNull()
        }
    }

    /// Operative bookings read through the rulebook's `parseBookingDocument`, the same reader web uses, so a
    /// lower-case status, a slot alias or a text date no longer drops a booking on iOS only.
    /// Falls back to `bookingFromFirestoreDocument` when the script does not answer.
    /// `wholeListOf`: the documents are the company's whole booking list, so a day no calendar has is noted
    /// (`StoredDateReads`, RULEBOOK 1.190.0 §1).
    func bookingsFromFirestoreDocuments(_ documents: [QueryDocumentSnapshot], wholeListOf organizationId: String? = nil) -> [Booking] {
        let stored = documents.map { (id: $0.documentID, data: $0.data()) }
        if let organizationId { StoredDateReads.note("bookings", organizationId: organizationId, records: stored.map(\.data)) }
        let payload: [[String: Any]] = stored.map { ["id": $0.id, "data": Self.firestoreJSON($0.data)] }
        guard let parsed = CanonicalBusinessEngine.parseBookingDocuments(payload) else {
            NSLog("BOOKINGS_PARSE_FAILED docs=%d — canonical script did not answer; using the fallback reader", documents.count)
            let fallback = documents.compactMap { bookingFromFirestoreDocument($0) }
            lastBookingDecodeReport = BookingDecodeReport(total: documents.count, refused: documents.count - fallback.count, repaired: 0, scriptFailed: true)
            return fallback
        }
        let bookings = parsed.compactMap(Self.booking(fromCanonical:))
        lastBookingDecodeReport = BookingDecodeReport(total: documents.count, refused: documents.count - bookings.count, repaired: 0, scriptFailed: false)
        if bookings.count < documents.count {
            NSLog("BOOKINGS_REFUSED kept=%d of %d — see BOOKING_UNREADABLE_ON_IOS lines for the ids", bookings.count, documents.count)
        }
        return bookings
    }

    /// 1.33.1 review fix 2: one labour booking read again after the server refused a write Firestore held for it
    /// (`BookingStore.dropLocalCopyAfterLateRefusal`). A server read bounded to 8 s, else this device's cache, read
    /// through the rulebook's `parseBookingDocument` (`parseBookingDocuments`) like every booking.
    func rereadBookingAfterLateRefusal(organizationId: String, documentId: String) async -> BookingLateRefusalReread {
        let orgId = normalizedOrganizationId(organizationId)
        guard !orgId.isEmpty, !documentId.isEmpty else { return .unknown }
        let ref = db.collection("organizations").document(orgId).collection("bookings").document(documentId)
        guard let snapshot = try? await getDocumentWithServerTimeoutAndCacheFallback(ref, timeoutSeconds: 8) else {
            return .unknown
        }
        guard snapshot.exists, let data = snapshot.data() else {
            // Only the server can say it is gone; a cache that lacks it says nothing.
            return snapshot.metadata.isFromCache ? .unknown : .missing
        }
        let payload: [[String: Any]] = [["id": snapshot.documentID, "data": Self.firestoreJSON(data)]]
        guard let parsed = CanonicalBusinessEngine.parseBookingDocuments(payload),
              let booking = parsed.compactMap(Self.booking(fromCanonical:)).first else { return .unknown }
        return .found(booking)
    }

    nonisolated static func booking(fromCanonical row: CanonicalBusinessEngine.CanonicalParsedBooking) -> Booking? {
        // RULEBOOK 1.7.0 §1: a job id is kept as stored (a lower-case or non-UUID job id no longer drops the booking).
        let storedProjectId = row.projectId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !storedProjectId.isEmpty,
              let timeSlot = TimeSlot.fromStored(row.timeSlot),
              let status = BookingStatus(rawValue: row.status) else {
            NSLog("BOOKING_UNREADABLE_ON_IOS id=%@ project=%@ slot=%@ status=%@", row.id, row.projectId, row.timeSlot, row.status)
            return nil
        }
        var booking = Booking(
            // A document id that is not a UUID keeps one stable in-app id instead of a new random one per read.
            id: UUID(uuidString: row.id) ?? OperativeKeyRegistry.derivedUUID(for: "booking.\(row.id)"),
            operativeId: Booking.internalOperativeId(for: row.operativeId),
            projectId: WorkDocumentKeys.inAppId(for: storedProjectId),
            date: Date(timeIntervalSince1970: row.dateMs / 1000),
            timeSlot: timeSlot,
            bookedBy: row.bookedBy,
            notes: row.notes.isEmpty ? nil : row.notes,
            status: status,
            workStartTime: row.workStartTime,
            workEndTime: row.workEndTime,
            isBreakRemoved: row.isBreakRemoved,
            otMultiplierOverride: row.otMultiplierOverride,
            bookingGroupId: row.bookingGroupId,
            createdAt: row.createdAtMs.map { Date(timeIntervalSince1970: $0 / 1000) },
            updatedAt: row.updatedAtMs.map { Date(timeIntervalSince1970: $0 / 1000) }
        )
        booking.operativeKey = row.operativeId
        booking.projectKey = storedProjectId
        // Firestore ids are case-sensitive: keep any id that `uuidString` would not spell the same way.
        booking.documentId = row.id == booking.id.uuidString ? nil : row.id
        // RULEBOOK 1.98.0 §8: the re-created booking's marker (`restoredFrom`).
        booking.restoredFrom = row.restoredFrom
        booking.bookedByUserId = row.bookedByUserId
        return booking
    }

    /// Manager site bookings read through the rulebook's `parseManagerSiteBookingDocument` (web uses the same reader).
    /// `wholeListOf`: as `bookingsFromFirestoreDocuments`.
    func managerSiteBookingsFromFirestoreDocuments(
        _ documents: [QueryDocumentSnapshot],
        wholeListOf organizationId: String? = nil
    ) -> [ManagerSiteBooking] {
        let stored = documents.map { (id: $0.documentID, data: $0.data()) }
        if let organizationId { StoredDateReads.note("managerSiteBookings", organizationId: organizationId, records: stored.map(\.data)) }
        let payload: [[String: Any]] = stored.map { ["id": $0.id, "data": Self.firestoreJSON($0.data)] }
        guard let parsed = CanonicalBusinessEngine.parseManagerSiteBookingDocuments(payload) else {
            return documents.compactMap { managerSiteBookingFromFirestoreDocument($0) }
        }
        // RULEBOOK 1.29.0 §25: the booking's own overtime rate, read by the same rulebook reader.
        let overtimeRates = OvertimeBookingInputs.managerSiteRates(documents: payload)
        return parsed.compactMap { row in
            guard let timeSlot = ManagerTimeSlot.fromStored(row.timeSlot),
                  let locationType = ManagerLocationType(rawValue: row.locationType) else { return nil }
            // RULEBOOK 1.7.0 §1: the document id and the job id are kept as stored (a non-UUID id gets a stable
            // in-app UUID and is written back unchanged).
            let locationKey = row.locationId?.trimmingCharacters(in: .whitespacesAndNewlines)
            var booking = ManagerSiteBooking(
                id: UUID(uuidString: row.id) ?? OperativeKeyRegistry.derivedUUID(for: "managerBooking.\(row.id)"),
                userId: row.userId,
                date: Date(timeIntervalSince1970: row.dateMs / 1000),
                timeSlot: timeSlot,
                locationType: locationType,
                locationId: (locationKey?.isEmpty == false ? locationKey : nil).map { WorkDocumentKeys.inAppId(for: $0) },
                customLocationName: row.customLocationName,
                workStartTime: row.workStartTime,
                workEndTime: row.workEndTime,
                isBreakRemoved: row.isBreakRemoved,
                bookingGroupId: row.bookingGroupId,
                createdAt: row.createdAtMs.map { Date(timeIntervalSince1970: $0 / 1000) } ?? Date(),
                updatedAt: row.updatedAtMs.map { Date(timeIntervalSince1970: $0 / 1000) } ?? Date()
            )
            booking.documentId = row.id == booking.id.uuidString ? nil : row.id
            booking.locationKey = locationKey?.isEmpty == false ? locationKey : nil
            booking.otMultiplierOverride = overtimeRates[row.id]
            // RULEBOOK 1.98.0 §8: the re-created booking's marker (`restoredFrom`).
            booking.restoredFrom = row.restoredFrom
            booking.bookedByUserId = row.bookedByUserId
            return booking
        }
    }

    func bookingFromFirestoreDocument(_ doc: QueryDocumentSnapshot) -> Booking? {
        let data = doc.data()
            
            // operativeId may be a Firebase Auth uid, not a UUID (web #189). Keep the booking and its stored id.
            guard let operativeIdString = (data["operativeId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !operativeIdString.isEmpty,
                  let projectIdString = (data["projectId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !projectIdString.isEmpty,
                  let date = (data["date"] as? Timestamp)?.dateValue(),
                  let timeSlotString = data["timeSlot"] as? String,
                  let timeSlot = TimeSlot.fromStored(timeSlotString),
                  let bookedBy = data["bookedBy"] as? String,
                  let statusString = data["status"] as? String,
                  let status = BookingStatus(rawValue: statusString) else {
                return nil
            }
            
            // Same stable in-app id as `booking(fromCanonical:)`, never a fresh random one.
            let id = UUID(uuidString: doc.documentID) ?? OperativeKeyRegistry.derivedUUID(for: "booking.\(doc.documentID)")
            let notes = data["notes"] as? String
            let workStartTime = data["workStartTime"] as? String
            let workEndTime = data["workEndTime"] as? String
            let isBreakRemoved = (data["isBreakRemoved"] as? Bool) ?? false
            let otMultiplierOverride: Double? = {
                guard let v = data["otMultiplierOverride"] else { return nil }
                if let n = v as? NSNumber { return n.doubleValue }
                if let d = v as? Double { return d }
                return nil
            }()
            let bookingGroupId = data["bookingGroupId"] as? String
            let createdAt = (data["createdAt"] as? Timestamp)?.dateValue() ?? Date()
            let updatedAt = (data["updatedAt"] as? Timestamp)?.dateValue() ?? Date()

            var booking = Booking(
                id: id,
                operativeId: Booking.internalOperativeId(for: operativeIdString),
                projectId: WorkDocumentKeys.inAppId(for: projectIdString),
                date: date,
                timeSlot: timeSlot,
                bookedBy: bookedBy,
                notes: notes,
                status: status,
                workStartTime: workStartTime,
                workEndTime: workEndTime,
                isBreakRemoved: isBreakRemoved,
                otMultiplierOverride: otMultiplierOverride,
                bookingGroupId: bookingGroupId,
                createdAt: createdAt,
                updatedAt: updatedAt
            )
            booking.operativeKey = operativeIdString
            booking.projectKey = projectIdString
            booking.documentId = doc.documentID == booking.id.uuidString ? nil : doc.documentID
            booking.bookedByUserId = data["bookedByUserId"] as? String
            return booking
    }

    func listenBookings(
        organizationId: String,
        startingOn start: Date? = nil,
        onAuthority: (@MainActor (_ authoritative: Bool) -> Void)? = nil,
        onChange: @escaping (_ bookings: [Booking], _ fromCache: Bool) -> Void
    ) {
        let orgId = normalizedOrganizationId(organizationId)
        guard !orgId.isEmpty else { return }
        // RULEBOOK 1.10.0 §17: one listener per `bookingQueryPlan` query, merged by id. The target names the plan, so
        // a new plan (visible jobs or own ids changed, `jobReadPlanDidChange`) re-attaches and the same plan is free.
        let plan = bookingReadSources(organizationId: orgId, collection: "bookings", startingOn: start)
        let target = "bookings:\(orgId)|\(start?.timeIntervalSince1970 ?? -1)|\(plan.signature)"
        bookingsLiveRequest = { [weak self] in self?.listenBookings(organizationId: organizationId, startingOn: start, onAuthority: onAuthority, onChange: onChange) }
        dataParityBookingsListenStart = .some(start)
        guard LaunchStartupPolicy.shouldAttachListener(
            activeTarget: bookingsLiveListenerTarget,
            requestedTarget: target
        ) else { return }
        bookingsLiveListener?.remove()
        bookingsLiveListenerTarget = target
        bookingsLiveListener = Self.listenPlannedSources(
            plan.sources,
            label: "bookings",
            fromQueryDocument: { $0 },
            fromDocument: { _ in nil },
            documentId: { $0.documentID },
            onRefused: { [weak self] in
                // RULEBOOK 1.26.0: refused by the rules. The listener keeps retrying on backoff; forgetting its target
                // lets the next re-plan replace it (removing it cancels the pending retry, so never two listeners).
                guard let self, self.bookingsLiveListenerTarget == target else { return }
                self.bookingsLiveListenerTarget = nil
            },
            parity: (key: "bookings", organizationId: orgId),
            onAuthority: onAuthority
        ) { [weak self] documents, fromCache in
            guard let self else { return }
            let currentOrganizationId = self.currentOrganization?.firestoreDocumentId
            guard WarningsBookingScanScheduler.acceptsListener(
                listenerOrganizationId: orgId,
                currentOrganizationId: currentOrganizationId,
                sessionOrganizationId: self.sessionOrganizationId
            ) else {
                print("🔥🔥🔥 DEBUG: bookings live listener ignored (organisation is no longer current) listener=\(orgId) current=\(currentOrganizationId ?? "nil") session=\(self.sessionOrganizationId)")
                return
            }
            if fromCache && documents.isEmpty {
                print("🔥🔥🔥 DEBUG: BOOKINGS_KEPT — ignored an empty cache snapshot")
                return
            }
            let list = self.bookingsFromFirestoreDocuments(documents, wholeListOf: orgId)
            onChange(list, fromCache)
        }
    }
    
    /// True when this call deleted it; false when it was already gone (RULEBOOK 1.138.1: only a real delete is told).
    @discardableResult
    func deleteBooking(_ booking: Booking, organizationId: String) async throws -> Bool {
        let orgId = try await resolveWritableOrganizationId(preferred: organizationId)
        do {
            return try await deleteBookingWithTombstone(
                collection: "bookings",
                bookingId: booking.documentKey,
                organizationId: orgId
            )
        } catch {
            let nsError = error as NSError
            // RULEBOOK 1.10.0 §2, §16: admins delete any labour booking, managers those on jobs they manage.
            if nsError.domain == "FIRFirestoreErrorDomain" && nsError.code == 7 {
                throw NSError(
                    domain: "FirebaseBackend",
                    code: 403,
                    userInfo: [
                        NSLocalizedDescriptionKey: "Only an admin or one of this job's managers can delete this booking.",
                        NSUnderlyingErrorKey: nsError
                    ]
                )
            }
            throw error
        }
    }

    /// RULEBOOK §2 / §16: deletes `organizations/{orgId}/{collection}/{bookingId}` and writes the tombstone
    /// `bookingTombstonePath` with `bookingTombstoneWriteFields` plus the server `deletedAt`, in ONE batch.
    /// The tombstone carries only its own fields (the rule allows nothing else; no write metadata).
    /// True when this call deleted it, false when it was already deleted (its tombstone is there).
    @discardableResult
    private func deleteBookingWithTombstone(collection: String, bookingId: String, organizationId orgId: String) async throws -> Bool {
        guard let uid = currentUser?.uid,
              let path = CanonicalBusinessEngine.bookingTombstonePath(organizationId: orgId, bookingId: bookingId),
              var tombstone = CanonicalBusinessEngine.bookingTombstoneWriteFields(
                bookingId: bookingId,
                collection: collection,
                deletedBy: uid,
                deletedFrom: "ios"
              ) else {
            throw NSError(
                domain: "FirebaseBackend",
                code: 400,
                userInfo: [NSLocalizedDescriptionKey: "Could not delete this booking: sign in again and retry."]
            )
        }
        tombstone["deletedAt"] = FieldValue.serverTimestamp()
        let batch = db.batch()
        batch.deleteDocument(db.collection("organizations").document(orgId).collection(collection).document(bookingId))
        batch.setData(tombstone, forDocument: db.document(path))
        do {
            try await batch.commit()
        } catch {
            let nsError = error as NSError
            // Tombstones are never updated. One already there means the booking is already deleted
            // (a second delete, or a replay whose first commit reached the server): nothing left to do.
            if nsError.domain == "FIRFirestoreErrorDomain" && nsError.code == 7,
               let existing = try? await db.document(path).getDocument(source: .server),
               existing.exists {
                return false
            }
            throw error
        }
        return true
    }

    /// Whether a delete run inside `FirestoreWriteAck` really deleted the booking (read after it settles).
    final class BookingDeleteApplied {
        var value = false
    }

    // MARK: - Manager / Admin site bookings (where I'm working – AM, PM, Full Day, Office)

    /// RULEBOOK §1 partial writes. `changedFields` nil is a create (every field plus `id`, `organizationId`,
    /// `createdAt`); otherwise only those fields (`BookingWritePatch.managerFieldNames`) with `updateData`.
    /// 1.33.1 review item 2: with a save's `session`, the read before an edit and the confirmation wait follow that
    /// save's waits (`BookingWriteSession`).
    func saveManagerSiteBooking(
        _ booking: ManagerSiteBooking,
        organizationId: String,
        changedFields: Set<String>? = nil,
        session: BookingWriteSession? = nil
    ) async throws {
        let ref = db.collection("organizations").document(organizationId).collection("managerSiteBookings").document(booking.documentKey)
        let uid = currentUser?.uid
        if let changedFields {
            // RULEBOOK 1.11.0: `jobCollection` goes with the location group.
            let patch = BookingWritePatch.patch(
                BookingWritePatch.managerValues(booking, deletesClearedFields: true),
                fields: BookingWritePatch.managerWriteFields(changedFields).union(["jobCollection"])
            )
            guard !patch.isEmpty else { return }
            // RULEBOOK 1.9.0 §1, §2: an edit is `managerSiteBookingUpdateWriteFields` against the stored copy — only
            // the fields the user changed, the slot group and the location group each together, never `id`,
            // `createdAt` or `organizationId`. An edit of a booking gone from the server is refused
            // (`editOfMissingDocumentIsRefused`), never re-created. Without a server read, the patch is sent with
            // `updateData` (which fails on a missing document).
            // 1.33.1: as `saveBooking` (`readBeforeEdit`): bounded, the local cache while this device's write to it is
            // still on its way, and only a server "not there" refuses. Otherwise (a read that failed too) the patch goes
            // with `updateData`, as before.
            let read = (try? await Self.readBeforeEdit(ref, session: session)) ?? (snapshot: nil, answeredByServer: false)
            if let snapshot = read.snapshot, snapshot.exists, let stored = snapshot.data() {
                var next = stored
                for (key, value) in patch { next[key] = value }
                guard let write = CanonicalBusinessEngine.managerSiteBookingUpdateWriteFields(before: stored, next: next) else {
                    throw CanonicalWriteUnavailableError(function: "managerSiteBookingUpdateWriteFields")
                }
                var changes = write.firestoreFields(from: next)
                for key in ["updatedAt", "updatedBy", "updatedFrom"] { changes.removeValue(forKey: key) }
                guard !changes.isEmpty else { return }
                // 1.33.1: bounded wait for the server's confirmation (`FirestoreWriteAck`); the write is unchanged.
                let stampedChanges = WriteMetadata.stamped(changes, userId: uid)
                try await FirestoreWriteAck.run(timeoutSeconds: session?.ackSeconds ?? FirestoreWriteAck.defaultTimeoutSeconds, pendingKey: ref.path) {
                    try await ref.updateData(stampedChanges)
                }
                return
            }
            if FirestoreWriteAck.editReadOutcome(answeredByServer: read.answeredByServer, exists: false) == .refuseMissing {
                if CanonicalBusinessEngine.editOfMissingDocumentIsRefused(isCreate: false, exists: false) ?? true {
                    throw NSError(
                        domain: "FIRFirestoreErrorDomain",
                        code: 5,
                        userInfo: [NSLocalizedDescriptionKey: CanonicalBusinessEngine.editOfMissingDocumentMessage]
                    )
                }
                return
            }
            let stampedPatch = WriteMetadata.stamped(patch, userId: uid)
            try await FirestoreWriteAck.run(timeoutSeconds: session?.ackSeconds ?? FirestoreWriteAck.defaultTimeoutSeconds, pendingKey: ref.path) {
                try await ref.updateData(stampedPatch)
            }
            return
        }
        var data = BookingWritePatch.managerValues(booking, deletesClearedFields: false)
        data["id"] = booking.documentKey
        data["organizationId"] = organizationId
        data["createdAt"] = Timestamp(date: booking.createdAt)
        let stampedCreate = WriteMetadata.stamped(data, userId: uid)
        try await FirestoreWriteAck.run(timeoutSeconds: session?.ackSeconds ?? FirestoreWriteAck.defaultTimeoutSeconds, pendingKey: ref.path) {
            try await ref.setData(stampedCreate, merge: true)
        }
    }

    func loadManagerSiteBookings(organizationId: String, startingOn start: Date? = nil) async throws -> [ManagerSiteBooking] {
        try await loadManagerSiteBookingsReportingAuthority(organizationId: organizationId, startingOn: start).bookings
    }

    /// `loadManagerSiteBookings`, and whether every query of the plan answered from the server (RULEBOOK 1.43.0 §8).
    func loadManagerSiteBookingsReportingAuthority(
        organizationId: String,
        startingOn start: Date? = nil
    ) async throws -> (bookings: [ManagerSiteBooking], authoritative: Bool) {
        // RULEBOOK 1.33.0 §17: `bookingQueryPlan` (whole collection for admins and every manager; 1.183.0: for operatives
        // the days booked while they were a manager, `PlannedReadSource.countsAsNoneWhenRefused`).
        let plan = bookingReadSources(organizationId: organizationId, collection: "managerSiteBookings", startingOn: start)
        let read = try await readPlannedQueryDocumentsReportingAuthority(plan.sources)
        return (managerSiteBookingsFromFirestoreDocuments(read.documents, wholeListOf: organizationId), read.authoritative)
    }

    func managerSiteBookingFromFirestoreDocument(_ doc: QueryDocumentSnapshot) -> ManagerSiteBooking? {
        let data = doc.data()
        guard let userId = data["userId"] as? String,
              let date = (data["date"] as? Timestamp)?.dateValue(),
              let timeSlotRaw = data["timeSlot"] as? String,
              let timeSlot = ManagerTimeSlot.fromStored(timeSlotRaw),
              let locationTypeRaw = data["locationType"] as? String,
              let locationType = ManagerLocationType(rawValue: locationTypeRaw) else { return nil }
        let id = UUID(uuidString: doc.documentID) ?? OperativeKeyRegistry.derivedUUID(for: "managerBooking.\(doc.documentID)")
        let locationKey = (data["locationId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let locationId = (locationKey?.isEmpty == false ? locationKey : nil).map { WorkDocumentKeys.inAppId(for: $0) }
        let customLocationName = data["customLocationName"] as? String
        let workStartTime = data["workStartTime"] as? String
        let workEndTime = data["workEndTime"] as? String
        let isBreakRemoved = (data["isBreakRemoved"] as? Bool) ?? false
        let bookingGroupId = data["bookingGroupId"] as? String
        let createdAt = (data["createdAt"] as? Timestamp)?.dateValue() ?? Date()
        let updatedAt = (data["updatedAt"] as? Timestamp)?.dateValue() ?? Date()
        var booking = ManagerSiteBooking(
            id: id,
            userId: userId,
            date: date,
            timeSlot: timeSlot,
            locationType: locationType,
            locationId: locationId,
            customLocationName: customLocationName,
            workStartTime: workStartTime,
            workEndTime: workEndTime,
            isBreakRemoved: isBreakRemoved,
            bookingGroupId: bookingGroupId,
            createdAt: createdAt,
            updatedAt: updatedAt
        )
        booking.documentId = doc.documentID == id.uuidString ? nil : doc.documentID
        // The booking's own overtime rate, as the labour reader above: without it two bookings at different rates
        // would read as the same booking.
        booking.otMultiplierOverride = (data["otMultiplierOverride"] as? NSNumber)?.doubleValue
        booking.bookedByUserId = data["bookedByUserId"] as? String
        booking.locationKey = locationKey?.isEmpty == false ? locationKey : nil
        return booking
    }

    func listenManagerSiteBookings(
        organizationId: String,
        startingOn start: Date? = nil,
        onAuthority: (@MainActor (_ authoritative: Bool) -> Void)? = nil,
        onChange: @escaping (_ bookings: [ManagerSiteBooking], _ fromCache: Bool) -> Void
    ) {
        let orgId = normalizedOrganizationId(organizationId)
        guard !orgId.isEmpty else { return }
        // RULEBOOK 1.10.0 §17: one listener per `bookingQueryPlan` query (see `listenBookings`).
        let plan = bookingReadSources(organizationId: orgId, collection: "managerSiteBookings", startingOn: start)
        let ownDaysOnly = plan.sources.contains { $0.countsAsNoneWhenRefused }
        let target = "managerSiteBookings:\(orgId)|\(start?.timeIntervalSince1970 ?? -1)|\(plan.signature)"
        managerScheduleLiveRequest = { [weak self] in self?.listenManagerSiteBookings(organizationId: organizationId, startingOn: start, onAuthority: onAuthority, onChange: onChange) }
        dataParityManagerScheduleListenStart = .some(start)
        guard LaunchStartupPolicy.shouldAttachListener(
            activeTarget: managerScheduleLiveListenerTarget,
            requestedTarget: target
        ) else { return }
        managerScheduleLiveListener?.remove()
        managerScheduleLiveListenerTarget = target
        managerScheduleLiveListener = Self.listenPlannedSources(
            plan.sources,
            label: "managerSiteBookings",
            fromQueryDocument: { $0 },
            fromDocument: { _ in nil },
            documentId: { $0.documentID },
            onRefused: { [weak self] in
                // Same as bookings: keep retrying, and let the next re-plan replace it.
                guard let self, self.managerScheduleLiveListenerTarget == target else { return }
                guard ownDaysOnly else {
                    self.managerScheduleLiveListenerTarget = nil
                    return
                }
                // An operative's own days as a manager: their jobs are read too, so days kept on this phone followed by
                // the refusal re-plan the job reads. Forgotten at once, that re-plan would ask again, and so on without
                // end. After 30 s the next re-plan asks again.
                let refused = self.managerScheduleLiveListener
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 30_000_000_000)
                    guard let self, let refused, self.managerScheduleLiveListener === refused else { return }
                    self.managerScheduleLiveListenerTarget = nil
                }
            },
            parity: (key: "managerSiteBookings", organizationId: orgId),
            onAuthority: onAuthority
        ) { [weak self] documents, fromCache in
            guard let self else { return }
            let currentOrganizationId = self.currentOrganization?.firestoreDocumentId
            guard WarningsBookingScanScheduler.acceptsListener(
                listenerOrganizationId: orgId,
                currentOrganizationId: currentOrganizationId,
                sessionOrganizationId: self.sessionOrganizationId
            ) else {
                print("🔥🔥🔥 DEBUG: manager schedule live listener ignored (organisation is no longer current) listener=\(orgId) current=\(currentOrganizationId ?? "nil") session=\(self.sessionOrganizationId)")
                return
            }
            if fromCache && documents.isEmpty {
                print("🔥🔥🔥 DEBUG: manager schedule kept — ignored an empty cache snapshot")
                return
            }
            let list = self.managerSiteBookingsFromFirestoreDocuments(documents, wholeListOf: orgId)
            onChange(list, fromCache)
        }
    }

    @discardableResult
    func deleteManagerSiteBooking(_ booking: ManagerSiteBooking, organizationId: String) async throws -> Bool {
        // Delete + `deletedBookings` tombstone in one batch (any member may write a managerSiteBookings tombstone).
        return try await deleteBookingWithTombstone(
            collection: "managerSiteBookings",
            bookingId: booking.documentKey,
            organizationId: organizationId
        )
    }

    // MARK: - Holiday Bookings

    /// Creates one leave request document per range (§9, `holidayRequestWriteFields`), all in one write: the whole request
    /// is saved or none of it (web `createRequests`).
    /// Use `updateHolidayBookingFields` / `decideHolidayBooking` for an existing document.
    /// Returns the bookings as stored (organisation-zone midnights, normalised slot and status).
    /// 1.33.1: `pendingSync` is true when the server did not confirm within the save's short wait (`LeaveWriteAck`):
    /// Firestore holds the write and sends it; a later refusal is announced (`SDKPendingWrites.settle`).
    @discardableResult
    func saveHolidayBookings(
        _ drafts: [HolidayBooking],
        organizationId: String,
        session: BookingWriteSession? = nil
    ) async throws -> (stored: [HolidayBooking], pendingSync: Bool) {
        guard !drafts.isEmpty else { return ([], false) }
        let orgId = try await resolveWritableOrganizationId(preferred: organizationId, session: session)
        let leave = db.collection("organizations").document(orgId).collection("holidayBookings")
        let creates = try drafts.map { try Self.holidayRequestCreate($0, organizationId: orgId) }
        let batch = db.batch()
        for create in creates {
            batch.setData(
                WriteMetadata.stamped(create.fields.mapValues(\.firestoreValue), userId: auth.currentUser?.uid),
                forDocument: leave.document(create.documentId)
            )
        }
        // Sent once; every record waits for that one answer, so each is marked Pending sync and settled by itself.
        let sent = Task { @MainActor in try await batch.commit() }
        var pending = false
        for create in creates {
            let ref = leave.document(create.documentId)
            let waits = try await LeaveWriteAck.run(ref: ref, organizationId: orgId, session: session) {
                try await sent.value
            }
            pending = pending || waits
        }
        return (creates.map { $0.stored }, pending)
    }

    /// The new leave request document (`holidayRequestWriteFields`, §9) as outbox values, so the online write and an
    /// offline queued create (RULEBOOK §2) send the same fields. `stored` is the booking as saved.
    static func holidayRequestCreate(
        _ booking: HolidayBooking,
        organizationId orgId: String
    ) throws -> (documentId: String, fields: [String: OfflineFieldValue], stored: HolidayBooking) {
        guard let fields = CanonicalBusinessEngine.holidayRequestWriteFields(
            id: booking.documentId,
            organizationId: orgId,
            userId: booking.userId,
            operativeId: booking.operativeIdRaw,
            startDayKey: booking.startDayKey,
            endDayKey: booking.endDayKey,
            timeSlot: booking.timeSlot.rawValue,
            status: booking.status.rawValue,
            approvedByUserId: booking.approvedByUserId
        ) else {
            throw NSError(domain: "FirebaseBackend", code: 400, userInfo: [NSLocalizedDescriptionKey: "This annual leave request is not complete."])
        }
        let isApproved = fields.status == HolidayStatus.approved.rawValue
        let data: [String: OfflineFieldValue] = [
            "id": .string(fields.id),
            "organizationId": .string(fields.organizationId),
            "userId": fields.userId.map { .string($0) } ?? .null,
            "operativeId": fields.operativeId.map { .string($0) } ?? .null,
            "startDate": .date(fields.startDate),
            "endDate": .date(fields.endDate),
            "status": .string(fields.status),
            "timeSlot": .string(fields.timeSlot),
            "approvedByUserId": fields.approvedByUserId.map { .string($0) } ?? .null,
            "approvedAt": isApproved ? .serverTimestamp : .null,
            "cancellationRequestedAt": .null,
            "cancellationRequestedByUserId": .null,
            "decisionNote": .null,
            "createdAt": .serverTimestamp,
        ]
        var stored = booking
        stored.organizationId = fields.organizationId
        stored.startDate = fields.startDate
        stored.endDate = fields.endDate
        stored.status = HolidayStatus(rawValue: fields.status) ?? booking.status
        stored.timeSlot = HolidayTimeSlot(rawValue: fields.timeSlot) ?? booking.timeSlot
        stored.approvedByUserId = fields.approvedByUserId
        stored.approvedAt = isApproved ? Date() : nil
        stored.cancellationRequestedAt = nil
        stored.cancellationRequestedByUserId = nil
        stored.decisionNote = nil
        return (fields.id, data, stored)
    }

    /// Partial update of an existing leave document: only `fields` plus `WriteMetadata` (§1).
    /// `documentId` is the stored document id (`HolidayBooking.documentId`), never the in-memory UUID.
    /// 1.33.1: returns true when the write is Pending sync (not confirmed within the save's short wait).
    @discardableResult
    func updateHolidayBookingFields(
        documentId: String,
        fields: [String: Any],
        organizationId: String,
        session: BookingWriteSession? = nil
    ) async throws -> Bool {
        guard !fields.isEmpty else { return false }
        let orgId = try await resolveWritableOrganizationId(preferred: organizationId, session: session)
        let ref = db.collection("organizations").document(orgId).collection("holidayBookings").document(documentId)
        let stamped = WriteMetadata.stamped(fields, userId: auth.currentUser?.uid)
        return try await LeaveWriteAck.run(ref: ref, organizationId: orgId, session: session) {
            try await ref.updateData(stamped)
        }
    }

    /// Approve or decline in one partial update (`holidayDecisionWriteFields`): status, approver,
    /// optional trimmed note (blank clears it), server `approvedAt`, and `WriteMetadata`. RULEBOOK 1.190.0 §9: only while
    /// the stored request still waits for it (`LeaveDecisionSave`).
    @discardableResult
    func decideHolidayBooking(
        _ booking: HolidayBooking,
        status: HolidayStatus,
        approverUid: String,
        decisionNote: String?,
        organizationId: String,
        session: BookingWriteSession? = nil
    ) async throws -> CanonicalHolidayDecisionFields {
        guard let decision = CanonicalBusinessEngine.holidayDecisionWriteFields(
            status: status.rawValue,
            approverUid: approverUid,
            decisionNote: decisionNote
        ) else {
            throw NSError(domain: "FirebaseBackend", code: 400, userInfo: [NSLocalizedDescriptionKey: "That decision is not valid."])
        }
        try await saveLeaveDecision(
            booking,
            action: status == .approved ? .approve : .decline,
            approverUid: approverUid,
            fields: [
                "status": decision.status,
                "approvedByUserId": decision.approvedByUserId,
                "decisionNote": decision.decisionNote.map { $0 as Any } ?? NSNull(),
                "approvedAt": FieldValue.serverTimestamp(),
            ],
            organizationId: organizationId,
            session: session
        )
        return decision
    }

    /// One decision on a leave record, in one transaction the server must answer (`LeaveDecisionSave.write`). `fields` nil
    /// removes the record (an accepted cancellation). It returns with the server's real answer, never after a wait of its
    /// own: a decision that was saved must be told to the person (as web).
    func saveLeaveDecision(
        _ booking: HolidayBooking,
        action: LeaveDecisionSave.Action,
        approverUid: String,
        fields: [String: Any]?,
        organizationId: String,
        session: BookingWriteSession? = nil
    ) async throws {
        let orgId = try await resolveWritableOrganizationId(preferred: organizationId, session: session)
        let ref = db.collection("organizations").document(orgId).collection("holidayBookings").document(booking.documentId)
        let database = db
        let seen = LeaveDecisionSave.seen(booking)
        let write = fields.map { RulebookJSONBox(object: WriteMetadata.stamped($0, userId: auth.currentUser?.uid)) }
        try await LeaveDecisionSave.answered(
            write: { sent in
                try await LeaveDecisionSave.write(
                    db: database, ref: ref, action: action, approverUid: approverUid, seen: seen, fields: write, sent: sent
                )
            },
            look: { await ServerCopy.of { try await ref.getDocument(source: .server) } },
            isMade: { copy in
                LeaveDecisionSave.state(
                    action, approverUid: approverUid, documentId: ref.documentID,
                    stored: copy.state == .found ? copy.fields : nil, seen: seen, sentBefore: true
                ) == .made
            }
        )
    }

    /// Document ids in `organizations/{orgId}/dismissedWarnings`. Empty when the read fails,
    /// so a denied or offline read does not hide qualification rows.
    func loadDismissedQualificationKeys(organizationId: String) async -> Set<String> {
        let trimmed = organizationId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        do {
            let snapshot = try await db.collection("organizations").document(trimmed)
                .collection("dismissedWarnings")
                .getDocuments()
            return Set(snapshot.documents.map(\.documentID))
        } catch {
            print("🔥🔥🔥 DEBUG: dismissedWarnings read failed for \(trimmed): \(error.localizedDescription)")
            return []
        }
    }

    /// Records that an expired qualification warning was dismissed. The document id is the
    /// script's `qualificationDismissKey`. Upcoming expiries must not be written here.
    func dismissExpiredQualification(
        operativeId: String,
        qualificationId: String,
        expiryDayKey: String,
        dismissKey: String
    ) async throws {
        guard let orgId = currentOrganization?.firestoreDocumentId.trimmingCharacters(in: .whitespacesAndNewlines),
              !orgId.isEmpty else {
            throw NSError(domain: "FirebaseBackend", code: 404, userInfo: [NSLocalizedDescriptionKey: "No organisation is open."])
        }
        guard let uid = auth.currentUser?.uid, !uid.isEmpty else {
            throw NSError(domain: "FirebaseBackend", code: 401, userInfo: [NSLocalizedDescriptionKey: "No user signed in"])
        }
        // RULEBOOK 1.149.0 §5 `qualificationDismissWriteFields`: the document id and its fields.
        guard let write = CanonicalBusinessEngine.qualificationDismissWriteFields(
            operativeId: operativeId,
            qualificationId: qualificationId,
            expiryDayKey: expiryDayKey,
            dismissedByUserId: uid
        ), write.documentId == dismissKey.trimmingCharacters(in: .whitespacesAndNewlines) else {
            throw NSError(domain: "FirebaseBackend", code: 400, userInfo: [NSLocalizedDescriptionKey: "This qualification warning cannot be dismissed."])
        }
        var fields = WriteMetadata.stamped(write.fields, userId: uid)
        fields["dismissedAt"] = FieldValue.serverTimestamp()
        try await db.collection("organizations").document(orgId)
            .collection("dismissedWarnings")
            .document(write.documentId)
            .setData(fields, merge: true)
    }

    /// RULEBOOK 1.56.0 §9, §17: `decision` is `leaveReadDecision(organizationId:)` — the whole collection (as before,
    /// `.all`) or an operative's own `or` queries (`.own`, each read from the server with the cache fallback, merged by
    /// document id; never the whole collection). `.nothing` reads nothing and returns an empty list.
    /// `fromServer` false: this phone's own copy answered, because the server refused or could not be reached.
    func loadHolidayBookings(
        organizationId: String,
        decision: LeaveReadDecision = .all
    ) async throws -> (bookings: [HolidayBooking], fromServer: Bool) {
        // Read path only — do not run writable-org repair (that can hang launch).
        let orgId = try await ensureReadableOrganization(organizationId)
        if case .nothing = decision { return ([], false) }
        if case .unavailable = decision {
            throw NSError(domain: "HolidayStore", code: 503, userInfo: [NSLocalizedDescriptionKey: LeaveReadDecision.unavailableMessage])
        }
        if case .own = decision {
            let read = try await readPlannedQueryDocumentsReportingAuthority(leaveReadSources(organizationId: orgId, decision: decision))
            let docs = read.documents
            let parsed = holidayBookingsFromFirestore(docs, organizationId: orgId)
            if LiveSnapshotMerge.loadYieldedNothing(collection: "holidayBookings", documentIds: docs.map(\.documentID), parsedCount: parsed.count) {
                throw RulebookReaderYieldedNothingError(collection: "annual leave", rowCount: docs.count)
            }
            return (parsed, read.authoritative)
        }
        let holidaysRef = db.collection("organizations").document(orgId).collection("holidayBookings")
        let snapshot: QuerySnapshot
        do {
            snapshot = try await holidaysRef.getDocuments(source: .server)
        } catch {
            if isFirestorePermissionDenied(error) {
                print("🔥🔥🔥 DEBUG: [HOLIDAY LOAD] Server denied holidayBookings read for \(orgId) - trying cache fallback")
                snapshot = try await holidaysRef.getDocuments(source: .cache)
            } else if isOfflineNetworkError(error) {
                print("🔥🔥🔥 DEBUG: [HOLIDAY LOAD] Offline while loading holidayBookings for \(orgId) - trying cache fallback")
                snapshot = try await holidaysRef.getDocuments(source: .cache)
            } else {
                throw error
            }
        }
        let parsed = holidayBookingsFromFirestore(snapshot.documents, organizationId: orgId)
        print("🔥🔥🔥 DEBUG: [HOLIDAY LOAD] docs=\(snapshot.documents.count) parsed=\(parsed.count) skipped=\(snapshot.documents.count - parsed.count)")
        // `HolidayStore.loadData` replaces its list with this result; a failed read keeps the leave on screen.
        if LiveSnapshotMerge.loadYieldedNothing(collection: "holidayBookings", documentIds: snapshot.documents.map(\.documentID), parsedCount: parsed.count) {
            throw RulebookReaderYieldedNothingError(collection: "annual leave", rowCount: snapshot.documents.count)
        }
        return (parsed, !snapshot.metadata.isFromCache)
    }

    /// RULEBOOK 1.5.0 §1 "Document readers", §9: leave documents are read only through the rulebook's
    /// `parseHolidayDocuments` (web reads them with the same function), so keys, status and slot synonyms,
    /// stored-case ids and organisation-zone day keys match web. Unreadable documents are dropped.
    private func holidayBookingsFromFirestore(
        _ documents: [QueryDocumentSnapshot],
        organizationId orgId: String
    ) -> [HolidayBooking] {
        let rows: [(id: String, data: [String: Any])] = documents.map { doc in
            (id: doc.documentID, data: doc.data())
        }
        StoredDateReads.note("holidayBookings", organizationId: orgId, records: rows.map(\.data))
        return Self.holidayBookings(fromDocuments: rows, organizationId: orgId)
    }

    /// `parseHolidayDocuments` over stored `{ id, data }` rows (Firestore values; converted with
    /// `firestoreJSON` for the script), mapped onto `HolidayBooking`. Tests call this with raw documents.
    static func holidayBookings(
        fromDocuments documents: [(id: String, data: [String: Any])],
        organizationId orgId: String
    ) -> [HolidayBooking] {
        let rows: [(id: String, data: [String: Any])] = documents.map { doc in
            (id: doc.id, data: (Self.firestoreJSON(doc.data) as? [String: Any]) ?? [:])
        }
        let records: [CanonicalHolidayDocument]
        if let all = CanonicalBusinessEngine.parseHolidayDocuments(rows) {
            records = all
        } else {
            // One document the script cannot take (for example a non-finite number) must not hide the rest.
            NSLog("HOLIDAYS_PARSE_FAILED docs=%d — reading leave documents one at a time", documents.count)
            records = rows.compactMap { CanonicalBusinessEngine.parseHolidayDocument(documentId: $0.id, data: $0.data) }
        }
        var rawById: [String: [String: Any]] = [:]
        for doc in documents where rawById[doc.id] == nil {
            rawById[doc.id] = doc.data
        }
        return records.compactMap { record in
            Self.holidayBooking(fromCanonical: record, raw: rawById[record.id] ?? [:], organizationId: orgId)
        }
    }

    /// Maps one `parseHolidayDocument` record onto `HolidayBooking`, keeping the document id, the stored
    /// `userId` / `operativeId` strings and the reader's day keys. Only the display timestamps the reader does
    /// not return (`createdAt`, `updatedAt`, `approvedAt`, `cancellationRequestedAt`) are read here.
    static func holidayBooking(
        fromCanonical record: CanonicalHolidayDocument,
        raw data: [String: Any],
        organizationId orgId: String
    ) -> HolidayBooking? {
        guard let startDate = OrganizationRulebookContext.date(fromDayKey: record.startDayKey),
              let endDate = OrganizationRulebookContext.date(fromDayKey: record.endDayKey) else {
            print("🔥🔥🔥 DEBUG: [HOLIDAY LOAD] skip \(record.id) — day keys \(record.startDayKey)…\(record.endDayKey)")
            return nil
        }
        func storedDate(_ key: String) -> Date? { firestoreDate(data[key]) }
        let createdAt = storedDate("createdAt") ?? Date()
        let updatedAt = storedDate("updatedAt") ?? createdAt
        let cancellationRequestedAt: Date? = record.cancellationRequested
            ? (storedDate("cancellationRequestedAt") ?? updatedAt)
            : nil
        return HolidayBooking(
            id: Manager.stableId(forFirestoreDocumentId: record.id),
            documentId: record.id,
            organizationId: record.organizationId ?? orgId,
            userId: record.userId,
            operativeIdRaw: record.operativeId,
            startDate: startDate,
            endDate: endDate,
            startDayKey: record.startDayKey,
            endDayKey: record.endDayKey,
            status: HolidayStatus(rawValue: record.status) ?? (record.approved ? .approved : .pending),
            timeSlot: HolidayTimeSlot(rawValue: record.timeSlot) ?? .fullDay,
            approvedByUserId: record.approvedByUserId,
            approvedAt: storedDate("approvedAt"),
            cancellationRequestedAt: cancellationRequestedAt,
            cancellationRequestedByUserId: record.cancellationRequestedByUserId,
            decisionNote: record.decisionNote,
            createdAt: createdAt,
            updatedAt: updatedAt
        )
    }

    /// Deletes the document the record was read from (`documentId`, stored case; web ids need not be UUIDs).
    /// 1.33.1: returns true when the delete is Pending sync (not confirmed within the save's short wait).
    @discardableResult
    func deleteHolidayBooking(
        _ booking: HolidayBooking,
        organizationId: String,
        session: BookingWriteSession? = nil
    ) async throws -> Bool {
        let orgId = try await resolveWritableOrganizationId(preferred: organizationId, session: session)
        let ref = db.collection("organizations").document(orgId).collection("holidayBookings").document(booking.documentId)
        return try await LeaveWriteAck.run(ref: ref, organizationId: orgId, session: session) {
            try await ref.delete()
        }
    }

    /// RULEBOOK 1.137.0 §2 `annual_leave.remove_for_other` (P411): deletes someone else's leave in a transaction, which
    /// the server must answer — Firestore never keeps it for later, even when the phone wrongly believes it is online.
    /// Same document and same delete as `deleteHolidayBooking`. A refusal or no answer is thrown.
    func deleteHolidayBookingOnline(
        _ booking: HolidayBooking,
        organizationId: String,
        session: BookingWriteSession? = nil
    ) async throws {
        let orgId = try await resolveWritableOrganizationId(preferred: organizationId, session: session)
        let ref = db.collection("organizations").document(orgId).collection("holidayBookings").document(booking.documentId)
        let database = db
        try await FirestoreWriteAck.run(timeoutError: FirestoreWriteAck.ReadTimedOut()) {
            try await FirebaseBackend.runOnlineLeaveDelete(db: database, ref: ref)
        }
    }

    /// `nonisolated` so the transaction block never runs on the main actor.
    nonisolated private static func runOnlineLeaveDelete(db: Firestore, ref: DocumentReference) async throws {
        _ = try await db.runTransaction { transaction, _ -> Any? in
            transaction.deleteDocument(ref)
            return nil
        }
    }

    func recordOperativeDayRateChange(
        organizationId: String,
        userId: String?,
        operativeId: UUID?,
        dayRate: Double?,
        effectiveAt: Date,
        payBasis: String? = nil
    ) async throws {
        let trimmedUser = userId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let uid = (trimmedUser?.isEmpty == false) ? trimmedUser : nil
        guard uid != nil || operativeId != nil else {
            throw NSError(
                domain: "FirebaseBackend",
                code: 0,
                userInfo: [NSLocalizedDescriptionKey: "recordOperativeDayRateChange requires userId and/or operativeId"]
            )
        }
        // RULEBOOK §8 `payRateHistoryWriteFields`: { userId, operativeId, dayRate, payBasis, effectiveAt } with
        // `effectiveAt` organisation-zone midnight; a nil rate writes a "rate cleared" row (dayRate and payBasis
        // null). The app adds `createdAt` and write metadata. History is never rewritten.
        guard let fields = CanonicalBusinessEngine.payRateHistoryWriteFields(
            userId: uid,
            // The stored operative id (a non-UUID or lower-case id keeps its stored form), never a re-cased UUID.
            // An id this phone cannot resolve is left out (never a derived id no one goes by).
            operativeId: operativeId.flatMap { Booking.storedOperativeId(for: $0) },
            rate: dayRate,
            payBasis: payBasis,
            effective: effectiveAt
        ) else {
            throw NSError(
                domain: "FirebaseBackend",
                code: 0,
                userInfo: [NSLocalizedDescriptionKey: "Could not build the rate history row."]
            )
        }
        let payload: [String: Any] = [
            "dayRate": fields.dayRate.map { $0 as Any } ?? NSNull(),
            "payBasis": fields.payBasis.map { $0 as Any } ?? NSNull(),
            "effectiveAt": Timestamp(date: fields.effectiveAt),
            "userId": fields.userId,
            "operativeId": fields.operativeId,
            "createdAt": FieldValue.serverTimestamp()
        ]
        try await db.collection("organizations")
            .document(organizationId)
            .collection("operativeDayRateHistory")
            .document(UUID().uuidString)
            .setData(WriteMetadata.stamped(payload, userId: auth.currentUser?.uid))
    }

    /// RULEBOOK 1.26.0 §8 `CanonicalBusinessEngine.rateHistoryQueryPlan`: the whole collection while `privatePay` is off
    /// (unchanged) or for a viewer who sees every pay; otherwise one `userId ==` query per person whose pay this viewer
    /// may see, merged by document id. 1.27.0: plus one `operativeId ==` + `userId == ''` query per catalogue operative
    /// in the plan's `operativeIds`. Each query stands alone: a refused one is skipped and the others still load; only
    /// when every query failed is the first error thrown.
    /// RULEBOOK 1.59.0 §11 / 1.70.0 §7: the organisation's former-person records (`deletedPeople`, staff only, may load on
    /// open), each read through the rulebook's `parseFormerPersonDocument`, for `weeklyReportLeaveRows` `formerPeople`.
    /// A refused or failed read is an empty list (the leave then reads "Person not found", as before 1.70.0).
    func loadFormerPeople(organizationId: String) async -> [[String: Any]] {
        do {
            let snapshot = try await db.collection("organizations").document(organizationId)
                .collection("deletedPeople").getDocuments()
            return snapshot.documents.compactMap { doc in
                let data = doc.data()
                // Only the record's own fields, JSON-safe (a Timestamp as epoch milliseconds).
                var row: [String: Any] = [:]
                if let name = data["displayName"] as? String { row["displayName"] = name }
                if let email = data["email"] as? String { row["email"] = email }
                if let ids = data["personIds"] as? [Any] { row["personIds"] = ids.compactMap { $0 as? String } }
                if let deletedBy = data["deletedBy"] as? String { row["deletedBy"] = deletedBy }
                if let deletedAt = data["deletedAt"] as? Timestamp {
                    row["deletedAt"] = deletedAt.dateValue().timeIntervalSince1970 * 1000
                }
                return CanonicalBusinessEngine.parseFormerPersonDocument(docId: doc.documentID, data: row)
            }
        } catch {
            NSLog("FORMER_PEOPLE_LOAD_FAILED org=%@ %@", organizationId, error.localizedDescription)
            return []
        }
    }

    /// `complete` (reports, RULEBOOK 1.150.0 §7, web `readOperativeDayRateHistory`): from the server, and every query must
    /// answer — part of the history is thrown as a failure, never used as the whole. `keepsRead` (the timesheet pages): see
    /// `PayHistoryRead`.
    func loadOperativeDayRateHistory(
        organizationId: String, complete: Bool = false, keepsRead: Bool = false
    ) async throws -> OperativeDayRateHistoryCollection {
        let orgRef = db.collection("organizations").document(organizationId)
        let collection = orgRef.collection("operativeDayRateHistory")
        let source: FirestoreSource = complete ? .server : .default
        switch rateHistoryPlan {
        case .all:
            let snapshot = try await collection.getDocuments(source: source)
            return try Self.payRateHistory(
                fromDocuments: snapshot.documents.map { (id: $0.documentID, data: $0.data()) }, organizationId: organizationId
            )
        case .people(let ids, let operativeIds):
            // With nobody signed in on the roster yet the plan asks nothing: an empty history is not the whole of it.
            if complete, payViewerRow == nil {
                throw NSError(
                    domain: "FirebaseBackend",
                    code: 0,
                    userInfo: [NSLocalizedDescriptionKey: "Pay-rate history not read: the signed-in person is not on the roster yet."]
                )
            }
            let queries: [(key: String, query: Query)] = ids.map { (key: "user|\($0)", query: collection.whereField("userId", isEqualTo: $0)) }
                + operativeIds.map { (key: "row|\($0)", query: Self.catalogueRateHistoryQuery(operativeId: $0)(orgRef)) }
            let scope = "\(organizationId)|\(currentUser?.uid ?? "")"
            var rows: [(id: String, data: [String: Any])] = []
            var seen = Set<String>()
            var firstError: Error?
            var failures = 0
            for (key, query) in queries {
                do {
                    let snapshot = try await query.getDocuments(source: source)
                    if keepsRead {
                        payHistoryRead.answered(
                            key, rows: snapshot.documents.map { (id: $0.documentID, data: $0.data()) },
                            fromCache: snapshot.metadata.isFromCache, scope: scope
                        )
                    }
                    for doc in snapshot.documents where seen.insert(doc.documentID).inserted {
                        rows.append((id: doc.documentID, data: doc.data()))
                    }
                } catch {
                    if complete { throw error }
                    if keepsRead, let held = payHistoryRead.held(key, scope: scope) {
                        for row in held where seen.insert(row.id).inserted { rows.append(row) }
                        continue
                    }
                    failures += 1
                    firstError = firstError ?? error
                    logAndReportError("⚠️ [PayHistory] one rate history query refused or failed: \(error.localizedDescription)")
                }
            }
            if !queries.isEmpty, failures == queries.count, let firstError { throw firstError }
            if keepsRead {
                for row in payHistoryRead.noLongerAsked(keys: queries.map(\.key), scope: scope) where seen.insert(row.id).inserted {
                    rows.append(row)
                }
            }
            return try Self.payRateHistory(fromDocuments: rows, organizationId: organizationId)
        }
    }

    /// The history a figure or a rate save is given: RULEBOOK 1.190.0 §1, §8 (web `dayRateHistoryStorage`): a rate change
    /// whose day is on no calendar could be in the period or not, so the read has failed. `organizationId`: noted for the
    /// message (`StoredDateReads`).
    static func payRateHistory(
        fromDocuments documents: [(id: String, data: [String: Any])],
        organizationId: String? = nil
    ) throws -> OperativeDayRateHistoryCollection {
        let records = documents.map(\.data)
        if let organizationId { StoredDateReads.note("operativeDayRateHistory", organizationId: organizationId, records: records) }
        let unread = FigureDates.unread("operativeDayRateHistory", records)
        guard unread.isEmpty else { throw FigureDates.unreadError(unread) }
        return operativeDayRateHistory(fromDocuments: documents)
    }

    /// RULEBOOK 1.6.0 §1 "Document readers", §8: `operativeDayRateHistory` rows are read only through the
    /// rulebook's `parsePayRateHistoryDocuments` (a "rate cleared" row keeps `dayRate` nil; a missing basis on an old
    /// row is day). The entry keeps its document id and the stored `operativeId` (a non-UUID id is kept, never
    /// dropped); `byOperativeId` is keyed by the in-app operative UUID string (`Booking.internalOperativeId`, the
    /// same id `Operative.id` uses), so a lookup with `operative.id.uuidString` finds rows stored in any case.
    static func operativeDayRateHistory(fromDocuments documents: [(id: String, data: [String: Any])]) -> OperativeDayRateHistoryCollection {
        let rows: [CanonicalDocumentRow]
        if let all = CanonicalBusinessEngine.parsePayRateHistoryDocuments(documents) {
            rows = all
        } else {
            NSLog("PAY_HISTORY_PARSE_FAILED docs=%d — reading history rows one at a time", documents.count)
            rows = documents.compactMap { CanonicalBusinessEngine.parsePayRateHistoryDocument(documentId: $0.id, data: $0.data) }
                .sorted { ($0.number("effectiveAt") ?? 0, $0.number("createdAt") ?? 0) < ($1.number("effectiveAt") ?? 0, $1.number("createdAt") ?? 0) }
        }
        var byUserId: [String: [OperativeDayRateHistoryEntry]] = [:]
        var byOperativeId: [String: [OperativeDayRateHistoryEntry]] = [:]
        for row in rows {
            guard let effectiveAt = row.date("effectiveAt") else { continue }
            let userId = row.optionalText("userId")
            let operativeIdRaw = row.optionalText("operativeId")
            let operativeId = operativeIdRaw.map { Booking.internalOperativeId(for: $0) }
            var entry = OperativeDayRateHistoryEntry(
                id: Manager.stableId(forFirestoreDocumentId: row.id),
                userId: userId,
                operativeId: operativeId,
                dayRate: row.bool("cleared") ? nil : row.number("dayRate"),
                effectiveAt: effectiveAt,
                createdAt: row.date("createdAt") ?? effectiveAt,
                payBasis: row.optionalText("payBasis")
            )
            entry.documentId = row.id
            entry.operativeIdRaw = operativeIdRaw
            if let userId {
                byUserId[userId, default: []].append(entry)
            }
            if let operativeId {
                byOperativeId[operativeId.uuidString, default: []].append(entry)
            }
        }
        return OperativeDayRateHistoryCollection(byUserId: byUserId, byOperativeId: byOperativeId)
    }

    // MARK: - Data Validation & Safeguards
    
    /// Validates that an organization exists before allowing operations
    func validateOrganizationExists(_ organizationId: String) async throws -> Bool {
        let trimmed = normalizedOrganizationId(organizationId)
        guard !trimmed.isEmpty else {
            throw NSError(domain: "FirebaseBackend", code: 400, userInfo: [NSLocalizedDescriptionKey: Self.companyNotOpenedMessage])
        }
        do {
            let doc = try await db.collection("organizations").document(trimmed).getDocument(source: .server)
            guard doc.exists else {
                print("🔥🔥🔥 DEBUG: ❌ Organization validation failed - organization does not exist: \(trimmed)")
                throw NSError(domain: "FirebaseBackend", code: 404, userInfo: [NSLocalizedDescriptionKey: "Organization not found"])
            }
            return true
        } catch {
            if isFirestorePermissionDenied(error) {
                // Match ensureReadableOrganization: some orgs deny root doc reads while subcollection writes still succeed.
                print("🔥🔥🔥 DEBUG: ⚠️ Org root read denied for \(trimmed) during validation — skipping strict existence check")
                return true
            }
            throw error
        }
    }
    
    /// Validates that user has organizationId before saving data
    func validateUserOrganizationLink(userId: String) async throws -> String {
        let userDoc = try await db.collection("users").document(userId).getDocument(source: .server)
        guard userDoc.exists, let userData = userDoc.data(),
              let organizationId = organizationIdFromFirestore(userData["organizationId"]) else {
            print("🔥🔥🔥 DEBUG: ❌ User validation failed - missing organizationId for user: \(userId)")
            throw NSError(domain: "FirebaseBackend", code: 400, userInfo: [NSLocalizedDescriptionKey: "User is not linked to an organization"])
        }
        
        // Validate organization exists
        _ = try await validateOrganizationExists(organizationId)
        return organizationId
    }
    
    /// Confirms the signed-in user document exists before a save.
    /// Does not write organizationId, role, adminAccess, isSuperAdmin, or permissions.adminAccess.
    @MainActor
    func ensureUserDocumentLinked(organizationId: String) async throws {
        guard let userId = currentUser?.uid,
              let userEmail = currentUser?.email else {
            print("🔥🔥🔥 DEBUG: [ensureUserDocumentLinked] ❌ User not authenticated")
            throw NSError(domain: "FirebaseBackend", code: 401, userInfo: [NSLocalizedDescriptionKey: "User not authenticated"])
        }
        
        let orgIdStr = normalizedOrganizationId(organizationId)
        print("🔥🔥🔥 DEBUG: [ensureUserDocumentLinked] Starting for user: \(userId), org: \(orgIdStr)")
        
        let userDocRef = db.collection("users").document(userId)
        
        do {
            let userDoc = try await userDocRef.getDocument(source: .server)
            
            if userDoc.exists {
                print("🔥🔥🔥 DEBUG: [ensureUserDocumentLinked] User document exists — not writing organizationId or privilege fields")
            } else {
                print("🔥🔥🔥 DEBUG: [ensureUserDocumentLinked] User document doesn't exist - creating it without organizationId or role")
                try await userDocRef.setData([
                    "email": userEmail,
                    "isActive": true,
                    "createdAt": Timestamp(date: Date()),
                    "updatedAt": Timestamp(date: Date())
                ])
                print("🔥🔥🔥 DEBUG: [ensureUserDocumentLinked] ✅ User document created without organizationId or role")
                
                let verifyDoc = try await userDocRef.getDocument()
                if verifyDoc.exists {
                    print("🔥🔥🔥 DEBUG: [ensureUserDocumentLinked] ✅ Verification passed - user document exists")
                } else {
                    print("🔥🔥🔥 DEBUG: [ensureUserDocumentLinked] ⚠️ Verification failed - user document was not created")
                }
            }
        } catch {
            let nsError = error as NSError
            print("🔥🔥🔥 DEBUG: [ensureUserDocumentLinked] ❌ Error: \(error.localizedDescription)")
            print("🔥🔥🔥 DEBUG: [ensureUserDocumentLinked] Error domain: \(nsError.domain), code: \(nsError.code)")
            if nsError.domain == "FIRFirestoreErrorDomain" && nsError.code == 7 {
                print("🔥🔥🔥 DEBUG: [ensureUserDocumentLinked] ❌ PERMISSION DENIED - User may not have permission to update their own document")
                print("🔥🔥🔥 DEBUG: [ensureUserDocumentLinked] This is OK - validation will check organization members as fallback")
            }
            throw error
        }
    }
    
    func recoverMissingOrganizationLink(userId: String, userEmail: String) async -> Bool {
        print("🔥🔥🔥 DEBUG: 🔧 Attempting to recover missing organization link for user: \(userId), email: \(userEmail)")
        if isRecoveringOrganizationLink {
            print("🔥🔥🔥 DEBUG: Organization recovery already in progress, skipping duplicate")
            return currentOrganization != nil
        }
        if let msg = errorMessage?.lowercased(), msg.contains("offline") {
            print("🔥🔥🔥 DEBUG: Skipping organization recovery while offline")
            return false
        }
        isRecoveringOrganizationLink = true
        defer { isRecoveringOrganizationLink = false }

        do {
            // Strategy 1/2: only orgs this uid belongs to — never scan the full collection (jetsam).
            let memberships = try await loadOrganizationMembershipDocuments(userId: userId)
            print("🔥🔥🔥 DEBUG: Found \(memberships.count) organisations for this user")
            if let preferred = memberships.first(where: { $0.role == "admin" }) ?? memberships.first {
                let organizationId = preferred.id
                let userRole = preferred.role
                let orgData = preferred.data
                print("🔥🔥🔥 DEBUG: ✅ Found organisation via membership: \(organizationId) (role: \(userRole))")
                print("🔥🔥🔥 DEBUG: Not writing users/\(userId).organizationId — opening \(organizationId) locally")

                await loadUserOrganization(userId: userId)
                if currentOrganization == nil {
                    await setCurrentOrganizationFromRecovery(orgId: organizationId, orgData: orgData, fallbackRole: userRole)
                }
                return currentOrganization != nil
            }
            
            // Strategy 3: Check user document for any organizationId that might exist
            let userDoc = try await db.collection("users").document(userId).getDocument(source: .server)
            if userDoc.exists, let userData = userDoc.data(),
               let orgId = organizationIdFromFirestore(userData["organizationId"]) {
                print("🔥🔥🔥 DEBUG: ✅ Found organizationId in user document: \(orgId)")
                // Verify organization exists
                let orgDoc = try await db.collection("organizations").document(orgId).getDocument(source: .server)
                if orgDoc.exists {
                    await loadUserOrganization(userId: userId)
                    return currentOrganization != nil
                }
            }
            
            // Same-email discovery across every users document is refused. There is no company to scope it to here.
            print("🔥🔥🔥 DEBUG: Skipping unscoped same-email user scan for \(userEmail)")
            if currentOrganization != nil {
                return true
            }

            // Do not scan the full `organizations` collection as a last resort — that jetsams
            // the Simulator. Membership and the user document already ran. Same-email listing did not.
            print("🔥🔥🔥 DEBUG: ⚠️ Could not find organization through any recovery strategy")
            print("🔥🔥🔥 DEBUG: User may need to contact support or recreate account")
            
            return false
        } catch {
            print("🔥🔥🔥 DEBUG: ❌ Error during recovery: \(error.localizedDescription)")
            return false
        }
    }
    
    /// Enhanced save with validation - ensures organizationId is valid before saving
    func saveProjectWithValidation(_ project: Project, organizationId: String) async throws {
        // Validate organization exists
        _ = try await validateOrganizationExists(organizationId)
        
        // Validate organizationId matches
        guard project.id.uuidString != "INITIAL-PLACEHOLDER" else {
            print("🔥🔥🔥 DEBUG: ⚠️ Skipping save of legacy placeholder project")
            return
        }
        
        // Save project (an edit of a stored project; never re-creates one deleted elsewhere)
        try await saveProject(project, organizationId: organizationId, mode: .update)
    }
    
    /// Enhanced load with recovery - automatically attempts recovery if organization link is missing
    @MainActor
    func loadUserOrganizationWithRecovery(userId: String) async {
        await loadUserOrganization(userId: userId)
        if let msg = errorMessage, msg.lowercased().contains("offline") {
            print("🔥🔥🔥 DEBUG: Skipping organization recovery retries while offline")
            return
        }
        
        // If organization is still nil after loading, attempt recovery
        if currentOrganization == nil, let userEmail = currentUser?.email {
            print("🔥🔥🔥 DEBUG: ⚠️ Organization is nil after load, attempting recovery...")
            let recovered = await recoverMissingOrganizationLink(userId: userId, userEmail: userEmail)
            if recovered, currentOrganization != nil {
                print("🔥🔥🔥 DEBUG: ✅ Recovery successful! Organization loaded: \(currentOrganization?.name ?? "N/A")")
                // Post notification that organization was recovered so stores can reload
                broadcastOrganizationDidLoadIfNeeded()
            } else {
                // Try one more time with a delay
                print("🔥🔥🔥 DEBUG: ⚠️ First recovery attempt failed, retrying in 2 seconds...")
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                let retryRecovered = await recoverMissingOrganizationLink(userId: userId, userEmail: userEmail)
                if retryRecovered, currentOrganization != nil {
                    print("🔥🔥🔥 DEBUG: ✅ Retry recovery successful!")
                    broadcastOrganizationDidLoadIfNeeded()
                } else {
                    errorMessage = Self.companyNotOpenedMessage
                }
            }
        } else if currentOrganization != nil {
            // Organization loaded successfully - notify stores to reload data
            print("🔥🔥🔥 DEBUG: ✅ Organization loaded successfully: \(currentOrganization?.name ?? "N/A")")
            broadcastOrganizationDidLoadIfNeeded()
        }
    }
    
    /// Force reload organization and all data - for manual recovery
    @MainActor
    func forceReloadOrganization() async {
        guard let userId = currentUser?.uid else {
            errorMessage = "User not authenticated"
            return
        }
        
        print("🔥🔥🔥 DEBUG: 🔄 Force reloading organization...")
        isLoading = true
        errorMessage = nil
        
        // Allow PlannerStoreWiring to run a fresh single-flight bootstrap after reload.
        hasBootstrappedOrgDataLoad = false
        isBootstrappingOrgDataLoad = false
        launchQuietUntil = nil

        // Refresh the company already chosen on this phone. Do not adopt another platform's organisation.
        currentOrganization = nil
        
        // First, try normal load
        await loadUserOrganization(userId: userId)
        if let msg = errorMessage, msg.lowercased().contains("offline") {
            isLoading = false
            print("🔥🔥🔥 DEBUG: Force reload aborted due to offline network")
            return
        }
        
        // If still nil, try recovery with all strategies
        if currentOrganization == nil {
            print("🔥🔥🔥 DEBUG: ⚠️ Normal load failed, attempting recovery...")
            if let userEmail = currentUser?.email {
                let recovered = await recoverMissingOrganizationLink(userId: userId, userEmail: userEmail)
                if recovered {
                    print("🔥🔥🔥 DEBUG: ✅ Recovery successful!")
                } else {
                    // Try one more time with a longer delay
                    print("🔥🔥🔥 DEBUG: ⚠️ First recovery failed, retrying...")
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    _ = await recoverMissingOrganizationLink(userId: userId, userEmail: userEmail)
                }
            }
        }
        
        // Post notification to reload all data
        broadcastOrganizationDidLoadIfNeeded(force: true)
        
        isLoading = false
        
        if currentOrganization != nil {
            print("🔥🔥🔥 DEBUG: ✅ Force reload successful: \(currentOrganization?.name ?? "N/A")")
            errorMessage = nil
        } else {
            let diagnostic = await diagnoseMissingData()
            print("🔥🔥🔥 DEBUG: ❌ Force reload failed. Diagnostic:\n\(diagnostic)")
            errorMessage = Self.companyNotOpenedMessage
        }
    }
    
    /// Validates data integrity before save operations
    func validateDataIntegrity(organizationId: String) async throws {
        // Check organization exists
        _ = try await validateOrganizationExists(organizationId)
        
        // Check user has access
        guard let userId = currentUser?.uid else {
            throw NSError(domain: "FirebaseBackend", code: 401, userInfo: [NSLocalizedDescriptionKey: "User not authenticated"])
        }
        
        // Try to validate user organization link
        // If user document doesn't have organizationId, check if user is in organization's members list
        do {
            let userOrgId = try await validateUserOrganizationLink(userId: userId)
            guard organizationIdsMatch(userOrgId, organizationId) else {
                throw NSError(domain: "FirebaseBackend", code: 403, userInfo: [NSLocalizedDescriptionKey: "User does not belong to this organization"])
            }
        } catch {
            // If user document validation fails, check if user is in organization's members list as fallback
            print("🔥🔥🔥 DEBUG: [validateDataIntegrity] User document validation failed, checking organization members as fallback...")
            let orgDoc = try await db.collection("organizations").document(organizationId).getDocument(source: .server)
            guard orgDoc.exists, let orgData = orgDoc.data() else {
                throw NSError(domain: "FirebaseBackend", code: 404, userInfo: [NSLocalizedDescriptionKey: "Organization not found"])
            }
            
            // Check if user is in members list
            if let members = orgData["members"] as? [String: String], members[userId] != nil {
                print("🔥🔥🔥 DEBUG: [validateDataIntegrity] ✅ User is in organization members list - validation passed")
                // Try to update user document with organizationId for future saves
                do {
                    try await ensureUserDocumentLinked(organizationId: organizationId)
                } catch {
                    print("🔥🔥🔥 DEBUG: [validateDataIntegrity] ⚠️ Could not update user document: \(error.localizedDescription)")
                    // Continue anyway since user is in members list
                }
                return // Validation passed
            }
            
            // If we get here, user is not in members list either - throw original error
            print("🔥🔥🔥 DEBUG: [validateDataIntegrity] ❌ User is not in organization members list")
            throw NSError(domain: "FirebaseBackend", code: 400, userInfo: [NSLocalizedDescriptionKey: "User is not linked to an organization"])
        }
    }
    
    /// Comprehensive diagnostic to check why data might be missing
    @MainActor
    func diagnoseMissingData() async -> String {
        var report = "🔍 DATA DIAGNOSTIC REPORT\n"
        report += "========================\n\n"
        
        // 1. Check authentication
        report += "1. AUTHENTICATION STATUS\n"
        if isAuthenticated {
            report += "   ✅ User is authenticated\n"
            if let user = currentUser {
                report += "   User ID: \(user.uid)\n"
                report += "   Email: \(user.email ?? "N/A")\n"
            }
        } else {
            report += "   ❌ User is NOT authenticated\n"
            report += "   ACTION: User needs to sign in\n"
            return report
        }
        
        guard let userId = currentUser?.uid else {
            report += "   ❌ Cannot get user ID\n"
            return report
        }
        
        // 2. Check user document
        report += "\n2. USER DOCUMENT\n"
        do {
            let userDoc = try await db.collection("users").document(userId).getDocument()
            if userDoc.exists {
                report += "   ✅ User document exists\n"
                if let userData = userDoc.data() {
                    report += "   User data keys: \(userData.keys.joined(separator: ", "))\n"
                    
                    if let orgId = userData["organizationId"] as? String {
                        report += "   ✅ organizationId found: \(orgId)\n"
                        
                        // 3. Check organization document
                        report += "\n3. ORGANIZATION DOCUMENT\n"
                        let orgDoc = try await db.collection("organizations").document(orgId).getDocument()
                        if orgDoc.exists {
                            report += "   ✅ Organization document exists\n"
                            if let orgData = orgDoc.data() {
                                let orgName = orgData["name"] as? String ?? "Unknown"
                                report += "   Organization name: \(orgName)\n"
                                
                                // 4. Check data in subcollections
                                report += "\n4. DATA IN SUBCOLLECTIONS\n"
                                
                                // Projects
                                // RULEBOOK 1.10.0 §17: the same planned reads the app runs (`jobQueryPlan`).
                                let projectRows = try await readPlannedJobRows(organizationId: orgId, collection: "projects")
                                let projectCount = projectRows.count
                                report += "   Projects: \(projectCount) found (plan: \(jobReadSources(organizationId: orgId, collection: "projects").signature))\n"
                                let readableProjects = Self.jobs(fromDocuments: projectRows, smallWorks: false).count
                                report += "   Projects read by the rulebook: \(readableProjects)\n"
                                let smallWorksRows = try await readPlannedJobRows(organizationId: orgId, collection: "smallWorks")
                                let readableSmallWorks = Self.jobs(fromDocuments: smallWorksRows, smallWorks: true).count
                                report += "   Small works: \(smallWorksRows.count) found, \(readableSmallWorks) read by the rulebook\n"
                                if projectCount > 0 {
                                    report += "   ✅ Projects exist in Firebase\n"
                                } else {
                                    report += "   ⚠️ No projects found (this might be normal if none created)\n"
                                }
                                
                                // Operatives
                                let operativesSnapshot = try await db.collection("organizations")
                                    .document(orgId)
                                    .collection("operatives")
                                    .getDocuments()
                                let operativeCount = operativesSnapshot.documents.count
                                report += "   Operatives: \(operativeCount) found, \(Self.operatives(fromDocuments: operativesSnapshot.documents.map { (id: $0.documentID, data: $0.data()) }).count) read by the rulebook\n"
                                if operativeCount > 0 {
                                    report += "   ✅ Operatives exist in Firebase\n"
                                } else {
                                    report += "   ⚠️ No operatives found (this might be normal if none created)\n"
                                }
                                
                                // Managers
                                let managersSnapshot = try await db.collection("organizations")
                                    .document(orgId)
                                    .collection("managers")
                                    .getDocuments()
                                let managerCount = managersSnapshot.documents.count
                                report += "   Managers: \(managerCount) found, \(Self.managers(fromDocuments: managersSnapshot.documents.map { (id: $0.documentID, data: $0.data()) }).count) read by the rulebook\n"
                                if managerCount > 0 {
                                    report += "   ✅ Managers exist in Firebase\n"
                                } else {
                                    report += "   ⚠️ No managers found (this might be normal if none created)\n"
                                }
                                
                                // Clients
                                let clientsSnapshot = try await db.collection("organizations")
                                    .document(orgId)
                                    .collection("clients")
                                    .getDocuments()
                                let clientCount = clientsSnapshot.documents.count
                                report += "   Clients: \(clientCount) found, \(Self.clients(fromDocuments: clientsSnapshot.documents.map { (id: $0.documentID, data: $0.data()) }).count) read by the rulebook\n"
                                if clientCount > 0 {
                                    report += "   ✅ Clients exist in Firebase\n"
                                } else {
                                    report += "   ⚠️ No clients found (this might be normal if none created)\n"
                                }
                                
                                // 5. Check current state
                                report += "\n5. APP STATE\n"
                                if currentOrganization != nil {
                                    report += "   ✅ Organization loaded in app: \(currentOrganization?.name ?? "N/A")\n"
                                } else {
                                    report += "   ❌ Organization NOT loaded in app\n"
                                    report += "   ACTION: Try 'Force Reload Data' button\n"
                                }
                                
                                report += "\n6. RULEBOOK READERS\n"
                                report += ReaderDiagnostics.shared.summary()

                                report += "\n7. RECOMMENDATION\n"
                                if currentOrganization == nil {
                                    report += "   ⚠️ Organization exists in Firebase but not loaded in app\n"
                                    report += "   ACTION: Tap 'Force Reload Data' in Settings\n"
                                } else if projectCount == 0 && operativeCount == 0 && managerCount == 0 && clientCount == 0 {
                                    report += "   ℹ️ No data exists in Firebase (this is normal for new accounts)\n"
                                } else {
                                    report += "   ✅ Data exists in Firebase. If not showing in app, try 'Force Reload Data'\n"
                                }
                                
                            } else {
                                report += "   ❌ Organization document has no data\n"
                            }
                        } else {
                            report += "   ❌ Organization document does NOT exist\n"
                            report += "   Organization ID: \(orgId)\n"
                            report += "   ACTION: Try recovery or contact support\n"
                        }
                    } else {
                        report += "   ❌ organizationId NOT found in user document\n"
                        report += "   ACTION: Try 'Force Reload Data' to trigger recovery\n"
                    }
                } else {
                    report += "   ❌ User document has no data\n"
                }
            } else {
                report += "   ❌ User document does NOT exist\n"
                report += "   ACTION: User may need to recreate account\n"
            }
        } catch {
            report += "   ❌ Error reading user document: \(error.localizedDescription)\n"
        }
        
        return report
    }
    
    /// Manually link user to a specific organization by ID
    /// Use this if you know the organization ID and want to force the link
    @MainActor
    func manuallyLinkToOrganization(organizationId: String) async -> Bool {
        do {
            try await switchActiveOrganization(to: organizationId)
            print("🔥🔥🔥 DEBUG: ✅✅✅ Organization loaded via manual link")
            return true
        } catch {
            print("🔥🔥🔥 DEBUG: ❌ Error linking to organization: \(error.localizedDescription)")
            errorMessage = error.localizedDescription
            return false
        }
    }

    /// Finds a better organization for this user when current org has no projects/small works.
    /// Returns true if the app switched `currentOrganization` and persisted the new org locally.
    @MainActor
    func autoSwitchToOrganizationWithWorkData(userId: String, currentOrganizationId: String) async -> Bool {
        // An empty project list must not move this phone to another company. The user stays until they tap Switch organisation.
        print("🔥🔥🔥 DEBUG: [OrgAutoSwitch] Skipped — this phone keeps \(currentOrganizationId)")
        _ = userId
        return false
    }
}

// MARK: - Data Models

struct UserData {
    let id: String
    let email: String
    let displayName: String
    let organizationId: String
    let role: String
    let createdAt: Date
}

struct OrganizationData {
    let id: String
    let name: String
    let members: [String: String] // userId: role
    let settings: [String: Any]
    let createdAt: Date
}

// MARK: - Firestore Rules Test Extension

extension FirebaseBackend {
    
    /// Test if Firestore rules are properly deployed by attempting a test write
    /// This helps diagnose if rules are actually deployed or if there's a permission issue
    func testFirestoreRules() async -> (success: Bool, message: String) {
        guard let currentUserId = currentUser?.uid else {
            return (false, "Not authenticated")
        }
        
        print("🔥🔥🔥 DEBUG: [RulesTest] Testing Firestore rules deployment...")
        print("🔥🔥🔥 DEBUG: [RulesTest] Current user ID: \(currentUserId)")
        
        // Try to read the current user's document (should always work if authenticated)
        do {
            let userDoc = try await db.collection("users").document(currentUserId).getDocument()
            if userDoc.exists {
                let data = userDoc.data() ?? [:]
                let isSuperAdmin = data["isSuperAdmin"] as? Bool ?? false
                let adminAccess = data["adminAccess"] as? Bool ?? false
                let role = data["role"] as? String ?? ""
                
                print("🔥🔥🔥 DEBUG: [RulesTest] ✅ Can read user document")
                print("🔥🔥🔥 DEBUG: [RulesTest] - isSuperAdmin: \(isSuperAdmin) (type: \(type(of: data["isSuperAdmin"])))")
                print("🔥🔥🔥 DEBUG: [RulesTest] - adminAccess: \(adminAccess) (type: \(type(of: data["adminAccess"])))")
                print("🔥🔥🔥 DEBUG: [RulesTest] - role: '\(role)' (type: \(type(of: data["role"])))")
                
                let hasAdmin = isSuperAdmin || adminAccess || role == "admin"
                
                if hasAdmin {
                    // Try a test write to verify rules allow admin writes
                    let testData: [String: Any] = [
                        "rulesTest": Timestamp(date: Date()),
                        "testedBy": currentUserId
                    ]
                    
                    // Try to update a test field (we'll remove it immediately)
                    try await db.collection("users").document(currentUserId).updateData(testData)
                    print("🔥🔥🔥 DEBUG: [RulesTest] ✅ Can write to user document - rules are working!")
                    
                    // Clean up test field
                    try? await db.collection("users").document(currentUserId).updateData([
                        "rulesTest": FieldValue.delete(),
                        "testedBy": FieldValue.delete()
                    ])
                    
                    return (true, "✅ Firestore rules are deployed and working correctly. Your user has admin permissions.")
                } else {
                    return (false, "⚠️ Rules are deployed, but your user document doesn't have admin permissions. Set isSuperAdmin=true, adminAccess=true, or role='admin' in Firebase Console.")
                }
            } else {
                return (false, "❌ User document doesn't exist. Please sign out and sign back in.")
            }
        } catch {
            print("🔥🔥🔥 DEBUG: [RulesTest] ❌ Error testing rules: \(error)")
            if let nsError = error as NSError? {
                if nsError.domain == "FIRFirestoreErrorDomain" && nsError.code == 7 {
                    return (false, "❌ Permission denied. This means:\n1. Firestore rules are NOT deployed, OR\n2. Your user document doesn't have admin permissions.\n\nPlease:\n- Deploy rules to Firebase Console\n- Set isSuperAdmin=true, adminAccess=true, or role='admin' in your user document")
                }
            }
            return (false, "❌ Error testing rules: \(error.localizedDescription)")
        }
    }
    
    // MARK: - Materials

    /// RULEBOOK 1.8.0 §1: a `materials/{id}` line read through `parseMaterialLineDocument` (non-UUID ids, odd units,
    /// numeric-string quantities and web lines are kept; the day is the organisation-zone `dayKey`, never device
    /// midnight). Ids map to stable in-app UUIDs with their stored spelling remembered. Nil without a job or name.
    static func materialItem(documentId: String, data: [String: Any]) -> MaterialItem? {
        guard let row = CanonicalBusinessEngine.parseMaterialLineDocument(documentId: documentId, data: data) else { return nil }
        let day = row.optionalText("dayKey").flatMap { OrganizationRulebookContext.date(fromDayKey: $0) }
            ?? row.date("dateMs")
            ?? row.date("addedAtMs")
            ?? Date()
        let quantity = row.number("quantity") ?? 1
        return MaterialItem(
            id: JobKeys.inAppId(row.id),
            // RULEBOOK 1.48.0: the stored quantity as it is (12.5 m stays 12.5; never rounded and written back).
            quantity: max(0, quantity),
            unit: MaterialUnit(rawValue: row.text("unit")) ?? .number,
            // RULEBOOK 1.48.0 `parseMaterialLineDocument` (`materialQuantityModel`): the order unit and what is in one,
            // worked out from the old fields for an older line, and from the old fields when an older build left the new
            // ones stale. Never derived in Swift.
            orderUnit: row.optionalText("orderUnit"),
            contentAmount: row.number("contentAmount"),
            contentMeasure: row.optionalText("contentMeasure"),
            material: row.text("material"),
            addedBy: row.text("addedBy"),
            addedByUserId: row.optionalText("addedByUserId"),
            addedAt: row.date("addedAtMs") ?? Date(timeIntervalSince1970: 0),
            editedBy: row.optionalText("editedBy"),
            editedByUserId: row.optionalText("editedByUserId"),
            editedAt: row.date("editedAtMs"),
            projectId: JobKeys.inAppId(row.text("projectId")),
            date: day,
            status: MaterialWorkflowStatus(rawValue: row.text("status")) ?? .draft,
            catalogueItemId: row.optionalText("catalogueItemId").map { JobKeys.inAppId($0) },
            brand: row.optionalText("brand"),
            productCode: row.optionalText("productCode"),
            size: row.optionalText("size"),
            length: row.optionalText("length"),
            lengthUnit: MaterialLengthUnit(rawValue: row.text("lengthUnit")),
            category: row.optionalText("category"),
            websiteURL: row.optionalText("websiteURL"),
            notes: row.optionalText("notes"),
            lastSentAt: row.date("lastSentAtMs"),
            lastSentRequestType: MaterialOrderRequest.RequestType(rawValue: row.text("lastSentRequestType"))
        )
    }

    private func materialItemFromFirestoreDocument(_ documentId: String, _ data: [String: Any]) -> MaterialItem? {
        Self.materialItem(documentId: documentId, data: data)
    }

    /// RULEBOOK 1.8.0 §1: the stored shape of a material line from `materialLineFields` (organisation-zone `dayKey`
    /// plus `date` at organisation-zone midnight; `material`/`name` and `length`/`sizeOrLength` mirrored; blanks null
    /// so a partial save removes them). Ids are written as stored. Native Timestamps for the instants.
    static func materialLinePayload(_ material: MaterialItem, addedByUserId: String?) -> [String: Any]? {
        let input: [String: Any] = [
            "id": WorkDocumentKeys.storedId(for: material.id),
            "projectId": JobKeys.storedJobId(for: material.projectId),
            "quantity": material.quantity,
            "unit": material.unit.rawValue,
            // RULEBOOK 1.48.0: the order unit and what is in one; `materialLineFields` writes the old `unit` / `length` /
            // `sizeOrLength` / `lengthUnit` with the nearest old meaning itself.
            "orderUnit": material.effectiveQuantityModel.orderUnit,
            "contentAmount": RulebookJSON.orNull(material.effectiveQuantityModel.contentAmount),
            "contentMeasure": RulebookJSON.orNull(material.effectiveQuantityModel.contentMeasure),
            "material": material.material,
            "dayKey": OrganizationRulebookContext.dayKey(material.date),
            "status": material.status.rawValue,
            "addedBy": material.addedBy,
            "addedByUserId": addedByUserId ?? NSNull(),
            "editedBy": material.editedBy ?? NSNull(),
            "editedByUserId": material.editedByUserId ?? NSNull(),
            "catalogueItemId": material.catalogueItemId.map { WorkDocumentKeys.storedId(for: $0) as Any } ?? NSNull(),
            "brand": material.brand ?? NSNull(),
            "productCode": material.productCode ?? NSNull(),
            "category": material.category ?? NSNull(),
            "size": material.size ?? NSNull(),
            "length": material.length ?? NSNull(),
            "lengthUnit": material.lengthUnit?.rawValue ?? NSNull(),
            "websiteURL": material.websiteURL ?? NSNull(),
            "notes": material.notes ?? NSNull(),
        ]
        guard var fields = CanonicalBusinessEngine.materialLineFields(input) else { return nil }
        fields["date"] = ScriptFirestoreValue.timestamp(ms: fields["date"]) ?? NSNull()
        fields["addedAt"] = Timestamp(date: material.addedAt)
        fields["editedAt"] = material.editedAt.map { Timestamp(date: $0) as Any } ?? NSNull()
        if let lastSentAt = material.lastSentAt { fields["lastSentAt"] = Timestamp(date: lastSentAt) }
        if let lastSentRequestType = material.lastSentRequestType { fields["lastSentRequestType"] = lastSentRequestType.rawValue }
        return fields
    }
    
    private func truthyFirestoreBool(_ value: Any?) -> Bool {
        (value as? Bool == true) || (value as? Int == 1)
    }

    private func normalizedMaterialOwnerString(_ value: String?) -> String {
        (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
    
    private func materialAddedByMatchesAuthUser(_ material: MaterialItem) -> Bool {
        let normalizedAddedBy = normalizedMaterialOwnerString(material.addedBy)
        let authDisplay = normalizedMaterialOwnerString(currentUser?.displayName)
        let authEmail = normalizedMaterialOwnerString(currentUser?.email)
        return normalizedAddedBy == authDisplay || normalizedAddedBy == authEmail
    }

    private func materialAddedByMatchesUserDocument(_ material: MaterialItem, userData: [String: Any]) -> Bool {
        let normalizedAddedBy = normalizedMaterialOwnerString(material.addedBy)
        let email = normalizedMaterialOwnerString(userData["email"] as? String)
        let firstName = normalizedMaterialOwnerString(userData["firstName"] as? String)
        let surname = normalizedMaterialOwnerString(userData["surname"] as? String)
        let lastName = normalizedMaterialOwnerString(userData["lastName"] as? String)
        let fullName = [firstName, surname].filter { !$0.isEmpty }.joined(separator: " ")
        let alternateFullName = [firstName, lastName].filter { !$0.isEmpty }.joined(separator: " ")
        return normalizedAddedBy == email ||
            (!fullName.isEmpty && normalizedAddedBy == fullName) ||
            (!alternateFullName.isEmpty && normalizedAddedBy == alternateFullName)
    }

    private func currentUserOwnsLegacyMaterial(_ material: MaterialItem, organizationId: String) async -> Bool {
        guard let uid = currentUser?.uid else { return false }
        let orgId = normalizedOrganizationId(organizationId)
        guard let snap = try? await db.collection("users").document(uid).getDocument(source: .server),
              snap.exists,
              let userData = snap.data(),
              organizationIdsMatch(organizationIdFromFirestore(userData["organizationId"]), orgId) else {
            return materialAddedByMatchesAuthUser(material)
        }
        return materialAddedByMatchesUserDocument(material, userData: userData) || materialAddedByMatchesAuthUser(material)
    }
    
    /// Mirrors materials delete rules: admins/managers may delete any; others only their own booking.
    private func canCurrentUserDeleteMaterial(_ material: MaterialItem, organizationId: String) async -> Bool {
        guard let uid = currentUser?.uid else { return false }
        let orgId = normalizedOrganizationId(organizationId)
        guard let snap = try? await db.collection("users").document(uid).getDocument(source: .server),
              snap.exists,
              let userData = snap.data(),
              organizationIdsMatch(organizationIdFromFirestore(userData["organizationId"]), orgId) else {
            if let ownerId = material.addedByUserId, !ownerId.isEmpty {
                return ownerId == uid
            }
            return materialAddedByMatchesAuthUser(material)
        }
        let isSuperAdmin = truthyFirestoreBool(userData["isSuperAdmin"])
        let adminAccess = truthyFirestoreBool(userData["adminAccess"])
        let role = userData["role"] as? String ?? ""
        let adminLike = isSuperAdmin || adminAccess || role == "admin"
        let manager = truthyFirestoreBool(userData["manager"])
        if adminLike || manager {
            return true
        }
        if let ownerId = material.addedByUserId, !ownerId.isEmpty {
            return ownerId == uid
        }
        return materialAddedByMatchesUserDocument(material, userData: userData) || materialAddedByMatchesAuthUser(material)
    }
    
    /// Same path resolution as material writes so loads and listeners see newly saved rows.
    func resolveOrganizationIdForMaterials(preferredOrganizationId: String) async throws -> String {
        let preferredOrgId = normalizedOrganizationId(preferredOrganizationId)
        // AGENTS rule 2: the open organisation only. A read failure is reported, never answered with another
        // company (the person's home company in `users/{uid}.organizationId`).
        let target = await resolveOrganizationIdForFirebaseWrites(preferredFallback: preferredOrgId) ?? ""
        guard !target.isEmpty else {
            throw NSError(
                domain: "FirebaseBackend",
                code: 400,
                userInfo: [NSLocalizedDescriptionKey: Self.companyNotOpenedMessage]
            )
        }
        return try await ensureReadableOrganization(target)
    }
    
    /// Whether a material save is a new line or an edit: an edit names the copy the user opened (`opened`); a line
    /// saved by an older build without it is an edit when it carries `editedAt` (every edit screen sets it, a new
    /// line never does).
    static func materialSaveMode(material: MaterialItem, opened: MaterialItem?) -> RecordSaveMode {
        (opened == nil && material.editedAt == nil) ? .create : .update
    }

    /// RULEBOOK §1 "Partial writes only" / `editOfMissingDocumentIsRefused`. A new line is created whole. An edit
    /// writes only the fields the user changed against the copy they opened (`opened`, `materialLineWriteFields`), so a
    /// field someone else changed meanwhile (status, quantity, notes) is never written back; an edit of a line that is
    /// gone from the server is refused (`RecordDeletedElsewhereError`), never re-created. Online only (RULEBOOK §2:
    /// material lines are not in `OFFLINE_ACTIONS`).
    func saveMaterialItem(_ material: MaterialItem, organizationId: String, opened: MaterialItem? = nil) async throws {
        let mode = Self.materialSaveMode(material: material, opened: opened)
        let orgId = try await resolveOrganizationIdForMaterials(preferredOrganizationId: organizationId)
        do {
            try await ensureUserDocumentLinked(organizationId: orgId)
        } catch {
            print("🔥🔥🔥 DEBUG: [saveMaterialItem] ensureUserDocumentLinked: \(error.localizedDescription)")
        }
        await repairCurrentUserOrganizationAccess(organizationId: orgId)

        // RULEBOOK 1.8.0 §1: the line lives at its stored document id; the day is an organisation-zone day key.
        let docRef = db.collection("organizations").document(orgId)
            .collection("materials")
            .document(WorkDocumentKeys.storedId(for: material.id))

        let serverSnapshot = try await docRef.getDocument(source: .server)
        if RecordWritePlan.action(mode: mode, documentExists: serverSnapshot.exists) == .refuseDeletedElsewhere {
            throw RecordDeletedElsewhereError(collection: "materials", documentId: docRef.documentID)
        }
        if serverSnapshot.exists,
           let serverData = serverSnapshot.data(),
           let serverMaterial = materialItemFromFirestoreDocument(serverSnapshot.documentID, serverData) {
            guard await canCurrentUserDeleteMaterial(serverMaterial, organizationId: orgId) else {
                throw NSError(
                    domain: "FirebaseBackend",
                    code: 403,
                    userInfo: [NSLocalizedDescriptionKey: "You can only edit materials that you booked."]
                )
            }
        }

        var effectiveAddedByUserId = material.addedByUserId?.trimmingCharacters(in: .whitespacesAndNewlines)
        if effectiveAddedByUserId?.isEmpty == true {
            effectiveAddedByUserId = nil
        }
        // RULEBOOK 1.188.0 §28: the claim comes before the owner is filled in below, or it would never be made.
        if effectiveAddedByUserId == nil, serverSnapshot.exists,
           let uid = currentUser?.uid,
           await currentUserOwnsLegacyMaterial(material, organizationId: orgId) {
            // Legacy material rows predate addedByUserId. Claim with a one-field update first so rules can
            // verify the existing addedBy value before the full edit save.
            do {
                try await docRef.updateData(["addedByUserId": uid])
            } catch {
                print("⚠️ [FirebaseBackend] Legacy material owner backfill skipped: \(error.localizedDescription)")
            }
            effectiveAddedByUserId = uid
        }
        if effectiveAddedByUserId == nil {
            let authUid = currentUser?.uid ?? Auth.auth().currentUser?.uid
            if let authUid, !authUid.isEmpty {
                effectiveAddedByUserId = authUid
            }
        }
        
        guard let data = Self.materialLinePayload(material, addedByUserId: effectiveAddedByUserId) else {
            throw CanonicalWriteUnavailableError(function: "materialLineFields")
        }
        let uid = currentUser?.uid
        // RULEBOOK 1.8.0 §1 "Partial writes only": a new line is created whole; an edit writes only the fields
        // `materialLineWriteFields` names against the server copy (never a full `setData`, which deleted fields the
        // other app writes). `addedAt` / `addedBy` / `addedByUserId` are never rewritten.
        if serverSnapshot.exists, let stored = serverSnapshot.data() {
            // The copy the user opened when there is one (only their own changes are sent); an older queued edit with
            // no opened copy still diffs against the server copy.
            let before: [String: Any]
            if let opened, let openedData = Self.materialLinePayload(opened, addedByUserId: effectiveAddedByUserId) {
                before = openedData
            } else {
                before = stored
            }
            guard let write = CanonicalBusinessEngine.peopleDocumentWrite("materialLineWriteFields", before: before, next: data) else {
                throw CanonicalWriteUnavailableError(function: "materialLineWriteFields")
            }
            let changes = write.firestoreFields(from: data)
            if !changes.isEmpty {
                try await docRef.updateData(WriteMetadata.stamped(changes, userId: uid))
            }
        } else {
            let createPayload = data.filter { !($0.value is NSNull) }
            try await docRef.setData(WriteMetadata.stamped(createPayload, userId: uid))
        }

        // RULEBOOK 1.33.0 §16 `canManageMaterialCatalogue`: only admins and super admins add catalogue items (the
        // rules refuse anyone else), so a manager's or operative's material line never tries to.
        if material.catalogueItemId == nil, let role = JobAccessContext.readViewer?.role,
           CanonicalBusinessEngine.canManageMaterialCatalogue(role) {
            // Reads the whole catalogue first. The material line is already saved, so this must not hold the sheet open.
            Task {
                do {
                    try await self.upsertMaterialCatalogueFromMaterial(material, viewer: role, organizationId: orgId)
                } catch {
                    logAndReportError("⚠️ [FirebaseBackend] Catalogue upsert from material failed: \(error.localizedDescription)")
                }
            }
        }
        
        print("✅ [FirebaseBackend] Material saved successfully to Firebase")
    }

    /// RULEBOOK 1.156.0 §28 `materialCatalogueItemFromLine`: the catalogue item a typed line adds, with its order unit and
    /// what is in one (a Reel stays a Reel); nil when a row already has the name or the code. A catalogue that did not load
    /// throws, so nothing is added.
    private func upsertMaterialCatalogueFromMaterial(
        _ material: MaterialItem,
        viewer: CanonicalBusinessEngine.CanonicalStaffAccountRole,
        organizationId: String
    ) async throws {
        guard !material.material.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let catalogItems = try await loadMaterialCatalogue(organizationId: organizationId)
        let itemId = WorkDocumentKeys.storedId(for: UUID())
        let now = Date()
        guard let answer = CanonicalBusinessEngine.materialCatalogueItemFromLine(
            Self.materialCatalogueLineInput(material),
            catalogue: catalogItems.map { ["name": $0.name, "productCode": RulebookJSON.orNull($0.productCode)] },
            viewer: viewer,
            newId: itemId,
            createdAt: now,
            createdByUserId: currentUser?.uid ?? material.addedByUserId ?? "unknown",
            createdByName: currentUser?.displayName ?? currentUser?.email ?? material.addedBy
        ) else { return }
        var payload = (ScriptFirestoreValue.native(answer) as? [String: Any]) ?? [:]
        payload["createdAt"] = Timestamp(date: now)
        let orgId = try await resolvedOrganizationIdForMaterialCatalogueWrite(organizationId)
        let ref = db.collection("organizations").document(orgId).collection("materialCatalogue").document(itemId)
        try await writeChangedRosterRow(ref, payload: payload, previousPayload: nil, writeFields: "materialCatalogueItemWriteFields", mode: .create)
    }

    /// The `line` of `materialCatalogueItemFromLine`, from a job's material line.
    static func materialCatalogueLineInput(_ material: MaterialItem) -> [String: Any] {
        let model = material.effectiveQuantityModel
        return [
            "material": material.material,
            "catalogueItemId": RulebookJSON.orNull(material.catalogueItemId.map { WorkDocumentKeys.storedId(for: $0) }),
            "brand": RulebookJSON.orNull(material.brand),
            "productCode": RulebookJSON.orNull(material.productCode),
            "unit": material.unit.rawValue,
            "orderUnit": model.orderUnit,
            "contentAmount": RulebookJSON.orNull(model.contentAmount),
            "contentMeasure": RulebookJSON.orNull(model.contentMeasure),
            "size": RulebookJSON.orNull(material.size),
            "length": RulebookJSON.orNull(material.length),
            "lengthUnit": RulebookJSON.orNull(material.lengthUnit?.rawValue),
            "category": RulebookJSON.orNull(material.category),
        ]
    }

    func backfillMaterialCatalogueFromExistingMaterials(organizationId: String) async throws {
        let orgId = try await resolveOrganizationIdForMaterials(preferredOrganizationId: organizationId)
        // A catalogue that did not load is not an empty one: throw, so its rows are never written a second time.
        let existingCatalogue = try await loadMaterialCatalogue(organizationId: orgId)
        // One-time historical bootstrap only.
        // Ongoing additions should come from save-time upsert, so we do not recreate deleted catalogue rows.
        guard existingCatalogue.isEmpty else { return }
        var knownKeys = Set(existingCatalogue.map { materialCatalogueNameKey(name: $0.name) })

        let materialsSnapshot = try await db.collection("organizations").document(orgId)
            .collection("materials")
            .getDocuments(source: .server)

        for doc in materialsSnapshot.documents {
            guard let material = materialItemFromFirestoreDocument(doc.documentID, doc.data()) else { continue }
            let normalizedName = material.material.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalizedName.isEmpty else { continue }
            let key = materialCatalogueNameKey(name: normalizedName)
            guard !knownKeys.contains(key) else { continue }
            let creatorName = currentUser?.displayName ?? currentUser?.email ?? material.addedBy
            let model = material.effectiveQuantityModel
            let entry = MaterialCatalogItem(
                name: normalizedName,
                brand: CanonicalBusinessEngine.materialBrandStored(material.brand), // RULEBOOK 1.58.0: none is ''
                productCode: material.productCode,
                defaultUnit: material.unit,
                orderUnit: model.orderUnit, // RULEBOOK 1.156.0 §28: a Reel stays a Reel, with what is in one
                contentAmount: model.contentAmount,
                contentMeasure: model.contentMeasure,
                size: material.size,
                length: material.length,
                lengthUnit: material.lengthUnit,
                category: normalizedMaterialCategory(material.category),
                createdByUserId: currentUser?.uid ?? material.addedByUserId ?? "unknown",
                createdByName: creatorName
            )
            try? await saveMaterialCatalogueItem(entry, opened: nil, organizationId: orgId, mode: .create)
            knownKeys.insert(key)
        }
    }
    
    func loadMaterialItems(organizationId: String, projectId: UUID) async throws -> [MaterialItem] {
        let orgId = try await resolveOrganizationIdForMaterials(preferredOrganizationId: organizationId)
        return try await loadMaterialItems(readableOrganizationId: orgId, projectId: projectId)
    }

    /// `loadMaterialItems(organizationId:projectId:)` after `resolveOrganizationIdForMaterials` has already answered.
    /// The warnings scan resolves the organisation once for every job it reads (owner, 8 Dec: Warnings load speed);
    /// it used to re-read the organisation document from the server before every job's lines and records.
    func loadMaterialItems(readableOrganizationId orgId: String, projectId: UUID) async throws -> [MaterialItem] {
        try await loadMaterialItemsReportingServer(readableOrganizationId: orgId, projectId: projectId).items
    }

    /// `loadMaterialItems`, and whether the server answered (not this phone's own copy).
    func loadMaterialItemsReportingServer(organizationId: String, projectId: UUID) async throws -> (items: [MaterialItem], fromServer: Bool) {
        let orgId = try await resolveOrganizationIdForMaterials(preferredOrganizationId: organizationId)
        return try await loadMaterialItemsReportingServer(readableOrganizationId: orgId, projectId: projectId)
    }

    private func loadMaterialItemsReportingServer(readableOrganizationId orgId: String, projectId: UUID) async throws -> (items: [MaterialItem], fromServer: Bool) {
        // RULEBOOK 1.8.0 §1 "Job keys": lines store the job's document id as stored; older iOS lines on a
        // lower-case job stored the upper-case UUID, so both spellings are matched.
        let materialsQuery = db.collection("organizations").document(orgId)
            .collection("materials")
            .whereField("projectId", in: JobKeys.queryValues(for: projectId))
        let snapshot: QuerySnapshot
        do {
            snapshot = try await materialsQuery.getDocuments(source: .server)
        } catch {
            logAndReportError("⚠️ [FirebaseBackend] Server materials read failed, using cache/default: \(error.localizedDescription)")
            snapshot = try await materialsQuery.getDocuments()
        }
        
        print("🔍 [FirebaseBackend] Found \(snapshot.documents.count) material documents in Firebase")
        
        var materials: [MaterialItem] = []
        
        for doc in snapshot.documents {
            guard let materialItem = materialItemFromFirestoreDocument(doc.documentID, doc.data()) else {
                print("⚠️ [FirebaseBackend] Skipping material document - missing required fields")
                continue
            }
            materials.append(materialItem)
            print("   ✅ Loaded: \(materialItem.material) for date \(materialItem.date)")
        }
        
        print("✅ [FirebaseBackend] Returning \(materials.count) materials")
        return (materials, !snapshot.metadata.isFromCache)
    }

    func loadAllMaterialItemsForOrganization(organizationId: String) async throws -> [MaterialItem] {
        let orgId = try await resolveOrganizationIdForMaterials(preferredOrganizationId: organizationId)
        let materialsQuery = db.collection("organizations").document(orgId)
            .collection("materials")
        let snapshot: QuerySnapshot
        do {
            snapshot = try await materialsQuery.getDocuments(source: .server)
        } catch {
            snapshot = try await materialsQuery.getDocuments()
        }

        var materials: [MaterialItem] = []
        for doc in snapshot.documents {
            guard let item = materialItemFromFirestoreDocument(doc.documentID, doc.data()) else { continue }
            materials.append(item)
        }
        return materials
    }

    func observeMaterialItems(
        organizationId: String,
        projectId: UUID,
        onChange: @escaping @MainActor ([MaterialItem], SnapshotMetadata) -> Void
    ) -> ListenerRegistration {
        let orgId = normalizedOrganizationId(organizationId)
        return db.collection("organizations").document(orgId)
            .collection("materials")
            .whereField("projectId", in: JobKeys.queryValues(for: projectId))
            .addSnapshotListener { snapshot, error in
                if let error {
                    logAndReportError("❌ [FirebaseBackend] observeMaterialItems error: \(error.localizedDescription)")
                    return
                }

                guard let snapshot else { return }
                let metadata = snapshot.metadata
                // Empty local-cache snapshots can arrive before the server/index reflects new writes; don't wipe a good list.
                if snapshot.documents.isEmpty, metadata.isFromCache {
                    return
                }

                let docs = snapshot.documents
                var loaded: [MaterialItem] = []

                for doc in docs {
                    guard let item = self.materialItemFromFirestoreDocument(doc.documentID, doc.data()) else { continue }
                    loaded.append(item)
                }

                Task { @MainActor in
                    onChange(loaded, metadata)
                }
            }
    }
    
    func deleteMaterialItem(_ materialId: UUID, organizationId: String) async throws {
        let orgId = try await resolveOrganizationIdForMaterials(preferredOrganizationId: organizationId)
        let docRef = db.collection("organizations").document(orgId)
            .collection("materials")
            .document(WorkDocumentKeys.storedId(for: materialId))
        let snapshot = try await docRef.getDocument(source: .server)
        guard let data = snapshot.data(),
              let material = materialItemFromFirestoreDocument(snapshot.documentID, data) else {
            throw NSError(domain: "FirebaseBackend", code: 404, userInfo: [NSLocalizedDescriptionKey: "Material could not be found."])
        }
        guard await canCurrentUserDeleteMaterial(material, organizationId: orgId) else {
            throw NSError(
                domain: "FirebaseBackend",
                code: 403,
                userInfo: [NSLocalizedDescriptionKey: "You can only delete materials that you booked."]
            )
        }
        if (material.addedByUserId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true),
           let uid = currentUser?.uid,
           await currentUserOwnsLegacyMaterial(material, organizationId: orgId) {
            do {
                try await docRef.updateData(["addedByUserId": uid])
            } catch {
                logAndReportError("⚠️ [FirebaseBackend] Legacy material owner backfill before delete failed: \(error.localizedDescription)")
                throw NSError(
                    domain: "FirebaseBackend",
                    code: 403,
                    userInfo: [NSLocalizedDescriptionKey: "This older material could not be deleted. Try again, or ask an admin to delete it."]
                )
            }
        }
        try await docRef.delete()
    }
    
    // MARK: - Site Audits

    /// The organisation a read or write goes to: the organisation the caller names (the one open when the action
    /// started, or the one a queued record belongs to), else the organisation open now (`currentOrganization`).
    /// AGENTS rule 2 / RULEBOOK §14: `users/{uid}.organizationId` is the home company and is never rewritten by a
    /// switch, so it is never used here — a person who switched to company B always reads and writes company B.
    /// With no organisation named and none open the answer is nil and the caller refuses (never another company).
    func resolveOrganizationIdForFirebaseWrites(preferredFallback: String?) async -> String? {
        Self.openOrganizationIdForWrites(
            requested: preferredFallback,
            openOrganizationId: currentOrganization?.firestoreDocumentId
        )
    }

    /// Pure rule behind `resolveOrganizationIdForFirebaseWrites` (tested): the requested organisation, else the open
    /// one, else nil. There is no third source.
    static func openOrganizationIdForWrites(requested: String?, openOrganizationId: String?) -> String? {
        let named = requested?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !named.isEmpty { return named }
        let open = openOrganizationId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return open.isEmpty ? nil : open
    }

    /// The organisation a queued site audit is written to: its own (`recordOrganizationId`), else the resolver's.
    nonisolated static func siteAuditWriteOrganizationId(recordOrganizationId: String, resolvedFallback: String?) -> String? {
        let own = recordOrganizationId.trimmingCharacters(in: .whitespacesAndNewlines)
        if !own.isEmpty { return own }
        let fallback = resolvedFallback?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return fallback.isEmpty ? nil : fallback
    }

    /// `opened`: the saved audit as the form opened it, for a change to it: only what was changed is written
    /// (`SiteAuditEditSave`). Nil: a new audit. Answers what to say when a colleague took off an item changed here.
    @discardableResult
    func saveSiteAudit(_ audit: SiteAudit, organizationId: String, opened: SiteAudit? = nil) async throws -> String? {
        guard currentUser != nil else {
            throw NSError(
                domain: "FirebaseBackend",
                code: 401,
                userInfo: [NSLocalizedDescriptionKey: "You must be signed in to save a site audit."]
            )
        }
        // AGENTS.md rule 2: the audit is written to the organisation it was made in (the queued record's), never the
        // person's home company from `users/{uid}.organizationId` — its photos are already uploaded under that
        // organisation's path. Only a record with no organisation falls back to the resolver. A person who is no
        // longer a member there is refused by the security rules; the audit stays queued with that error.
        let requested = normalizedOrganizationId(organizationId)
        var fallback: String?
        if requested.isEmpty {
            fallback = await resolveOrganizationIdForFirebaseWrites(preferredFallback: nil)
        }
        let resolved = Self.siteAuditWriteOrganizationId(recordOrganizationId: requested, resolvedFallback: fallback) ?? ""
        guard !resolved.isEmpty else {
            throw NSError(
                domain: "FirebaseBackend",
                code: 400,
                userInfo: [NSLocalizedDescriptionKey: Self.companyNotOpenedMessage]
            )
        }
        let orgId = try await ensureReadableOrganization(resolved)
        guard !orgId.isEmpty else {
            throw NSError(
                domain: "FirebaseBackend",
                code: 400,
                userInfo: [NSLocalizedDescriptionKey: Self.companyNotOpenedMessage]
            )
        }
        do {
            try await ensureUserDocumentLinked(organizationId: orgId)
        } catch {
            print("🔥🔥🔥 DEBUG: [saveSiteAudit] ensureUserDocumentLinked: \(error.localizedDescription)")
        }
        await repairCurrentUserOrganizationAccess(organizationId: orgId)

        // RULEBOOK 1.8.0 §1: `siteAuditWriteFields` against the server copy (`createdAt`, `createdByUserId` and
        // `organizationId` never rewritten); each item laid over its stored row (`mergeStoredRows`) so fields the
        // other app writes are kept. The audit lives at its stored id and names the job by its stored id.
        let ref = db.collection("organizations").document(orgId)
            .collection("siteAudits")
            .document(WorkDocumentKeys.storedId(for: audit.id))
        if let opened {
            // The change waits on this phone only while the person who made it is signed in.
            let isOpenCompany = organizationIdsMatch(currentOrganization?.firestoreDocumentId, orgId)
            let editor = isOpenCompany ? SiteAuditVisibility.signedInPerson?.permissionSubject : nil
            let dropped = try await SiteAuditEditSave.write(
                db: db, ref: ref, input: SiteAuditEditSave.input(opened: opened, next: audit, user: editor),
                date: audit.date, userId: auth.currentUser?.uid
            )
            return SiteAuditEditSave.droppedItemsText(dropped)
        }
        // RULEBOOK 1.183.0 §29 (P701): "Visible to operatives" is asked again when the audit is sent, of the person who made it.
        let maker = SiteAuditVisibility.makerToAskAgain(
            createdByUserId: audit.createdByUserId,
            organizationId: orgId,
            signedInUserId: auth.currentUser?.uid,
            openOrganizationId: currentOrganization?.firestoreDocumentId
        )
        try await writeOperationsDocument(ref, writeFields: "siteAuditWriteFields") { stored in
            var audit = audit
            if let maker {
                audit.visibleToOperatives = SiteAuditVisibility.whenSent(
                    maker: maker,
                    chosen: audit.visibleToOperatives,
                    stored: stored.map { $0["visibleToOperatives"] as? Bool ?? true }
                )
            }
            return try Self.siteAuditPayload(audit, organizationId: orgId, storedItems: stored?["items"])
        }
        return nil
    }

    static func siteAuditItemRow(_ item: SiteAuditItem) -> [String: Any] {
        [
            "id": WorkDocumentKeys.storedId(for: item.id),
            "title": item.title,
            "location": item.location,
            "assignee": item.assignee,
            "comments": item.comments,
            "annotations": item.annotations,
            "createdAt": Timestamp(date: item.createdAt),
            "imageURL": item.imageURL ?? NSNull(),
            "imageCapturedAt": item.imageCapturedAt.map { Timestamp(date: $0) as Any } ?? NSNull(),
        ]
    }

    static func siteAuditPayload(_ audit: SiteAudit, organizationId: String, storedItems: Any?) throws -> [String: Any] {
        let itemRows: [[String: Any]] = audit.items.map { siteAuditItemRow($0) }
        guard let merged = CanonicalBusinessEngine.mergeStoredRows(stored: storedItems, next: itemRows) else {
            throw CanonicalWriteUnavailableError(function: "mergeStoredRows")
        }
        return [
            "id": WorkDocumentKeys.storedId(for: audit.id),
            "organizationId": organizationId,
            "projectId": JobKeys.storedJobId(for: audit.projectId),
            "projectJobNumber": audit.projectJobNumber,
            "projectName": audit.projectName,
            "type": audit.storedTypeText,
            "customTitle": audit.customTitle,
            "authorName": audit.authorName,
            "date": Timestamp(date: audit.date),
            "createdAt": Timestamp(date: audit.createdAt),
            "createdByUserId": audit.createdByUserId,
            "visibleToOperatives": audit.visibleToOperatives,
            "items": merged.map { (ScriptFirestoreValue.native($0) as? [String: Any]) ?? $0 },
        ]
    }

    /// `createdByUserIds`: only the audits written under one of these ids (one person can have several).
    func loadSiteAudits(organizationId: String, projectId: UUID? = nil, createdByUserIds: [String]? = nil) async throws -> [SiteAudit] {
        var query: Query = db.collection("organizations").document(organizationId)
            .collection("siteAudits")

        if let projectId {
            query = query.whereField("projectId", in: JobKeys.queryValues(for: projectId))
        }
        // Firestore takes at most 30 values in one `in`.
        let queries: [Query] = createdByUserIds.map { ids in
            ids.chunked(into: 30).map { query.whereField("createdByUserId", in: $0) }
        } ?? [query]

        var audits: [SiteAudit] = []
        for query in queries {
            let snapshot = try await query.getDocuments()
            // Nothing in this phone's own copy is not "this job has no audits" (as `getDocumentsPreferringServer`).
            if projectId != nil, snapshot.isEmpty, snapshot.metadata.isFromCache { throw ServerReadTimeoutError.timedOut }
            audits += snapshot.documents.compactMap { Self.siteAudit(documentId: $0.documentID, data: $0.data()) }
        }
        return SiteAudit.inListOrder(audits)
    }

    /// RULEBOOK 1.8.0 §1: one audit through `parseSiteAuditDocument` (non-UUID ids, unknown types and items
    /// without an id are kept; an item without an id gets a derived id).
    static func siteAudit(documentId: String, data: [String: Any]) -> SiteAudit? {
        guard let row = CanonicalBusinessEngine.parseSiteAuditDocument(documentId: documentId, data: data) else { return nil }
        let items = row.rows("items").map { item in
            SiteAuditItem(
                id: JobKeys.inAppId(item.id),
                title: item.text("title"),
                location: item.text("location"),
                assignee: item.text("assignee"),
                comments: item.text("comments"),
                annotations: item.text("annotations"),
                imageURL: item.optionalText("imageURL"),
                imageCapturedAt: item.date("imageCapturedAtMs"),
                createdAt: item.date("createdAtMs") ?? Date(timeIntervalSince1970: 0)
            )
        }
        let storedType = row.text("type")
        let date = row.optionalText("dayKey").flatMap { OrganizationRulebookContext.date(fromDayKey: $0) }
            ?? row.date("dateMs") ?? Date(timeIntervalSince1970: 0)
        var audit = SiteAudit(
            id: JobKeys.inAppId(row.id),
            projectId: JobKeys.inAppId(row.text("projectId")),
            projectJobNumber: row.text("projectJobNumber"),
            projectName: row.text("projectName"),
            type: SiteAuditType(rawValue: storedType) ?? .general,
            customTitle: row.text("customTitle"),
            authorName: row.text("authorName"),
            date: row.date("dateMs") ?? date,
            items: items,
            createdAt: row.date("createdAtMs") ?? date,
            createdByUserId: row.text("createdByUserId"),
            visibleToOperatives: row.bool("visibleToOperatives", default: true)
        )
        audit.storedType = storedType
        return audit
    }
    
    // MARK: - Wholesalers
    
    /// RULEBOOK 1.8.0 §1 "Partial writes only": an operations document saved as a partial update. `makePayload`
    /// gets the server copy (nil when the document is missing) and returns the native fields the save would write
    /// (`NSNull` / `FieldValue.delete()` for "no value"). A missing document is created whole; otherwise only the
    /// fields `writeFields` names are written, with `WriteMetadata`. Never a whole-document overwrite.
    /// RULEBOOK 1.174.0 §1: the copy it is worked out from and the write are one step. When somebody saved the document
    /// since it was read, nothing is written and `makePayload` is asked again with their copy.
    func writeOperationsDocument(
        _ ref: DocumentReference,
        writeFields: String,
        makePayload: ([String: Any]?) throws -> [String: Any]
    ) async throws {
        let uid = auth.currentUser?.uid
        // Asked of the server first: without a signal this fails at once, a transaction only after its own tries.
        var stored = StoredDocumentCopy(try await ref.getDocument(source: .server).data())
        for _ in 0..<5 {
            let payload = try makePayload(stored.data)
            var fields = payload.filter { !($0.value is FieldValue) && !($0.value is NSNull) }
            if let before = stored.data {
                guard let write = CanonicalBusinessEngine.peopleDocumentWrite(writeFields, before: before, next: payload) else {
                    throw CanonicalWriteUnavailableError(function: writeFields)
                }
                fields = write.firestoreFields(from: payload)
                fields.removeValue(forKey: "updatedAt")
                guard !fields.isEmpty else { return }
            }
            let write = RulebookJSONBox(object: WriteMetadata.stamped(fields, userId: uid))
            guard let now = try await Self.commitOperationsWrite(db: db, ref: ref, write: write, over: stored) else { return }
            stored = now
        }
        throw CanonicalWriteUnavailableError(function: writeFields)
    }

    /// Writes `write` when the document is still `stored` (nil then); otherwise writes nothing and returns it as it is now.
    /// `nonisolated` so the transaction block never runs on the main actor.
    nonisolated private static func commitOperationsWrite(
        db: Firestore,
        ref: DocumentReference,
        write: RulebookJSONBox,
        over stored: StoredDocumentCopy
    ) async throws -> StoredDocumentCopy? {
        let answer = try await db.runTransaction { transaction, errorPointer -> Any? in
            do {
                let now = try transaction.getDocument(ref).data()
                guard stored.isSame(as: now) else { return StoredDocumentCopy(now) }
                if now == nil {
                    transaction.setData(write.object, forDocument: ref)
                } else {
                    transaction.updateData(write.object, forDocument: ref)
                }
            } catch {
                errorPointer?.pointee = error as NSError
            }
            return nil
        }
        return answer as? StoredDocumentCopy
    }

    /// RULEBOOK 1.8.0 §1: a wholesaler saved with `wholesalerWriteFields` (contacts with the primary contact written
    /// together; each contact laid over its stored row with `wholesalerFields`, so fields web writes are kept).
    /// `opened` is the wholesaler as the screen opened it (nil for a new one): only what this person changed since is
    /// written, so what a colleague saved meanwhile stays. RULEBOOK 1.128.0 §28: an edit of a wholesaler deleted on
    /// another device is refused (`editOfMissingDocumentIsRefused`), never re-created.
    func saveWholesaler(_ wholesaler: Wholesaler, opened: Wholesaler?, organizationId: String) async throws {
        let ref = db.collection("organizations").document(organizationId)
            .collection("wholesalers")
            .document(WorkDocumentKeys.storedId(for: wholesaler.id))
        try await writeOperationsDocument(ref, writeFields: "wholesalerWriteFields") { stored in
            if RecordWritePlan.action(mode: opened == nil ? .create : .update, documentExists: stored != nil) == .refuseDeletedElsewhere {
                throw RecordDeletedElsewhereError(collection: ref.parent.collectionID, documentId: ref.documentID)
            }
            return try Self.wholesalerPayload(wholesaler, opened: opened, stored: stored)
        }
    }

    /// RULEBOOK 1.156.0 §28 `wholesalerFields`, as native fields. `stored` is the stored document (nil when there is none:
    /// it is then written whole, whatever `opened` is); its `contacts` list goes to the rule as it is: every entry keeps its
    /// place, because a contact stored without an id is known by its position. Throws the rule's own message for a
    /// wholesaler without a name; one with no usable contact is saved with none, as this app always did.
    static func wholesalerPayload(_ wholesaler: Wholesaler, opened: Wholesaler?, stored: [String: Any]?, now: Date = Date()) throws -> [String: Any] {
        guard let answer = CanonicalBusinessEngine.wholesalerFields(
            wholesaler,
            opened: stored == nil ? nil : opened,
            storedContacts: stored?["contacts"],
            storedPrimaryContactId: stored?["primaryContactId"],
            now: now
        ) else {
            throw CanonicalWriteUnavailableError(function: "wholesalerFields")
        }
        guard var fields = answer.fields else {
            throw NSError(domain: "WholesalerNotSaved", code: 0, userInfo: [NSLocalizedDescriptionKey: answer.error ?? "This wholesaler could not be saved."])
        }
        let contactRows: [Any] = fields["contacts"] as? [Any] ?? []
        fields["contacts"] = contactRows.map { entry -> Any in
            guard let row = entry as? [String: Any], var contact = ScriptFirestoreValue.native(row) as? [String: Any] else { return entry }
            for key in answer.contactTimestampFields {
                if let timestamp = ScriptFirestoreValue.timestamp(ms: row[key]) { contact[key] = timestamp }
            }
            return contact
        }
        fields["id"] = WorkDocumentKeys.storedId(for: wholesaler.id)
        fields["createdAt"] = Timestamp(date: wholesaler.createdAt)
        return fields
    }

    func deleteWholesaler(wholesalerId: UUID, organizationId: String) async throws {
        try await db.collection("organizations").document(organizationId)
            .collection("wholesalers")
            .document(WorkDocumentKeys.storedId(for: wholesalerId))
            .delete()
    }
    
    /// RULEBOOK 1.8.0 §1: wholesalers through `parseWholesalerDocument` (a firm with no `updatedAt`, a contact with a
    /// non-UUID id or without one is kept; exactly one primary contact).
    func loadWholesalers(organizationId: String) async throws -> [Wholesaler] {
        try await loadWholesalersReportingServer(organizationId: organizationId).wholesalers
    }

    /// `loadWholesalers`, and whether the server answered (not this phone's own copy).
    func loadWholesalersReportingServer(organizationId: String) async throws -> (wholesalers: [Wholesaler], fromServer: Bool) {
        let snapshot = try await db.collection("organizations").document(organizationId)
            .collection("wholesalers")
            .getDocuments()
        return (snapshot.documents.compactMap { Self.wholesaler(documentId: $0.documentID, data: $0.data()) }, !snapshot.metadata.isFromCache)
    }

    static func wholesaler(documentId: String, data: [String: Any]) -> Wholesaler? {
        guard let row = CanonicalBusinessEngine.parseWholesalerDocument(documentId: documentId, data: data) else { return nil }
        let contacts = row.rows("contacts").map { contact in
            WholesalerContact(
                id: JobKeys.inAppId(contact.id),
                name: contact.text("name"),
                email: contact.text("email"),
                isPrimary: contact.bool("isPrimary"),
                createdAt: contact.date("createdAtMs") ?? Date(timeIntervalSince1970: 0),
                phone: contact.optionalText("phone")
            )
        }
        let createdAt = row.date("createdAtMs") ?? Date(timeIntervalSince1970: 0)
        return Wholesaler(
            id: JobKeys.inAppId(row.id),
            name: row.text("name"),
            address: row.optionalText("address"),
            trade: row.optionalText("trade"),
            accountNumber: row.optionalText("accountNumber"),
            primaryContactId: row.optionalText("primaryContactId").map { JobKeys.inAppId($0) },
            contacts: contacts,
            createdAt: createdAt,
            updatedAt: row.date("updatedAtMs") ?? createdAt
        )
    }
    
    /// Adds or updates one contact: the firm is read through `parseWholesalerDocument` and saved with
    /// `wholesalerWriteFields` (a mobile saved on web is kept when this edit carried none).
    func addContactToWholesaler(_ contact: WholesalerContact, wholesalerId: UUID, organizationId: String) async throws {
        let wholesalerRef = db.collection("organizations").document(organizationId)
            .collection("wholesalers")
            .document(WorkDocumentKeys.storedId(for: wholesalerId))
        try await writeOperationsDocument(wholesalerRef, writeFields: "wholesalerWriteFields") { stored in
            guard let stored, var firm = Self.wholesaler(documentId: wholesalerRef.documentID, data: stored) else {
                throw NSError(domain: "WholesalerNotFound", code: 404, userInfo: [NSLocalizedDescriptionKey: "Wholesaler not found"])
            }
            let read = firm
            if let index = firm.contacts.firstIndex(where: { $0.id == contact.id }) {
                let storedPhone = firm.contacts[index].phone
                firm.contacts[index] = contact
                if contact.phone == nil { firm.contacts[index].phone = storedPhone }
            } else {
                firm.contacts.append(contact)
            }
            return try Self.wholesalerPayload(firm, opened: read, stored: stored)
        }
    }
    
    // MARK: - Subcontractors
    
    /// `mode` says whether this is a new firm (`.create`) or an edit of one already saved (`.update`): an edit of a
    /// firm deleted on another device is refused (`RecordDeletedElsewhereError`), never re-created.
    /// `opened` is the firm as the editor opened it (nil for a new one). Returns the firm as it is stored after the save.
    func saveSubcontractor(_ subcontractor: Subcontractor, opened: Subcontractor?, organizationId: String, mode: RecordSaveMode) async throws -> Subcontractor {
        let contactsData = subcontractor.contacts.map { contact in
            [
                "id": WorkDocumentKeys.storedId(for: contact.id),
                "name": contact.name,
                "email": contact.email,
                "contactNumber": contact.contactNumber,
                "position": contact.position.rawValue,
                "tradeType": contact.displayTrade,
                "createdAt": Timestamp(date: contact.createdAt)
            ] as [String : Any]
        }
        
        // RULEBOOK 1.6.0 §1, §11: a partial update of the fields `subcontractorWriteFields` names (the contacts
        // list is one field, written whole when it changes); a new firm is created whole. `id`, `createdAt` and
        // `organizationId` are written on create only.
        let data: [String: Any] = [
            "id": subcontractor.documentId,
            "name": subcontractor.name,
            "subcontractorType": subcontractor.subcontractorType,
            "website": subcontractor.website.map { $0 as Any } ?? FieldValue.delete(),
            "address": subcontractor.address.map { $0 as Any } ?? FieldValue.delete(),
            "contacts": contactsData,
            "createdAt": Timestamp(date: subcontractor.createdAt)
        ]
        
        let ref = db.collection("organizations").document(organizationId)
            .collection("subcontractors")
            .document(subcontractor.documentId)
        var saved = subcontractor
        if mode == .update {
            // RULEBOOK 1.156.0 §30: the operatives are laid over the stored list, so one added on another device since
            // the editor opened stays.
            try await writeOperationsDocument(ref, writeFields: "subcontractorWriteFields") { stored in
                guard let stored else {
                    throw RecordDeletedElsewhereError(collection: ref.parent.collectionID, documentId: ref.documentID)
                }
                let payload = try Self.subcontractorEditPayload(subcontractor, opened: opened, storedContacts: stored["contacts"])
                let document = stored.merging(payload) { _, new in new }
                saved = Self.subcontractors(fromDocuments: [(id: ref.documentID, data: document)], organizationId: organizationId).first ?? subcontractor
                return payload
            }
        } else {
            try await writeChangedRosterRow(ref, payload: data, previousPayload: nil, writeFields: "subcontractorWriteFields", mode: mode)
        }

        let extraTrades = subcontractor.contacts.map(\.displayTrade) + [subcontractor.subcontractorType]
        try? await mergeOrganizationTradeTypes(extraTrades, organizationId: organizationId)
        return saved
    }

    /// RULEBOOK 1.156.0 §30 `subcontractorFirmFields` for an edit, as native fields: `storedContacts` is the stored
    /// `contacts` list as it is, `opened` the firm as the editor opened it. A kept operative's created time goes back as
    /// it was stored; only a number becomes a Timestamp.
    static func subcontractorEditPayload(_ firm: Subcontractor, opened: Subcontractor?, storedContacts: Any?, now: Date = Date()) throws -> [String: Any] {
        guard let write = CanonicalBusinessEngine.subcontractorFirmFields(firm, opened: opened, storedContacts: storedContacts, now: now) else {
            throw CanonicalWriteUnavailableError(function: "subcontractorFirmFields")
        }
        func withTimestamps(_ row: [String: Any], _ keys: [String]) -> [String: Any] {
            var out = row
            for key in keys {
                if let timestamp = ScriptFirestoreValue.timestamp(ms: row[key]) { out[key] = timestamp }
            }
            return out
        }
        var fields = withTimestamps(write.fields, write.timestampFields)
        let contactRows: [Any] = write.fields["contacts"] as? [Any] ?? []
        fields["contacts"] = contactRows.map { row -> Any in
            guard let native = ScriptFirestoreValue.native(row) as? [String: Any] else { return row }
            return withTimestamps(native, write.contactTimestampFields)
        }
        return fields
    }

    /// RULEBOOK 1.8.0 §1: `settings/tradeTypeInventory` through `parseTradeTypeInventory`.
    func loadOrganizationTradeTypes(organizationId: String) async -> [String] {
        let orgId = organizationId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !orgId.isEmpty else { return [] }
        do {
            let snap = try await db.collection("organizations").document(orgId)
                .collection("settings")
                .document("tradeTypeInventory")
                .getDocument()
            return CanonicalBusinessEngine.parseTradeTypeInventory(snap.data()) ?? []
        } catch {
            return []
        }
    }

    /// RULEBOOK 1.8.0 §1: `tradeTypeInventoryWriteFields` (the stored list plus new trades, never removing one; no
    /// write when nothing is new). The new ones are added to the list as the server has it (`arrayUnion`), so two people
    /// adding one in the same second keep both, also when a phone sends it later.
    func mergeOrganizationTradeTypes(_ trades: [String], organizationId: String) async throws {
        let orgId = try await ensureReadableOrganization(organizationId)
        guard !trades.isEmpty else { return }
        let ref = db.collection("organizations").document(orgId)
            .collection("settings")
            .document("tradeTypeInventory")
        let stored = try await ref.getDocument().data()
        guard let answer = CanonicalBusinessEngine.tradeTypeInventoryWriteFields(stored: stored, incoming: trades) else {
            throw CanonicalWriteUnavailableError(function: "tradeTypeInventoryWriteFields")
        }
        guard let merged = answer, let before = CanonicalBusinessEngine.parseTradeTypeInventory(stored) else { return }
        // The rulebook's list is the stored one with the new trades after it.
        let added = Array(merged.dropFirst(before.count))
        try await ref.setData(WriteMetadata.stamped(["trades": FieldValue.arrayUnion(added)], userId: currentUser?.uid), merge: true)
    }

    /// `organizations/{orgId}/subcontractors`, read through `parseSubcontractorDocument` (`subcontractors(fromDocuments:)`).
    func loadSubcontractors(organizationId: String) async throws -> [Subcontractor] {
        try await loadSubcontractorsReportingServer(organizationId: organizationId).firms
    }

    /// `loadSubcontractors`, and whether the server answered (not this phone's own copy).
    func loadSubcontractorsReportingServer(organizationId: String) async throws -> (firms: [Subcontractor], fromServer: Bool) {
        let snapshot = try await db.collection("organizations").document(organizationId)
            .collection("subcontractors").getDocuments()
        let firms = Self.subcontractors(fromDocuments: snapshot.documents.map { (id: $0.documentID, data: $0.data()) }, organizationId: organizationId)
            .sorted(by: Subcontractor.byName)
        return (firms, !snapshot.metadata.isFromCache)
    }

    /// `organizationId` is the organisation the documents were read from: `parseSubcontractorDocuments` keeps only files
    /// in that organisation's own folder for the firm (a firm stored without `organizationId` still reads its files).
    static func subcontractors(fromDocuments documents: [(id: String, data: [String: Any])], organizationId: String?) -> [Subcontractor] {
        documents.compactMap { doc -> Subcontractor? in
            guard let row = CanonicalBusinessEngine.parseSubcontractorDocument(documentId: doc.id, data: doc.data) else { return nil }
            let createdAt = row.date("createdAtMs") ?? Date(timeIntervalSince1970: 0)
            let contacts: [SubcontractorContact] = row.rows("contacts").map { contact in
                // RULEBOOK 1.8.0 §1: a contact stored without an id carries the reader's `subcontractorContactId`
                // (the same on web), so `bookedContactIds` match it on both platforms.
                let contactId = contact.id
                let positionRaw = contact.text("position")
                return SubcontractorContact(
                    // RULEBOOK 1.7.0: remembered so a subcontractor booking writes the stored contact id back.
                    id: WorkDocumentKeys.inAppId(for: contactId),
                    name: contact.text("name"),
                    email: contact.text("email"),
                    contactNumber: contact.text("contactNumber"),
                    position: SubcontractorContactPosition(rawValue: positionRaw) ?? .installer,
                    tradeType: contact.optionalText("tradeType") ?? positionRaw,
                    createdAt: contact.date("createdAtMs") ?? createdAt
                )
            }
            return Subcontractor(
                id: WorkDocumentKeys.inAppId(for: row.id),
                name: row.text("name"),
                subcontractorType: row.text("subcontractorType"),
                website: row.optionalText("website"),
                address: row.optionalText("address"),
                contacts: contacts,
                createdAt: createdAt,
                updatedAt: row.date("updatedAtMs") ?? createdAt,
                firestoreDocumentId: row.id,
                // RULEBOOK 1.80.0 §30: only files in this firm's own folder (`parseSubcontractorDocuments`).
                documents: CanonicalBusinessEngine.parseSubcontractorDocuments(subcontractorId: row.id, data: doc.data, organizationId: organizationId)
            )
        }
    }
    
    /// RULEBOOK 1.7.0 §1: a new subcontractor booking is created with `subcontractorBookingCreateFields` at
    /// `subcontractorBookings/{id}` (the same `id` in the document, `status`, `isBreakRemoved` and the contact lists
    /// always written). An edit writes only what `subcontractorBookingWriteFields` names against the stored copy;
    /// `bookedBy` is never rewritten and a booking deleted elsewhere is never re-created. Ids are the stored ids.
    /// `operativeNames` are the names written with the booking's contact ids (nil: the people were not changed, neither
    /// list is written; `subcontractorBookingPeopleWriteFields`). `writesHours` false (an
    /// edit whose hours were not changed, RULEBOOK 1.160.0 §4.3) leaves out the slot, times and break. `editedFrom`: the
    /// booking an edit started from; the firm, job, day and status are sent only when they differ from it.
    func saveSubcontractorBooking(
        _ booking: SubcontractorBooking,
        organizationId: String,
        editedFrom base: SubcontractorBooking? = nil,
        operativeNames: [String]? = nil,
        writesHours: Bool = true
    ) async throws {
        let ref = db.collection("organizations").document(organizationId)
            .collection("subcontractorBookings")
            .document(booking.documentId)
        let uid = currentUser?.uid
        func nonEmpty(_ value: String?) -> String? {
            guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
            return value
        }
        guard booking.firestoreDocumentId != nil else {
            guard var fields = CanonicalBusinessEngine.subcontractorBookingCreateFields(
                id: booking.documentId,
                subcontractorId: booking.storedSubcontractorId,
                projectId: booking.storedProjectId,
                date: booking.date,
                timeSlot: booking.timeSlot.rawValue,
                workStartTime: nonEmpty(booking.workStartTime),
                workEndTime: nonEmpty(booking.workEndTime),
                isBreakRemoved: booking.isBreakRemoved,
                bookedBy: booking.bookedBy,
                status: booking.status.rawValue,
                bookedContactIds: booking.storedContactIds,
                bookedOperativeNames: operativeNames ?? booking.storedOperativeNames,
                createdAt: booking.createdAt,
                jobCollection: BookingJobCollectionContext.jobCollection(forJobId: booking.storedProjectId)
            ) else {
                throw CanonicalWriteUnavailableError(function: "subcontractorBookingCreateFields")
            }
            // The rulebook gives instants as milliseconds; this app writes its Timestamp type.
            fields["date"] = Timestamp(date: booking.date)
            fields["createdAt"] = Timestamp(date: booking.createdAt)
            fields["updatedAt"] = Timestamp(date: booking.createdAt)
            try await ref.setData(WriteMetadata.stamped(fields, userId: uid))
            return
        }
        let snapshot = try await ref.getDocument(source: .server)
        guard snapshot.exists, let stored = snapshot.data() else {
            throw NSError(
                domain: "FIRFirestoreErrorDomain",
                code: 5,
                userInfo: [NSLocalizedDescriptionKey: CanonicalBusinessEngine.bookingReplayRefusedMessage]
            )
        }
        var next: [String: Any] = [:]
        if base?.storedSubcontractorId != booking.storedSubcontractorId { next["subcontractorId"] = booking.storedSubcontractorId }
        if base?.storedProjectId != booking.storedProjectId { next["projectId"] = booking.storedProjectId }
        if base?.date != booking.date { next["date"] = Timestamp(date: booking.date) }
        if base?.status != booking.status { next["status"] = booking.status.rawValue }
        if writesHours {
            next["timeSlot"] = booking.timeSlot.rawValue
            next["workStartTime"] = nonEmpty(booking.workStartTime).map { $0 as Any } ?? FieldValue.delete()
            next["workEndTime"] = nonEmpty(booking.workEndTime).map { $0 as Any } ?? FieldValue.delete()
            next["isBreakRemoved"] = booking.isBreakRemoved
        }
        if let operativeNames {
            next["bookedContactIds"] = booking.storedContactIds
            next["bookedOperativeNames"] = operativeNames
        }
        guard let write = CanonicalBusinessEngine.subcontractorBookingWrite(before: stored, next: next) else {
            throw CanonicalWriteUnavailableError(function: "subcontractorBookingWriteFields")
        }
        let changes = write.firestoreFields(from: next)
        guard !changes.isEmpty else { return }
        try await ref.updateData(WriteMetadata.stamped(changes, userId: uid))
    }

    /// RULEBOOK 1.10.0 §2: subcontractor bookings are tombstoned (`TOMBSTONED_BOOKING_COLLECTIONS`): the delete and its
    /// `deletedBookings` tombstone go in one batch, so an offline edit elsewhere cannot bring it back.
    func deleteSubcontractorBooking(_ booking: SubcontractorBooking, organizationId: String) async throws {
        try await deleteBookingWithTombstone(
            collection: "subcontractorBookings",
            bookingId: booking.documentId,
            organizationId: organizationId
        )
    }
    
    /// `fromServer`: the server answered every query of the plan (not this phone's own copy).
    func loadSubcontractorBookings(organizationId: String) async throws -> (bookings: [SubcontractorBooking], fromServer: Bool) {
        // RULEBOOK 1.33.0 §17: `bookingQueryPlan` (whole collection for admins and every manager; none for operatives).
        let plan = bookingReadSources(organizationId: organizationId, collection: "subcontractorBookings", startingOn: nil)
        let read = try await readPlannedQueryDocumentsReportingAuthority(plan.sources)
        let rows = read.documents.map { (id: $0.documentID, data: $0.data()) }
        StoredDateReads.note("subcontractorBookings", organizationId: organizationId, records: rows.map(\.data))
        return (Self.subcontractorBookings(fromDocuments: rows), read.authoritative)
    }

    /// RULEBOOK 1.7.0 §1 "Document readers": `subcontractorBookings/{id}` are read only through
    /// `parseSubcontractorBookingDocument` (web uses the same reader), so a booking web created (lower-case id, no
    /// `id`, `status` or slot field) shows here. The document id and the firm, job and contact ids are kept as
    /// stored; a non-UUID id gets a stable in-app UUID. Tests call this with raw documents.
    static func subcontractorBookings(fromDocuments documents: [(id: String, data: [String: Any])]) -> [SubcontractorBooking] {
        documents.compactMap { doc -> SubcontractorBooking? in
            guard let row = CanonicalBusinessEngine.parseSubcontractorBookingDocument(documentId: doc.id, data: doc.data),
                  let date = row.date("dateMs"),
                  let timeSlot = TimeSlot.fromStored(row.text("timeSlot")),
                  let status = BookingStatus(rawValue: row.text("status")) else { return nil }
            let contactKeys = row.strings("bookedContactIds")
            let createdAt = row.date("createdAtMs") ?? date
            var booking = SubcontractorBooking(
                id: WorkDocumentKeys.inAppId(for: row.id),
                subcontractorId: WorkDocumentKeys.inAppId(for: row.text("subcontractorId")),
                projectId: WorkDocumentKeys.inAppId(for: row.text("projectId")),
                date: date,
                timeSlot: timeSlot,
                workStartTime: row.optionalText("workStartTime"),
                workEndTime: row.optionalText("workEndTime"),
                isBreakRemoved: row.bool("isBreakRemoved"),
                bookedBy: row.text("bookedBy"),
                status: status,
                bookedContactIds: contactKeys.map { WorkDocumentKeys.inAppId(for: $0) },
                createdAt: createdAt,
                updatedAt: row.date("updatedAtMs") ?? createdAt
            )
            booking.firestoreDocumentId = row.id
            booking.subcontractorKey = row.text("subcontractorId")
            booking.projectKey = row.text("projectId")
            booking.bookedContactKeys = contactKeys
            booking.storedOperativeNames = row.strings("bookedOperativeNames")
            return booking
        }
        .sorted { $0.date < $1.date }
    }
    
    // MARK: - Material catalogue

    func loadMaterialCatalogue(organizationId: String) async throws -> [MaterialCatalogItem] {
        let orgId = try await resolveOrganizationIdForMaterials(preferredOrganizationId: organizationId)
        let snapshot: QuerySnapshot
        do {
            snapshot = try await db.collection("organizations").document(orgId)
                .collection("materialCatalogue")
                .getDocuments(source: .server)
        } catch {
            snapshot = try await db.collection("organizations").document(orgId)
                .collection("materialCatalogue")
                .getDocuments()
        }
        // RULEBOOK 1.8.0 §1: `parseMaterialCatalogueDocument` (document id in stored case, `sizeOrLength` / `packSize`
        // read as the length, a missing or "Custom" brand '' — RULEBOOK 1.58.0). No write on read.
        let loaded = snapshot.documents.compactMap { Self.materialCatalogItem(documentId: $0.documentID, data: $0.data()) }
        return loaded.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// RULEBOOK 1.8.0 §1: one catalogue item saved as a partial update (`materialCatalogueItemWriteFields`; creator
    /// fields and `createdAt` never rewritten), or created whole when it is new (`mode: .create`). An edit
    /// (`mode: .update`) of an item deleted on another device is refused, never re-created. `opened` is the item as the
    /// form opened it (nil for a new one): only what this person changed is written, so what a colleague saved stays.
    func saveMaterialCatalogueItem(_ item: MaterialCatalogItem, opened: MaterialCatalogItem?, organizationId: String, mode: RecordSaveMode) async throws {
        let orgId = try await resolvedOrganizationIdForMaterialCatalogueWrite(organizationId)
        guard let payload = Self.materialCatalogueItemPayload(item) else {
            throw CanonicalWriteUnavailableError(function: "materialCatalogueItemFields")
        }
        let ref = db.collection("organizations").document(orgId)
            .collection("materialCatalogue")
            .document(WorkDocumentKeys.storedId(for: item.id))
        let openedPayload = opened.flatMap { Self.materialCatalogueItemPayload($0) }
        try await writeChangedRosterRow(ref, payload: payload, previousPayload: openedPayload, writeFields: "materialCatalogueItemWriteFields", mode: mode)
    }

    func deleteMaterialCatalogueItem(_ itemId: UUID, organizationId: String) async throws {
        let orgId = try await resolvedOrganizationIdForMaterialCatalogueWrite(organizationId)
        try await db.collection("organizations").document(orgId)
            .collection("materialCatalogue")
            .document(WorkDocumentKeys.storedId(for: itemId))
            .delete()
    }

    /// RULEBOOK 1.8.0 §1: saving the catalogue as a list (CSV import) with `materialCatalogueWrites` — never
    /// delete-all and rewrite. Each changed item is a partial write; an unchanged item is not written; a stored item
    /// missing from `next` is deleted only when `loaded` (the list on screen came from a successful catalogue load),
    /// the server copy was read now, and `next` is not empty. `onProgress` reports committed writes plus deletes.
    @discardableResult
    func writeMaterialCatalogue(
        _ next: [MaterialCatalogItem],
        loaded: Bool,
        organizationId: String,
        onProgress: ((Int) -> Void)? = nil
    ) async throws -> (written: Int, removed: Int) {
        let orgId = try await resolvedOrganizationIdForMaterialCatalogueWrite(organizationId)
        let collection = db.collection("organizations").document(orgId).collection("materialCatalogue")
        let storedSnapshot = try await collection.getDocuments(source: .server)
        let stored = storedSnapshot.documents.map { (id: $0.documentID, data: $0.data()) }
        let nextRows = next.compactMap { Self.materialCatalogueItemInput($0) }
        guard let plan = CanonicalBusinessEngine.materialCatalogueWrites(stored: stored, next: nextRows, loaded: loaded) else {
            throw CanonicalWriteUnavailableError(function: "materialCatalogueWrites")
        }
        let uid = currentUser?.uid
        var completed = 0
        var index = 0
        while index < plan.write.count {
            let batch = db.batch()
            let end = min(index + Self.materialCatalogueBatchSize, plan.write.count)
            for row in plan.write[index..<end] {
                let set = (ScriptFirestoreValue.native(row.set) as? [String: Any]) ?? [:]
                let ref = collection.document(row.id)
                if row.create {
                    batch.setData(WriteMetadata.stamped(set.filter { !($0.value is NSNull) }, userId: uid), forDocument: ref)
                } else {
                    var changes = set
                    for key in row.remove { changes[key] = FieldValue.delete() }
                    batch.updateData(WriteMetadata.stamped(changes, userId: uid), forDocument: ref)
                }
            }
            try await batch.commit()
            completed = end
            index = end
            let progressValue = completed
            await MainActor.run { onProgress?(progressValue) }
        }
        index = 0
        while index < plan.remove.count {
            let batch = db.batch()
            let end = min(index + Self.materialCatalogueBatchSize, plan.remove.count)
            for id in plan.remove[index..<end] {
                batch.deleteDocument(collection.document(id))
            }
            try await batch.commit()
            index = end
            let progressValue = plan.write.count + end
            await MainActor.run { onProgress?(progressValue) }
        }
        return (plan.write.count, plan.remove.count)
    }

    private static let materialCatalogueBatchSize = 100

    private func resolvedOrganizationIdForMaterialCatalogueWrite(_ organizationId: String) async throws -> String {
        guard currentUser != nil else {
            throw NSError(
                domain: "FirebaseBackend",
                code: 401,
                userInfo: [NSLocalizedDescriptionKey: "You must be signed in to update the material catalogue."]
            )
        }
        let resolved = await resolveOrganizationIdForFirebaseWrites(preferredFallback: organizationId)
            ?? normalizedOrganizationId(organizationId)
        guard !resolved.isEmpty else {
            throw NSError(
                domain: "FirebaseBackend",
                code: 400,
                userInfo: [NSLocalizedDescriptionKey: Self.companyNotOpenedMessage]
            )
        }
        let orgId = try await ensureReadableOrganization(resolved)
        do {
            try await ensureUserDocumentLinked(organizationId: orgId)
        } catch {
            print("🔥🔥🔥 DEBUG: [materialCatalogue write] ensureUserDocumentLinked: \(error.localizedDescription)")
        }
        await repairCurrentUserOrganizationAccess(organizationId: orgId)
        return orgId
    }

    /// Marks the lines of a quote or an order whose email has gone. Each line stands on its own: one that cannot be marked
    /// never leaves the lines after it on "Draft", where a colleague would order them again. When the server does not
    /// answer, an order is marked from the line as this phone holds it, and Firestore keeps the change until there is a
    /// signal. A quote is not: a colleague may have ordered the line, and "ordered" never goes back to "sent for quote".
    func updateMaterialWorkflowStatuses(
        materialIds: [UUID],
        status: MaterialWorkflowStatus,
        requestType: MaterialOrderRequest.RequestType,
        organizationId: String
    ) async throws {
        let orgId = try await resolveOrganizationIdForMaterials(preferredOrganizationId: organizationId)
        let now = Date()
        var signalGone = false
        for id in materialIds {
            let docRef = db.collection("organizations").document(orgId)
                .collection("materials")
                .document(WorkDocumentKeys.storedId(for: id))
            var snap: DocumentSnapshot?
            if !signalGone {
                snap = try? await Self.readDocumentFromServer(docRef, timeoutSeconds: requestType == .quote ? 15 : 4)
                signalGone = snap == nil
            }
            if snap == nil {
                guard requestType == .order else { continue }
                snap = try? await docRef.getDocument(source: .cache)
            }
            guard let snap, snap.exists,
                  let data = snap.data(),
                  let row = CanonicalBusinessEngine.parseMaterialLineDocument(documentId: snap.documentID, data: data) else { continue }
            // RULEBOOK 1.8.0 §1: `materialSendStatusWriteFields` (Order → ordered; Quote → sentForQuote, an ordered
            // line is never downgraded). The security rules allow staff exactly these keys plus `updatedAt`.
            guard let next = CanonicalBusinessEngine.materialSendStatusWriteFields(
                currentStatus: row.text("status"),
                requestType: requestType.rawValue
            ) else {
                throw CanonicalWriteUnavailableError(function: "materialSendStatusWriteFields")
            }
            do {
                try await FirestoreWriteAck.run(timeoutSeconds: signalGone ? 0.2 : FirestoreWriteAck.defaultTimeoutSeconds) {
                    try await docRef.updateData([
                        "status": next.status,
                        "lastSentAt": Timestamp(date: now),
                        "lastSentRequestType": next.lastSentRequestType,
                        "updatedAt": Timestamp(date: now)
                    ])
                }
            } catch {
                if FirestoreWriteAck.isPendingInSDK(error) { signalGone = true }
                print("🔥🔥🔥 DEBUG: [materials/send] line \(docRef.documentID) not confirmed: \(error.localizedDescription)")
            }
        }
    }

    /// The `MaterialCatalogueItemInput` for an item: stored ids, native `createdAt`.
    static func materialCatalogueItemInput(_ item: MaterialCatalogItem) -> [String: Any]? {
        let name = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        return [
            "id": WorkDocumentKeys.storedId(for: item.id),
            "name": name,
            "brand": item.brand,
            "productCode": item.productCode ?? NSNull(),
            "defaultUnit": item.defaultUnit.rawValue,
            // RULEBOOK 1.48.0: `materialCatalogueItemFields` writes the old `defaultUnit` / length fields from these.
            "orderUnit": item.effectiveQuantityModel.orderUnit,
            "contentAmount": RulebookJSON.orNull(item.effectiveQuantityModel.contentAmount),
            "contentMeasure": RulebookJSON.orNull(item.effectiveQuantityModel.contentMeasure),
            "size": item.size ?? NSNull(),
            "length": item.length ?? NSNull(),
            "lengthUnit": item.lengthUnit?.rawValue ?? NSNull(),
            "category": item.category ?? NSNull(),
            "createdAt": Timestamp(date: item.createdAt),
            "createdByUserId": item.createdByUserId,
            "createdByName": item.createdByName,
        ]
    }

    /// `materialCatalogueItemFields` with native values (Timestamps), ready for `writeChangedRosterRow`.
    static func materialCatalogueItemPayload(_ item: MaterialCatalogItem) -> [String: Any]? {
        guard let input = materialCatalogueItemInput(item),
              let fields = CanonicalBusinessEngine.materialCatalogueItemFields(input) else { return nil }
        var payload = (ScriptFirestoreValue.native(fields) as? [String: Any]) ?? [:]
        payload["createdAt"] = Timestamp(date: item.createdAt)
        return payload
    }

    /// RULEBOOK 1.8.0 §1: one `materialCatalogue/{id}` item through `parseMaterialCatalogueDocument`.
    static func materialCatalogItem(documentId: String, data: [String: Any]) -> MaterialCatalogItem? {
        guard let row = CanonicalBusinessEngine.parseMaterialCatalogueDocument(documentId: documentId, data: data) else { return nil }
        return MaterialCatalogItem(
            id: JobKeys.inAppId(row.id),
            name: row.text("name"),
            brand: row.text("brand"),
            productCode: row.optionalText("productCode"),
            defaultUnit: MaterialUnit(rawValue: row.text("defaultUnit")) ?? .number,
            // RULEBOOK 1.48.0 `parseMaterialCatalogueDocument` (`materialQuantityModel`).
            orderUnit: row.optionalText("orderUnit"),
            contentAmount: row.number("contentAmount"),
            contentMeasure: row.optionalText("contentMeasure"),
            size: row.optionalText("size"),
            length: row.optionalText("length"),
            lengthUnit: MaterialLengthUnit(rawValue: row.text("lengthUnit")),
            category: row.optionalText("category"),
            createdAt: row.date("createdAtMs") ?? Date(timeIntervalSince1970: 0),
            createdByUserId: row.text("createdByUserId"),
            createdByName: row.text("createdByName")
        )
    }

    private func normalizedMaterialCategory(_ value: String?) -> String {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "Other" : trimmed
    }

    private func materialCatalogueNameKey(name: String) -> String {
        MaterialCatalogDuplicateDetection.normalizeName(name)
    }

    // MARK: - Email Service
    
    /// Launch checklist 3.1: one `sendEmail` call (template `material_request`) for every recipient. The function sends
    /// one message per recipient with the signed-in user in CC (`ccCaller`), as "<user> via Project Planner"
    /// (`fromCaller`), Reply-To the user, and renders the subject and body with web's builder. No separate "Copy:" email.
    /// Returns the addresses it refused while others went: they belong in no send record.
    func sendMaterialRequest(_ request: MaterialOrderRequest, organizationId: String) async throws -> [String] {
        let orgId = try await resolveOrganizationIdForMaterials(preferredOrganizationId: organizationId)
        let senderEmail = (currentUser?.email ?? request.senderEmail).trimmingCharacters(in: .whitespacesAndNewlines)
        let result: MaterialRequestEmailResult
        do {
            result = try await MaterialRequestEmailClient.send(request, organizationId: orgId, senderEmail: senderEmail)
        } catch {
            logAndReportError("❌ [materials/send] sendEmail failed: \(error.localizedDescription)")
            throw error
        }
        print("✅ [materials/send] sendEmail sent \(result.sentCount) · ids \(result.messageIds) · cc \(result.cc)")
        if result.deduped {
            print("✅ [materials/send] already sent earlier with this request id; not sent again")
        }
        if !result.failed.isEmpty {
            logAndReportError("❌ [materials/send] not sent to \(result.failed)")
        }
        if result.cc.isEmpty {
            // The deployed function ignored `ccCaller` (app callers need the server change in web functions/email).
            print("⚠️ [materials/send] sendEmail did not CC the sender (ccSupported \(result.ccSupported))")
        }

        let requestedStatus: MaterialWorkflowStatus = request.requestType == .quote ? .sentForQuote : .ordered
        do {
            try await updateMaterialWorkflowStatuses(
                materialIds: request.materials.map(\.id),
                status: requestedStatus,
                requestType: request.requestType,
                organizationId: organizationId
            )
        } catch {
            print("🔥🔥🔥 DEBUG: [materials/send] email sent; material status write failed: \(error.localizedDescription)")
        }
        return result.failed
    }

    // MARK: - Material send history

    func saveMaterialSendRecord(_ record: MaterialSendRecord, organizationId: String) async throws {
        let orgId = try await resolveOrganizationIdForMaterials(preferredOrganizationId: organizationId)
        // RULEBOOK 1.8.0 §1: `materialSendRecordCreateFields` (records are written once; `requestType` Quote / Order;
        // `deliveryRequiredAt` only on an order). Ids are the stored ids of the record, the job and each line.
        guard var data = Self.materialSendRecordPayload(record) else {
            throw CanonicalWriteUnavailableError(function: "materialSendRecordCreateFields")
        }
        data = WriteMetadata.stamped(data, userId: currentUser?.uid)
        let stored = data
        let ref = db.collection("organizations").document(orgId)
            .collection("materialSendRecords")
            .document(WorkDocumentKeys.storedId(for: record.id))
        // The email has gone: without a signal Firestore keeps the record, and the sheet does not wait for ever.
        try await FirestoreWriteAck.run { try await ref.setData(stored) }
    }

    /// The stored shape of a new send record from `materialSendRecordCreateFields`, instants as Timestamps.
    static func materialSendRecordPayload(_ record: MaterialSendRecord) -> [String: Any]? {
        var input: [String: Any] = [
            "id": WorkDocumentKeys.storedId(for: record.id),
            "projectId": JobKeys.storedJobId(for: record.projectId),
            "requestType": record.requestType.rawValue,
            "sentAt": record.sentAt.timeIntervalSince1970 * 1000,
            "sentBy": record.sentBy,
            "recipients": record.recipients.map { recipient -> [String: Any] in
                ["name": recipient.name, "email": recipient.email, "wholesalerName": recipient.wholesalerName ?? NSNull()]
            },
            "lines": record.lines.map { line -> [String: Any] in
                [
                    "materialId": WorkDocumentKeys.storedId(for: line.materialId),
                    "name": line.name,
                    "quantity": line.quantity,
                    "unit": line.unit.rawValue,
                    "brand": line.brand ?? NSNull(),
                    "productCode": line.productCode ?? NSNull(),
                    "lengthDisplay": line.lengthDisplay ?? NSNull(),
                    // RULEBOOK 1.48.0: `materialSendRecordCreateFields` writes `quantityText` (`materialLineText`).
                    "orderUnit": RulebookJSON.orNull(line.orderUnit),
                    "contentAmount": RulebookJSON.orNull(line.contentAmount),
                    "contentMeasure": RulebookJSON.orNull(line.contentMeasure),
                    "quantityText": RulebookJSON.orNull(line.quantityText),
                ]
            },
        ]
        if let materialsDate = record.materialsDate { input["materialsDate"] = materialsDate.timeIntervalSince1970 * 1000 }
        if let deliveryRequiredAt = record.deliveryRequiredAt {
            input["deliveryRequiredAt"] = deliveryRequiredAt.timeIntervalSince1970 * 1000
        }
        guard var fields = CanonicalBusinessEngine.materialSendRecordCreateFields(input) else { return nil }
        for key in ["sentAt", "materialsDate", "deliveryRequiredAt"] {
            if fields[key] != nil { fields[key] = ScriptFirestoreValue.timestamp(ms: fields[key]) ?? NSNull() }
        }
        return fields.filter { !($0.value is NSNull) }
    }

    func loadAllMaterialSendRecords(organizationId: String) async throws -> [MaterialSendRecord] {
        let orgId = try await resolveOrganizationIdForMaterials(preferredOrganizationId: organizationId)
        let snapshot = try await db.collection("organizations").document(orgId)
            .collection("materialSendRecords")
            .getDocuments(source: .server)
        return snapshot.documents.compactMap { Self.materialSendRecord(documentId: $0.documentID, data: $0.data()) }
            .sorted { $0.sentAt > $1.sentAt }
    }

    func loadMaterialSendRecords(organizationId: String, projectId: UUID) async throws -> [MaterialSendRecord] {
        let orgId = try await resolveOrganizationIdForMaterials(preferredOrganizationId: organizationId)
        return try await loadMaterialSendRecords(readableOrganizationId: orgId, projectId: projectId)
    }

    /// `loadMaterialSendRecords(organizationId:projectId:)` after `resolveOrganizationIdForMaterials` has answered.
    func loadMaterialSendRecords(readableOrganizationId orgId: String, projectId: UUID) async throws -> [MaterialSendRecord] {
        let snapshot = try await db.collection("organizations").document(orgId)
            .collection("materialSendRecords")
            .whereField("projectId", in: JobKeys.queryValues(for: projectId))
            .getDocuments(source: .server)
        return snapshot.documents.compactMap { Self.materialSendRecord(documentId: $0.documentID, data: $0.data()) }
            .sorted { $0.sentAt > $1.sentAt }
    }

    /// RULEBOOK 1.8.0 §1: one send record through `parseMaterialSendRecordDocument` (non-UUID ids, lower-case request
    /// types and unknown units kept; `deliveryRequiredAt` only on an order).
    static func materialSendRecord(documentId: String, data: [String: Any]) -> MaterialSendRecord? {
        guard let row = CanonicalBusinessEngine.parseMaterialSendRecordDocument(documentId: documentId, data: data),
              let sentAt = row.date("sentAtMs") else { return nil }
        let recipients = row.rows("recipients").map { recipient in
            MaterialSendRecipientSnapshot(
                name: recipient.text("name"),
                email: recipient.text("email"),
                wholesalerName: recipient.optionalText("wholesalerName")
            )
        }
        let lines = row.rows("lines").map { line in
            MaterialSendLineSnapshot(
                materialId: JobKeys.inAppId(line.text("materialId")),
                name: line.text("name"),
                quantity: max(0, line.number("quantity") ?? 1),
                unit: MaterialUnit(rawValue: line.text("unit")) ?? .number,
                brand: line.optionalText("brand"),
                productCode: line.optionalText("productCode"),
                lengthDisplay: line.optionalText("lengthDisplay"),
                orderUnit: line.optionalText("orderUnit"),
                contentAmount: line.number("contentAmount"),
                contentMeasure: line.optionalText("contentMeasure"),
                // RULEBOOK 1.48.0: the text it was sent with (nil on a record sent before 1.48.0).
                quantityText: line.optionalText("quantityText")
            )
        }
        let materialsDate = row.optionalText("materialsDayKey").flatMap { OrganizationRulebookContext.date(fromDayKey: $0) }
            ?? row.date("materialsDateMs")
        return MaterialSendRecord(
            id: JobKeys.inAppId(row.id),
            projectId: JobKeys.inAppId(row.text("projectId")),
            requestType: row.text("requestType") == "order" ? .order : .quote,
            sentAt: sentAt,
            materialsDate: materialsDate,
            deliveryRequiredAt: row.date("deliveryRequiredAtMs"),
            sentBy: row.text("sentBy"),
            recipients: recipients,
            lines: lines
        )
    }
    
    // MARK: - Health & Safety (Project / Small Works)

    // MARK: - Timesheets (Operative + Manager sign-off state)

    private func timesheetStateDocumentRef(
        organizationId: String,
        userId: String,
        weekStart: Date
    ) throws -> DocumentReference {
        guard let startDayKey = CanonicalBusinessEngine.dayKeyInOrganizationZone(weekStart),
              let docId = CanonicalBusinessEngine.timesheetDocumentId(userId: userId, startDayKey: startDayKey) else {
            throw NSError(
                domain: "FirebaseBackend",
                code: 400,
                userInfo: [NSLocalizedDescriptionKey: "Could not identify this timesheet period."]
            )
        }
        return db.collection("organizations")
            .document(organizationId)
            .collection("settings")
            .document(docId)
    }

    /// Live `settings/timesheet_{uid}_{unix}` (`timesheetDocumentId`) while a timesheet screen is open, so a sign-off,
    /// review or export made on web shows without reopening it. `onServerChange` runs for confirmed server copies
    /// only (this device's own unsent write and cache copies are skipped). `key` names the screen's listener;
    /// the screen stops it with `stopLiveListener(key:)` when it closes.
    /// RULEBOOK 1.55.0 §8: listens to the pay run's LATEST version (`timesheetLatestVersion` — a revision once one
    /// exists), never also the frozen original. `documentId` is the version the screen loaded (`versionDocumentId`);
    /// without it the version chain is read first. The next revision is a document of its own, so it is listened to as well
    /// (`nextTimesheetListenerKey`): one started, sent or taken back elsewhere shows without reopening the page.
    /// Stopped with `stopTimesheetListener(key:)`.
    func listenTimesheetState(
        key: String,
        organizationId: String,
        userId: String,
        weekStart: Date,
        documentId: String? = nil,
        onServerChange: @escaping @MainActor () -> Void
    ) {
        guard let ref = try? timesheetStateDocumentRef(organizationId: normalizedOrganizationId(organizationId), userId: userId, weekStart: weekStart) else { return }
        if let loaded = Self.versionDocumentId(documentId, ofCanonical: ref.documentID) {
            attachTimesheetListener(key: key, organizationId: organizationId, documentId: loaded, onServerChange: onServerChange)
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let chain = (try? await self.loadTimesheetVersionChain(organizationId: normalizedOrganizationId(organizationId), userId: userId, weekStart: weekStart)) ?? []
            let latest = CanonicalBusinessEngine.timesheetLatestVersion(chain)?.documentId ?? ref.documentID
            self.attachTimesheetListener(key: key, organizationId: organizationId, documentId: latest, onServerChange: onServerChange)
        }
    }

    private func attachTimesheetListener(
        key: String,
        organizationId: String,
        documentId: String,
        onServerChange: @escaping @MainActor () -> Void
    ) {
        let version = CanonicalBusinessEngine.parseTimesheetRevisionDocId(documentId)
        listenOrganizationDocument(
            key: key,
            organizationId: organizationId,
            document: { $0.collection("settings").document(documentId) }
        ) { data, fromCache, pending in
            // A revision the server says is gone was taken back; an original that is not there yet is a new sheet.
            guard data != nil || version.map({ $0.revision > 0 }) == true, !fromCache, !pending else { return }
            onServerChange()
        }
        guard let version,
              let nextId = CanonicalBusinessEngine.timesheetRevisionDocId(baseDocumentId: version.baseDocumentId, revision: version.revision + 1) else {
            stopLiveListener(key: Self.nextTimesheetListenerKey(key))
            return
        }
        listenOrganizationDocument(
            key: Self.nextTimesheetListenerKey(key),
            organizationId: organizationId,
            document: { $0.collection("settings").document(nextId) }
        ) { data, fromCache, pending in
            guard data != nil, !fromCache, !pending else { return }
            onServerChange()
        }
    }

    nonisolated static func nextTimesheetListenerKey(_ key: String) -> String { "\(key).next" }

    /// Stops `listenTimesheetState`: the version shown and the one after it.
    func stopTimesheetListener(key: String) {
        stopLiveListener(key: key)
        stopLiveListener(key: Self.nextTimesheetListenerKey(key))
    }

    /// RULEBOOK 1.55.0 §8: the pay run's LATEST version (`timesheetLatestVersion`): the canonical
    /// `timesheet_{uid}_{unix}` document, then — once it is exported — `timesheetRevisionDocId(id, 1)`, `2`, … read
    /// until one is missing (`loadTimesheetVersionChain`). The row carries `__documentId` (the version's own id, the one
    /// a save, the listener and the entry ids use) and, on a revision, `__previousExportedTotal`
    /// (`timesheetExportedTotal` of the version it corrects). `findsOlder`: see `loadTimesheetVersionChain`.
    func loadTimesheetState(
        organizationId: String,
        userId: String,
        weekStart: Date,
        findsOlder: Bool = true
    ) async throws -> [String: Any]? {
        let chain = try await loadTimesheetVersionChain(
            organizationId: organizationId, userId: userId, weekStart: weekStart, findsOlder: findsOlder
        )
        guard let latest = CanonicalBusinessEngine.timesheetLatestVersion(chain) else { return nil }
        return Self.versionRow(latest, chain: chain)
    }

    /// A version as a timesheet row: its stored data with `__documentId` and, on a revision, `__previousExportedTotal`.
    nonisolated static func versionRow(_ version: TimesheetVersionInfo, chain: [TimesheetVersionInfo]) -> [String: Any] {
        var data = version.data
        // The sheet id `parseTimesheetEntries` derives entry ids from (as `listTimesheetStates` rows carry it).
        data["__documentId"] = version.documentId
        // The original's stored `userId` (the invoice number is built from the original only).
        if let original = chain.first(where: { $0.revision == 0 }), let userId = original.data["userId"] as? String {
            data["__originalUserId"] = userId
        }
        if version.revision > 0, let previous = chain.first(where: { $0.revision == version.revision - 1 }) {
            data["__previousVersionKnown"] = true
            if let total = CanonicalBusinessEngine.timesheetExportedTotal(previous.data) {
                data["__previousExportedTotal"] = total
            }
        }
        return data
    }

    /// RULEBOOK 1.55.0 §8 (web `readVersionChain`): every stored version of the pay run whose original is
    /// `canonicalRef` — the original, then each revision while the version before it is exported, read until one is
    /// missing. Oldest first (`timesheetVersionsForPeriod`). [] when the original does not exist. A read that fails
    /// throws (never read as "no revision"). The chain is remembered for the screens (`TimesheetVersionChainCache`).
    func loadTimesheetVersionChain(organizationId: String, canonicalRef: DocumentReference) async throws -> [TimesheetVersionInfo] {
        let original = try await canonicalRef.getDocument()
        guard let originalData = original.data() else { return [] }
        var documents: [(documentId: String, data: [String: Any])] = [(original.documentID, originalData)]
        // Exported as the rules read it (`resolveTimesheetExportedAtMs`: a leftover invoice `exportedAt` is not).
        var latestExported = CanonicalBusinessEngine.timesheetStoredExported(originalData)
        var revision = 1
        let settings = canonicalRef.parent
        while latestExported, let nextId = CanonicalBusinessEngine.timesheetRevisionDocId(baseDocumentId: original.documentID, revision: revision) {
            let next = try await settings.document(nextId).getDocument()
            guard let data = next.data() else { break }
            documents.append((next.documentID, data))
            latestExported = CanonicalBusinessEngine.timesheetStoredExported(data)
            revision += 1
        }
        guard let chain = CanonicalBusinessEngine.timesheetVersionsForPeriod(documents)?.first else {
            throw NSError(
                domain: "FirebaseBackend",
                code: 500,
                userInfo: [NSLocalizedDescriptionKey: "The timesheet rules did not load. Try again."]
            )
        }
        TimesheetVersionChainCache.remember(chain)
        return chain
    }

    /// The version chain of `userId`'s pay run starting `weekStart` (`loadTimesheetVersionChain`).
    /// Fault 83 (owner 24 Dec): when nothing is stored at today's document id, the sheet an older build stored under another
    /// id is found among the person's own sheets, as web `loadTimesheetDraft` does; it used to open empty, and signing made a
    /// second sheet. `findsOlder` false: a list that reads all of these people's stored sheets anyway.
    func loadTimesheetVersionChain(
        organizationId: String,
        userId: String,
        weekStart: Date,
        findsOlder: Bool = true
    ) async throws -> [TimesheetVersionInfo] {
        let ref = try timesheetStateDocumentRef(organizationId: organizationId, userId: userId, weekStart: weekStart)
        let chain = try await loadTimesheetVersionChain(organizationId: organizationId, canonicalRef: ref)
        guard chain.isEmpty, findsOlder, let startDayKey = CanonicalBusinessEngine.dayKeyInOrganizationZone(weekStart),
              let olderId = TimesheetSheetTarget.olderDocumentId(
                in: try await olderTimesheetSheets(organizationId: organizationId, userId: userId), startDayKey: startDayKey
              ) else { return chain }
        return try await loadTimesheetVersionChain(organizationId: organizationId, canonicalRef: ref.parent.document(olderId))
    }

    /// The person's sheets stored under an older document id, kept for `exportedHistoryMemoSeconds` (My Timesheets opens many
    /// pay runs at once). A new sheet is always stored under today's id, so the kept answer hides none. A query the rules
    /// refuse finds none, as before; any other failure is thrown, never read as "no sheet".
    private func olderTimesheetSheets(organizationId: String, userId: String) async throws -> [TimesheetSheetTarget.OlderSheet] {
        let key = "\(normalizedOrganizationId(organizationId))|\(userId)"
        if let hit = Self.olderTimesheetsMemo[key], Date().timeIntervalSince(hit.at) < Self.exportedHistoryMemoSeconds { return hit.sheets }
        let snapshot: QuerySnapshot
        do {
            snapshot = try await db.collection("organizations").document(organizationId).collection("settings")
                .whereField("userId", isEqualTo: userId)
                .getDocuments()
        } catch where LiveListenerAttachPolicy.isPermissionDenied(error) {
            return []
        }
        let sheets = TimesheetSheetTarget.olderSheets(
            in: snapshot.documents.map { (documentId: $0.documentID, data: $0.data()) }, userId: userId
        )
        if !snapshot.metadata.isFromCache { Self.olderTimesheetsMemo[key] = (Date(), sheets) }
        return sheets
    }

    private static var olderTimesheetsMemo: [String: (at: Date, sheets: [TimesheetSheetTarget.OlderSheet])] = [:]

    /// RULEBOOK 1.55.0 §8: `documentId` when it names a version of the sheet whose original is `canonical`
    /// (`parseTimesheetRevisionDocId`); else nil.
    nonisolated static func versionDocumentId(_ documentId: String?, ofCanonical canonical: String) -> String? {
        guard let documentId, !documentId.isEmpty,
              let ref = CanonicalBusinessEngine.parseTimesheetRevisionDocId(documentId),
              ref.baseDocumentId == canonical else { return nil }
        return ref.documentId
    }

    /// RULEBOOK 1.55.0 §8 / §16 ("lock all"): why a save to this stored version is refused — it is exported, and an
    /// exported timesheet never changes (admins included). A correction is a revision.
    static let exportedTimesheetLockedMessage = "This timesheet has been exported and can't be changed. A correction is made as a revision."

    /// RULEBOOK 1.55.0 §8: creates the next revision of the pay run whose latest version is `previousDocumentId` — the
    /// person's own write ("Review and sign again") or a reviewer's ("Create revision"). One transaction re-reads the
    /// version it corrects (it must be exported) and the target (it must not exist) and creates ONLY the new document:
    /// `timesheetRevisionCreateFields` + `revisionCreatedAt` (server time) + write metadata. Nothing else is written.
    /// Returns `created`, `exists`, `not-exported` or `missing`, with the target id when known.
    /// `liveLines`: the period's live payroll lines (owner decision finding 6 = a: labour decisions are kept only for
    /// bookings unchanged since the version it corrects). `writerIsSubject`: the person's own revision copies
    /// `payrollLineReviews` exactly (review of web #344, M1; the rules require it).
    func createTimesheetRevision(
        organizationId: String,
        previousDocumentId: String,
        writerIsSubject: Bool,
        liveLines: [[String: Any]],
        draft: Bool = false
    ) async throws -> (status: String, documentId: String?, revision: Int?) {
        let writerId = Auth.auth().currentUser?.uid ?? ""
        let settings = db.collection("organizations").document(normalizedOrganizationId(organizationId)).collection("settings")
        let previousRef = settings.document(previousDocumentId)
        let answer = try await Self.runTimesheetRevisionCreate(
            db: db,
            settings: settings,
            previousRef: previousRef,
            writerId: writerId,
            writerIsSubject: writerIsSubject,
            liveLines: RulebookJSONBox(object: ["lines": liveLines]),
            draft: draft
        )
        let parts = answer.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        let status = parts.first ?? "missing"
        let documentId = parts.count > 1 && !parts[1].isEmpty ? parts[1] : nil
        let revision = parts.count > 2 ? Int(parts[2]) : nil
        return (status, documentId, revision)
    }

    /// The transaction of `createTimesheetRevision` (`nonisolated`: the block never runs on the main actor; it calls only
    /// the packed script). Answers `status|documentId|revision`.
    nonisolated private static func runTimesheetRevisionCreate(
        db: Firestore,
        settings: CollectionReference,
        previousRef: DocumentReference,
        writerId: String,
        writerIsSubject: Bool,
        liveLines: RulebookJSONBox,
        draft: Bool
    ) async throws -> String {
        let answer = try await db.runTransaction { transaction, errorPointer -> Any? in
            let previous: DocumentSnapshot
            do {
                previous = try transaction.getDocument(previousRef)
            } catch {
                errorPointer?.pointee = error as NSError
                return nil
            }
            guard let data = previous.data() else { return "missing||" }
            guard let made = CanonicalBusinessEngine.timesheetRevisionCreateFields(
                previousDocumentId: previous.documentID,
                previousData: data,
                writerUserId: writerId,
                writerIsSubject: writerIsSubject,
                liveLines: liveLines.object["lines"] as? [[String: Any]] ?? [],
                draft: draft
            ) else { return "not-exported||" }
            let targetRef = settings.document(made.documentId)
            let target: DocumentSnapshot
            do {
                target = try transaction.getDocument(targetRef)
            } catch {
                errorPointer?.pointee = error as NSError
                return nil
            }
            if target.exists { return "exists|\(made.documentId)|\(made.revision)" }
            var fields = made.fields
            fields["revisionCreatedAt"] = FieldValue.serverTimestamp()
            transaction.setData(WriteMetadata.stamped(fields, userId: writerId.isEmpty ? nil : writerId), forDocument: targetRef)
            return "created|\(made.documentId)|\(made.revision)"
        }
        return (answer as? String) ?? "missing||"
    }

    /// RULEBOOK 1.90.0 §8: Send — end a reviewer's draft revision so the person can sign it. One transaction re-reads the
    /// revision and deletes `revisionDraft` only while it is still a draft (`timesheetRevisionDraftSendWriteFields`).
    /// False when it was no longer a draft (sent, cancelled or exported elsewhere).
    func sendTimesheetRevisionDraft(organizationId: String, documentId: String) async throws -> Bool {
        let writerId = Auth.auth().currentUser?.uid ?? ""
        let ref = db.collection("organizations").document(normalizedOrganizationId(organizationId)).collection("settings").document(documentId)
        return try await Self.runTimesheetRevisionDraftWrite(db: db, ref: ref, writerId: writerId, cancel: false)
    }

    /// RULEBOOK 1.90.0 §8: Cancel revision — delete a reviewer's draft revision, only while it is still a draft (one
    /// transaction re-reads it). Callers undo its changes first (`cancelTimesheetReviewerChanges`). False when it was no longer a draft.
    func cancelTimesheetRevisionDraft(organizationId: String, documentId: String) async throws -> Bool {
        let ref = db.collection("organizations").document(normalizedOrganizationId(organizationId)).collection("settings").document(documentId)
        return try await Self.runTimesheetRevisionDraftWrite(db: db, ref: ref, writerId: "", cancel: true)
    }

    nonisolated private static func runTimesheetRevisionDraftWrite(db: Firestore, ref: DocumentReference, writerId: String, cancel: Bool) async throws -> Bool {
        let answer = try await db.runTransaction { transaction, errorPointer -> Any? in
            let snap: DocumentSnapshot
            do {
                snap = try transaction.getDocument(ref)
            } catch {
                errorPointer?.pointee = error as NSError
                return nil
            }
            guard var data = snap.data() else { return false }
            if data["revision"] == nil, let revision = CanonicalBusinessEngine.parseTimesheetRevisionDocId(snap.documentID)?.revision {
                data["revision"] = revision
            }
            let sheet = FirebaseBackend.firestoreJSON(data) as? [String: Any] ?? [:]
            if cancel {
                guard CanonicalBusinessEngine.timesheetRevisionIsDraft(sheet) else { return false }
                transaction.deleteDocument(ref)
                return true
            }
            guard let removed = CanonicalBusinessEngine.timesheetRevisionDraftSendRemovedFields(sheet), !removed.isEmpty else { return false }
            var fields: [String: Any] = [:]
            for key in removed { fields[key] = FieldValue.delete() }
            transaction.updateData(WriteMetadata.stamped(fields, userId: writerId.isEmpty ? nil : writerId), forDocument: ref)
            return true
        }
        return (answer as? Bool) ?? false
    }

    /// Writes the changed timesheet fields only (rulebook §6, §1 "Writes carry metadata").
    /// `payload` is what changed (dotted `extraEntryReviews.{id}` keys allowed). An existing document
    /// gets `updateData`; a new one gets `setData(merge:)` with dotted keys nested, never dotted.
    /// `storedDocument` is the server copy the caller just read (period fields are written only when
    /// they differ from it); `documentExists` nil reads the document first. `newSignature`: the payload puts a signature on the
    /// sheet, checked on the stored sheet in the same transaction (`TimesheetSignatureRefused`).
    func saveTimesheetState(
        organizationId: String,
        userId: String,
        weekStart: Date,
        weekEnd: Date,
        payload: [String: Any],
        storedDocument: [String: Any]? = nil,
        documentExists: Bool? = nil,
        newSignature: TimesheetNewSignature? = nil
    ) async throws {
        guard let startDayKey = CanonicalBusinessEngine.dayKeyInOrganizationZone(weekStart),
              let endDayKey = CanonicalBusinessEngine.dayKeyInOrganizationZone(weekEnd),
              let startInstant = CanonicalBusinessEngine.date(fromDayKey: startDayKey),
              let endInstant = CanonicalBusinessEngine.date(fromDayKey: endDayKey),
              let periodFields = CanonicalBusinessEngine.timesheetPeriodWriteFields(
                userId: userId,
                startDayKey: startDayKey,
                endDayKey: endDayKey
              ) else {
            throw NSError(
                domain: "FirebaseBackend",
                code: 400,
                userInfo: [NSLocalizedDescriptionKey: "Could not identify this timesheet period."]
            )
        }
        let canonicalRef = try timesheetStateDocumentRef(
            organizationId: organizationId,
            userId: userId,
            weekStart: weekStart
        )
        // RULEBOOK 1.55.0 §8: a save goes to the version the caller read (`__documentId` of `storedDocument`, the
        // latest version — a revision once one exists), never also the canonical id. Without it the chain is read.
        let ref: DocumentReference
        let stored: [String: Any]?
        let exists: Bool
        if let loadedId = Self.versionDocumentId(storedDocument?["__documentId"] as? String, ofCanonical: canonicalRef.documentID)
            ?? TimesheetSheetTarget.olderCopyId(stored: storedDocument, userId: userId, startDayKey: startDayKey) {
            ref = canonicalRef.parent.document(loadedId)
            if let documentExists {
                exists = documentExists
            } else {
                exists = try await ref.getDocument().exists
            }
            stored = exists ? storedDocument : nil
        } else if let documentExists, !documentExists {
            ref = canonicalRef
            exists = false
            stored = nil
        } else {
            let chain = try await loadTimesheetVersionChain(organizationId: organizationId, userId: userId, weekStart: weekStart)
            if let latest = CanonicalBusinessEngine.timesheetLatestVersion(chain) {
                ref = canonicalRef.parent.document(latest.documentId)
                exists = true
                stored = storedDocument ?? latest.data
            } else {
                ref = canonicalRef
                exists = false
                stored = nil
            }
        }
        var data = payload
        func putIfChanged(_ key: String, _ value: String) {
            if (stored?[key] as? String) != value { data[key] = value }
        }
        func putInstantIfChanged(_ key: String, _ value: Date) {
            let storedDate = (stored?[key] as? Timestamp)?.dateValue()
            if storedDate.map({ abs($0.timeIntervalSince(value)) >= 0.001 }) ?? true {
                data[key] = Timestamp(date: value)
            }
        }
        // RULEBOOK §16 (`timesheetSubjectFiled`): a stored `userId` is never rewritten (the rules refuse the whole save);
        // it is added only to a new sheet or one stored without it (`TimesheetSheetTarget.userIdWrite`).
        if let userIdWrite = TimesheetSheetTarget.userIdWrite(stored: stored, exists: exists, userId: periodFields.userId) {
            data["userId"] = userIdWrite
        }
        putIfChanged("weekStartKey", periodFields.weekStartKey)
        putIfChanged("weekEndKey", periodFields.weekEndKey)
        putInstantIfChanged("weekStart", startInstant)
        putInstantIfChanged("weekEnd", endInstant)
        // Nothing changed on an existing sheet: no write at all.
        if exists && data.isEmpty { return }
        // RULEBOOK 1.55.0 §8 / §16 ("lock all"): an exported version never changes — no iPhone save touches it, admins
        // included. Only the period fields an older sheet lacks would be written: skipped quietly; anything else is
        // refused with the reason (a correction is a revision).
        // Exported as the rules read it (`tsExportedIn` / `resolveTimesheetExportedAtMs`, 1.54.1): an `exportedAt` a
        // leftover web build copied from `invoiceGeneratedAt` is not an export, so that sheet still saves.
        if exists, CanonicalBusinessEngine.timesheetStoredExported(stored) {
            let periodKeys: Set<String> = ["userId", "weekStartKey", "weekEndKey", "weekStart", "weekEnd"]
            if Set(data.keys).isSubset(of: periodKeys) { return }
            throw NSError(domain: "FirebaseBackend", code: 409, userInfo: [NSLocalizedDescriptionKey: Self.exportedTimesheetLockedMessage])
        }
        let stamped = WriteMetadata.stamped(data, userId: Auth.auth().currentUser?.uid)
        // A new document: nest any dotted key (`extraEntryReviews.{id}`) so setData never sees one.
        func nested() -> [String: Any] {
            var nested: [String: Any] = [:]
            for (key, value) in stamped {
                let parts = key.split(separator: ".", maxSplits: 1).map(String.init)
                if parts.count == 2 {
                    var inner = nested[parts[0]] as? [String: Any] ?? [:]
                    inner[parts[1]] = value
                    nested[parts[0]] = inner
                } else {
                    nested[key] = value
                }
            }
            return nested
        }
        if let newSignature {
            let refusal = try await Self.runTimesheetSignature(
                db: db, ref: ref, fields: RulebookJSONBox(object: exists ? stamped : nested()), exists: exists, newSignature: newSignature
            )
            if let refusal { throw TimesheetSignatureRefused(message: refusal) }
        } else if exists {
            try await ref.updateData(stamped)
        } else {
            try await ref.setData(nested(), merge: true)
        }
    }

    /// The write of a new signature: one transaction re-reads the stored sheet and writes the same fields as `updateData`
    /// (or, for a sheet not stored yet, `setData`) would, or nothing when the signature is refused. Answers why it was
    /// refused, else nil.
    nonisolated private static func runTimesheetSignature(
        db: Firestore,
        ref: DocumentReference,
        fields: RulebookJSONBox,
        exists: Bool,
        newSignature: TimesheetNewSignature
    ) async throws -> String? {
        let answer = try await db.runTransaction { transaction, errorPointer -> Any? in
            let snapshot: DocumentSnapshot
            do {
                snapshot = try transaction.getDocument(ref)
            } catch {
                errorPointer?.pointee = error as NSError
                return nil
            }
            if let refusal = newSignature.refusal(stored: snapshot.data(), documentId: snapshot.documentID) {
                return "refused|" + refusal
            }
            if exists {
                transaction.updateData(fields.object, forDocument: ref)
            } else {
                transaction.setData(fields.object, forDocument: ref, merge: true)
            }
            return "saved"
        }
        guard let text = answer as? String, text.hasPrefix("refused|") else { return nil }
        return String(text.dropFirst("refused|".count))
    }

    /// RULEBOOK 1.54.0 (third review of #337, web `stampTimesheetExport`): Export's stamp. In one transaction it re-reads
    /// the stored sheet and writes ONLY the export fields — the signed snapshot and `exportedAt` (+ write metadata) —
    /// never a whole sheet from the copy Export loaded, so a late extra the person added, edited or deleted meanwhile is
    /// never written back over. RULEBOOK 1.176.0 §8: `signedCopy` makes the snapshot from the stored sheet the transaction
    /// read, and it is written only while that sheet is still the stored one, so an exported sheet is the sheet as it stands.
    /// It refuses (writes nothing) when the stored sheet is already exported, or when its late extras now wait for the line
    /// manager with the snapshot about to be written (`timesheetLateExtrasSummary`). Returns `stamped`, `left-out`
    /// (`signedCopy` answered nil), `already-exported`, `superseded`, `late-extras-waiting` or `missing`.
    func stampTimesheetExport(
        organizationId: String,
        userId: String,
        weekStart: Date,
        exportedAt: Date,
        documentId: String? = nil,
        signedCopy: (_ stored: [String: Any], _ documentId: String) -> [String: Any]?
    ) async throws -> String {
        let canonicalRef = try timesheetStateDocumentRef(organizationId: organizationId, userId: userId, weekStart: weekStart)
        // RULEBOOK 1.55.0 §8 (web `stampTimesheetExport(documentId)`, review of #243 M1): Export stamps exactly the
        // version the caller prepared (`documentId`, the draft's `versionDocumentId`) — never a later one read now, so a
        // snapshot is never frozen onto a revision it was not built from. Without one, the original (canonical id).
        // The transaction refuses a version that is already exported, and answers `superseded` when a later revision
        // of it exists (it is no longer the latest).
        var targetId = Self.versionDocumentId(documentId, ofCanonical: canonicalRef.documentID) ?? canonicalRef.documentID
        // Fault 83: the caller prepared a sheet stored under an older id; that document is stamped.
        if let documentId, documentId != targetId,
           try await loadTimesheetVersionChain(organizationId: organizationId, userId: userId, weekStart: weekStart)
            .contains(where: { $0.documentId == documentId }) {
            targetId = documentId
        }
        let ref = canonicalRef.parent.document(targetId)
        let nextRef = CanonicalBusinessEngine.parseTimesheetRevisionDocId(targetId).flatMap { version in
            CanonicalBusinessEngine.timesheetRevisionDocId(baseDocumentId: version.baseDocumentId, revision: version.revision + 1)
        }.map { canonicalRef.parent.document($0) }
        // The signed copy needs the bookings, people and pay on the main actor, and a transaction never waits for that. So
        // the first turn only reads the sheet, and the copy made from it is stamped by the next one, which starts again when
        // somebody saved the sheet in between.
        var made: (stored: RulebookJSONBox, signedCopy: RulebookJSONBox)?
        for _ in 0...5 {
            let answer = try await Self.runTimesheetExportStamp(
                db: db,
                ref: ref,
                nextRef: nextRef,
                made: made,
                exportedAt: exportedAt,
                userId: Auth.auth().currentUser?.uid
            )
            guard let stored = answer.stored else { return answer.result }
            guard let copy = signedCopy(stored.object, targetId) else { return "left-out" }
            made = (stored: stored, signedCopy: RulebookJSONBox(object: copy))
        }
        throw NSError(
            domain: "FirebaseBackend", code: 409,
            userInfo: [NSLocalizedDescriptionKey: "It changed while it was being exported. Try again."]
        )
    }

    /// The transaction of `stampTimesheetExport`. `nonisolated` so the block never runs on the main actor; it calls
    /// only the packed script (`TimesheetExportStampStep`, `timesheetExportStampDecision`) on the stored JSON. `stored` is
    /// the sheet a signed copy is to be made from; nothing was written then.
    nonisolated private static func runTimesheetExportStamp(
        db: Firestore,
        ref: DocumentReference,
        nextRef: DocumentReference?,
        made: (stored: RulebookJSONBox, signedCopy: RulebookJSONBox)?,
        exportedAt: Date,
        userId: String?
    ) async throws -> (result: String, stored: RulebookJSONBox?) {
        let answer = try await db.runTransaction { transaction, errorPointer -> Any? in
            let snapshot: DocumentSnapshot
            do {
                snapshot = try transaction.getDocument(ref)
            } catch {
                errorPointer?.pointee = error as NSError
                return nil
            }
            guard let stored = snapshot.data() else { return "missing" }
            // RULEBOOK 1.55.0 §8: a later revision of this version exists — it is no longer the latest; nothing is stamped.
            var nextVersionExists = false
            if let nextRef {
                do {
                    nextVersionExists = try transaction.getDocument(nextRef).exists
                } catch {
                    errorPointer?.pointee = error as NSError
                    return nil
                }
            }
            switch TimesheetExportStampStep.next(
                stored: stored, nextVersionExists: nextVersionExists, made: made, sheetDocId: snapshot.documentID
            ) {
            case nil:
                errorPointer?.pointee = NSError(
                    domain: "FirebaseBackend", code: 500,
                    userInfo: [NSLocalizedDescriptionKey: "The timesheet rules did not load. Try again."]
                )
                return nil
            case .answer(let decision)?:
                return decision
            case .makeCopy?:
                return ["sheet": stored]
            case .stamp(let signedCopy)?:
                let fields: [String: Any] = ["weeklyReportOverride": signedCopy, "exportedAt": Timestamp(date: exportedAt)]
                transaction.updateData(WriteMetadata.stamped(fields, userId: userId), forDocument: ref)
                return "stamped"
            }
        }
        if let row = answer as? [String: Any], let sheet = row["sheet"] as? [String: Any] {
            return ("sheet", RulebookJSONBox(object: sheet))
        }
        return ((answer as? String) ?? "missing", nil)
    }

    func listTimesheetStates(
        organizationId: String,
        userId: String,
        limit: Int = 200,
        versions: TimesheetListVersions = .latest
    ) async throws -> [[String: Any]] {
        // Query by userId only, then sort/limit in memory.
        // Ordering by weekStart requires a composite index that may not exist yet and was
        // crashing/failing My Timesheets history loads in Simulator.
        // RULEBOOK 1.43.0: an operative's own `userId ==` query is allowed once the 1.43.0 rules are published. A refused
        // or failed query is logged (never swallowed without a trace) and thrown; callers read nothing from it, and a
        // period still opens from its direct document read (`loadTimesheetState`) — as a new sheet when it has none.
        let snapshot: QuerySnapshot
        do {
            snapshot = try await db.collection("organizations")
                .document(organizationId)
                .collection("settings")
                .whereField("userId", isEqualTo: userId)
                .getDocuments()
        } catch {
            NSLog(
                "TIMESHEET_HISTORY_QUERY_FAILED org=%@ user=%@ %@ — periods open from their direct reads",
                organizationId,
                userId,
                error.localizedDescription
            )
            throw error
        }
        let rows = Self.collapseTimesheetVersions(
            snapshot.documents.map { (documentId: $0.documentID, data: $0.data()) },
            versions: versions
        )
        let sorted = rows.sorted { lhs, rhs in
            let left = (lhs["weekStart"] as? Timestamp)?.dateValue() ?? .distantPast
            let right = (rhs["weekStart"] as? Timestamp)?.dateValue() ?? .distantPast
            return left > right
        }
        return Array(sorted.prefix(max(1, limit)))
    }

    /// RULEBOOK 1.150.0 §7 (web `readStoredTimesheets`): one person's stored timesheet documents for a report, whole.
    /// From the server: with no signal the saved copy would answer "none" (owner 23 Dec, D-Q1). Throws when the read
    /// failed; an empty list means the person has no timesheet.
    func readStoredTimesheets(organizationId: String, userId: String) async throws -> [StoredReportDocument] {
        let snapshot = try await db.collection("organizations")
            .document(organizationId)
            .collection("settings")
            .whereField("userId", isEqualTo: userId)
            .getDocuments(source: .server)
        return snapshot.documents.map { StoredReportDocument(id: $0.documentID, data: $0.data()) }
    }

    /// RULEBOOK 1.66.0 §8 (web `loadTimesheetQueueSheets`): every stored timesheet of `userIds`, however old, grouped by the
    /// stored `userId` — one `userId in` query per 10 ids instead of one query per person. A chunk the rules refuse is asked
    /// id by id and only the refused ids are skipped (web review of #368 S1); any other failure throws. Each group is the
    /// latest version of each pay run (`collapseTimesheetVersions`), as `listTimesheetStates` gives one person.
    func listTimesheetStates(organizationId: String, userIds: [String]) async throws -> [String: [[String: Any]]] {
        var seen = Set<String>()
        let ids = userIds.filter { !$0.isEmpty && seen.insert($0).inserted }
        let settings = db.collection("organizations").document(organizationId).collection("settings")
        var documents: [(documentId: String, data: [String: Any])] = []
        var start = 0
        while start < ids.count {
            let chunk = Array(ids[start..<min(start + 10, ids.count)])
            start += 10
            do {
                let snapshot = try await settings.whereField("userId", in: chunk).getDocuments()
                documents += snapshot.documents.map { (documentId: $0.documentID, data: $0.data()) }
            } catch {
                let nsError = error as NSError
                guard nsError.domain == "FIRFirestoreErrorDomain" && nsError.code == 7 else { throw error }
                // Only a per-id permission refusal is skipped (an unreadable alias id); any other failure throws, so
                // the list shows its load error instead of an incomplete queue (web `queryIdsSkippingRefused`).
                for id in chunk {
                    do {
                        let snapshot = try await settings.whereField("userId", isEqualTo: id).getDocuments()
                        documents += snapshot.documents.map { (documentId: $0.documentID, data: $0.data()) }
                    } catch {
                        let single = error as NSError
                        guard single.domain == "FIRFirestoreErrorDomain" && single.code == 7 else { throw error }
                    }
                }
            }
        }
        var byUser: [String: [(documentId: String, data: [String: Any])]] = [:]
        for document in documents {
            guard let userId = document.data["userId"] as? String, !userId.isEmpty else { continue }
            byUser[userId, default: []].append(document)
        }
        return byUser.mapValues { Self.collapseTimesheetVersions($0, versions: .latest) }
    }

    /// RULEBOOK 1.66.0 §8 (web `loadRecentRunTimesheetsForIds`, admins): the timesheets of `startDayKeys` (the last six
    /// pay runs) read by `weekStartKey`, kept when their `userId` — or, with none, the id in the document id — is one of
    /// `userIds` without case, so a sheet stored under another spelling of an id (or with no `userId`) stays listed.
    /// Grouped by the spelling in `userIds` that matched (the id the queue caches it under), each group the latest
    /// version of each pay run. A key the rules refuse is skipped; any other failure throws.
    func listRecentRunTimesheetStates(
        organizationId: String,
        userIds: [String],
        startDayKeys: [String]
    ) async throws -> [String: [[String: Any]]] {
        var wanted: [String: String] = [:]
        for id in userIds where !id.isEmpty && wanted[id.lowercased()] == nil { wanted[id.lowercased()] = id }
        var keySeen = Set<String>()
        let keys = startDayKeys.filter { !$0.isEmpty && keySeen.insert($0).inserted }
        guard !keys.isEmpty, !wanted.isEmpty else { return [:] }
        let settings = db.collection("organizations").document(organizationId).collection("settings")
        var byUser: [String: [(documentId: String, data: [String: Any])]] = [:]
        var documentSeen = Set<String>()
        for key in keys {
            let snapshot: QuerySnapshot
            do {
                snapshot = try await settings.whereField("weekStartKey", isEqualTo: key).getDocuments()
            } catch {
                let nsError = error as NSError
                guard nsError.domain == "FIRFirestoreErrorDomain" && nsError.code == 7 else { throw error }
                continue
            }
            for document in snapshot.documents where document.documentID.hasPrefix("timesheet_") {
                guard documentSeen.insert(document.documentID).inserted else { continue }
                let data = document.data()
                let storedUserId = (data["userId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let stored = storedUserId.isEmpty
                    ? (CanonicalBusinessEngine.timesheetDocumentSubjectId(document.documentID) ?? "")
                    : storedUserId
                guard !stored.isEmpty, let asked = wanted[stored.lowercased()] else { continue }
                byUser[asked, default: []].append((documentId: document.documentID, data: data))
            }
        }
        return byUser.mapValues { Self.collapseTimesheetVersions($0, versions: .latest) }
    }

    /// RULEBOOK 1.55.0 §8 (web `collapseVersionRows`): one row per pay run of each original — its latest version
    /// (`timesheetLatestVersion`, the script's choice; owner decision J4: lists and reports alike), or every version for `all`.
    /// Settings documents that are not timesheets pass through. Each row carries `__documentId` (and, on a revision,
    /// `__previousExportedTotal`). Without a script answer every row is kept, as before 1.55.0.
    nonisolated static func collapseTimesheetVersions(
        _ documents: [(documentId: String, data: [String: Any])],
        versions: TimesheetListVersions
    ) -> [[String: Any]] {
        func plain(_ row: (documentId: String, data: [String: Any])) -> [String: Any] {
            var data = row.data
            data["__documentId"] = row.documentId
            return data
        }
        guard let chains = CanonicalBusinessEngine.timesheetVersionsForPeriod(documents) else { return documents.map(plain) }
        var out: [[String: Any]] = []
        var inChains = Set<String>()
        for chain in chains {
            for version in chain { inChains.insert(version.documentId) }
            let picked: [TimesheetVersionInfo]
            switch versions {
            case .latest: picked = CanonicalBusinessEngine.timesheetLatestVersion(chain).map { [$0] } ?? []
            case .all: picked = chain
            }
            out.append(contentsOf: picked.map { versionRow($0, chain: chain) })
        }
        for row in documents where !inChains.contains(row.documentId) { out.append(plain(row)) }
        return out
    }

    /// `w-timesheet-lookups` (web `loadExportedTimesheetHistory` fast path): every exported timesheet of the
    /// organisation (`exportedAt != null`, timesheet documents only). Each row carries `__documentId` and `__subjectId` —
    /// its stored `userId`, else the id its document id names (`timesheetDocumentSubjectId`). Memoised per organisation
    /// for `exportedHistoryMemoSeconds` (web's `EXPORTED_HISTORY_TTL_MS`, 20 s). Throws when the rules refuse the read
    /// (for example a manager while `privatePay` is on); the caller then reads person by person.
    func listExportedTimesheets(organizationId: String, now: Date = Date()) async throws -> [[String: Any]] {
        let key = normalizedOrganizationId(organizationId)
        if let hit = Self.exportedTimesheetsMemo[key], now.timeIntervalSince(hit.at) < Self.exportedHistoryMemoSeconds {
            return hit.rows
        }
        let snapshot = try await db.collection("organizations")
            .document(organizationId)
            .collection("settings")
            .whereField("exportedAt", isNotEqualTo: NSNull())
            .getDocuments()
        let rows = snapshot.documents.compactMap { doc -> [String: Any]? in
            guard doc.documentID.hasPrefix("timesheet_") else { return nil }
            var row = doc.data()
            let subject = PersonTimesheetLookup.documentOwnerId(documentId: doc.documentID, data: row)
            guard !subject.isEmpty else { return nil }
            row["__documentId"] = doc.documentID
            row["__subjectId"] = subject
            return row
        }
        Self.exportedTimesheetsMemo[key] = (now, rows)
        return rows
    }

    /// A sheet was exported or changed: the next list reads again.
    static func forgetExportedTimesheets() {
        exportedTimesheetsMemo.removeAll()
    }

    static let exportedHistoryMemoSeconds: TimeInterval = 20
    /// The end of a Firestore document-id prefix range: U+F8FF, the highest code point used in ids.
    static let documentIdPrefixEnd = "\u{F8FF}"
    private static var exportedTimesheetsMemo: [String: (at: Date, rows: [[String: Any]])] = [:]

    /// `w-timesheet-lookups` (guardrail 1, web `listPersonTimesheetStates`): one person's timesheet rows under every id
    /// they go by. `ids[0]` is their own id (`userId ==`, the query the 1.43.0 rules allow everyone for themselves);
    /// the other ids (`personIdSet`: former invite ids, a second users document on the same email) are asked with
    /// `userId in` in chunks of `PersonTimesheetLookup.idChunk`, and every id's document-id prefix `timesheet_{id}_`
    /// finds sheets stored without `userId`. A query the rules refuse (an operative asking about their own former id)
    /// is skipped and logged, never at the cost of the rows already read. Rows carry `__documentId` and `__subjectId`
    /// (the id they are filed under); versions collapse as `listTimesheetStates`; newest `weekStart` first.
    func listPersonTimesheetStates(
        organizationId: String,
        ids: [String],
        limit: Int = 400,
        versions: TimesheetListVersions = .latest,
        /// Review of #259 (N1): the rules refuse the document-id query to an operative — not asked for them.
        includeDocumentPrefix: Bool = true
    ) async -> [[String: Any]] {
        let settings = db.collection("organizations").document(organizationId).collection("settings")
        let documents: (Query) async throws -> [PersonTimesheetLookup.Document] = { query in
            try await query.getDocuments().documents.map { (documentId: $0.documentID, data: $0.data()) }
        }
        var byDocumentPrefix: ((String) async throws -> [PersonTimesheetLookup.Document])?
        if includeDocumentPrefix {
            byDocumentPrefix = { id in
                let prefix = "timesheet_\(id)_"
                return try await documents(settings
                    .whereField(FieldPath.documentID(), isGreaterThanOrEqualTo: prefix)
                    .whereField(FieldPath.documentID(), isLessThan: prefix + Self.documentIdPrefixEnd))
            }
        }
        let mine = await PersonTimesheetLookup.gather(
            ids: ids,
            byUserIds: { chunk in
                if chunk.count == 1 { return try await documents(settings.whereField("userId", isEqualTo: chunk[0])) }
                return try await documents(settings.whereField("userId", in: chunk))
            },
            byDocumentPrefix: byDocumentPrefix,
            warn: { NSLog("TIMESHEET_PERSON_QUERY_SKIPPED org=%@ %@", organizationId, $0) }
        )
        let rows = Self.collapseTimesheetVersions(mine, versions: versions).map { row -> [String: Any] in
            var row = row
            let documentId = (row["__documentId"] as? String) ?? ""
            row["__subjectId"] = PersonTimesheetLookup.documentOwnerId(
                documentId: documentId,
                data: row.filter { !$0.key.hasPrefix("__") }
            )
            return row
        }
        let sorted = rows.sorted { lhs, rhs in
            let left = (lhs["weekStart"] as? Timestamp)?.dateValue() ?? .distantPast
            let right = (rhs["weekStart"] as? Timestamp)?.dateValue() ?? .distantPast
            return left > right
        }
        return Array(sorted.prefix(max(1, limit)))
    }

    private func hsCollectionName(for project: Project) -> String {
        project.isSmallWorksDocument ? "smallWorks" : "projects"
    }

    /// RULEBOOK 1.8.0 §1 "Job keys": `settings/healthSafetyDocumentId(job, isSmallWorks)` —
    /// `healthSafety_{projects|smallWorks}_{KEY}`, KEY the job's stored document id upper-cased (what iOS has always
    /// written for a UUID job); never built from the in-app UUID, so a non-UUID job id works.
    private func hsStateDocumentRef(organizationId: String, project: Project) -> DocumentReference {
        let isSmallWorks = project.isSmallWorksDocument
        let docId = CanonicalBusinessEngine.healthSafetyDocumentId(jobId: project.documentId, isSmallWorks: isSmallWorks)
            ?? "healthSafety_\(hsCollectionName(for: project))_\(project.documentId.uppercased())"
        return db.collection("organizations")
            .document(organizationId)
            .collection("settings")
            .document(docId)
    }

    /// Every settings document to read for the job (`healthSafetyDocumentIds`: the shared id, then an older
    /// stored-case id web wrote).
    private func hsStateDocumentRefs(organizationId: String, project: Project) -> [DocumentReference] {
        let ids = CanonicalBusinessEngine.healthSafetyDocumentIds(
            jobId: project.documentId,
            isSmallWorks: project.isSmallWorksDocument
        ) ?? []
        let settings = db.collection("organizations").document(organizationId).collection("settings")
        let refs = ids.map { settings.document($0) }
        return refs.isEmpty ? [hsStateDocumentRef(organizationId: organizationId, project: project)] : refs
    }

    /// RULEBOOK 1.82.0 §13 (owner 24 Nov, item 4): the job an older toolbox notice belongs to. Rows written before 1.79
    /// carry the talk's issue id, not the job id; this reads the health & safety documents of the jobs this phone holds
    /// (the settings copies `healthSafetyDocumentIds` and the web nested copy — single-document reads every member may
    /// make), ten jobs at a time with each batch's reads in parallel, and asks `healthSafetyIssueJob`. Nothing is written; nil when no job holds the issue.
    func toolboxNoticeJob(issueId: String, jobs: [Project]) async -> Project? {
        guard let organizationId = currentOrganization?.firestoreDocumentId, !organizationId.isEmpty else { return nil }
        let candidates = Array(jobs.prefix(300))
        var start = 0
        while start < candidates.count {
            let batch = Array(candidates[start..<min(start + 10, candidates.count)])
            start += 10
            // Review of #442 (item 9): the batch's reads run at the same time (ten jobs, a few documents each), never one
            // after another; at most 300 jobs are looked at.
            var refsByJob: [[DocumentReference]] = []
            for project in batch {
                var refs = hsStateDocumentRefs(organizationId: organizationId, project: project)
                refs.append(db.collection("organizations").document(organizationId)
                    .collection(hsCollectionName(for: project)).document(project.documentId)
                    .collection("healthSafety").document("data"))
                refsByJob.append(refs)
            }
            var documentsByJob: [[[String: Any]?]] = refsByJob.map { Array(repeating: nil, count: $0.count) }
            await withTaskGroup(of: (Int, Int, [String: Any]?).self) { group in
                for (jobIndex, refs) in refsByJob.enumerated() {
                    for (refIndex, ref) in refs.enumerated() {
                        group.addTask {
                            let snap = try? await ref.getDocument()
                            return (jobIndex, refIndex, snap?.data())
                        }
                    }
                }
                for await (jobIndex, refIndex, data) in group {
                    documentsByJob[jobIndex][refIndex] = data
                }
            }
            var rows: [(jobId: String, collection: String, documents: [[String: Any]?])] = []
            for (jobIndex, project) in batch.enumerated() {
                rows.append((project.documentId, hsCollectionName(for: project), documentsByJob[jobIndex]))
            }
            if let found = CanonicalBusinessEngine.healthSafetyIssueJob(issueId: issueId, candidates: rows) {
                return batch.first { $0.documentId == found.jobId && hsCollectionName(for: $0) == found.collection }
            }
        }
        return nil
    }

    // Row maps a save sends. Nil optionals are left out, so `healthSafetyDocumentWriteFields` keeps the stored value.
    func hsTalkMap(_ talk: HSToolboxTalk) -> [String: Any] {
        var map: [String: Any] = [
            "id": talk.id,
            "title": talk.title,
            "category": talk.category.rawValue,
            "isGeneral": talk.isGeneral,
            "trades": talk.trades,
            "purpose": talk.purpose,
            "keyPoints": talk.keyPoints,
            "source": talk.source.rawValue,
            "ownerOrganizationId": talk.ownerOrganizationId ?? "",
            "status": talk.status.rawValue,
            "version": talk.version,
            "updatedAt": Timestamp(date: talk.updatedAt),
        ]
        if let fileURL = talk.fileURL { map["fileURL"] = fileURL }
        return map
    }

    /// One `parseHealthSafetyDocument` talk row.
    static func hsTalk(_ row: CanonicalDocumentRow) -> HSToolboxTalk {
        HSToolboxTalk(
            id: row.id,
            title: row.text("title"),
            category: HSToolboxTalkCategory(rawValue: row.text("category").lowercased()) ?? .general,
            isGeneral: row.bool("isGeneral"),
            trades: row.strings("trades"),
            purpose: row.text("purpose"),
            keyPoints: row.strings("keyPoints"),
            source: HSToolboxTalkSource(rawValue: row.text("source")) ?? .library,
            ownerOrganizationId: row.optionalText("ownerOrganizationId"),
            status: HSToolboxTalkStatus(rawValue: row.text("status")) ?? .approved,
            version: Int(row.number("version") ?? 1),
            updatedAt: row.date("updatedAtMs") ?? Date(timeIntervalSince1970: 0),
            fileURL: row.optionalText("fileURL")
        )
    }

    /// RULEBOOK 1.8.0 §1: a job's health & safety data through `parseHealthSafetyDocument` (issue status `complete`
    /// / `completed` / `scheduled` understood; signatures from the `signatures` array and the per-signer
    /// `signatureRecords` map, folded to one per issue and person, a signed copy winning).
    static func healthSafetyData(fromStored data: [String: Any], jobId: String, fallbackProjectId: UUID) -> HSProjectSafetyData? {
        guard let parsed = CanonicalBusinessEngine.parseHealthSafetyDocument(data, projectId: jobId) else { return nil }
        let issues = parsed.rows("issues").map { row in
            HSToolboxIssue(
                id: row.id,
                projectId: row.optionalText("projectId").map { JobKeys.inAppId($0) } ?? fallbackProjectId,
                talkId: row.text("talkId"),
                weekCommencing: row.optionalText("weekCommencingDayKey").flatMap { OrganizationRulebookContext.date(fromDayKey: $0) }
                    ?? row.date("weekCommencingMs") ?? Date(timeIntervalSince1970: 0),
                issuedByUserId: row.text("issuedByUserId"),
                issuedAt: row.date("issuedAtMs") ?? Date(timeIntervalSince1970: 0),
                publishAt: row.date("publishAtMs"),
                recipientUserIds: row.strings("recipientUserIds"),
                status: HSToolboxIssueStatus.fromRulebook(row.text("status")),
                ramsDocumentId: row.optionalText("ramsDocumentId")
            )
        }
        let signatures = parsed.rows("signatures").map { row in
            HSToolboxSignature(
                id: row.id,
                issueId: row.text("issueId"),
                userId: row.text("userId"),
                status: HSToolboxSignatureStatus(rawValue: row.text("status")) ?? .pending,
                readConfirmed: row.bool("readConfirmed"),
                signatureImageBase64: row.optionalText("signatureImageBase64"),
                signatureImageId: row.optionalText("signatureImageId"),
                signedAt: row.date("signedAtMs"),
                reminderSentAt: row.date("reminderSentAtMs")
            )
        }
        let rams = parsed.rows("ramsDocuments").map { row in
            HSRamsDocument(
                id: row.id,
                title: row.text("title"),
                trade: row.text("trade"),
                version: Int(row.number("version") ?? 1),
                status: row.text("status"),
                uploadedAt: row.date("uploadedAtMs") ?? Date(timeIntervalSince1970: 0),
                fileURL: row.optionalText("fileURL"),
                fileName: row.optionalText("fileName"),
                reviewDate: row.date("reviewDateMs"),
                attachedDocTitles: row.strings("attachedDocTitles")
            )
        }
        let others = parsed.rows("otherDocuments").map { row in
            HSOtherDocument(
                id: row.id,
                title: row.text("title"),
                trade: row.optionalText("trade"),
                category: row.text("category"),
                uploadedAt: row.date("uploadedAtMs") ?? Date(timeIntervalSince1970: 0),
                fileURL: row.optionalText("fileURL"),
                fileName: row.optionalText("fileName"),
                issuableToClient: row.bool("issuableToClient")
            )
        }
        return HSProjectSafetyData(
            talks: parsed.rows("talks").map(hsTalk),
            issues: issues,
            signatures: signatures,
            ramsDocuments: rams,
            otherDocuments: others,
            updatedAt: parsed.date("updatedAtMs") ?? Date()
        )
    }

    /// Two copies of a job's settings document (the shared id and an older web id) as one stored map for the reader:
    /// rows through `mergeHealthSafetyRowCopies` (RULEBOOK 1.16.1: one row per id, the first copy first, but the copy
    /// that still has a `fileURL` wins so a copy that lost its link never hides the download); every signature row
    /// and `signatureRecords` entry of both (the reader folds them).
    nonisolated static func mergedHealthSafetyDocuments(_ documents: [[String: Any]]) -> [String: Any] {
        guard var merged = documents.first else { return [:] }
        for other in documents.dropFirst() {
            for field in ["talks", "issues", "ramsDocuments", "otherDocuments"] {
                let primary = (merged[field] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
                let secondary = (other[field] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
                if let rows = CanonicalBusinessEngine.mergeHealthSafetyRowCopies(primary: primary, secondary: secondary) {
                    merged[field] = rows
                } else {
                    // The script did not answer: keep the first copy's rows untouched (no second merge rule here).
                    merged[field] = primary
                }
            }
            merged["signatures"] = (merged["signatures"] as? [Any] ?? []) + (other["signatures"] as? [Any] ?? [])
            var records = merged["signatureRecords"] as? [String: Any] ?? [:]
            for (key, value) in other["signatureRecords"] as? [String: Any] ?? [:] where records[key] == nil {
                records[key] = value
            }
            merged["signatureRecords"] = records
        }
        return merged
    }

    func loadHealthSafetyData(project: Project, organizationId: String) async throws -> HSProjectSafetyData {
        let resolved = await resolveOrganizationIdForFirebaseWrites(preferredFallback: organizationId)
            ?? normalizedOrganizationId(organizationId)
        guard !resolved.isEmpty else { return .empty }
        let orgId = try await ensureReadableOrganization(resolved)

        var stored: [[String: Any]] = []
        for (index, ref) in hsStateDocumentRefs(organizationId: orgId, project: project).enumerated() {
            let doc: DocumentSnapshot
            do {
                doc = try await ref.getDocument(source: .server)
            } catch {
                do {
                    doc = try await ref.getDocument(source: .cache)
                } catch {
                    // The shared document must be readable; an older copy that cannot be read is skipped.
                    if index == 0 { throw error }
                    continue
                }
            }
            if let data = doc.data() { stored.append(data) }
        }
        guard !stored.isEmpty else { return .empty }
        guard let output = Self.healthSafetyData(
            fromStored: Self.mergedHealthSafetyDocuments(stored),
            jobId: project.documentId,
            fallbackProjectId: project.id
        ) else {
            throw CanonicalWriteUnavailableError(function: "parseHealthSafetyDocument")
        }
        return output
    }

    func loadPlatformToolboxLibrary() async throws -> [HSToolboxTalk] {
        let docIds = ["toolboxTalkLibrary", "toolboxLibrary", "healthSafetyLibrary"]
        for docId in docIds {
            let snapshot: DocumentSnapshot
            do {
                snapshot = try await db.collection("platformConfig").document(docId).getDocument(source: .server)
            } catch {
                do {
                    snapshot = try await db.collection("platformConfig").document(docId).getDocument(source: .cache)
                } catch {
                    continue
                }
            }
            guard let data = snapshot.data() else { continue }
            let raw = (data["talks"] as? [[String: Any]])
                ?? (data["toolboxTalks"] as? [[String: Any]])
                ?? (data["items"] as? [[String: Any]])
                ?? []
            // RULEBOOK 1.8.0: library talks read with the same reader (`parseHealthSafetyDocument` talks).
            let talks = CanonicalBusinessEngine.parseHealthSafetyDocument(["talks": raw], projectId: "")?
                .rows("talks").map(Self.hsTalk) ?? []
            if !talks.isEmpty {
                return talks
            }
        }
        return []
    }

    /// RULEBOOK §1 (1.8.0, 1.9.0): one press that changes a job's Health & Safety lists, worked out from the document as
    /// it is stored at that moment and written in the same transaction (`healthSafetyListWrite`).
    func saveHealthSafetyChange(_ change: HealthSafetyListChange, project: Project, organizationId: String) async throws {
        let orgId = try await healthSafetyWriteOrganization(organizationId)
        try await Self.runHealthSafetyTransaction(
            db: db,
            refs: hsStateDocumentRefs(organizationId: orgId, project: project),
            change: change,
            userId: currentUser?.uid
        )
    }

    /// The read, plan and write of `saveHealthSafetyChange`. `nonisolated` so the transaction block never runs on the main
    /// actor; it calls only the packed script.
    nonisolated private static func runHealthSafetyTransaction(
        db: Firestore,
        refs: [DocumentReference],
        change: HealthSafetyListChange,
        userId: String?
    ) async throws {
        _ = try await db.runTransaction { transaction, errorPointer -> Any? in
            let snapshot: DocumentSnapshot
            do {
                snapshot = try transaction.getDocument(refs[0])
            } catch {
                errorPointer?.pointee = error as NSError
                return nil
            }
            var olderCopies: [[String: Any]] = []
            if change.readsOlderCopies {
                // An older copy that cannot be read is skipped, as in `loadHealthSafetyData`.
                for ref in refs.dropFirst() {
                    if let older = (try? transaction.getDocument(ref))?.data() { olderCopies.append(older) }
                }
            }
            guard let write = CanonicalBusinessEngine.healthSafetyListWrite(
                change,
                stored: snapshot.exists ? snapshot.data() : nil,
                olderCopies: olderCopies
            ) else {
                errorPointer?.pointee = CanonicalWriteUnavailableError(function: "healthSafetyDocumentWriteFields") as NSError
                return nil
            }
            guard !write.isEmpty else { return nil }
            var fields = write.set
            for key in write.deleteKeys { fields[key] = FieldValue.delete() }
            let stamped = WriteMetadata.stamped(fields, userId: userId)
            if snapshot.exists {
                var update: [AnyHashable: Any] = [:]
                for (key, value) in stamped { update[key] = value }
                for path in write.removeFieldPaths { update[FieldPath(path)] = FieldValue.delete() }
                transaction.updateData(update, forDocument: refs[0])
                if let organization = refs[0].parent.parent {
                    for path in write.deletePaths { transaction.deleteDocument(db.document("\(organization.path)/\(path)")) }
                }
            } else {
                transaction.setData(stamped, forDocument: refs[0], merge: true)
            }
            return nil
        }
    }

    /// The signatures with every picture that is a document of its own in them (RULEBOOK 1.198.0 §1), for a page or a PDF.
    /// A document that is not there: signed without a picture. A read that fails is thrown, so nothing is shown as if it
    /// had none. Without a signal the phone's own copy is read.
    func signaturesWithPictures(_ signatures: [HSToolboxSignature]) async throws -> [HSToolboxSignature] {
        var loaded: [String: String] = [:]
        var filled = signatures
        for index in filled.indices {
            guard let path = filled[index].pictureToLoad else { continue }
            if loaded[path] == nil {
                let orgId = normalizedOrganizationId(currentOrganization?.firestoreDocumentId ?? "")
                guard !orgId.isEmpty else {
                    throw NSError(domain: "FirebaseBackend", code: 400, userInfo: [NSLocalizedDescriptionKey: Self.companyNotOpenedMessage])
                }
                let document = try await db.document("organizations/\(orgId)/\(path)").getDocument()
                loaded[path] = document.data()?["signatureImageBase64"] as? String ?? ""
            }
            filled[index].signatureImageBase64 = loaded[path]
            filled[index].signatureImageId = nil
        }
        return filled
    }

    /// The organisation a Health & Safety save writes to, once the signed-in person's access to it is in order.
    private func healthSafetyWriteOrganization(_ organizationId: String) async throws -> String {
        guard currentUser != nil else {
            throw NSError(
                domain: "FirebaseBackend",
                code: 401,
                userInfo: [NSLocalizedDescriptionKey: "You must be signed in to save health and safety data."]
            )
        }
        let resolved = await resolveOrganizationIdForFirebaseWrites(preferredFallback: organizationId)
            ?? normalizedOrganizationId(organizationId)
        guard !resolved.isEmpty else {
            throw NSError(
                domain: "FirebaseBackend",
                code: 400,
                userInfo: [NSLocalizedDescriptionKey: Self.companyNotOpenedMessage]
            )
        }
        let orgId = try await ensureReadableOrganization(resolved)
        do {
            try await ensureUserDocumentLinked(organizationId: orgId)
        } catch {
            print("🔥🔥🔥 DEBUG: [healthSafetyWriteOrganization] ensureUserDocumentLinked: \(error.localizedDescription)")
        }
        await repairCurrentUserOrganizationAccess(organizationId: orgId)
        try await validateDataIntegrity(organizationId: orgId)
        return orgId
    }

    /// What `saveToolboxTalkChange` did. `refusal`: the rulebook's words; nothing was written. `saved` false without
    /// one: nobody was new. `data`: the job's document as it now stands. `notices`: who is to be told, and how.
    struct ToolboxTalkChangeResult {
        var saved: Bool
        var refusal: String?
        var data: HSProjectSafetyData?
        var notices: [RulebookToolboxNotice]
    }

    /// RULEBOOK 1.162.0 §39: a talk issued (`toolboxTalkIssueWrite`) or sent to more people
    /// (`toolboxTalkAddRecipientsWrite`), or a RAMS sent for signatures (`ramsSignatureWrite`), worked out from the job's
    /// document as it is at that moment and written in the same transaction, so a talk, a person or a signature another
    /// device added since this phone's copy is kept.
    func saveToolboxTalkChange(
        _ change: RulebookToolboxChange,
        project: Project,
        organizationId: String
    ) async throws -> ToolboxTalkChangeResult {
        let orgId = try await healthSafetyWriteOrganization(organizationId)
        let outcome = try await Self.runToolboxTalkTransaction(
            db: db,
            refs: hsStateDocumentRefs(organizationId: orgId, project: project),
            change: change,
            userId: currentUser?.uid
        )
        let after = outcome.object["data"] as? [String: Any]
        return ToolboxTalkChangeResult(
            saved: (outcome.object["saved"] as? Bool) == true,
            refusal: outcome.object["refusal"] as? String,
            data: after.flatMap { Self.healthSafetyData(fromStored: $0, jobId: project.documentId, fallbackProjectId: project.id) },
            notices: (outcome.object["notices"] as? [[String: Any]] ?? []).compactMap { RulebookToolboxNotice($0) }
        )
    }

    /// The read, plan and write of `saveToolboxTalkChange`. `nonisolated` so the transaction block never runs on the main
    /// actor; it calls only the packed script.
    nonisolated private static func runToolboxTalkTransaction(
        db: Firestore,
        refs: [DocumentReference],
        change: RulebookToolboxChange,
        userId: String?
    ) async throws -> RulebookJSONBox {
        let answer = try await db.runTransaction { transaction, errorPointer -> Any? in
            let snapshot: DocumentSnapshot
            do {
                snapshot = try transaction.getDocument(refs[0])
            } catch {
                errorPointer?.pointee = error as NSError
                return nil
            }
            var stored: [String: Any]? = snapshot.exists ? snapshot.data() : nil
            var planned = CanonicalBusinessEngine.toolboxTalkWrite(change, stored: stored)
            if planned?.refusal == "missingIssue", refs.count > 1 {
                // The talk may still be in an older copy of the job's document only; the reader shows both.
                var copies: [[String: Any]] = []
                if let shared = stored { copies.append(shared) }
                for ref in refs.dropFirst() {
                    if let older = (try? transaction.getDocument(ref))?.data() { copies.append(older) }
                }
                let merged = FirebaseBackend.mergedHealthSafetyDocuments(copies)
                stored = merged
                planned = CanonicalBusinessEngine.toolboxTalkWrite(change, stored: merged)
            }
            guard let plan = planned else {
                errorPointer?.pointee = CanonicalWriteUnavailableError(function: change.function) as NSError
                return nil
            }
            if plan.refusal != nil {
                return ["saved": false, "refusal": plan.message ?? "This change was not saved."] as NSDictionary
            }
            var after = stored ?? [:]
            if plan.writes {
                var fields = plan.set
                for (key, value) in plan.set { after[key] = value }
                for key in plan.deleteKeys {
                    fields[key] = FieldValue.delete()
                    after.removeValue(forKey: key)
                }
                let stamped = WriteMetadata.stamped(fields, userId: userId)
                if snapshot.exists {
                    transaction.updateData(stamped, forDocument: refs[0])
                } else {
                    transaction.setData(stamped, forDocument: refs[0], merge: true)
                }
            }
            return [
                "saved": plan.writes,
                "data": after,
                "notices": plan.notices.map(\.json),
            ] as NSDictionary
        }
        return RulebookJSONBox(object: (answer as? [String: Any]) ?? [:])
    }

    /// RULEBOOK 1.8.0 §1: one person signing one issue — `healthSafetySignatureWriteFields`, a
    /// field-path update of `signatureRecords.{key}` plus an `arrayUnion` of the row onto `signatures` (older builds
    /// read the array), in one `update`. Two signers write different keys, so neither signature is lost.
    /// `others`: the same person's rows under their other logins, signed in the same `update` (point 94, as web).
    func saveHealthSafetySignature(
        _ signature: HSToolboxSignature, also others: [HSToolboxSignature] = [], project: Project, organizationId: String
    ) async throws {
        let resolved = await resolveOrganizationIdForFirebaseWrites(preferredFallback: organizationId)
            ?? normalizedOrganizationId(organizationId)
        let orgId = try await ensureReadableOrganization(resolved)
        let writes = try ([signature] + others).map { try Self.healthSafetySignatureWrite($0) }
        let update = Self.healthSafetySignatureUpdate(writes, userId: currentUser?.uid)
        let ref = hsStateDocumentRef(organizationId: orgId, project: project)
        do {
            try await ref.updateData(update)
        } catch {
            let nsError = error as NSError
            guard nsError.domain == "FIRFirestoreErrorDomain", nsError.code == 5 else { throw error }
            // Missing document: create it with the signer's entry as a nested map (never a dotted key).
            var rows: [String: Any] = [:]
            for write in writes {
                rows[write.fieldPath[1]] = (ScriptFirestoreValue.native(write.value) as? [String: Any]) ?? write.value
            }
            let arrayRows = writes.map { (ScriptFirestoreValue.native($0.arrayRow) as? [String: Any]) ?? $0.arrayRow }
            try await ref.setData(WriteMetadata.stamped([
                writes[0].fieldPath[0]: rows,
                "signatures": FieldValue.arrayUnion(arrayRows),
            ], userId: currentUser?.uid), merge: true)
        }
    }

    /// RULEBOOK 1.152.0 §39 `toolboxTalkReminder`: every reminder stamp in one `update`, each value at its own field path
    /// inside the person's entry. Never `saveHealthSafetySignature`, which writes the whole entry as pending: somebody
    /// who had signed since the sender's copy was read could lose their signature.
    func saveToolboxReminder(_ reminder: RulebookToolboxReminder, project: Project, organizationId: String) async throws {
        let resolved = await resolveOrganizationIdForFirebaseWrites(preferredFallback: organizationId)
            ?? normalizedOrganizationId(organizationId)
        let orgId = try await ensureReadableOrganization(resolved)
        let ref = hsStateDocumentRef(organizationId: orgId, project: project)
        do {
            try await ref.updateData(Self.toolboxReminderUpdate(reminder, userId: currentUser?.uid))
        } catch {
            let nsError = error as NSError
            guard nsError.domain == "FIRFirestoreErrorDomain", nsError.code == 5 else { throw error }
            // The talk is still in an older document only: create the shared one, as `saveHealthSafetySignature` does,
            // with the stamps as nested maps (never a dotted key).
            var entries: [String: [String: Any]] = [:]
            for write in reminder.fieldWrites { entries[write.path[1], default: [:]][write.path[2]] = write.value }
            try await ref.setData(WriteMetadata.stamped([
                "signatureRecords": entries,
                "signatures": FieldValue.arrayUnion(reminder.arrayRows),
            ], userId: currentUser?.uid), merge: true)
        }
    }

    /// The `updateData` map of a reminder: each value at its field path, the rows unioned once, metadata.
    nonisolated static func toolboxReminderUpdate(_ reminder: RulebookToolboxReminder, userId: String?) -> [AnyHashable: Any] {
        var update: [AnyHashable: Any] = ["signatures": FieldValue.arrayUnion(reminder.arrayRows)]
        for write in reminder.fieldWrites { update[FieldPath(write.path)] = write.value }
        for (key, value) in WriteMetadata.fields(userId: userId) { update[key] = value }
        return update
    }

    /// The same signature write as `saveHealthSafetySignature`, handed to Firestore's own write queue WITHOUT waiting
    /// for the server (offline, an awaited write never returns). Returns once the write is queued on this device;
    /// `completion` runs on the main actor when the server confirms (nil) or refuses it. No server read first (the
    /// organisation is the open one, passed in). Used only when signing is allowed offline (`OfflinePolicy`
    /// `.signToolboxTalk`). The health & safety document already exists for an issued talk, so the update applies.
    func queueHealthSafetySignature(
        _ signature: HSToolboxSignature,
        also others: [HSToolboxSignature] = [],
        project: Project,
        organizationId: String,
        completion: @escaping @MainActor (Error?) -> Void
    ) throws {
        let orgId = normalizedOrganizationId(organizationId)
        guard !orgId.isEmpty else {
            throw NSError(domain: "FirebaseBackend", code: 400, userInfo: [NSLocalizedDescriptionKey: Self.companyNotOpenedMessage])
        }
        let writes = try ([signature] + others).map { try Self.healthSafetySignatureWrite($0) }
        let update = Self.healthSafetySignatureUpdate(writes, userId: currentUser?.uid)
        hsStateDocumentRef(organizationId: orgId, project: project).updateData(update) { error in
            Task { @MainActor in completion(error) }
        }
    }

    private static func healthSafetySignatureWrite(_ signature: HSToolboxSignature) throws -> CanonicalHealthSafetySignatureWrite {
        guard let write = CanonicalBusinessEngine.healthSafetySignatureWriteFields(
            issueId: signature.issueId,
            userId: signature.userId,
            signatureId: signature.id,
            status: signature.status.rawValue,
            readConfirmed: signature.readConfirmed,
            signatureImageBase64: signature.signatureImageBase64,
            signedAt: signature.signedAt,
            reminderSentAt: signature.reminderSentAt
        ) else {
            throw CanonicalWriteUnavailableError(function: "healthSafetySignatureWriteFields")
        }
        return write
    }

    /// The `updateData` map for one person's signature: each entry at its field path, the array rows unioned, metadata.
    /// Instants the script passed through as epoch ms are written as Timestamps.
    nonisolated static func healthSafetySignatureUpdate(_ writes: [CanonicalHealthSafetySignatureWrite], userId: String?) -> [AnyHashable: Any] {
        func native(_ row: [String: Any]) -> [String: Any] {
            var out = row
            for key in ["signedAt", "reminderSentAt"] {
                if let stamp = ScriptFirestoreValue.timestamp(ms: row[key]) { out[key] = stamp }
            }
            return out
        }
        var update: [AnyHashable: Any] = ["signatures": FieldValue.arrayUnion(writes.map { native($0.arrayRow) })]
        for write in writes { update[FieldPath(write.fieldPath)] = native(write.value) }
        for (key, value) in WriteMetadata.fields(userId: userId) { update[key] = value }
        return update
    }

    // MARK: - Deadlines (Project / Small Works)

    private func deadlinesStateDocumentRef(organizationId: String, project: Project) -> DocumentReference {
        deadlinesStateDocumentRef(organizationId: organizationId, projectKey: project.documentId, isSmallWorks: project.isSmallWorksDocument)
    }

    /// `settings/deadlinesDocumentId(projectId, isSmallWorks)` (RULEBOOK 1.7.0): `deadlines_{collection}_{KEY}` with
    /// the job key from `deadlineProjectKey` (upper case, the key both apps have always written).
    private func deadlinesStateDocumentRef(organizationId: String, projectKey: String, isSmallWorks: Bool) -> DocumentReference {
        let collection = isSmallWorks ? "smallWorks" : "projects"
        let docId = CanonicalBusinessEngine.deadlinesDocumentId(projectId: projectKey, isSmallWorks: isSmallWorks)
            ?? "deadlines_\(collection)_\(projectKey.uppercased())"
        return db.collection("organizations")
            .document(organizationId)
            .collection("settings")
            .document(docId)
    }

    private func deadlineAssignmentsDocumentRef(organizationId: String) -> DocumentReference {
        db.collection("organizations")
            .document(organizationId)
            .collection("settings")
            .document("deadlineAssignments")
    }

    /// One `parseDeadlineItem` history row (RULEBOOK 1.7.0): the stored change id is kept (UUID or not); an
    /// unknown type reads as a note carrying the stored type.
    private static func deadlineChange(fromCanonical row: CanonicalDocumentRow) -> DLChange? {
        guard !row.id.isEmpty else { return nil }
        let kind: DLChange.Kind
        switch row.text("type") {
        case "created":
            kind = .created(due: row.date("dueMs"))
        case "rescheduled":
            kind = .rescheduled(from: row.date("fromMs"), to: row.date("toMs") ?? Date(), reason: row.text("reason"))
        case "progress":
            kind = .progress(to: Int(row.number("progress") ?? 0))
        case "status":
            kind = .status(to: DLStatus(rawValue: row.text("status")) ?? .notStarted)
        case "completed":
            kind = .completed(on: row.date("completedOnMs") ?? Date())
        case "assigned":
            kind = .assigned(to: row.text("assignedTo"))
        case "fileAttached":
            kind = .fileAttached(name: row.optionalText("name") ?? "File")
        case "siteAuditAttached":
            kind = .siteAuditAttached(name: row.optionalText("name") ?? "Site audit")
        default:
            kind = .note(row.text("note"))
        }
        return DLChange(id: WorkDocumentKeys.inAppId(for: row.id), at: row.date("atMs") ?? Date(), author: row.text("author"), kind: kind)
    }

    /// RULEBOOK 1.7.0 §1 "Document readers": a deadlines document is read only through `parseDeadlineDocument`
    /// (items keep their stored ids, UUID or not; an item without an id is skipped; ordered by due day). Tests call
    /// this with a raw document.
    static func deadlines(fromDocument documentId: String, data: [String: Any], projectKey: String) -> [DLDeadline]? {
        guard let document = CanonicalBusinessEngine.parseDeadlineDocument(documentId: documentId, data: data, projectId: projectKey) else {
            return nil
        }
        return document.rows("items").map(deadline(fromCanonical:))
    }

    /// One `parseDeadlineItem` row as a `DLDeadline`. Ids get stable in-app UUIDs and are written back as stored.
    static func deadline(fromCanonical row: CanonicalDocumentRow) -> DLDeadline {
        DLDeadline(
            id: WorkDocumentKeys.inAppId(for: row.id),
            title: row.optionalText("title") ?? "Untitled deadline",
            location: row.optionalText("location"),
            locations: row.strings("locations"),
            trade: row.optionalText("trade"),
            detail: row.optionalText("detail"),
            start: row.date("startMs"),
            due: row.date("dueMs"),
            completedAt: row.date("completedAtMs"),
            assignees: row.strings("assignees"),
            assigneeUserIds: row.strings("assigneeUserIds"),
            company: row.optionalText("company"),
            status: DLStatus(rawValue: row.text("status")) ?? .notStarted,
            progress: row.number("progress") ?? 0,
            isCritical: row.bool("isCritical"),
            dependsOn: row.strings("dependsOn").map { WorkDocumentKeys.inAppId(for: $0) },
            blockedReason: row.optionalText("blockedReason"),
            reminderDaysBefore: row.number("reminderDaysBefore").map { Int($0) },
            originalDue: row.date("originalDueMs"),
            history: row.rows("history").compactMap(deadlineChange(fromCanonical:)),
            contextKind: row.optionalText("contextKind") ?? "Project",
            projectId: row.optionalText("projectId").map { WorkDocumentKeys.inAppId(for: $0) },
            createdByUserId: row.text("createdByUserId"),
            fileURL: row.optionalText("fileURL"),
            fileName: row.optionalText("fileName"),
            siteAuditId: row.optionalText("siteAuditId").map { WorkDocumentKeys.inAppId(for: $0) },
            siteAuditTitle: row.optionalText("siteAuditTitle")
        )
    }

    func loadDeadlines(project: Project, organizationId: String) async throws -> [DLDeadline] {
        try await loadDeadlinesState(project: project, organizationId: organizationId).items
    }

    /// `storedRows`: the stored row each deadline was read from, so a later `saveDeadlineChanges` can tell whether
    /// somebody changed it since.
    func loadDeadlinesState(project: Project, organizationId: String) async throws -> (items: [DLDeadline], updatedAt: Date?, storedRows: [DLDeadline: RulebookJSONBox]) {
        let resolved = await resolveOrganizationIdForFirebaseWrites(preferredFallback: organizationId)
            ?? normalizedOrganizationId(organizationId)
        guard !resolved.isEmpty else { return ([], nil, [:]) }
        let orgId = try await ensureReadableOrganization(resolved)
        let ref = deadlinesStateDocumentRef(organizationId: orgId, project: project)
        let doc: DocumentSnapshot
        do {
            doc = try await ref.getDocument(source: .server)
        } catch {
            if isFirestorePermissionDenied(error) || isOfflineNetworkError(error) {
                doc = try await ref.getDocument(source: .cache)
            } else {
                throw error
            }
        }
        guard let data = doc.data() else {
            return ([], nil, [:])
        }
        guard let items = Self.deadlines(fromDocument: ref.documentID, data: data, projectKey: project.documentId) else {
            throw CanonicalWriteUnavailableError(function: "parseDeadlineDocument")
        }
        let updatedAt = (data["updatedAt"] as? Timestamp)?.dateValue()
        return (items, updatedAt, Self.deadlineStoredRows(data["items"] as? [Any] ?? [], of: items))
    }

    /// The stored row each of `items` was read from; the first of two rows with one id, as the reader takes it.
    static func deadlineStoredRows(_ stored: [Any], of items: [DLDeadline]) -> [DLDeadline: RulebookJSONBox] {
        func key(_ id: String) -> String { id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        var byId: [String: [String: Any]] = [:]
        for case let row as [String: Any] in stored {
            let id = key((row["id"] as? String) ?? "")
            if !id.isEmpty, byId[id] == nil { byId[id] = row }
        }
        var rows: [DLDeadline: RulebookJSONBox] = [:]
        for item in items {
            if let row = byId[key(WorkDocumentKeys.storedId(for: item.id))] { rows[item] = RulebookJSONBox(object: row) }
        }
        return rows
    }

    /// A copy of a deadline a person had open: what their change is compared with.
    struct DeadlineOpenedCopy {
        /// Nil: before this person added it, so it may not be stored at all.
        var item: DLDeadline?
        /// The stored row it was read from; nil for a copy this device made itself.
        var storedRow: RulebookJSONBox?
    }

    /// What one save of a job's deadlines did: the list now stored (`items`, read back through the rulebook reader, so
    /// it is exactly what a later load gives), the row each was read from, and the rulebook's words when a change was
    /// not saved because someone else changed or deleted that deadline (shown to the person, never dropped silently).
    struct DeadlineSaveResult {
        var items: [DLDeadline]
        var storedRows: [DLDeadline: RulebookJSONBox]
        var message: String?
    }

    /// Saves one person's change to a job's deadlines. Online only (RULEBOOK §2: deadlines are not in
    /// `OFFLINE_ACTIONS`). The read, the rulebook's plan (§23 `deadlineListSavePlan`) and the write run in one Firestore
    /// transaction, so a change made on another device is never overwritten; `updatedAt` is the server time.
    ///
    /// `next` is only what the person changed. `opened` is the copy they changed, then any earlier copy of their own
    /// that led to it and may still be the stored one (a first press that did not save); empty for a new deadline. Nil
    /// is a list an older build queued without it: when the stored list changed after `baseUpdatedAt`, or that is
    /// missing, only its new deadlines are added. `onStored`: the server's answer about the deadlines themselves, before
    /// the job's list of assigned people is written.
    @discardableResult
    func saveDeadlineChanges(
        opened: [DeadlineOpenedCopy]?,
        next items: [DLDeadline],
        projectId: UUID,
        projectKey: String? = nil,
        isSmallWorks: Bool,
        organizationId: String,
        baseUpdatedAt: Date? = nil,
        onStored: ((DeadlineSaveResult) -> Void)? = nil
    ) async throws -> DeadlineSaveResult {
        // The job id as stored (RULEBOOK 1.7.0): the caller's, else the remembered stored id, else the UUID.
        let jobKey = projectKey ?? WorkDocumentKeys.storedId(for: projectId)
        guard currentUser != nil else {
            throw NSError(
                domain: "FirebaseBackend",
                code: 401,
                userInfo: [NSLocalizedDescriptionKey: "You must be signed in to save deadlines."]
            )
        }
        let resolved = await resolveOrganizationIdForFirebaseWrites(preferredFallback: organizationId) ?? ""
        guard !resolved.isEmpty else {
            throw NSError(
                domain: "FirebaseBackend",
                code: 400,
                userInfo: [NSLocalizedDescriptionKey: Self.companyNotOpenedMessage]
            )
        }
        let orgId = try await ensureReadableOrganization(resolved)
        do {
            try await ensureUserDocumentLinked(organizationId: orgId)
        } catch {
            print("🔥🔥🔥 DEBUG: [saveDeadlines] ensureUserDocumentLinked: \(error.localizedDescription)")
        }
        await repairCurrentUserOrganizationAccess(organizationId: orgId)
        try await validateDataIntegrity(organizationId: orgId)

        let ref = deadlinesStateDocumentRef(organizationId: orgId, projectKey: jobKey, isSmallWorks: isSmallWorks)
        var values: [String: Any] = ["next": items.map(\.saveDocument)]
        if let opened {
            values["opened"] = opened.map { copy -> [String: Any] in
                var value: [String: Any] = ["base": copy.item.map { [$0.saveDocument] } ?? []]
                if let row = copy.storedRow { value["loaded"] = [row.object] }
                return value
            }
        }
        if let baseUpdatedAt { values["baseUpdatedAtMs"] = baseUpdatedAt.timeIntervalSince1970 * 1000 }
        let input = RulebookJSONBox(object: values)
        let outcome = try await Self.runDeadlineSaveTransaction(
            db: db,
            ref: ref,
            jobKey: jobKey,
            input: input
        )
        let written = outcome.object["items"] as? [Any] ?? []
        guard let parsed = Self.deadlines(fromDocument: ref.documentID, data: ["items": written], projectKey: jobKey) else {
            throw CanonicalWriteUnavailableError(function: "parseDeadlineDocument")
        }
        let message = outcome.object["message"] as? String
        let result = DeadlineSaveResult(items: parsed, storedRows: Self.deadlineStoredRows(written, of: parsed), message: message)
        onStored?(result)
        // Also when nothing changed and nothing was refused: an earlier try was stored but its answer was lost, so this
        // write after it may be missing.
        if (outcome.object["changed"] as? Bool) == true || message == nil {
            try await writeDeadlineAssignments(
                projectKey: jobKey,
                assigneeUserIds: parsed.flatMap(\.assigneeUserIds),
                organizationId: orgId
            )
        }
        return result
    }

    /// The plan for a change to a deadline the person had open: compared with the copy they changed, else with an
    /// earlier copy of their own (`opened`, newest first), whichever is the stored one. Somebody else's copy is neither,
    /// so it is refused. `opened` empty is a new deadline.
    nonisolated static func deadlineSavePlan(
        projectKey: String,
        stored: [Any],
        opened: [[String: Any]],
        next: [[String: Any]]
    ) -> RulebookDeadlineSavePlan? {
        guard !opened.isEmpty else {
            return CanonicalBusinessEngine.deadlineListSavePlan(projectId: projectKey, stored: stored, base: [], next: next)
        }
        var refused: RulebookDeadlineSavePlan?
        for copy in opened {
            guard let plan = CanonicalBusinessEngine.deadlineListSavePlan(
                projectId: projectKey,
                stored: stored,
                base: copy["base"] as? [[String: Any]] ?? [],
                next: next,
                loaded: copy["loaded"] as? [Any]
            ) else { return nil }
            if plan.message == nil { return plan }
            refused = plan
        }
        return refused
    }

    /// Whether a list an older build queued may only add its new deadlines: the stored list changed after it was loaded,
    /// or nothing says when it was.
    nonisolated static func queuedDeadlinesOnlyAdd(loadedMs: Double?, storedMs: Double?) -> Bool {
        guard let loadedMs else { return true }
        guard let storedMs else { return false }
        return storedMs > loadedMs + 400
    }

    /// The read, plan and write of `saveDeadlineChanges` in one transaction. `nonisolated` so the transaction block
    /// never runs on the main actor; it calls only the packed script.
    nonisolated private static func runDeadlineSaveTransaction(
        db: Firestore,
        ref: DocumentReference,
        jobKey: String,
        input: RulebookJSONBox
    ) async throws -> RulebookJSONBox {
        let answer = try await db.runTransaction { transaction, errorPointer -> Any? in
            let snapshot: DocumentSnapshot
            do {
                snapshot = try transaction.getDocument(ref)
            } catch {
                errorPointer?.pointee = error as NSError
                return nil
            }
            let data = snapshot.data() ?? [:]
            let stored = data["items"] as? [Any] ?? []
            let next = input.object["next"] as? [[String: Any]] ?? []
            let planned: RulebookDeadlineSavePlan?
            if let opened = input.object["opened"] as? [[String: Any]] {
                planned = FirebaseBackend.deadlineSavePlan(projectKey: jobKey, stored: stored, opened: opened, next: next)
            } else {
                let addOnly = FirebaseBackend.queuedDeadlinesOnlyAdd(
                    loadedMs: input.object["baseUpdatedAtMs"] as? Double,
                    storedMs: (data["updatedAt"] as? Timestamp).map { $0.dateValue().timeIntervalSince1970 * 1000 }
                )
                planned = CanonicalBusinessEngine.deadlineListSavePlan(projectId: jobKey, stored: stored, base: nil, next: next, addOnly: addOnly)
            }
            guard let plan = planned else {
                errorPointer?.pointee = CanonicalWriteUnavailableError(function: "deadlineListSavePlan") as NSError
                return nil
            }
            if plan.changed {
                var fields = plan.set
                fields["items"] = plan.items
                fields["updatedAt"] = FieldValue.serverTimestamp()
                transaction.setData(fields, forDocument: ref, merge: true)
            }
            var outcome: [String: Any] = ["items": plan.items, "changed": plan.changed]
            if let message = plan.message { outcome["message"] = message }
            return outcome as NSDictionary
        }
        return RulebookJSONBox(object: (answer as? [String: Any]) ?? [:])
    }

    /// RULEBOOK 1.7.0 §1 "Partial writes only": one job's assignees in `settings/deadlineAssignments` are written
    /// with `deadlineAssignmentWriteFields` as a field-path update (`['projects', KEY]`). The document is created
    /// from `createFields` only when it is missing. Never a merge-set with a dotted key, which stored a literal
    /// field named `projects.{KEY}` that nothing read back.
    private func writeDeadlineAssignments(projectKey: String, assigneeUserIds: [String], organizationId orgId: String) async throws {
        guard let write = CanonicalBusinessEngine.deadlineAssignmentWriteFields(projectId: projectKey, assigneeUserIds: assigneeUserIds) else {
            throw CanonicalWriteUnavailableError(function: "deadlineAssignmentWriteFields")
        }
        let ref = deadlineAssignmentsDocumentRef(organizationId: orgId)
        let update: [AnyHashable: Any] = [
            FieldPath(write.fieldPath): write.value,
            "updatedAt": Timestamp(date: Date())
        ]
        do {
            try await ref.updateData(update)
        } catch {
            let nsError = error as NSError
            guard nsError.domain == "FIRFirestoreErrorDomain", nsError.code == 5 else { throw error }
            // Missing: create it. A nested map (never a dotted key); merge keeps any other job's entry a racing
            // device wrote first.
            var create = write.createFields
            create["updatedAt"] = Timestamp(date: Date())
            try await ref.setData(create, merge: true)
        }
    }

    /// `jobIds`: the job list's stored document ids. With them each assignment key is mapped back to the job's stored
    /// id (`deadlineAssignedProjectIds` with `jobIds`, `storedJobIdForKey`, 1.8.0) and keys naming no job are left out.
    func loadDeadlineAssignedProjectIds(userId: String, organizationId: String, jobIds: [String]? = nil) async -> Set<UUID> {
        let trimmed = userId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let resolved = await resolveOrganizationIdForFirebaseWrites(preferredFallback: organizationId)
            ?? normalizedOrganizationId(organizationId)
        guard !resolved.isEmpty else { return [] }
        do {
            let orgId = try await ensureReadableOrganization(resolved)
            let snap = try await deadlineAssignmentsDocumentRef(organizationId: orgId).getDocument()
            guard let data = snap.data() else { return [] }
            // Every id the person goes by (`personIdSet`), so a ghost's deadlines follow them after app access
            // (RULEBOOK 1.92.0).
            let personIds = RulebookRosterSnapshot.personIds(forUserId: trimmed)
            // `deadlineAssignedProjectIds`: the nested map and older literal `projects.{KEY}` fields, ids compared
            // without case. Keys are upper case (`deadlineProjectKey`); a UUID key is the job's in-app id.
            let keys = CanonicalBusinessEngine.deadlineAssignedProjectIds(data, personIds: personIds) ?? []
            // RULEBOOK §21: an operative's job reads name these jobs too (`jobDocumentIds`).
            // Not when another company was opened while this was loading: its jobs are not the open company's.
            if organizationIdsMatch(currentOrganization?.firestoreDocumentId ?? "", orgId) {
                JobAccessContext.updateOperativeJobIds(deadlineJobIds: keys)
            }
            if let jobIds, !jobIds.isEmpty {
                let stored = CanonicalBusinessEngine.deadlineAssignedProjectIds(data, personIds: personIds, jobIds: jobIds) ?? []
                let named = Set(stored.map { WorkDocumentKeys.inAppId(for: $0) })
                // Then a UUID key naming a job not loaded yet counts too: its document is only read from now on.
                return named.union(keys.compactMap { UUID(uuidString: $0) })
            }
            return Set(keys.map { UUID(uuidString: $0) ?? WorkDocumentKeys.inAppId(for: $0) })
        } catch {
            print("🔥🔥🔥 DEBUG: [loadDeadlineAssignedProjectIds] \(error.localizedDescription)")
            return []
        }
    }

}

// MARK: - Firebase Configuration

class FirebaseConfig {
    static func configure() {
        // Firebase is configured in AppDelegate or App struct
        // This class can be used for additional configuration
    }
}

/// The `manager` label a job save writes (RULEBOOK 1.31.0 §21, web `buildProjectFirestorePayload` `managerLegacy`):
/// the primary manager's name when known (every new job), else the legacy label as read.
/// A label only — who manages the job is `managerIds` / `managerUserIds`.
enum JobManagerLabel {
    static func storedValue(_ job: Project) -> String {
        if let name = job.managerName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !name.isEmpty, name.lowercased() != "custom" {
            return name
        }
        // A job read without a name keeps its stored legacy label (an older document's "Custom" is not rewritten by an
        // unrelated edit; cross-platform contract iOS sample). A new job always carries its primary manager's name.
        return job.manager.rawValue
    }
}

/// Holds the snapshot a bounded read got (`FirebaseBackend.boundedServerRead`).
private final class ServerReadBox: @unchecked Sendable {
    var snapshot: DocumentSnapshot?
}
