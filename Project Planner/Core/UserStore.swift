//
//  UserStore.swift
//  Project Planner
//
//  Created by Assistant on 24/10/2025.
//

import Foundation
import SwiftUI
import Combine
import UIKit
import FirebaseAuth
import FirebaseFirestore

@MainActor
class UserStore: ObservableObject {
    @Published var currentUser: AppUser? {
        // RULEBOOK 1.10.0 §17: the job and booking read plans follow the signed-in profile.
        didSet {
            // RULEBOOK 1.81.0 §11: the signed-in person's name in the open organisation (`memberNames`).
            if let user = currentUser, let named = MemberNameOverlay.apply([user], names: memberNames)?.first {
                currentUser = named
            }
            // RULEBOOK 1.195.0 §11: in a company that is not their own, what that company keeps of them (`memberDetails`).
            if let user = currentUser, let laid = withDetailsHere(user) { currentUser = laid }
            refreshJobAccessContext()
            // RULEBOOK §8: the signed-in person's own pay profile (`currentUserWithPay`, `OwnPayOverlay.swift`).
            scheduleOwnPayOverlay()
            readRosterPayAgainAtNewLevel()
        }
    }
    /// When set, tab visibility and `can*` helpers use a simulated role. Identity and Firestore still use `currentUser`.
    @Published var roleTestingPreset: RoleTestingPreset?
    @Published var organizationUsers: [AppUser] = [] {
        didSet {
            // RULEBOOK 1.81.0 §11: every person's name in the open organisation (`memberNames`), laid over once here so
            // every screen, PDF and notice that takes names from the roster shows it. (A set inside didSet does not
            // run didSet again.)
            if let named = MemberNameOverlay.apply(organizationUsers, names: memberNames) { organizationUsers = named }
            // RULEBOOK 1.88.0 §8, §11: a visiting member's line manager in this company (this company's record
            // `memberLineManagers/{uid}`, live), laid over once here so every rule that reads line managers from the
            // roster reads this company's.
            if let laid = OrgLineManagerOverlay.apply(
                organizationUsers,
                organizationId: lineManagerRecordsOrg,
                records: lineManagerRecords
            ) { organizationUsers = laid }
            // RULEBOOK 1.195.0 §11: a visiting member's number, photo, trade, start date, leave settings and Timesheets
            // switch are this company's (`memberDetails/{uid}`, live). After their pay here: a type changes them.
            if let laid = OtherCompanyDetails.lay(organizationUsers, organizationId: openOrganizationIdForDetails) {
                organizationUsers = laid
            }
            revision &+= 1
            restampSameEmailAliasesIfNeeded()
            // Rules that run without a store (`timesheetSelfSigned` in `TimesheetApprovalPolicy`) read this roster.
            RulebookRosterSnapshot.update(organizationUsers)
            refreshJobAccessContext()
            schedulePrivatePayOverlay()
            scheduleOwnPayOverlay()
        }
    }
    /// Bumped by every roster change, so an overlay that finishes after a newer roster arrived is dropped.
    private var privatePayOverlayGeneration = 0
    /// The signed-in person as the people's pay was last asked for (`FirebaseBackend.payReader`).
    private var rosterPayReadAs: AppUser?
    /// True while the overlay's own result is being published (it must not schedule another read).
    private var publishingPrivatePayOverlay = false
    /// Whether the roster's pay can be priced (`privatePay` on): ready, or loading (no answer yet for this set of
    /// people). Pay screens about other people wait for it (`PrivatePayOverlayReadiness`).
    private(set) var rosterPayOverlayLoad: PayOverlayLoad = .ready
    /// Roster people (user ids, lower case) whose pay-profile read failed or was refused, with no good copy held. Only
    /// their own screens and actions (review, invoice, Export row) are blocked (review of #240).
    private(set) var rosterPayFailedIds: Set<String> = []
    /// True while the roster's last answer came from this phone's cache with no last good server overlay of the same
    /// people (offline): those people are failed, and their pay is read again when online.
    private(set) var rosterPayFromCache = false
    /// RULEBOOK 1.189.0 §8: the people whose own company is another one, and whose pay here is not known (yet).
    private(set) var visitorPay = VisitorPayReadiness()
    /// Bumped whenever roster pay is laid over again or the pay readiness changes, so screens that keep their own rows
    /// (User Timesheets, the Payrun Snapshot) rebuild them from the current pay (review of #240).
    @Published private(set) var payOverlayVersion = 0

    /// Bumps `payOverlayVersion` (the overlay code in `OwnPayOverlay.swift` cannot set it directly).
    func bumpPayOverlayVersion() { payOverlayVersion &+= 1 }
    /// Re-reads failed or cache-answered pay profiles when the phone comes back online.
    private var onlineCancellable: AnyCancellable?
    /// Starts the pay overlays when the open organisation becomes known (review of #240: `.loading` with no organisation).
    private var organizationCancellable: AnyCancellable?
    /// RULEBOOK 1.81.0 §11: the open organisation's `memberNames` entries (lower-case users id → name), live.
    private(set) var memberNames: [String: [String: String]] = [:]
    /// RULEBOOK 1.88.0 §8, §11: the open organisation's `memberLineManagers` records (lower-case users id → the three
    /// line-manager keys), live from one snapshot listener; this company's line manager for members whose home is
    /// another company.
    private var lineManagerRecords: [String: [String: Any]] = [:]
    private var lineManagerRecordsOrg = ""
    private var lineManagerRecordsListener: ListenerRegistration?
    private var companyListCancellable: AnyCancellable?
    private var companyListSeen: CompanyList?
    private var companyListReload: Task<Void, Never>?
    /// The memberships here the list of people was read from (`membershipContent`), by users id, and a listener on each.
    private var membershipsRead: [String: NSDictionary] = [:]
    private var membershipListeners: [ListenerRegistration] = []
    private var lineManagerRecordsCancellable: AnyCancellable?
    private var lineManagerRecordsFailures = 0
    /// Bumped on every attach, so a late error or retry of an earlier listener is ignored.
    private var lineManagerRecordsGeneration = UUID()
    /// True after the listener failed and has not answered since: the line managers shown for visiting members are
    /// the last ones read (or their users documents'), not live. Logged; the listener is retried.
    private(set) var lineManagerRecordsStale = false
    /// RULEBOOK 1.195.0 §11: the listener on the open organisation's `memberDetails` records.
    private let memberDetailsLive = MemberDetailsLive()
    private var memberDetailsCancellable: AnyCancellable?
    private var memberNamesOrganizationId = ""
    private var memberNamesListener: ListenerRegistration?
    private var memberNamesCancellable: AnyCancellable?
    private var memberNamesFailures = 0
    /// Bumped on every attach, so a late error or retry of an earlier listener is ignored.
    private var memberNamesGeneration = UUID()
    /// True while a roster pay-profile read is running (the foreground retry never starts a second one).
    private var rosterPayReadInFlight = false
    /// The pay this store laid over each roster row (raw → shown), so the next overlay starts from the raw rows.
    private var rosterPayLaid: [String: (raw: RosterPayFields, shown: RosterPayFields)] = [:]
    /// Tests: the organisation and reader the own-pay overlay uses instead of `firebaseBackend`.
    var ownPayOrganizationIdOverride: String?
    var payProfileReaderOverride: PayProfileReading?
    /// How long a failed pay-profile overlay waits before it is read again (tests shorten it).
    static var payOverlayRetryDelayNanoseconds: UInt64 = 15_000_000_000
    /// The last good roster overlay: the pay profiles read, for one organisation, viewer and set of people. A new roster
    /// snapshot of the same people is laid over from it at once, so pay stays ready between snapshots (review of #240).
    var rosterPayProfileCache: RosterPayProfileCache?
    /// RULEBOOK §8: the signed-in person's own pay-profile read (`OwnPayOverlay.swift`; nothing while `privatePay` is off).
    @Published var ownPayOverlay = OwnPayOverlayState()
    /// Bumped by every own-pay read, so a read that finishes after a newer one started is dropped.
    var ownPayOverlayGeneration = 0
    /// RULEBOOK 1.31.0 §11: every `users` document of the open organisation, unfolded (one row per document, not per
    /// email), from the last roster load plus live changes. `organizationUserDocumentsOrganizationId` names its company.
    private(set) var organizationUserDocuments: [AppUser] = [] {
        didSet {
            // These rows name people and are listed too (`bookingNameUsers`, `unfoldedOrganizationUsers`).
            if let laid = OtherCompanyDetails.lay(organizationUserDocuments, organizationId: openOrganizationIdForDetails) {
                organizationUserDocuments = laid
            }
        }
    }
    private var organizationUserDocumentsOrganizationId: String?
    /// Folded same-email `users` document id → the id the roster kept, from the last roster load.
    /// Bookings saved under the folded id (often the person's sign-in uid) must count for the kept person.
    private(set) var organizationUserIdAliases: [String: String] = [:]
    /// Document ids of `organizations/{orgId}/userEmails/{email}` from the last successful roster read.
    /// Nil when that read has not completed or failed. People lists pass this into `listedRosterUsers`.
    @Published var organizationUserEmailClaims: Set<String>?
    @Published var isLoading = false
    @Published var errorMessage: String?
    /// RULEBOOK 1.13.0 §14 `selfEmailChangeSentMessage`: shown after a person asked to change their own sign-in email.
    @Published var selfEmailChangeNotice: String?
    /// RULEBOOK 1.113 §11: the last profile save was kept, but copying it onto the person's own Operatives row failed
    /// (web My Profile: "Saved. Updating your Operatives record failed: …"). Nil when the copy succeeded or had nothing
    /// to write.
    var lastLinkedRowCopyError: String?
    /// RULEBOOK 1.59.0 §11 `FORMER_PERSON_RECORD_SKIPPED_MESSAGE`: the person was deleted but their past bookings could
    /// not keep their name (the former-person record was refused, or an Operatives manager deleted an invite
    /// placeholder or a list row — only admins write those records). Shown to the deleter once.
    @Published var deleteNotice: String?
    
    private(set) var firebaseBackend: FirebaseBackend?
    /// Company activity notices written after Manage Users changes (RULEBOOK 1.31.0 `job_manager_removed`,
    /// `operative_deleted`). Set by `NotificationService.setUserStore`.
    weak var notificationService: NotificationService?
    private var smartCache: SmartCacheService?
    @Published var isOffline: Bool = false
    /// Throttle `lastSeenAt` writes (foreground heartbeats).
    private var lastSeenAtWriteTime: Date?
    /// Single-flight + short cooldown to prevent duplicate org user roster fetches.
    /// Bumped on every change to `organizationUsers`, so answers built from the roster can be memoised per revision.
    private(set) var revision = 0
    private var organizationUsersLoadInProgress = false
    /// The organisation whose roster load last finished (read or failed). Warnings wait for it
    /// (`WarningInputsReadiness`). Published so a screen that waits for the roster (User Timesheets → Exported lists
    /// "Unknown person" rows only once it has loaded, web `rosterLoaded`) reloads when it arrives.
    @Published private(set) var organizationUsersFinishedLoadOrganizationId: String?
    private var organizationUsersLoadGeneration = 0
    private var organizationUsersLoadOrganizationId: String?
    private var lastOrganizationUsersLoadAt: Date?
    private var currentUserListener: ListenerRegistration?
    private var currentUserListenerTarget: String?
    /// Counts `users/{uid}` snapshots; only the newest one's device-session result is applied (RULEBOOK §12:
    /// an older copy finishing its async step late must not roll back the photo or any other field).
    private var currentUserSnapshotGeneration = 0
    /// `users/{uid}` as last read, before this phone's company is laid over it.
    private var accountProfile: AppUser?
    /// Live roster: `users where organizationId == org` (RULEBOOK §1, §11). Keyed to one organisation;
    /// results that arrive after an organisation switch are ignored.
    private var organizationUsersListener: ListenerRegistration?
    private var organizationUsersListenerOrganizationId: String?
    /// The organisation whose roster listener failed; the one-off load is the fallback there.
    private var organizationUsersListenerFailedOrganizationId: String?
    /// Stops a roster reload that started before a name save from putting the old name back.
    private var identityRevision: IdentityRevision?

    private struct IdentityRevision {
        var userIds: Set<String>
        var previousFirst: String
        var previousSurname: String
        var firstName: String
        var surname: String
        var email: String
        var mobile: String?
        var savedAt: Date
    }

    init() {
        // RULEBOOK 1.56.0 (review of #246): an organisation switch clears the read viewer; re-derive it from this
        // store's profile straight away (the profile may have loaded before the switch).
        JobAccessContext.viewerRederiver = { [weak self] in self?.refreshJobAccessViewer() }
        // RULEBOOK 1.8.0 `CanonicalBusinessEngine.parseUserDocument` `annualLeaveDefaultsPending`: a user read before the organisation's
        // `annualLeaveDefaults` were loaded carries the rulebook default figures. Read them again once the
        // organisation document arrives (or its defaults change on another device).
        NotificationCenter.default.addObserver(
            forName: .organizationAnnualLeaveDefaultsDidChange,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let changed = (note.userInfo?["changed"] as? Bool) ?? false
            Task { @MainActor [weak self] in
                self?.rereadUsersAfterLeaveDefaultsArrive(defaultsChanged: changed)
            }
        }
        NotificationCenter.default.addObserver(forName: .securitySwitchesDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.securitySwitchesChanged() }
        }
        // Own-pay decisions (My Timesheets, the timesheet reminder) wait until `platformConfig/app` has answered.
        NotificationCenter.default.addObserver(forName: .payProfileSaved, object: nil, queue: .main) { [weak self] note in
            guard let subjectId = note.userInfo?["subjectId"] as? String else { return }
            let fields = note.userInfo?["fields"] as? [String: Any] ?? [:]
            Task { @MainActor [weak self] in self?.payProfileSaved(subjectId: subjectId, fields: fields) }
        }
        NotificationCenter.default.addObserver(forName: .securitySwitchesFirstRead, object: nil, queue: .main) { [weak self] note in
            let changed = (note.userInfo?["switchesChanged"] as? Bool) ?? false
            Task { @MainActor [weak self] in self?.securitySwitchesFirstRead(switchesChanged: changed) }
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    /// RULEBOOK 1.26.0 §8: while `privatePay` is on for the open organisation, every roster row's pay is read from the
    /// pay profiles this viewer may see (`CanonicalBusinessEngine.payProfileReadPlan` + `overlayPayProfile`), so
    /// timesheets, invoices, the weekly report and people lists keep showing pay after the strip. While it is off only the
    /// people whose own company is another one are read (`scheduleVisitorPay`): the users documents of everybody else are
    /// shown as stored.
    func schedulePrivatePayOverlay(attempt: Int = 0) {
        guard !publishingPrivatePayOverlay else { return }
        privatePayOverlayGeneration &+= 1
        rosterPayReadAs = firebaseBackend?.payReader
        guard SecuritySwitchContext.privatePay, let firebaseBackend, !organizationUsers.isEmpty,
              let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId, !orgId.isEmpty else {
            rosterPayReadInFlight = false
            // Nothing to read: no roster pay is priced from pay profiles — unless `privatePay` is on with people listed
            // and the organisation not known yet: then their pay is still loading, never ready (review of #240).
            rosterPayOverlayLoad = SecuritySwitchContext.privatePay && !organizationUsers.isEmpty ? .loading : .ready
            rosterPayFailedIds = []
            rosterPayFromCache = false
            if !SecuritySwitchContext.privatePay || organizationUsers.isEmpty {
                rosterPayLaid = [:]
                scheduleVisitorPay(attempt: attempt)
            }
            publishPayOverlayReadiness()
            return
        }
        let generation = privatePayOverlayGeneration
        // Always from the raw rows: pay this store laid over earlier is taken off again first (review of #240).
        let account = Self.rosterRawRows(organizationUsers, laid: rosterPayLaid)
        // 1.189.0 `organizationPayPerson`: never the pay of another company.
        let raw = OtherCompanyPay.withoutAccountPay(account, organizationId: orgId)
        let visitorIds = Set(raw.filter { $0.otherCompanyPay != nil }.map { $0.id.lowercased() })
        let key = Self.rosterPaySubjectsKey(raw, organizationId: orgId, viewerId: currentUser?.id)
        let scope = Self.rosterPayScopeKey(organizationId: orgId, viewerId: currentUser?.id)
        // Same people as the last good overlay: lay it over now and stay ready while the refresh runs. Other people:
        // the last good profiles stay over those still present while the new read runs (loading).
        let applied = Self.rosterPayAfterSnapshot(raw, cache: rosterPayProfileCache, key: key, scope: scope)
        rosterPayOverlayLoad = applied.load
        rosterPayFailedIds = applied.failedIds
        visitorPay.failedIds = []
        visitorPay.waitingIds = visitorIds.subtracting(applied.load == .ready ? rosterPayProfileCache?.coveredIds ?? [] : [])
        publishRosterPayRows(applied.users, raw: account)
        publishPayOverlayReadiness()
        rosterPayReadInFlight = true
        Task { @MainActor [weak self] in
            let result = await firebaseBackend.overlayRosterPayIfPrivateResult(raw)
            guard let self, generation == self.privatePayOverlayGeneration else { return }
            self.rosterPayReadInFlight = false
            let merged = Self.rosterPayAfterResult(
                raw, result: result, cache: self.rosterPayProfileCache, key: key, scope: scope
            )
            if let next = merged.cache { self.rosterPayProfileCache = next }
            self.rosterPayFailedIds = merged.failedIds
            // A reused last good server overlay that covers the people is not "from the cache" (review of #240).
            self.rosterPayFromCache = result.fromCache && merged.cache == nil
            self.rosterPayOverlayLoad = Self.rosterPayLoadAfterResult(raw, failedIds: merged.failedIds)
            // Somebody of another company this viewer's plan does not name is "not loaded", never "no rate".
            let unplanned = result.plannedIds.map { visitorIds.subtracting($0) } ?? []
            self.rosterPayProfileCache?.coveredIds.subtract(unplanned)
            self.visitorPay.waitingIds = unplanned
            self.publishRosterPayRows(merged.users, raw: account)
            self.publishPayOverlayReadiness()
            guard result.failed || result.fromCache else { return }
            // Reported, never "no profile": the people affected wait; read again a few times (and on foreground).
            NSLog(
                "PAY_PROFILE_ROSTER_OVERLAY_FAILED org=%@ people=%ld cache=%@ attempt=%ld",
                orgId, result.failedUserIds.count, result.fromCache ? "yes" : "no", attempt
            )
            guard attempt < 3 else { return }
            try? await Task.sleep(nanoseconds: Self.payOverlayRetryDelayNanoseconds)
            guard generation == self.privatePayOverlayGeneration else { return }
            self.schedulePrivatePayOverlay(attempt: attempt + 1)
        }
    }

    /// Whose pay is read follows the signed-in person's level and toggles (`payProfileReadPlan`). In a company that is not
    /// their own those can answer after the people list (`OtherCompanyPay.reader`): the people's pay is then read again, and
    /// is loading until it answers. In their own company their row on the people list brings the change (`organizationUsers`).
    private func readRosterPayAgainAtNewLevel() {
        guard let now = currentUser, let firebaseBackend, firebaseBackend.deviceSessionProfile?.id == now.id,
              OtherCompanyPay.readsAgain(
                  last: rosterPayReadAs, next: firebaseBackend.payReader, profile: now,
                  organizationId: firebaseBackend.currentOrganization?.firestoreDocumentId
              ) else { return }
        rosterPayProfileCache = nil
        schedulePrivatePayOverlay()
    }

    /// RULEBOOK 1.189.0 §8 `payKeptInCompanyProfile`, while `privatePay` is off: the people whose own company is another one
    /// lose that company's pay at once and get this company's pay profile when it has been read. Nobody else's row is
    /// touched, and with no such person on the roster nothing is read.
    private func scheduleVisitorPay(attempt: Int) {
        let orgId = firebaseBackend?.currentOrganization?.firestoreDocumentId ?? ""
        let marked = organizationUsers.contains { $0.otherCompanyPay != nil }
        let account = marked ? organizationUsers.map(\.withAccountPay) : organizationUsers
        let visitors = account.filter { OtherCompanyPay.isVisitor($0, organizationId: orgId) }
        guard !SecuritySwitchContext.privatePay, let firebaseBackend, !visitors.isEmpty else {
            rosterPayProfileCache = nil
            visitorPay = VisitorPayReadiness()
            if marked { publishRosterPayRows(account, raw: account) }
            return
        }
        let generation = privatePayOverlayGeneration
        let scope = Self.visitorPayScopeKey(organizationId: orgId, viewerId: currentUser?.id)
        let key = Self.rosterPaySubjectsKey(visitors, organizationId: orgId, viewerId: currentUser?.id)
        if rosterPayProfileCache?.scope != scope { rosterPayProfileCache = nil }
        showVisitorPay(account, visitors: visitors, organizationId: orgId)
        Task { @MainActor [weak self] in
            let read = await firebaseBackend.readVisitorPay(visitors, roster: account, organizationId: orgId)
            guard let self, generation == self.privatePayOverlayGeneration else { return }
            self.rosterPayProfileCache = OtherCompanyPay.cache(
                after: read, held: self.rosterPayProfileCache, visitors: visitors, key: key, scope: scope
            )
            self.showVisitorPay(account, visitors: visitors, organizationId: orgId)
            self.publishPayOverlayReadiness()
            guard !read.failedIds.isEmpty || !read.unreachedIds.isEmpty else { return }
            NSLog("PAY_PROFILE_VISITOR_READ_FAILED org=%@ people=%ld attempt=%ld", orgId, read.failedIds.count + read.unreachedIds.count, attempt)
            guard attempt < 3 else { return }
            try? await Task.sleep(nanoseconds: Self.payOverlayRetryDelayNanoseconds)
            guard generation == self.privatePayOverlayGeneration else { return }
            self.schedulePrivatePayOverlay(attempt: attempt + 1)
        }
    }

    /// The rows with what this company pays each visitor, as far as it was read.
    private func showVisitorPay(_ account: [AppUser], visitors: [AppUser], organizationId: String) {
        let ids = Set(visitors.map { $0.id.lowercased() })
        let failed = ids.intersection(rosterPayProfileCache?.failedIds ?? [])
        visitorPay.failedIds = failed
        visitorPay.waitingIds = ids.subtracting(rosterPayProfileCache?.coveredIds ?? []).subtracting(failed)
        let stripped = OtherCompanyPay.withoutAccountPay(account, organizationId: organizationId)
        publishRosterPayRows(OtherCompanyPay.layingProfiles(stripped, profiles: rosterPayProfileCache?.profiles ?? [:]), raw: account)
    }

    /// Shows `shown` (the raw rows with pay laid over) and remembers what was laid over.
    private func publishRosterPayRows(_ rows: [AppUser], raw: [AppUser]) {
        let shown = OtherCompanyPay.marked(
            rows, waitingIds: visitorPay.waitingIds, failedIds: visitorPay.failedIds.union(rosterPayFailedIds)
        )
        rosterPayLaid = Self.rosterPayLaidMap(raw: raw, shown: shown)
        guard shown != organizationUsers else { return }
        publishingPrivatePayOverlay = true
        organizationUsers = shown
        publishingPrivatePayOverlay = false
        payOverlayVersion &+= 1
    }

    /// Reads the signed-in person's own pay and the roster's pay profiles again (the reports' Retry).
    func retryPayProfiles() {
        scheduleOwnPayOverlay(force: true)
        schedulePrivatePayOverlay()
    }

    /// The person as the roster holds them now (pay laid over), matched by id without case; `user` when not found. Screens
    /// that keep a person from an earlier build price from this, never from the copy they kept.
    static func livePerson(_ user: AppUser, in users: [AppUser]) -> AppUser {
        let key = user.id.lowercased()
        return users.first { $0.id.lowercased() == key } ?? user
    }

    /// The app came back to the foreground: a failed roster overlay is tried again.
    func retryRosterPayOverlayIfFailed() {
        let stuckLoading = rosterPayOverlayLoad == .loading && !rosterPayReadInFlight
        let failed = SecuritySwitchContext.privatePay
            ? !rosterPayFailedIds.isEmpty || rosterPayFromCache || stuckLoading
            : !visitorPay.failedIds.isEmpty
        guard failed else { return }
        schedulePrivatePayOverlay()
    }

    /// A switch changed: on → lay the pay profiles over; off → read the roster again, so no overlaid value stays.
    private func securitySwitchesChanged() {
        bumpPayOverlayVersion()
        scheduleOwnPayOverlay(force: true)
        if SecuritySwitchContext.privatePay {
            schedulePrivatePayOverlay()
        } else {
            Task { await loadOrganizationUsers(forceRefresh: true) }
        }
    }

    private func rereadUsersAfterLeaveDefaultsArrive(defaultsChanged: Bool) {
        guard firebaseBackend?.currentOrganization != nil else { return }
        if defaultsChanged || currentUser?.annualLeaveDefaultsPending == true {
            Task { await self.loadCurrentUser() }
        }
        if defaultsChanged || organizationUsers.contains(where: { $0.annualLeaveDefaultsPending }) {
            Task { await self.loadOrganizationUsers(forceRefresh: true) }
        }
    }
    
    /// Last-used organisation is `users/{uid}.organizationId`. `isActive == false` means that organisation deactivated them.
    var isDeactivatedForLastUsedOrganization: Bool {
        currentUser?.isActive == false
    }

    var lastUsedOrganizationId: String {
        let fromUser = currentUser?.organizationId.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !fromUser.isEmpty { return fromUser }
        return firebaseBackend?.currentOrganization?.firestoreDocumentId ?? ""
    }

    func setFirebaseBackend(_ firebaseBackend: FirebaseBackend) {
        guard LaunchStartupPolicy.shouldRewireStore(isSameInstance: self.firebaseBackend === firebaseBackend) else { return }
        self.firebaseBackend = firebaseBackend
        firebaseBackend.ownMembershipChanged = { [weak self] in await self?.openCompanyAgain() }
        memberNamesCancellable = firebaseBackend.$currentOrganization
            .map { $0?.firestoreDocumentId ?? "" }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] organizationId in
                Task { @MainActor [weak self] in self?.listenToMemberNames(organizationId: organizationId) }
            }
        lineManagerRecordsCancellable = firebaseBackend.$currentOrganization
            .map { $0?.firestoreDocumentId ?? "" }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] organizationId in
                Task { @MainActor [weak self] in self?.listenToMemberLineManagers(organizationId: organizationId) }
            }
        memberDetailsLive.answered = { [weak self] in self?.memberDetailsAnswered() }
        memberDetailsLive.isOffline = { [weak self] in self?.isOffline ?? false }
        memberDetailsLive.mayRetry = { [weak self] organizationId in
            LiveListenerAttachPolicy.mayRetryAttach(
                listenerOrganizationId: organizationId,
                currentOrganizationId: self?.firebaseBackend?.currentOrganization?.firestoreDocumentId,
                isAuthenticated: self?.firebaseBackend?.isAuthenticated ?? false
            )
        }
        memberDetailsCancellable = firebaseBackend.$currentOrganization
            .map { $0?.firestoreDocumentId ?? "" }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] organizationId in
                Task { @MainActor [weak self] in self?.listenToMemberDetails(organizationId: organizationId) }
            }
        companyListCancellable = firebaseBackend.$organizationMembersSnapshot
            .compactMap { $0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] list in
                Task { @MainActor [weak self] in self?.companyListDidChange(organizationId: list.organizationId, members: list.members) }
            }
        organizationCancellable = firebaseBackend.$currentOrganization
            .map { $0?.firestoreDocumentId ?? "" }
            .removeDuplicates()
            .filter { !$0.isEmpty }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.organizationDidLoadForPay() }
            }
    }

    /// Who is on a company's list, at which level, and who made the company.
    struct CompanyList: Equatable {
        var organizationId: String
        var members: [String: String]
        var creatorUserId: String

        /// Whether the list of people has to be read again after `previous`: somebody joined or left, or the level changed of
        /// somebody whose account is not this company's. Their level is on this list (`organizationLevelFor`) and the live
        /// query on people never returns them. Everybody else is on that query.
        func needsRoster(after previous: CompanyList, roster: [AppUser]) -> Bool {
            guard previous.organizationId == organizationId else { return false }
            guard previous.creatorUserId == creatorUserId else { return true }
            let changed = Set(previous.members.keys).union(members.keys).filter { previous.members[$0] != members[$0] }
            return changed.contains { id in
                guard let person = roster.first(where: { $0.id.caseInsensitiveCompare(id) == .orderedSame }) else { return true }
                return !organizationIdsMatch(person.accountOrganizationId, organizationId)
            }
        }
    }

    /// Each time the company's own document arrives. The first one only starts the comparison: the list of people read the
    /// company's list itself.
    private func companyListDidChange(organizationId: String, members: [String: String]) {
        let next = CompanyList(
            organizationId: organizationId, members: members, creatorUserId: firebaseBackend?.currentOrganization?.creatorUserId ?? ""
        )
        let previous = companyListSeen
        companyListSeen = next
        guard let previous, next.needsRoster(after: previous, roster: unfoldedOrganizationUsers) else { return }
        readRosterAgain(organizationId: organizationId)
    }

    /// Hears the memberships here the list was just read from (web `watchMembershipHere`), so a status, level or switch
    /// changed elsewhere shows without a reload. Only people whose own company is another one have one here, and only
    /// admins may read them: for everybody else nothing is heard.
    private func followMembershipsHere(_ read: [String: [String: Any]], organizationId: String) {
        let followed = Set(membershipsRead.keys)
        membershipsRead = read.mapValues(Self.membershipContent)
        guard membershipListeners.isEmpty || followed != Set(read.keys) else { return }
        membershipListeners.forEach { $0.remove() }
        membershipListeners = read.keys.compactMap { userId in
            firebaseBackend?.observeMembershipHere(userId: userId, organizationId: organizationId) { [weak self] data in
                guard let self, self.organizationUsersListenerOrganizationId == organizationId,
                      let read = self.membershipsRead[userId], Self.membershipContent(data) != read else { return }
                self.membershipsRead[userId] = Self.membershipContent(data)
                self.readRosterAgain(organizationId: organizationId)
            }
        }
    }

    /// A membership as it is compared: when it was written says nothing about the person.
    static func membershipContent(_ data: [String: Any]) -> NSDictionary {
        data.filter { $0.key != "updatedAt" } as NSDictionary
    }

    /// Reads the list of people again from the server: once a second at most, over a read that is still running.
    private func readRosterAgain(organizationId: String) {
        companyListReload?.cancel()
        companyListReload = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled, let self,
                  organizationIdsMatch(self.firebaseBackend?.currentOrganization?.firestoreDocumentId, organizationId) else { return }
            self.companyListReload = nil // a next change starts its own read, and never stops this one half way
            self.invalidateInFlightRosterLoads()
            await self.loadOrganizationUsers(forceRefresh: true)
        }
    }

    /// RULEBOOK 1.88.0 §8, §11: ONE snapshot listener on `organizations/{orgId}/memberLineManagers` for the open
    /// organisation (every active member may read it), removed on a company switch or sign-out (no company open).
    /// Each record is laid over the roster (`OrgLineManagerOverlay`, `parseMemberLineManagerDocuments`). A listener
    /// error is logged, marks the records stale and attaches again after `LiveListenerAttachPolicy.retryDelay` while
    /// the same company is open; a permission refusal that persists (rules before 1.88.0) drops the records (visiting
    /// members then have no line manager here, as the rules read it).
    private func listenToMemberLineManagers(organizationId: String) {
        let org = organizationId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard org.lowercased() != lineManagerRecordsOrg.lowercased() || lineManagerRecordsListener == nil else { return }
        lineManagerRecordsListener?.remove()
        lineManagerRecordsListener = nil
        if org.lowercased() != lineManagerRecordsOrg.lowercased() {
            lineManagerRecordsOrg = org
            lineManagerRecordsFailures = 0
            lineManagerRecordsStale = false
            applyLineManagerRecords([:])
        }
        guard !org.isEmpty else { return }
        let generation = UUID()
        lineManagerRecordsGeneration = generation
        lineManagerRecordsListener = Firestore.firestore()
            .collection("organizations").document(org).collection(CanonicalBusinessEngine.memberLineManagersCollection)
            .addSnapshotListener { [weak self] snapshot, error in
                if let error {
                    NSLog("LIVE_LISTENER_FAILED key=memberLineManagers org=%@ error=%@", org, error.localizedDescription)
                    let permissionDenied = LiveListenerAttachPolicy.isPermissionDenied(error)
                    Task { @MainActor [weak self] in
                        self?.memberLineManagersListenerFailed(organizationId: org, generation: generation, permissionDenied: permissionDenied)
                    }
                    return
                }
                guard let snapshot else { return }
                let docs = snapshot.documents.map { (id: $0.documentID, data: $0.data()) }
                Task { @MainActor [weak self] in
                    guard let self, self.lineManagerRecordsGeneration == generation,
                          self.lineManagerRecordsOrg.lowercased() == org.lowercased() else { return }
                    self.lineManagerRecordsFailures = 0
                    self.lineManagerRecordsStale = false
                    self.applyLineManagerRecords(CanonicalBusinessEngine.parseMemberLineManagerDocuments(docs))
                }
            }
    }

    /// A failed `memberLineManagers` listener drops its registration and is attached again after
    /// `LiveListenerAttachPolicy.retryDelay` while the same company is open and someone is signed in.
    private func memberLineManagersListenerFailed(organizationId org: String, generation: UUID, permissionDenied: Bool) {
        guard lineManagerRecordsGeneration == generation, lineManagerRecordsOrg.lowercased() == org.lowercased() else { return }
        lineManagerRecordsListener?.remove()
        lineManagerRecordsListener = nil
        lineManagerRecordsStale = true
        lineManagerRecordsFailures += 1
        guard let delay = LiveListenerAttachPolicy.retryDelay(afterFailures: lineManagerRecordsFailures, permissionDenied: permissionDenied) else {
            // No more retries this session (the next company switch, or launch, attaches again).
            if permissionDenied {
                // Rules before 1.88.0 refuse the collection: no records (visitors have no line manager here).
                applyLineManagerRecords([:])
            }
            print("[memberLineManagers] listener stopped after \(lineManagerRecordsFailures) failures")
            return
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, self.lineManagerRecordsGeneration == generation,
                  self.lineManagerRecordsListener == nil,
                  LiveListenerAttachPolicy.mayRetryAttach(
                      listenerOrganizationId: org,
                      currentOrganizationId: self.firebaseBackend?.currentOrganization?.firestoreDocumentId,
                      isAuthenticated: self.firebaseBackend?.isAuthenticated ?? false
                  ) else { return }
            self.listenToMemberLineManagers(organizationId: org)
        }
    }

    private func applyLineManagerRecords(_ records: [String: [String: Any]]) {
        lineManagerRecords = records
        if let laid = OrgLineManagerOverlay.apply(organizationUsers, organizationId: lineManagerRecordsOrg, records: records) {
            organizationUsers = laid
        }
    }

    /// RULEBOOK 1.88.0: after this phone saved a visiting member's line manager here, use it straight away (the
    /// listener confirms it).
    func noteOrgLineManagerSaved(userId: String, record: [String: Any]) {
        var next = lineManagerRecords
        next[userId.lowercased()] = record
        applyLineManagerRecords(next)
    }

    /// RULEBOOK 1.195.0 §11: one listener on `organizations/{orgId}/memberDetails` for the open organisation (every
    /// member may read it). What it held goes with a company switch and with the sign-out (no company open).
    private func listenToMemberDetails(organizationId: String) {
        memberDetailsLive.listen(organizationId: organizationId, userId: Auth.auth().currentUser?.uid ?? "")
    }

    /// The company the details are laid over the people for; empty before one is open.
    private var openOrganizationIdForDetails: String { firebaseBackend?.currentOrganization?.firestoreDocumentId ?? "" }

    /// The signed-in person with the open company's details; nil when nothing changes. Their own company is the one their
    /// account names (`ownHomeOrganizationId`): their profile here can be the open company's membership.
    private func withDetailsHere(_ user: AppUser) -> AppUser? {
        let open = openOrganizationIdForDetails
        let laid = OtherCompanyDetails.lay(
            user, organizationId: open.isEmpty ? user.organizationId : open,
            home: firebaseBackend?.sharedUserOrganizationId ?? user.storedOrganizationId
        )
        return laid == user ? nil : laid
    }

    /// The open company's records changed: laid over the people and the signed-in person again. The reminder about
    /// timesheets waits for the person's own record.
    private func memberDetailsAnswered() {
        let open = openOrganizationIdForDetails
        if let laid = OtherCompanyDetails.lay(organizationUserDocuments, organizationId: open) { organizationUserDocuments = laid }
        if let laid = OtherCompanyDetails.lay(organizationUsers, organizationId: open) { organizationUsers = laid }
        guard let user = currentUser, let laid = withDetailsHere(user) else { return }
        currentUser = laid
        if ownDetailsRead == .loaded {
            Task { await self.notificationService?.refreshTimesheetSubmissionReminders() }
        }
    }

    /// RULEBOOK 1.81.0 §11: listens to `organizations/{orgId}/memberNames` for the open organisation and lays the
    /// entries over the roster and the signed-in user. A refused or failed read keeps the names shown and is asked again
    /// (`memberNamesListenerFailed`).
    private func listenToMemberNames(organizationId: String) {
        let org = organizationId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard org != memberNamesOrganizationId || memberNamesListener == nil else { return }
        memberNamesListener?.remove()
        memberNamesListener = nil
        if org != memberNamesOrganizationId {
            memberNamesOrganizationId = org
            memberNamesFailures = 0
            applyMemberNames([:])
        }
        guard !org.isEmpty else { return }
        let generation = UUID()
        memberNamesGeneration = generation
        memberNamesListener = Firestore.firestore()
            .collection("organizations").document(org).collection(CanonicalBusinessEngine.memberNamesCollection)
            .addSnapshotListener { [weak self] snapshot, error in
                if let error {
                    NSLog("LIVE_LISTENER_FAILED key=memberNames org=%@ error=%@", org, error.localizedDescription)
                    let permissionDenied = LiveListenerAttachPolicy.isPermissionDenied(error)
                    Task { @MainActor [weak self] in
                        self?.memberNamesListenerFailed(organizationId: org, generation: generation, permissionDenied: permissionDenied)
                    }
                    return
                }
                guard let snapshot else { return }
                let docs = snapshot.documents.map { (id: $0.documentID, data: $0.data()) }
                let serverRead = !snapshot.metadata.isFromCache
                Task { @MainActor [weak self] in
                    guard let self, self.memberNamesOrganizationId == org, self.memberNamesGeneration == generation else { return }
                    if serverRead { self.memberNamesFailures = 0 }
                    let names = CanonicalBusinessEngine.parseMemberNames(docs)
                    self.applyMemberNames(names)
                    self.seedOwnMemberName(organizationId: org, names: names, serverRead: serverRead)
                }
            }
    }

    /// A failed `memberNames` listener is attached again after `LiveListenerAttachPolicy.retryDelay`, as the line manager
    /// records' one is, while the same company is open and someone is signed in.
    private func memberNamesListenerFailed(organizationId org: String, generation: UUID, permissionDenied: Bool) {
        guard memberNamesGeneration == generation, memberNamesOrganizationId == org else { return }
        memberNamesListener?.remove()
        memberNamesListener = nil
        memberNamesFailures += 1
        // Nil: no more this time; a launch, a return to the front or a company switch asks again.
        guard let delay = LiveListenerAttachPolicy.retryDelay(afterFailures: memberNamesFailures, permissionDenied: permissionDenied) else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, self.memberNamesGeneration == generation, self.memberNamesListener == nil,
                  LiveListenerAttachPolicy.mayRetryAttach(
                      listenerOrganizationId: org,
                      currentOrganizationId: self.firebaseBackend?.currentOrganization?.firestoreDocumentId,
                      isAuthenticated: self.firebaseBackend?.isAuthenticated ?? false
                  ) else { return }
            self.listenToMemberNames(organizationId: org)
        }
    }

    /// `orgId/uid` pairs already tried this session (one attempt each).
    private var seededMemberNames: Set<String> = []

    /// RULEBOOK 1.82.0 §1, §11 (`memberNameEntryMissing`): the signed-in person has no entry in the open organisation
    /// yet — create it once, with the name this organisation shows them today (the users document's name), so a name
    /// edit in another of their companies never changes it here. Create-only in a transaction (never over an entry);
    /// the rules let a member write their own entry. A refusal or a lost race changes nothing.
    private func seedOwnMemberName(organizationId: String, names: [String: [String: String]], serverRead: Bool) {
        guard let user = currentUser, firebaseBackend?.currentOrganization?.firestoreDocumentId == organizationId else { return }
        let pair = "\(organizationId)/\(user.id)".lowercased()
        guard !seededMemberNames.contains(pair) else { return }
        guard CanonicalBusinessEngine.memberNameEntryMissing(userId: user.id, aliases: user.formerUserIds + user.sameEmailUserIds, names: names, serverRead: serverRead) else { return }
        let account = MemberNameOverlay.accountName(user)
        guard let name = CanonicalBusinessEngine.memberNameJoinEntry([account]),
              var fields = CanonicalBusinessEngine.memberNameWriteFields(firstName: name.firstName, surname: name.surname, writerUserId: user.id)
        else { return }
        seededMemberNames.insert(pair)
        fields["updatedAt"] = FieldValue.serverTimestamp()
        let entry = fields
        let db = Firestore.firestore()
        let ref = db.collection("organizations").document(organizationId)
            .collection(CanonicalBusinessEngine.memberNamesCollection).document(user.id)
        db.runTransaction({ transaction, errorPointer -> Any? in
            do {
                if try transaction.getDocument(ref).exists { return nil }
            } catch {
                errorPointer?.pointee = error as NSError
                return nil
            }
            transaction.setData(entry, forDocument: ref)
            return nil
        }) { _, error in
            if let error { print("[memberNames] own entry not created: \((error as NSError).code)") }
        }
    }

    private func applyMemberNames(_ names: [String: [String: String]]) {
        memberNames = names
        firebaseBackend?.memberNameEntryIds = Set(names.keys)
        if let named = MemberNameOverlay.apply(organizationUsers, names: names) { organizationUsers = named }
        if let user = currentUser, let named = MemberNameOverlay.apply([user], names: names)?.first { currentUser = named }
    }

    /// The open organisation's own name entry for this person, if any (lower-case users id).
    func hasOrganizationName(for userId: String) -> Bool {
        memberNames[userId.lowercased()] != nil
    }

    /// RULEBOOK 1.81.0 §11 (`memberNameEditTarget`): whether a name edit of `user` in the open organisation is this
    /// company's own name for them (`organization`) rather than their users document's (`account`).
    func nameEditIsOrganizations(_ user: AppUser) -> Bool {
        CanonicalBusinessEngine.memberNameEditTarget(
            organizationId: firebaseBackend?.currentOrganization?.firestoreDocumentId,
            homeOrganizationId: user.storedOrganizationId ?? (user.id == Auth.auth().currentUser?.uid ? firebaseBackend?.sharedUserOrganizationId : nil)
        ) == "organization"
    }

    /// The local copy after a saved name edit (review of #287): for this company's own name the users document's
    /// name stays under it (`orgNameOverlay`, the account name is the one before the edit), so it never takes the
    /// company's name and never survives an organisation switch; for the users document the plain new name.
    static func withSavedName(_ user: AppUser, firstName: String, surname: String, organizationName: Bool) -> AppUser {
        var copy = user
        if organizationName {
            let account = MemberNameOverlay.accountName(user)
            copy.firstName = firstName
            copy.surname = surname
            copy.orgNameOverlay = OrgNameOverlay(firstName: firstName, surname: surname, accountFirstName: account.firstName, accountSurname: account.surname)
        } else {
            copy.firstName = firstName
            copy.surname = surname
            copy.orgNameOverlay = nil
        }
        return copy
    }

    /// Whether the signed-in person may write this person's name here (`canWriteMemberName`; the rules hold the same).
    /// RULEBOOK 1.82.0 §11: every name edit writes this company's own entry, so the check applies in the home company
    /// too — the person themself, an admin, or a manager who manages operatives for an operative (never another
    /// manager).
    func canEditName(of user: AppUser) -> Bool {
        // Owner correction 24 Nov: an Operatives manager of this organisation, for any operative member of it.
        let managesOperative = displayUser.map {
            CanonicalBusinessEngine.memberNameWriterManagesOperative(writer: $0.permissionSubject, subject: user.permissionSubject)
        } ?? false
        return CanonicalBusinessEngine.canWriteMemberName(
            writerUserId: Auth.auth().currentUser?.uid,
            subjectUserId: user.id,
            writerIsAdmin: hasAdminAccess(),
            writerManagesOperative: managesOperative
        )
    }

    /// Saves the open company's own name for a person and nothing else: `memberNames/{uid}` (`memberNameWriteFields`). For
    /// an Operatives manager whose own company is another one (`canEditNameAndQualifications`), whom the rules refuse the
    /// person's account. False with `errorMessage` set when it was not saved.
    func saveNameHere(of user: AppUser, firstName: String, surname: String) async -> Bool {
        errorMessage = nil
        guard let firebaseBackend, let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId else {
            errorMessage = "Organization not loaded. Please wait a moment and try again."
            return false
        }
        let previous = rosterRow(for: user.id) ?? user
        let entry: [String: Any]
        do {
            // With no company of their own named, the plan is this company's entry only, never the account's name.
            let plan = try firebaseBackend.nameEditPlan(
                subjectUserId: previous.id, firstName: firstName, surname: surname, previous: previous, homeOrganizationId: nil
            )
            guard let fields = plan.entryFields else { return true }
            try await firebaseBackend.commitNameEntry(plan)
            entry = fields
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
        guard memberNamesOrganizationId == organizationId,
              firebaseBackend.currentOrganization?.firestoreDocumentId == organizationId else { return true }
        // Shown at once; the listener on the company's names brings the same.
        var names = memberNames
        names[previous.id.lowercased()] = [
            "userId": previous.id,
            "firstName": (entry["firstName"] as? String) ?? "",
            "surname": (entry["surname"] as? String) ?? "",
        ]
        applyMemberNames(names)
        return true
    }

    /// The open organisation is known: the own read and a roster overlay left loading with no organisation start now.
    private func organizationDidLoadForPay() {
        scheduleOwnPayOverlay()
        if SecuritySwitchContext.privatePay ? rosterPayOverlayLoad == .loading && !rosterPayReadInFlight : !organizationUsers.isEmpty {
            schedulePrivatePayOverlay()
        }
    }
    
    func setSmartCache(_ smartCache: SmartCacheService) {
        self.smartCache = smartCache
        self.isOffline = !smartCache.isOnline
        // Back online: pay profiles that failed or came only from this phone's copy are read again (review of #240).
        onlineCancellable = smartCache.$isOnline
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] online in
                Task { @MainActor [weak self] in
                    self?.isOffline = !online
                    if !online { self?.memberDetailsLive.wentOffline() }
                    guard online else { return }
                    self?.retryOwnPayOverlayIfFailed()
                    self?.retryRosterPayOverlayIfFailed()
                }
            }
    }

    /// Writes `users/{uid}.lastSeenAt` (merge). Call from app foreground; throttled to ~2 minutes.
    func recordCurrentUserLastSeenIfDue() async {
        retryOwnPayOverlayIfFailed()
        retryRosterPayOverlayIfFailed()
        guard let firebaseBackend = firebaseBackend else { return }
        guard let uid = firebaseBackend.currentUser?.uid, !uid.isEmpty else { return }
        let now = Date()
        if let t = lastSeenAtWriteTime, now.timeIntervalSince(t) < LastSeenHeartbeat.minGapSeconds { return }
        lastSeenAtWriteTime = now
        do {
            try await firebaseBackend.updateUserLastSeenAt(userId: uid)
            if var cu = currentUser, cu.id == uid {
                cu.lastSeenAt = now
                currentUser = cu
            }
            // The roster is not republished here (review of #284): a whole-roster publish re-runs every roster
            // consumer (pay overlay read, job access). The live users listener brings the stored value, and the
            // warnings rescan gate (`WarningsRosterFingerprint`) ignores `lastSeenAt`.
        } catch {
            print("🔥🔥🔥 DEBUG: lastSeenAt heartbeat failed: \(error.localizedDescription)")
        }
    }

    /// "Last active" for a person: the newest `lastSeenAt` across every users document of that person in this
    /// organisation (`personIdSet` over the unfolded roster — an old invite id or a second same-email document may
    /// hold the newer heartbeat, e.g. the person signs in on web under one and on iPhone under another).
    func newestLastSeenAt(for user: AppUser) -> Date? {
        let documents = unfoldedOrganizationUsers
        let ids = CanonicalBusinessEngine.personIdSet(person: RulebookPeople.person(user), roster: unfoldedRosterRows)
            ?? ([user.id] + user.formerUserIds + user.sameEmailUserIds)
        return Self.newestLastSeenAt(personIds: ids, documents: documents, fallback: user.lastSeenAt)
    }

    /// Pure part of `newestLastSeenAt(for:)`: ids compared without case (RULEBOOK §1).
    nonisolated static func newestLastSeenAt(personIds: [String], documents: [AppUser], fallback: Date?) -> Date? {
        let wanted = Set(personIds.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        var newest = fallback
        for document in documents where wanted.contains(document.id.lowercased()) {
            guard let seen = document.lastSeenAt else { continue }
            if newest.map({ seen > $0 }) ?? true { newest = seen }
        }
        return newest
    }

    /// The `operatives` roster row for this app user, so qualifications can attach (`OperativeProfileLinkPolicy`).
    /// The person's own row is the rulebook's (`qualificationRowPlan`, 1.184.0): by their email, their
    /// logins or (1.199.0) an email this company gave them, never by name and never a colleague's on a shared email. A missing row is created only by staff (never from an
    /// operative-level account) and only once the `operatives` list has come from the server — a cache copy without the
    /// row proves nothing and created duplicates with random ids. The create is confirmed by the server before the row is used (`OperativeStore.addOperative`).
    /// Nil when nothing may be created or the create failed; `operativeProfileLinkError` then says why.
    func ensureOperativeProfileForAppUser(_ user: AppUser, operativeStore: OperativeStore) async -> Operative? {
        operativeProfileLinkError = nil
        let rows = operativeStore.allOperatives
        let decision = OperativeProfileLinkPolicy.decide(
            subject: user,
            actorLevel: currentUser?.permissionLevel,
            operatives: rows,
            users: unfoldedOrganizationUsers,
            emailClaims: RulebookRosterSnapshot.emailClaimsHere(firebaseBackend?.currentOrganization?.firestoreDocumentId),
            listConfirmedByServer: operativeStore.operativesConfirmedByServer
        )
        switch decision {
        case .existing(let id):
            return rows.first { $0.id == id }
        case .refuseListNotLoaded, .refuseNotStaff, .refuseCannotMatch:
            operativeProfileLinkError = OperativeProfileLinkPolicy.message(for: decision)
            return nil
        case .create:
            break
        }
        let first = user.firstName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (String(user.email.split(separator: "@").first ?? "User"))
            : user.firstName.trimmingCharacters(in: .whitespacesAndNewlines)
        let last = user.surname.trimmingCharacters(in: .whitespacesAndNewlines)
        let op = Operative(
            firstName: first,
            lastName: last,
            email: user.email.trimmingCharacters(in: .whitespacesAndNewlines),
            phone: user.mobileNumber,
            startDate: OrganizationRulebookContext.calendar.startOfDay(for: Date()),
            // Pay fields of `operatives/{id}` are written only by someone who may change this person's pay (§8).
            // Never the rate of another company (`accountForNewEntry`, 1.179.0).
            dayRate: canChangePay(of: user) && !ownCompanyIsAnother(user) ? user.dayRate : nil,
            tradeTypePreset: user.tradeTypePreset,
            tradeTypeCustom: user.tradeTypeCustom
        )
        guard await operativeStore.addOperative(op) else {
            operativeProfileLinkError = operativeStore.errorMessage ?? OperativeProfileLinkPolicy.cannotMatchMessage
            return nil
        }
        return operativeStore.allOperatives.first(where: { $0.id == op.id }) ?? op
    }

    /// Why the last `ensureOperativeProfileForAppUser` returned nil (shown by the screen that asked).
    @Published var operativeProfileLinkError: String?
    
    /// Effective user for UI and permission helpers (respects role testing).
    /// RULEBOOK §8: built from `currentUserWithPay` (the signed-in person's own pay profile laid over while `privatePay`
    /// is on; the users document as stored while it is off), so every screen reading the person's own employment type
    /// or rates through `displayUser` keeps working after the strip.
    var displayUser: AppUser? {
        guard let base = currentUserWithPay else { return nil }
        guard let preset = roleTestingPreset else { return base }
        return Self.applyRoleTesting(preset, to: base)
    }

    /// Firebase Auth session exists but the org `AppUser` isn’t in memory yet. Home shouldn’t hide admin/manager tiles during this window.
    var isHomeProfileLoading: Bool {
        Auth.auth().currentUser != nil && currentUser == nil
    }
    
    /// Whether the signed-in account may open role testing (not available in real operative-only login).
    var canConfigureRoleTesting: Bool {
        guard let u = currentUser else { return false }
        if u.permissions.operativeMode { return false }
        return u.isSuperAdmin || u.permissions.adminAccess || u.permissions.manager
    }
    
    private static func applyRoleTesting(_ preset: RoleTestingPreset, to user: AppUser) -> AppUser {
        var u = user
        switch preset {
        case .superAdmin:
            u.isSuperAdmin = true
            u.permissions = UserPermissions(
                adminAccess: true,
                manager: true,
                operatives: true,
                skills: false,
                qualifications: true,
                materials: true,
                projects: true,
                smallWorks: true,
                operativeMode: false,
                siteAudit: true
            )
            u.role = .admin
        case .admin:
            u.isSuperAdmin = false
            u.permissions = UserPermissions(
                adminAccess: true,
                manager: true,
                operatives: true,
                skills: false,
                qualifications: true,
                materials: true,
                projects: true,
                smallWorks: true,
                operativeMode: false,
                siteAudit: true
            )
            u.role = .admin
        case .manager:
            u.isSuperAdmin = false
            u.permissions = UserPermissions(
                adminAccess: false,
                manager: true,
                operatives: true,
                skills: false,
                qualifications: true,
                materials: true,
                projects: true,
                smallWorks: true,
                operativeMode: false,
                siteAudit: true
            )
            u.role = .manager
        case .operative:
            u.isSuperAdmin = false
            u.permissions = UserPermissions(
                adminAccess: false,
                manager: false,
                operatives: false,
                skills: false,
                qualifications: false,
                materials: false,
                projects: true,
                smallWorks: true,
                operativeMode: true,
                siteAudit: true
            )
            u.role = .operative
        }
        return u
    }
    
    /// Mass-assignment audit 17 Nov: a confirmed-missing `users/{uid}` is re-created (as the Super Admin) only for the
    /// organisation's creator.
    /// The rulebook decides (`isOrganizationSuperAdmin`, review of #263): with no profile there is no stored flag, so
    /// only the creator matches. A blank uid, a blank creator, or no answer from the script never matches.
    nonisolated static func mayRecreateOwnProfileAsSuperAdmin(uid: String, organizationId: String, organizationCreatorUserId: String?) -> Bool {
        let creator = (organizationCreatorUserId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let me = uid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !creator.isEmpty, !me.isEmpty else { return false }
        return CanonicalBusinessEngine.isOrganizationSuperAdmin(
            viewerId: me,
            viewerIsSuperAdmin: false,
            viewerOrganizationId: nil,
            organizationId: organizationId,
            creatorUserId: creator
        ) == true
    }

    /// Shown when the signed-in person's profile is missing from the open organisation and they are not its creator.
    static let missingOwnProfileMessage =
        "Your profile was not found in this organisation. Ask an admin to add you again."

    // MARK: - User Management
    
    func loadCurrentUser() async {
        guard let firebaseBackend = firebaseBackend else {
            print("🔥🔥🔥 DEBUG: loadCurrentUser skipped — FirebaseBackend not wired yet")
            return
        }
        
        isLoading = true
        errorMessage = nil
        
        do {
            if let firebaseUser = Auth.auth().currentUser {
                // A live snapshot that lands while this one-off read runs is newer: the read must not replace it.
                let generationAtStart = currentUserSnapshotGeneration
                // Load user data from Firestore
                var userData = try await firebaseBackend.getUserData(userId: firebaseUser.uid)

                // Org load runs in parallel from the auth listener; first profile fetch can win the race and see no org.
                if userData == nil, firebaseBackend.currentOrganization == nil {
                    print("🔥🔥🔥 DEBUG: Profile/org race — loading organization before user document")
                    await firebaseBackend.loadUserOrganizationWithRecovery(userId: firebaseUser.uid)
                    userData = try await firebaseBackend.getUserData(userId: firebaseUser.uid)
                }
                
                // If user doesn't exist or isn't a super admin, check if they created the organization
                if userData == nil, let organization = firebaseBackend.currentOrganization {
                    // A cache miss is not proof the account is gone. Writing a new profile over `users/{uid}`
                    // used to replace the real document. Only create when the server confirms it is missing.
                    let probe = await firebaseBackend.probeOrganizationUser(
                        userId: firebaseUser.uid,
                        organizationId: organization.firestoreDocumentId
                    )
                    switch probe {
                    case .present(let existing):
                        userData = existing
                    case .unconfirmed, .permissionDenied:
                        print("🔥🔥🔥 DEBUG: Not creating a user document — the server did not confirm users/\(firebaseUser.uid) is missing")
                    case .confirmedMissing where Self.mayRecreateOwnProfileAsSuperAdmin(
                        uid: firebaseUser.uid,
                        organizationId: organization.firestoreDocumentId,
                        organizationCreatorUserId: organization.creatorUserId
                    ):
                        // Mass-assignment audit 17 Nov: only the organisation's creator re-creates their own missing
                        // profile, and only as its Super Admin (RULEBOOK §16: a self-created profile is super admin
                        // only for the creator). Anyone else never writes their own privileged profile.
                        let superAdminPermissions = UserPermissions(
                            adminAccess: true,
                            operatives: true,
                            skills: false,
                            qualifications: true,
                            materials: true,
                            projects: true,
                            smallWorks: true
                        )
                        userData = AppUser(
                            id: firebaseUser.uid,
                            email: firebaseUser.email ?? "",
                            organizationId: organization.firestoreDocumentId,
                            role: .admin,
                            createdAt: Date(),
                            firstName: "",
                            surname: "",
                            isActive: true,
                            passwordSet: true,
                            permissions: superAdminPermissions,
                            isSuperAdmin: true, // Organization creator = super admin
                            policyAccepted: false,
                            policyAcceptedAt: nil
                        )
                        try await firebaseBackend.saveUser(userData!)
                    case .confirmedMissing:
                        // Not the creator: no profile is written from this device (the security rules would refuse a
                        // privileged self-create, and a plain one would hide the real problem). An admin re-adds them.
                        print("🔥🔥🔥 DEBUG: Not creating users/\(firebaseUser.uid) — only the organisation's creator re-creates their own profile")
                        errorMessage = Self.missingOwnProfileMessage
                    }
                }

                if let loaded = userData {
                    if generationAtStart == currentUserSnapshotGeneration { accountProfile = loaded }
                    // Paint with the profile already read. The phone-session overlay must not hold Home blank.
                    // RULEBOOK 1.130.0 §14: in another company than their own never with their own company's rights.
                    let first = await firebaseBackend.profileToDrawFirst(loaded)
                    if let next = Self.oneOffReadProfile(
                        current: self.currentUser,
                        loaded: first,
                        generationAtStart: generationAtStart,
                        generationNow: currentUserSnapshotGeneration
                    ) {
                        self.currentUser = next
                    }
                    userData = await firebaseBackend.applyDeviceSessionIfNeeded(to: loaded)
                }
                if let resolved = userData {
                    if let next = Self.oneOffReadProfile(
                        current: self.currentUser,
                        loaded: resolved,
                        generationAtStart: generationAtStart,
                        generationNow: currentUserSnapshotGeneration
                    ) {
                        self.currentUser = next
                    }
                } else {
                    self.currentUser = nil
                }
                startCurrentUserListener(userId: firebaseUser.uid)

                if userData?.isActive == false {
                    isLoading = false
                    return
                }

                // Load org roster in the background so a slow / stuck org query cannot block the main shell.
                Task { await self.loadOrganizationUsers() }
            }
        } catch {
            errorMessage = "Failed to load user data: \(error.localizedDescription)"
            print("🔥🔥🔥 DEBUG: Error loading current user: \(error)")
        }

        if currentUser == nil, let firebaseUser = Auth.auth().currentUser,
           let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId,
           !organizationId.isEmpty {
            currentUser = provisionalSessionUser(
                firebaseUser: firebaseUser,
                organizationId: organizationId
            )
            print("🔥🔥🔥 DEBUG: Using provisional session profile so the main shell can render")
        }
        
        isLoading = false
    }

    /// Leaves the launch splash if the profile read has not returned. Uses the organisation already stored on this phone.
    func unblockLaunchProfileIfNeeded() {
        guard currentUser == nil, let firebaseUser = Auth.auth().currentUser else { return }
        let organizationId = firebaseBackend?.currentOrganization?.firestoreDocumentId
            ?? firebaseBackend?.cachedOrganizationDocumentId()
            ?? ""
        currentUser = provisionalSessionUser(firebaseUser: firebaseUser, organizationId: organizationId)
        print("🔥🔥🔥 DEBUG: Launch profile opened locally org=\(organizationId.isEmpty ? "none yet" : organizationId)")
    }

    /// Minimal profile when Firestore is slow or unreachable — keeps `isHomeProfileLoading` false enough to show UI.
    private func provisionalSessionUser(firebaseUser: FirebaseAuth.User, organizationId: String) -> AppUser {
        let email = firebaseUser.email ?? ""
        let namePart = email.components(separatedBy: "@").first ?? ""
        var placeholder = AppUser(
            id: firebaseUser.uid,
            email: email,
            organizationId: organizationId,
            role: .manager,
            firstName: namePart.capitalized,
            surname: "",
            passwordSet: true,
            permissions: UserPermissions(
                adminAccess: true,
                manager: true,
                operatives: true,
                skills: false,
                qualifications: true,
                materials: true,
                projects: true,
                smallWorks: true,
                operativeMode: false,
                siteAudit: true,
                wholesalersOrderHistory: true
            ),
            policyAccepted: true
        )
        // Not read from `users/{uid}`: the legal gate waits for the real document (`AppUser.legalGateState`).
        placeholder.isProvisional = true
        return placeholder
    }
    
    /// Puts the last roster saved on this phone on screen before a network load.
    /// An organisation switch must not sit on an empty list, and it must not keep the previous organisation's people.
    func showCachedRoster(for organizationId: String) {
        let orgId = normalizedOrganizationId(organizationId)
        guard !orgId.isEmpty else { return }
        let cached = RosterRetention.users(for: orgId)
        if organizationUsersListenerOrganizationId != orgId {
            // The previous organisation's live roster must not keep writing into this one.
            stopOrganizationUsersListener()
        }
        organizationUsers = cached
        organizationUserEmailClaims = nil
        organizationUsersLoadOrganizationId = orgId
        let managers = cached.filter(\.appearsOnManagersList).count
        let operatives = cached.filter(\.appearsOnOperativesList).count
        print("🔥🔥🔥 DEBUG: ROSTER_RESTORED org=\(orgId) count=\(cached.count) managers=\(managers) operatives=\(operatives)")
    }

    /// One-off roster load (members, email claims and staff links included), then the live listener on the
    /// organisation's users query keeps it current. `forceRefresh` skips the short repeat-load cooldown.
    func loadOrganizationUsers(forceRefresh: Bool = false) async {
        guard let firebaseBackend = firebaseBackend,
              let currentUser = currentUser else {
            print("🔥🔥🔥 DEBUG: Cannot load users - missing firebaseBackend or currentUser")
            return
        }
        // The open organisation is `FirebaseBackend.currentOrganization` (AGENTS rule 2). `currentUser.organizationId`
        // is only a fallback: before the phone-session overlay lands it is `users/{uid}.organizationId`, the company
        // the person last opened, and loading that roster showed another company's people here.
        let requestedOrganizationId = Self.rosterOrganizationId(
            openOrganizationId: firebaseBackend.currentOrganization?.firestoreDocumentId,
            profileOrganizationId: currentUser.organizationId
        )
        guard !requestedOrganizationId.isEmpty else {
            print("🔥🔥🔥 DEBUG: ROSTER_LOAD skipped — no organisation id, leaving the current list in place")
            return
        }
        let sameOrgInFlight = organizationUsersLoadInProgress && organizationUsersLoadOrganizationId == requestedOrganizationId
        if sameOrgInFlight {
            return
        }
        let now = Date()
        // A one-person roster, or a roster with nobody on Managers or Operatives, is the failure mode.
        // Do not treat that as a fresh success and ignore the next load for 3 seconds.
        let cachedCount = RosterRetention.users(for: requestedOrganizationId).count
        let listedStaff = organizationUsers.filter { $0.appearsOnManagersList || $0.appearsOnOperativesList }.count
        let rosterLooksComplete = organizationUsers.count > 1
            && listedStaff > 0
            && cachedCount <= organizationUsers.count
        if !forceRefresh,
           rosterLooksComplete,
           organizationUsersLoadOrganizationId == requestedOrganizationId,
           let last = lastOrganizationUsersLoadAt,
           now.timeIntervalSince(last) < 3 {
            return
        }
        organizationUsersLoadGeneration += 1
        let generation = organizationUsersLoadGeneration
        organizationUsersLoadOrganizationId = requestedOrganizationId
        organizationUsersLoadInProgress = true
        defer {
            if organizationUsersLoadGeneration == generation {
                organizationUsersLoadInProgress = false
                lastOrganizationUsersLoadAt = Date()
                organizationUsersFinishedLoadOrganizationId = requestedOrganizationId
            }
        }

        if organizationUsers.isEmpty {
            let cached = RosterRetention.users(for: requestedOrganizationId)
            if !cached.isEmpty {
                organizationUsers = cached
                print("🔥🔥🔥 DEBUG: ROSTER_RESTORED before fetch count=\(cached.count)")
            }
        }
        
        print("🔥🔥🔥 DEBUG: loadOrganizationUsers called for organizationId: \(requestedOrganizationId)")
        
        // The signed-in account and the creator are never deleted in-app (`canDeleteUser`): lift any burial an older
        // build left after one denied read, or they stay off this phone's roster for good.
        let signedInUserId = Auth.auth().currentUser?.uid ?? currentUser.id
        RosterRetention.untombstone(
            [signedInUserId, firebaseBackend.currentOrganization?.creatorUserId ?? ""],
            organizationId: requestedOrganizationId
        )

        do {
            let roster = try await firebaseBackend.getOrganizationUsers(
                organizationId: requestedOrganizationId,
                signedInUserId: signedInUserId
            )
            // Rows the rulebook could not read (no role, no permissions) never replace rows it did read.
            let users = Self.rosterKeepingReadRows(roster.users, onScreen: organizationUsers)
            guard generation == organizationUsersLoadGeneration else {
                print("🔥🔥🔥 DEBUG: Ignoring organisation user roster for \(requestedOrganizationId) — a newer organisation load replaced it")
                return
            }
            let stillSameOrg = normalizedOrganizationId(self.currentUser?.organizationId ?? "") == requestedOrganizationId
                || normalizedOrganizationId(firebaseBackend.currentOrganization?.firestoreDocumentId ?? "") == requestedOrganizationId
            guard stillSameOrg else {
                print("🔥🔥🔥 DEBUG: Ignoring organisation user roster for \(requestedOrganizationId) — the signed-in organisation changed")
                return
            }
            print("🔥🔥🔥 DEBUG: Loaded \(users.count) users from Firebase")
            for user in users {
                print("🔥🔥🔥 DEBUG: - \(user.email) (\(user.firstName) \(user.surname)) - Active: \(user.isActive), PasswordSet: \(user.passwordSet)")
            }

            // `users/{uid}` is the only source of pay and line manager (RULEBOOK §1, §8). The
            // `operativeProfiles` mirror and on-device copies are never laid over it.
            let anchored = roster.anchoredUserIds
                .union([signedInUserId, firebaseBackend.currentOrganization?.creatorUserId ?? ""].filter { !$0.isEmpty })
            let healed = await healRosterKeepingKnownPeople(
                incoming: users,
                organizationId: requestedOrganizationId,
                anchoredIds: anchored,
                staff: roster.staff
            )
            // Healing probes absent people for up to 8 seconds. A save made meanwhile (a role change) ends this
            // load: its server copy is older than what the save wrote, so it is never published.
            guard generation == organizationUsersLoadGeneration else {
                print("🔥🔥🔥 DEBUG: Ignoring organisation user roster for \(requestedOrganizationId) — a save or a newer load replaced it while healing")
                return
            }
            guard let listed = GhostRulebook.listed(healed, claimedEmails: roster.claimedEmails) else {
                print("🔥🔥🔥 DEBUG: ROSTER_LIST script did not return a list — keeping the roster already on screen")
                ReaderDiagnostics.shared.record(
                    collection: "users",
                    rowCount: healed.count,
                    parsedCount: 0,
                    keptCount: organizationUsers.count,
                    source: "roster load (listedRosterUsers did not answer)"
                )
                return
            }
            // People documents arrived but none could be read or listed: keep the roster on screen (and the saved
            // copy), never publish and save an empty one.
            if LiveSnapshotMerge.refusesUnreadSnapshot(
                collection: "users",
                rowCount: roster.users.count,
                parsedCount: listed.filter { !$0.parsedWithoutRulebook }.count,
                existingCount: organizationUsers.count,
                fromCache: false
            ) {
                return
            }
            organizationUserEmailClaims = roster.claimedEmails
            RulebookRosterSnapshot.holdEmailClaims(roster.staff.emailClaims, organizationId: requestedOrganizationId)
            organizationUserIdAliases = roster.userIdAliases
            organizationUserDocuments = roster.documents
            organizationUserDocumentsOrganizationId = requestedOrganizationId
            publishRoster(listed, organizationId: requestedOrganizationId)
            startOrganizationUsersListener(organizationId: requestedOrganizationId)
            followMembershipsHere(roster.memberships, organizationId: requestedOrganizationId)
        } catch {
            errorMessage = "Failed to load organization users: \(error.localizedDescription)"
            print("🔥🔥🔥 DEBUG: Error loading organization users: \(error)")
            if organizationUsers.isEmpty {
                let cached = RosterRetention.users(for: requestedOrganizationId)
                if !cached.isEmpty {
                    organizationUsers = cached
                    print("🔥🔥🔥 DEBUG: ROSTER_KEPT cached count=\(cached.count) after fetch error")
                }
            } else {
                print("🔥🔥🔥 DEBUG: ROSTER_KEPT on-screen count=\(organizationUsers.count) after fetch error")
            }
        }
    }

    /// Whether the roster and the Operatives list must be fetched again from the server (not the copy saved on this
    /// phone): the signed-in account's level changed (`rosterListKind`, the rulebook's `permissionLevelOf`) or its ID
    /// token now carries new claims (RULEBOOK 1.32.4 §16, `.authClaimsDidRefresh`). A demoted admin kept the roster and
    /// catalogue rows read while they were an admin, so names on the Scheduling grid could no longer be resolved.
    nonisolated static func rosterNeedsFreshLoad(
        levelBefore: RulebookRosterListKind?,
        levelAfter: RulebookRosterListKind?,
        claimsRefreshed: Bool
    ) -> Bool {
        if claimsRefreshed { return true }
        guard let levelBefore, let levelAfter else { return false }
        return levelBefore != levelAfter
    }

    /// The fetched roster with every row `parseUserDocument` could not read replaced by the row already on screen
    /// for that id (when there is one). Nothing is decided about the person here.
    static func rosterKeepingReadRows(_ fetched: [AppUser], onScreen: [AppUser]) -> [AppUser] {
        guard fetched.contains(where: \.parsedWithoutRulebook) else { return fetched }
        var known: [String: AppUser] = [:]
        for user in onScreen where !user.parsedWithoutRulebook && known[user.id] == nil { known[user.id] = user }
        let kept = fetched.map { user in user.parsedWithoutRulebook ? (known[user.id] ?? user) : user }
        NSLog(
            "ROSTER_UNREAD_ROWS unread=%d of %d — kept %d rows already on screen",
            fetched.filter(\.parsedWithoutRulebook).count,
            fetched.count,
            zip(fetched, kept).filter { $0.0.parsedWithoutRulebook && !$0.1.parsedWithoutRulebook }.count
        )
        return kept
    }

    /// The organisation whose roster to load: the open one, else the profile's. Not a business rule — which
    /// company is open is `chooseSessionOrganization`, already applied to `currentOrganization`.
    static func rosterOrganizationId(openOrganizationId: String?, profileOrganizationId: String) -> String {
        let open = normalizedOrganizationId(openOrganizationId ?? "")
        if !open.isEmpty { return open }
        return normalizedOrganizationId(profileOrganizationId)
    }

    /// One live-listener snapshot laid over the roster on screen, before the `rosterPeople` fold.
    /// Changed rows replace or join by id; a row the snapshot does not mention — including one that left the
    /// `organizationId` query (`removedIds`) — stays. Someone found through the members map, a membership, the
    /// creator or a staff link has a `users` document naming another company, so this query never returns them;
    /// only the full load decides who leaves (RULEBOOK §1).
    static func liveRosterMerge(
        onScreen: [AppUser],
        changed: [AppUser],
        isTombstoned: (String) -> Bool
    ) -> [AppUser] {
        var byId: [String: AppUser] = [:]
        var order: [String] = []
        for user in onScreen where byId[user.id] == nil {
            byId[user.id] = user
            order.append(user.id)
        }
        for incoming in changed where !isTombstoned(incoming.id) {
            var user = incoming
            if user.parsedWithoutRulebook, let existing = byId[user.id], !existing.parsedWithoutRulebook {
                NSLog("ROSTER_ROW_KEPT id=%@ — parseUserDocument did not answer for the live copy", user.id)
                continue
            }
            if let existing = byId[user.id] {
                user.sameEmailUserIds = existing.sameEmailUserIds
            } else {
                order.append(user.id)
            }
            byId[user.id] = user
        }
        return order.compactMap { byId[$0] }
    }

    /// Sorts and publishes a `listedRosterUsers` result and saves it on this phone.
    private func publishRoster(_ listed: [AppUser], organizationId: String) {
        let sortedUsers = listed.sorted { user1, user2 in
            if user1.isSuperAdmin != user2.isSuperAdmin {
                return user1.isSuperAdmin
            }
            return user1.email < user2.email
        }
        let published = sortedUsers.filter(\.isStoredUserDocument)
        organizationUsers = published
        // Empty is stored only when this load ended with nobody. People the server could not
        // confirm as gone stay in `published`, so a short fetch cannot wipe the saved roster.
        // Save the list with its same-email ids put back, so a cold start still matches bookings.
        // The raw rows (review of #240): pay this store laid over from pay profiles is never saved on the phone.
        RosterRetention.save(
            Self.rosterRawRows(organizationUsers, laid: rosterPayLaid),
            organizationId: organizationId,
            allowEmpty: published.isEmpty
        )
        let admins = published.filter(\.appearsOnAdminsList).count
        let managers = published.filter(\.appearsOnManagersList).count
        let operatives = published.filter(\.appearsOnOperativesList).count
        print("🔥🔥🔥 DEBUG: ROSTER_PUBLISHED count=\(published.count) admins=\(admins) managers=\(managers) operatives=\(operatives)")
    }

    /// Every `users` document read for `organizationId`'s roster (`organizationUserDocuments`); empty until a roster load
    /// of that organisation has finished.
    func rosterDocuments(organizationId: String) -> [AppUser] {
        organizationIdsMatch(organizationUserDocumentsOrganizationId, organizationId) ? organizationUserDocuments : []
    }

    /// RULEBOOK 1.38.0 §27 (data check): the users document ids this device holds for the roster query
    /// (`users` where `organizationId` = the open organisation), before the `rosterPeople` fold and any rulebook
    /// filter: `organizationUserDocuments` whose stored organisation is the open one. Nil until a roster load of the
    /// open organisation has finished or while no live roster listener is attached.
    func dataParityHeldUserIds(organizationId: String) -> [String]? {
        let orgId = normalizedOrganizationId(organizationId)
        guard !orgId.isEmpty,
              organizationUsersListenerOrganizationId == orgId,
              normalizedOrganizationId(organizationUserDocumentsOrganizationId ?? "") == orgId else { return nil }
        return organizationUserDocuments
            .filter { normalizedOrganizationId($0.organizationId) == orgId }
            .map(\.id)
    }

    /// RULEBOOK 1.38.0 §27 self-heal: attaches the live roster listener again and reloads the roster from the server.
    func reattachOrganizationUsersForDataCheck(organizationId: String) async {
        let orgId = normalizedOrganizationId(organizationId)
        guard !orgId.isEmpty else { return }
        stopOrganizationUsersListener()
        organizationUsersListenerFailedOrganizationId = nil
        startOrganizationUsersListener(organizationId: orgId)
        await loadOrganizationUsers(forceRefresh: true)
    }

    private func stopOrganizationUsersListener() {
        organizationUsersListener?.remove()
        organizationUsersListener = nil
        organizationUsersListenerOrganizationId = nil
        membershipListeners.forEach { $0.remove() }
        membershipListeners = []
    }

    /// Attaches the live roster listener for `organizationId` (replacing one for another organisation).
    /// If it cannot start or fails, the one-off load stays the source for that organisation.
    private func startOrganizationUsersListener(organizationId: String) {
        guard let firebaseBackend else { return }
        let orgId = normalizedOrganizationId(organizationId)
        guard !orgId.isEmpty else { return }
        if organizationUsersListener != nil, organizationUsersListenerOrganizationId == orgId { return }
        if organizationUsersListenerFailedOrganizationId == orgId { return }
        stopOrganizationUsersListener()
        organizationUsersListenerOrganizationId = orgId
        organizationUsersListener = firebaseBackend.observeOrganizationUsers(
            organizationId: orgId,
            onChange: { [weak self] changed, removedIds in
                self?.applyLiveRosterChange(changed: changed, removedIds: removedIds, organizationId: orgId)
            },
            onError: { [weak self] error in
                guard let self, self.organizationUsersListenerOrganizationId == orgId else { return }
                print("🔥🔥🔥 DEBUG: ROSTER_LISTENER failed org=\(orgId): \(error.localizedDescription) — using one-off loads")
                self.stopOrganizationUsersListener()
                self.organizationUsersListenerFailedOrganizationId = orgId
                // RULEBOOK §1: a cached roster never stands alone for the session (owner report 13 Nov). Before, one
                // failure stopped the roster listener until the app was relaunched.
                self.scheduleRosterListenerRetry(
                    organizationId: orgId,
                    permissionDenied: LiveListenerAttachPolicy.isPermissionDenied(error)
                )
            }
        )
        if organizationUsersListener != nil {
            LiveListenerClock.shared.markAttached(key: "users", organizationId: orgId)
        }
        if organizationUsersListener == nil {
            organizationUsersListenerOrganizationId = nil
            organizationUsersListenerFailedOrganizationId = orgId
        }
    }

    /// One more roster listener failure: after `LiveListenerAttachPolicy.retryDelay` the roster is read again from the
    /// server (which attaches the listener). When that read did not attach it either — the load failed or the
    /// listener was refused again — the failure is counted and the next, longer delay scheduled, until the policy
    /// stops (then the next launch, foreground return or organisation switch starts afresh).
    private func scheduleRosterListenerRetry(organizationId orgId: String, permissionDenied: Bool) {
        let failures = LiveListenerClock.shared.markFailed(key: "users", organizationId: orgId)
        guard let delay = LiveListenerAttachPolicy.retryDelay(afterFailures: failures, permissionDenied: permissionDenied) else {
            return
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self,
                  normalizedOrganizationId(self.firebaseBackend?.currentOrganization?.firestoreDocumentId ?? "") == orgId,
                  !self.organizationUsersListenerAttached(organizationId: orgId) else { return }
            self.organizationUsersListenerFailedOrganizationId = nil
            await self.loadOrganizationUsers(forceRefresh: true)
            // A listener that fails again reports through its own `onError`, which schedules the next retry.
            guard !self.organizationUsersListenerAttached(organizationId: orgId),
                  self.organizationUsersListenerFailedOrganizationId != orgId else { return }
            // The load itself failed (it never reached the listener): count it and wait longer.
            self.scheduleRosterListenerRetry(organizationId: orgId, permissionDenied: false)
        }
    }

    /// True while the live roster listener is attached for `organizationId`.
    func organizationUsersListenerAttached(organizationId: String) -> Bool {
        organizationUsersListener != nil
            && organizationUsersListenerOrganizationId == normalizedOrganizationId(organizationId)
    }

    /// RULEBOOK §1: the roster of the open organisation is live, never a cached copy alone. Called on every launch,
    /// foreground return and organisation switch (`PlannerStoreWiring.startOrgLiveListeners`): when no roster listener
    /// is attached for the open organisation, the roster is read again from the server, which attaches it. A failure
    /// left by an earlier attempt is cleared, so the retry starts afresh.
    func ensureOrganizationUsersLive() {
        if let open = firebaseBackend?.currentOrganization?.firestoreDocumentId, !open.isEmpty {
            // The company's names for people and its line managers of visiting members; nothing happens while they listen.
            listenToMemberNames(organizationId: open)
            listenToMemberLineManagers(organizationId: open)
            listenToMemberDetails(organizationId: open)
        }
        let orgId = normalizedOrganizationId(firebaseBackend?.currentOrganization?.firestoreDocumentId ?? "")
        guard !orgId.isEmpty, !organizationUsersListenerAttached(organizationId: orgId) else { return }
        if organizationUsersListenerFailedOrganizationId == orgId { organizationUsersListenerFailedOrganizationId = nil }
        guard !organizationUsersLoadInProgress else { return }
        Task { await self.loadOrganizationUsers(forceRefresh: true) }
    }

    /// A snapshot from the live roster query, fed through the same pipeline as a load
    /// (`rosterPeople` fold, then `listedRosterUsers`). Ignored after an organisation switch.
    private func applyLiveRosterChange(changed: [AppUser], removedIds: [String], organizationId: String) {
        guard organizationUsersListenerOrganizationId == organizationId else { return }
        let stillSameOrg = normalizedOrganizationId(currentUser?.organizationId ?? "") == organizationId
            || normalizedOrganizationId(firebaseBackend?.currentOrganization?.firestoreDocumentId ?? "") == organizationId
        guard stillSameOrg, organizationUsersLoadOrganizationId == organizationId else { return }
        if !removedIds.isEmpty {
            // Leaving the query is not proof someone left the company (they may have opened another
            // organisation last). The full load confirms who is still a member.
            Task { await self.loadOrganizationUsers(forceRefresh: true) }
        }
        guard !changed.isEmpty else { return }
        if organizationUserDocumentsOrganizationId == organizationId {
            organizationUserDocuments = Self.liveRosterMerge(
                onScreen: organizationUserDocuments,
                changed: changed,
                isTombstoned: { RosterRetention.isTombstoned($0, organizationId: organizationId) }
            )
        }
        let merged = Self.liveRosterMerge(
            onScreen: organizationUsers,
            changed: changed,
            isTombstoned: { RosterRetention.isTombstoned($0, organizationId: organizationId) }
        )
        let folded = collapseRosterByEmail(merged)
        guard let listed = GhostRulebook.listed(folded, claimedEmails: organizationUserEmailClaims) else {
            print("🔥🔥🔥 DEBUG: ROSTER_LISTENER script did not return a list — keeping the roster on screen")
            return
        }
        if LiveSnapshotMerge.refusesUnreadSnapshot(
            collection: "users (live)",
            rowCount: folded.count,
            parsedCount: listed.count,
            existingCount: organizationUsers.count,
            fromCache: false
        ) {
            return
        }
        publishRoster(listed, organizationId: organizationId)
    }

    #if DEBUG
    /// Unit tests: the alias map a roster load would set.
    func applyRosterAliasesForTesting(_ aliases: [String: String]) {
        organizationUserIdAliases = aliases
        restampSameEmailAliasesIfNeeded()
    }
    #endif

    /// Puts every folded same-email id back on the person it was folded into. Several paths replace
    /// people in `organizationUsers` (cache restore, healing, profile edits); none may lose these ids,
    /// or bookings under them stop counting for that person on Daily Overview, warnings, the weekly
    /// report, and timesheets (`bookingIdsForAccount` / `resolveBookingPerson` read them as `aliasIds`).
    private func restampSameEmailAliasesIfNeeded() {
        guard !organizationUserIdAliases.isEmpty else { return }
        var foldedByKept: [String: Set<String>] = [:]
        for (folded, kept) in organizationUserIdAliases {
            foldedByKept[kept, default: []].insert(folded)
        }
        var changed = false
        var users = organizationUsers
        for index in users.indices {
            guard let folded = foldedByKept[users[index].id] else { continue }
            let merged = Set(users[index].sameEmailUserIds).union(folded).subtracting([users[index].id])
            if merged != Set(users[index].sameEmailUserIds) {
                users[index].sameEmailUserIds = merged.sorted()
                changed = true
            }
        }
        if changed { organizationUsers = users }
    }

    /// A short Firestore query must not delete managers or operatives who were already on the list.
    /// Someone leaves when their user document is confirmed gone, an admin deletes them, or that
    /// document's read is permission-denied. A timeout is not a reason to drop them.
    /// `anchoredIds` (members map, creator, signed-in account) leave only when their document is confirmed gone.
    private func healRosterKeepingKnownPeople(
        incoming: [AppUser],
        organizationId: String,
        anchoredIds: Set<String> = [],
        staff: CompanyStaffHere
    ) async -> [AppUser] {
        guard let firebaseBackend else { return incoming }
        var byId: [String: AppUser] = [:]
        for user in RosterRetention.users(for: organizationId) where user.isStoredUserDocument && !RosterRetention.isTombstoned(user.id, organizationId: organizationId) {
            byId[user.id] = user
        }
        let inMemoryMatchesOrg = !organizationUsers.isEmpty
            && organizationUsersLoadOrganizationId == normalizedOrganizationId(organizationId)
        if inMemoryMatchesOrg {
            for user in organizationUsers where user.isStoredUserDocument && !RosterRetention.isTombstoned(user.id, organizationId: organizationId) {
                byId[user.id] = user
            }
        }
        let incomingIds = Set(incoming.map(\.id))
        for user in incoming where user.isStoredUserDocument && !RosterRetention.isTombstoned(user.id, organizationId: organizationId) {
            var stored = user
            if let rev = identityRevision,
               rev.userIds.contains(user.id),
               Date().timeIntervalSince(rev.savedAt) < 30,
               stored.firstName == rev.previousFirst,
               stored.surname == rev.previousSurname {
                stored.firstName = rev.firstName
                stored.surname = rev.surname
                stored.email = rev.email
                // Of somebody whose own company is another one that number is not their account's (1.195.0).
                if !OtherCompanyPay.isVisitor(user, organizationId: organizationId) { stored.mobileNumber = rev.mobile }
            }
            byId[user.id] = stored
        }
        let missingIds = byId.keys.filter { id in
            !incomingIds.contains(id) && !id.hasPrefix("directory:")
        }
        let started = Date()
        for id in missingIds {
            if Date().timeIntervalSince(started) > 8 {
                print("🔥🔥🔥 DEBUG: ROSTER_KEPT remaining people — stopped confirming absences after 8s")
                break
            }
            let probe = await firebaseBackend.probeOrganizationUser(userId: id, organizationId: organizationId)
            let read: LaunchStartupPolicy.RosterUserDocumentRead
            switch probe {
            case .present:
                read = .present
            case .confirmedMissing:
                read = .confirmedMissing
            case .permissionDenied:
                read = .permissionDenied
            case .unconfirmed:
                read = .unconfirmed
            }
            switch LaunchStartupPolicy.rosterAbsenceDecision(read, anchored: anchoredIds.contains(id)) {
            case .keep:
                if case .present(let user) = probe {
                    byId[id] = await firebaseBackend.asOpenCompanyHasThem(user, organizationId: organizationId, staff: staff)
                } else {
                    print("🔥🔥🔥 DEBUG: ROSTER_KEPT \(byId[id]?.email ?? id) — this fetch missed them and their document was not confirmed gone")
                }
            case .drop:
                byId.removeValue(forKey: id)
                if read == .permissionDenied {
                    // Off this list only. A denied read is never a tombstone: a burial outlived the read and kept the
                    // person (the super admin included) off this phone's roster on every later load, under any account.
                    print("🔥🔥🔥 DEBUG: ROSTER_DROPPED \(id) — user document read was denied")
                } else {
                    print("🔥🔥🔥 DEBUG: ROSTER_CONFIRMED_GONE \(id)")
                }
            }
        }
        return collapseRosterByEmail(Array(byId.values))
    }

    /// Two `users` documents can share an email. The Managers list must show that person once.
    /// Same rule as the roster load: `rosterPeople` through `FirebaseBackend.foldRosterBySameEmail`.
    private func collapseRosterByEmail(_ users: [AppUser]) -> [AppUser] {
        let folded = FirebaseBackend.foldRosterBySameEmail(users)
        for (alias, kept) in folded.aliases where organizationUserIdAliases[alias] != kept {
            organizationUserIdAliases[alias] = kept
        }
        return folded.users
    }
    
    /// The roster row for `userId` under any of the person's ids: the row with that id (ignoring case), else the row
    /// the `rosterPeople` fold kept for it (`sameEmailUserIds`, `formerUserIds`, `userIdAliases`). Two `users`
    /// documents on one email are one row, and which document the fold keeps can change when a save writes both (a
    /// user type change writes every same-email document): a lookup by the exact id an editor opened then missed the
    /// person ("not in the loaded user list") although the change had landed. Nothing about the person is decided
    /// here; the fold is the rulebook's.
    static func rosterIndex(for userId: String, in users: [AppUser], aliases: [String: String]) -> Int? {
        let wanted = userId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wanted.isEmpty else { return nil }
        func same(_ a: String, _ b: String) -> Bool { a.caseInsensitiveCompare(b) == .orderedSame }
        if let exact = users.firstIndex(where: { $0.id == wanted }) { return exact }
        if let index = users.firstIndex(where: { same($0.id, wanted) }) { return index }
        if let index = users.firstIndex(where: { user in
            user.sameEmailUserIds.contains { same($0, wanted) } || user.formerUserIds.contains { same($0, wanted) }
        }) {
            return index
        }
        if let kept = aliases.first(where: { same($0.key, wanted) })?.value,
           let index = users.firstIndex(where: { same($0.id, kept) }) {
            return index
        }
        return nil
    }

    /// `rosterIndex(for:in:aliases:)` over the roster on screen.
    func rosterIndex(for userId: String) -> Int? {
        Self.rosterIndex(for: userId, in: organizationUsers, aliases: organizationUserIdAliases)
    }

    /// The roster row for `userId` under any of the person's ids (`rosterIndex(for:)`).
    func rosterRow(for userId: String) -> AppUser? {
        rosterIndex(for: userId).map { organizationUsers[$0] }
    }

    /// RULEBOOK 1.31.0 §11 (platform guardrail 1): every users document of the open organisation, unfolded. Falls
    /// back to the folded roster (with each person's same-email ids as rows of their own) until a full load has read
    /// the documents for this organisation.
    var unfoldedOrganizationUsers: [AppUser] {
        let openOrg = normalizedOrganizationId(firebaseBackend?.currentOrganization?.firestoreDocumentId ?? "")
        if !organizationUserDocuments.isEmpty, organizationUserDocumentsOrganizationId == openOrg {
            var rows = organizationUserDocuments
            // A person on screen the document read did not return (anchored, healed) stays in.
            let known = Set(rows.map { $0.id.lowercased() })
            rows += organizationUsers.filter { !known.contains($0.id.lowercased()) }
            return rows
        }
        return organizationUsers
    }

    /// RULEBOOK §6 / §11 (platform guardrail 1): the people a labour booking's person id is resolved against for its
    /// name (`rosterNameForLabourBooking`, `resolveBookingPerson`). `organizationUsers` is the people-list roster:
    /// it has been through `listedRosterUsers` (an invite placeholder whose email claim is gone, a named document
    /// with no email that is not a ghost and never signed up) and healing / tombstones, so a booking stored under one
    /// of those documents read "Unknown person" on iOS. Web Daily Overview names bookings from its whole roster
    /// (`useOrgUserStore.users`: the `rosterPeople` fold, folded ids only through `userIdAliases`, no
    /// `listedRosterUsers` filter). This is the listed roster, then every other users document of the open
    /// organisation that the email fold did not fold into a listed person. For naming only: people lists, warnings,
    /// pickers and notifications keep `organizationUsers`.
    ///
    /// Until the first full roster load of the open organisation (cold start, the documents are not saved on the
    /// phone), this is `organizationUsers` alone.
    var bookingNameUsers: [AppUser] {
        Self.bookingNameRoster(
            listed: organizationUsers,
            documents: organizationUserDocuments,
            documentsOrganizationId: organizationUserDocumentsOrganizationId,
            openOrganizationId: firebaseBackend?.currentOrganization?.firestoreDocumentId,
            aliases: organizationUserIdAliases
        )
    }

    /// `bookingNameUsers` as a pure function (tests). `listed` in order, then each document that is not already there
    /// (id without case) and is not one of a listed person's other ids: its id is on no listed row's
    /// `sameEmailUserIds` or `formerUserIds` and is no key of `aliases` (the fold's `userIdAliases`). Leftover
    /// documents of nobody listed are kept. `documents` are used only when they were read for the open organisation.
    static func bookingNameRoster(
        listed: [AppUser],
        documents: [AppUser],
        documentsOrganizationId: String?,
        openOrganizationId: String?,
        aliases: [String: String]
    ) -> [AppUser] {
        let documentsOrg = normalizedOrganizationId(documentsOrganizationId ?? "")
        guard !documentsOrg.isEmpty, documentsOrg == normalizedOrganizationId(openOrganizationId ?? "") else { return listed }
        var skip = Set(listed.map { $0.id.lowercased() })
        // A listed person's own other ids: a same-email document, or a former invite placeholder that survived
        // (possibly on another email). `resolveBookingPerson` matches an exact id before former ids, so such a
        // document would otherwise take that person's bookings (split rows, the placeholder's stale rate).
        for row in listed {
            skip.formUnion(row.sameEmailUserIds.map { $0.lowercased() })
            skip.formUnion(row.formerUserIds.map { $0.lowercased() })
        }
        skip.formUnion(aliases.keys.map { $0.lowercased() })
        var rows = listed
        for document in documents where !skip.contains(document.id.lowercased()) {
            skip.insert(document.id.lowercased())
            rows.append(document)
        }
        return rows
    }

    /// The roster read of the open organisation has finished (read or failed), so `unfoldedOrganizationUsers` is all this
    /// phone will have until the next load.
    var rosterDocumentsLoadedForOpenOrganization: Bool {
        guard let open = firebaseBackend?.currentOrganization?.firestoreDocumentId else { return false }
        return organizationIdsMatch(organizationUsersFinishedLoadOrganizationId, open)
    }

    #if DEBUG
    /// Unit tests: the unfolded documents a roster load of `organizationId` would set.
    func applyRosterDocumentsForTesting(_ documents: [AppUser], organizationId: String) {
        organizationUserDocuments = documents
        organizationUserDocumentsOrganizationId = organizationId
    }
    #endif

    /// `RulebookPeople.roster` over the unfolded documents, with `organizationId` as each document stores it.
    var unfoldedRosterRows: [[String: Any]] {
        unfoldedOrganizationUsers.map { Self.unfoldedRosterRow($0) }
    }

    static func unfoldedRosterRow(_ user: AppUser) -> [String: Any] {
        var row = RulebookPeople.person(user)
        row["organizationId"] = user.storedOrganizationId ?? user.organizationId
        row["firstName"] = user.firstName
        row["surname"] = user.surname
        return row
    }

    /// Call when the user signs out so deleted/other-org users don't persist in the UI.
    func clearOnSignOut() {
        stopOrganizationUsersListener()
        organizationUsersListenerFailedOrganizationId = nil
        currentUserListener?.remove()
        currentUserListener = nil
        currentUserListenerTarget = nil
        currentUserSnapshotGeneration += 1
        accountProfile = nil
        organizationUsers = []
        organizationUserDocuments = []
        organizationUserDocumentsOrganizationId = nil
        organizationUsersFinishedLoadOrganizationId = nil
        organizationUserEmailClaims = nil
        rosterPayProfileCache = nil
        rosterPayLaid = [:]
        rosterPayFailedIds = []
        rosterPayFromCache = false
        visitorPay = VisitorPayReadiness()
        currentUser = nil
        roleTestingPreset = nil
        errorMessage = nil
    }

    /// The profile a one-off read of `users/{uid}` (`loadCurrentUser`) puts on screen, or nil to keep the one there.
    /// - nil when a live snapshot arrived while the read ran (`currentUserSnapshotGeneration` moved): the listener
    ///   copy is newer and resolves this phone's company itself.
    /// - A cached read over a server copy of the same person (a timed-out read falls back to the cache): the read is
    ///   still applied, because an organisation switch or membership refresh needs the new company's role and
    ///   permissions, but the legal acceptance and its source stay the server copy's, so a stale cache never lifts the
    ///   legal gate.
    static func oneOffReadProfile(current: AppUser?, loaded: AppUser, generationAtStart: Int, generationNow: Int) -> AppUser? {
        guard let current, current.id == loaded.id, !current.isProvisional, !current.parsedWithoutRulebook else {
            return loaded
        }
        if generationNow != generationAtStart { return nil }
        if loaded.readFromLocalCache && !current.readFromLocalCache {
            return loaded.carryingLegalAcceptance(from: current)
        }
        return loaded
    }

    /// The signed-in person's profile after their own roster row changed (Timesheets toggle): the row's fields, but
    /// the legal acceptance stays the one read from `users/{uid}` (a saved roster copy may be older).
    static func currentUserReplacedByRosterRow(_ row: AppUser, current: AppUser) -> AppUser {
        row.carryingLegalAcceptance(from: current)
    }

    /// Puts a profile this phone just changed itself on screen (the legal acceptance). Counts as the newest copy:
    /// a live snapshot or one-off read already in flight does not replace it; the next live snapshot does.
    func applyLocalCurrentUser(_ user: AppUser) {
        currentUserSnapshotGeneration += 1
        accountProfile = accountProfile?.carryingLegalAcceptance(from: user)
        currentUser = user
    }

    private func startCurrentUserListener(userId: String) {
        guard let firebaseBackend else { return }
        let target = "user:\(userId)"
        guard LaunchStartupPolicy.shouldAttachListener(
            activeTarget: currentUserListenerTarget,
            requestedTarget: target
        ) else { return }
        currentUserListener?.remove()
        currentUserListenerTarget = target
        currentUserListener = firebaseBackend.observeCurrentUserDocument(userId: userId) { [weak self] user in
            guard let self, let user else { return }
            // A copy the rulebook could not read has no role or permissions: keep the profile already read.
            if user.parsedWithoutRulebook, let existing = self.currentUser, existing.id == user.id, !existing.parsedWithoutRulebook {
                NSLog("CURRENT_USER_KEPT id=%@ — parseUserDocument did not answer for the live copy", user.id)
                return
            }
            self.currentUserSnapshotGeneration += 1
            self.accountProfile = user
            Task { @MainActor in await self.openCompanyAgain() }
        }
    }

    /// The signed-in person worked out again for the open company from their account as last read: the account, or their
    /// membership of a company that is not their own, changed, or that company is asked again.
    func openCompanyAgain() async {
        guard let account = accountProfile else { return }
        currentUserSnapshotGeneration += 1
        let generation = currentUserSnapshotGeneration
        let resolved = await firebaseBackend?.applyDeviceSessionIfNeeded(to: account) ?? account
        // A newer copy arrived while this one was resolved: it decides the profile.
        guard generation == currentUserSnapshotGeneration else { return }
        currentUser = resolved
    }
    
    // MARK: - Permission Checks
    
    func hasPermission(_ permission: (AppUser) -> Bool) -> Bool {
        // Firestore profile not loaded yet but Auth session exists — keep gates open so admin/manager shells
        // (Manage Users, holiday, etc.) don’t flash “access denied” or empty permission state during startup.
        guard let user = displayUser else {
            return Auth.auth().currentUser != nil
        }
        return permission(user)
    }
    
    // MARK: - Admin, then operative, then manager
    
    // Admin wins over operativeMode. A super admin or admin is not placed on Operatives.
    func hasAdminAccess() -> Bool {
        guard let currentUser = displayUser else { return false }
        return currentUser.isRosterAdmin
    }

    /// RULEBOOK 1.119.0 §35 `navigationPages(user, { profileLoading })` through `CanonicalBusinessEngine`: the main
    /// pages this person gets (tab bar, main menu, Home tiles and the page guards behind them). `displayUser` is passed
    /// as `permissionSubject`, so a role preview gets the preset's pages. The only "who sees which page" rule here.
    func navigationPages() -> [RulebookNavigationPage] {
        CanonicalBusinessEngine.navigationPages(displayUser?.permissionSubject, profileLoading: isHomeProfileLoading)
    }

    /// `navigationPages()` holds `page` (RULEBOOK §35 `canOpenNavigationPage`).
    func canOpenPage(_ page: RulebookNavigationPage) -> Bool {
        navigationPages().contains(page)
    }

    /// The Clients page and its menu row (RULEBOOK §35 `canOpenClients`).
    func canOpenClients() -> Bool {
        CanonicalBusinessEngine.canOpenClients(displayUser?.permissionSubject) ?? !isOperativeMode()
    }

    /// The Job types page and its menu row (RULEBOOK §35 `canOpenJobTypes`).
    func canOpenJobTypes() -> Bool {
        CanonicalBusinessEngine.canOpenJobTypes(displayUser?.permissionSubject) ?? hasAdminAccess()
    }

    /// Annual Leave page (§35: everyone). Holiday stays available when a person has no paid allowance;
    /// `annualLeaveEnabled` is the allowance, not this switch.
    func isAnnualLeaveFeatureEnabled() -> Bool {
        canOpenPage(.annualLeave)
    }

    /// RULEBOOK 1.133.0 §35 (P155): the menu words come from the rulebook (`menuItemLabel`), the same on every
    /// platform. A company's stored `settings.uiLabels.navigationLabels` are no longer read.
    func navigationLabel(_ key: String, fallback: String) -> String {
        Self.normalizedScheduleNavigationLabel(key: key, value: CanonicalBusinessEngine.menuItemLabel(key, fallback: fallback))
    }

    /// Legacy orgs may still store "Schedule" for the shared dashboard key.
    private static func normalizedScheduleNavigationLabel(key: String, value: String) -> String {
        guard key == "dashboard_schedule" else { return value }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower == "schedule" || lower == "my schedule" {
            return "My Schedule"
        }
        if !lower.contains("my") && lower.contains("schedule") {
            return "My Schedule"
        }
        return value
    }
    
    // Simplified permission checks using user.permissions. Operatives get restricted access.
    func canManageUsers() -> Bool {
        if isOperativeMode() { return false }
        return hasAdminAccess() || hasPermission { $0.permissions.adminAccess }
    }
    
    /// RULEBOOK 1.158.0 §35 `canDeleteClient(user)`: admin level; false until the person is known.
    func canDeleteClient() -> Bool {
        CanonicalBusinessEngine.canDeleteClient(displayUser?.permissionSubject)
    }

    /// Operatives page (§35, owner Q1): the Super Admin, else `canManageOperatives`.
    func canViewOperatives() -> Bool {
        canOpenPage(.operatives)
    }
    
    /// Organisation material catalogue (batch upload, CRUD). RULEBOOK 1.33.0 §16 `canManageMaterialCatalogue` (owner
    /// decision 4 Nov): admins and super admins only — managers still search the catalogue and send orders.
    func canManageMaterialCatalogue() -> Bool {
        if isOperativeMode() { return false }
        guard let u = displayUser else { return false }
        return CanonicalBusinessEngine.canManageMaterialCatalogue(Self.staffAccountRole(for: u))
    }

    /// Wholesalers page (§35, owner Q3): the Super Admin, else staff with the Wholesalers toggle in effect.
    func canAccessWholesalers() -> Bool {
        canOpenPage(.wholesalers)
    }

    /// Quote and order history follows the same Wholesalers toggle as the page.
    func canViewWholesalerOrderHistory() -> Bool {
        canAccessWholesalers()
    }

    /// Skills catalogue management has been removed from the product.
    func canManageSkills() -> Bool {
        false
    }

    /// Organisation qualification templates (add / rename / delete).
    /// Every admin can. Managers follow the Qualifications toggle.
    ///
    /// **Permission scope (important):** toggling `permissions.qualifications` only
    /// changes who may open the Organisation Qualifications editor. It must never
    /// delete or rewrite:
    /// - `organizations/{orgId}/qualifications` (org catalogue — shared org data)
    /// - any staff member's assigned qualifications / expiry / certificates on
    ///   their operative profile (including the manager's own My Qualifications)
    /// Templates someone created while they had manage access remain org property.
    func canManageOrganisationQualifications() -> Bool {
        QualificationsAccessPolicy.canManageOrganisationCatalogue(
            user: displayUser,
            isOperativeMode: isOperativeMode(),
            hasAdminAccess: hasAdminAccess()
        )
    }

    /// Opens the Qualifications hub (org templates and/or My Qualifications).
    /// Admins and managers always get at least My Qualifications; operatives use `my_qualifications`.
    /// Losing manage-org access still leaves this true for managers so My Qualifications remains available.
    func canAccessQualificationsHub() -> Bool {
        QualificationsAccessPolicy.canOpenQualificationsHub(
            user: displayUser,
            isOperativeMode: isOperativeMode(),
            hasAdminAccess: hasAdminAccess()
        )
    }
    
    func canManageQualifications() -> Bool {
        canManageOrganisationQualifications()
    }
    
    /// Projects page (§35: everyone; which jobs it lists is §17 / §21).
    func canViewProjects() -> Bool {
        canOpenPage(.projects)
    }

    func organizationAnnualLeaveDefaults() -> OrganizationAnnualLeaveDefaults {
        firebaseBackend?.currentOrganization?.settings.annualLeaveDefaults ?? .default
    }

    func canViewMaterials() -> Bool {
        if isOperativeMode() {
            return displayUser?.effectivePermissions.materials == true
        }
        return true
    }

    func canAccessInvoicing() -> Bool {
        canAccessTimesheetsSurface()
    }

    /// Self-employed users can submit their own timesheets. PAYE users keep access until the open pay run is paid
    /// when that period still includes self-employed days (e.g. after switching from self-employed to PAYE).
    func canAccessMyTimesheets() -> Bool {
        // RULEBOOK §8: never decided on a stripped users document before the person's own pay profile was read.
        guard ownPayReady, let user = displayUser else { return false }
        let settings = firebaseBackend?.currentOrganization?.settings.invoicing ?? .default
        return TimesheetPayrollPolicy.canAccessMyTimesheets(user: user, settings: settings)
    }

    /// Operative timesheets visibility:
    /// - Admin/super-admin accounts (`seesEveryUserTimesheet`) always have User Timesheets, even while the
    ///   roster is loading or the company has no active operative. The roster must not turn an admin's hub
    ///   into the operative one.
    /// - Managers: `userTimesheetSubjects` once the packed script has it (anyone active they line-manage,
    ///   under any of their ids). Before that, the previous check stays: an active operative-mode report.
    /// - While the profile or this organisation's roster is still loading, a manager keeps the screen.
    func canAccessOperativeTimesheets() -> Bool {
        guard let user = displayUser else { return false }
        let role = Self.staffAccountRole(for: user)
        guard CanonicalBusinessEngine.canReviewUserTimesheets(role) == true else {
            return false
        }
        if CanonicalBusinessEngine.seesEveryUserTimesheet(role) == true {
            return true
        }
        if isUserTimesheetRosterLoading {
            return true
        }
        // `userTimesheetSubjects`; closed when the script did not answer (no Swift copy of the rule, AGENTS.md Rule 0).
        guard let ids = UserTimesheetAccessRulebook.subjectUserIds(viewer: user, members: organizationUsers) else {
            return false
        }
        return !ids.isEmpty
    }

    /// The profile, or this organisation's roster, has not arrived yet. Screens wait instead of deciding on an empty list.
    var isUserTimesheetRosterLoading: Bool {
        if isHomeProfileLoading { return true }
        return organizationUsers.isEmpty && organizationUsersLoadInProgress
    }

    /// People on User Timesheets for the signed-in viewer (role testing applies), sorted by name.
    /// `userTimesheetSubjects` decides once the packed script has it; before that, the screen's previous filter.
    func userTimesheetSubjectUsers() -> [AppUser] {
        guard let viewer = displayUser else { return [] }
        // `userTimesheetSubjects`; empty when the script did not answer (no Swift copy of the rule, AGENTS.md Rule 0).
        guard let ids = UserTimesheetAccessRulebook.subjectUserIds(viewer: viewer, members: organizationUsers) else {
            return []
        }
        let wanted = Set(ids)
        let users = organizationUsers.filter { wanted.contains($0.id) }
        // RULEBOOK 1.30.2 `userTimesheetSubjects`: never the viewer (their own sheet is My Timesheets).
        let viewerIds = Set(RulebookPeople.ownerIds(for: viewer, users: organizationUsers).map { $0.lowercased() })
        return users
            .filter { !viewerIds.contains($0.id.lowercased()) }
            .sorted(by: { $0.fullName < $1.fullName })
    }

    /// RULEBOOK 1.31.0 §8 `exportedTimesheetHistorySubjects` (Exported list and its count): the people
    /// `userTimesheetSubjects` lists, the viewer's own sheets and inactive people in scope, sorted by name. Empty when
    /// the script did not answer (never a wider Swift list).
    func exportedTimesheetHistoryUsers(viewer: AppUser) -> [AppUser] {
        guard let ids = UserTimesheetAccessRulebook.exportedHistoryUserIds(viewer: viewer, members: organizationUsers) else {
            return []
        }
        var seen = Set<String>()
        var users: [AppUser] = []
        for id in ids {
            let match = organizationUsers.first { $0.id.caseInsensitiveCompare(id) == .orderedSame }
                ?? (viewer.id.caseInsensitiveCompare(id) == .orderedSame ? viewer : nil)
            guard let user = match, seen.insert(user.id.lowercased()).inserted else { continue }
            users.append(user)
        }
        return users.sorted { $0.fullName < $1.fullName }
    }

    func canAccessTimesheetsSurface() -> Bool {
        canAccessMyTimesheets() || canAccessOperativeTimesheets() || shouldShowTimesheetsDisabledMessage()
    }

    /// User has a timesheet-eligible role but is PAYE with no remaining self-employed days in the open pay run.
    func shouldShowTimesheetsDisabledMessage() -> Bool {
        guard ownPayReady, let user = displayUser else { return false }
        guard user.employmentType(on: Date()) != .selfEmployed else { return false }
        guard !canAccessMyTimesheets() else { return false }
        return isTimesheetEligibleRole(user)
    }

    func isTimesheetEligibleRole(_ user: AppUser) -> Bool {
        user.permissions.operativeMode
            || user.permissions.manager
            || user.permissions.adminAccess
            || user.role == .manager
            || user.role == .admin
    }

    // MARK: - Sensitive profile (UTR and VAT number)

    #if DEBUG
    /// `-uiTesting` stand-in for users/{uid}/private/taxIds. TEST data only; never touches Firestore.
    var uiTestSensitiveProfiles: [String: CanonicalBusinessEngine.CanonicalSensitiveProfile] = [:]
    #endif

    /// `canViewSensitiveProfile` for the signed-in viewer (role testing applies).
    func canViewSensitiveProfile(of subjectUserId: String) -> Bool {
        guard let viewer = displayUser else { return false }
        return CanonicalBusinessEngine.canViewSensitiveProfile(
            viewerRole: Self.staffAccountRole(for: viewer),
            viewerUserId: viewer.id,
            subjectUserId: subjectUserId
        )
    }

    /// Resolved UTR and VAT number, or nil without any read when the viewer may not see them.
    func loadSensitiveProfile(for user: AppUser) async -> CanonicalBusinessEngine.CanonicalSensitiveProfile? {
        guard canViewSensitiveProfile(of: user.id) else { return nil }
        #if DEBUG
        if UITestingMode.shouldSkipNetworkBootstrap {
            return uiTestSensitiveProfiles[user.id]
                ?? CanonicalBusinessEngine.resolveSensitiveProfile(privateDoc: nil, legacyUser: nil)
        }
        #endif
        guard let firebaseBackend else { return nil }
        do {
            return try await firebaseBackend.loadSensitiveProfile(userId: user.id, legacyUser: user.legacySensitiveFields)
        } catch {
            errorMessage = "Could not load UTR and VAT number: \(error.localizedDescription)"
            return nil
        }
    }

    /// Saves UTR and VAT number to users/{uid}/private/taxIds. Blank clears. RULEBOOK 1.190.0 §12: only a number that was
    /// typed or removed is sent; the other one stays as stored. The numbers as they then stand, or nil when nothing was saved.
    func updateUserBillingProfile(userId: String, vat: SensitiveFieldDraft, utr: SensitiveFieldDraft) async -> CanonicalBusinessEngine.CanonicalSensitiveProfile? {
        guard canViewSensitiveProfile(of: userId) else { return nil }
        let (vatNumber, utrNumber) = (vat.valueToSave, utr.valueToSave)
        #if DEBUG
        if UITestingMode.shouldSkipNetworkBootstrap {
            guard let write = CanonicalBusinessEngine.sensitiveProfileWriteFields(
                utrNumber: utrNumber,
                vatNumber: vatNumber,
                updatedByUserId: displayUser?.id ?? ""
            ), write.ok, let fields = write.fields else { return nil }
            let kept = CanonicalBusinessEngine.CanonicalSensitiveProfile(utrNumber: fields.utrNumber, vatNumber: fields.vatNumber, source: "private")
            uiTestSensitiveProfiles[userId] = kept
            return kept
        }
        #endif
        guard let firebaseBackend = firebaseBackend else { return nil }
        if smartCache?.isOnline == false {
            // Without a connection the stored numbers cannot be read: the whole document is kept, as this page read it.
            guard queueOwnBillingProfile(
                userId: userId, vatNumber: vatNumber, utrNumber: utrNumber,
                read: (utrNumber: utr.saved, vatNumber: vat.saved), firebaseBackend: firebaseBackend
            ) else { return nil }
            return .init(utrNumber: utrNumber, vatNumber: vatNumber, source: "private")
        }
        do {
            let saved = try await firebaseBackend.saveSensitiveProfile(userId: userId, utrNumber: utr.changedValue, vatNumber: vat.changedValue)
            if let index = rosterIndex(for: userId) {
                organizationUsers[index].vatNumber = nil
                organizationUsers[index].utrNumber = nil
            }
            if currentUser?.id == userId {
                currentUser?.vatNumber = nil
                currentUser?.utrNumber = nil
            }
            return saved
        } catch {
            errorMessage = "Could not save billing details: \(error.localizedDescription)"
            return nil
        }
    }

    /// Outbox entity id of the signed-in person's queued billing details ("Pending sync").
    static func billingOutboxEntityId(userId: String) -> String { "taxIds_\(userId)" }

    /// RULEBOOK §2: the person's own profile fields are allowed offline. Billing details are queued as the whole
    /// `users/{uid}/private/taxIds` document (`sensitiveProfileDocPath`, `sensitiveProfileWriteFields`) with no write
    /// metadata, since its rules allow only its own keys. Someone else's details stay online only.
    private func queueOwnBillingProfile(
        userId: String,
        vatNumber: String?,
        utrNumber: String?,
        read: (utrNumber: String, vatNumber: String)?,
        firebaseBackend: FirebaseBackend
    ) -> Bool {
        guard let signedIn = firebaseBackend.currentUser?.uid, signedIn == userId else {
            errorMessage = OfflinePolicy.onlineOnlyMessage
            return false
        }
        guard let path = CanonicalBusinessEngine.sensitiveProfileDocPath(userId: userId),
              let write = CanonicalBusinessEngine.sensitiveProfileWriteFields(
                utrNumber: utrNumber,
                vatNumber: vatNumber,
                updatedByUserId: signedIn
              ), write.ok, let fields = write.fields else {
            let limit = CanonicalBusinessEngine.sensitiveValueMax ?? 20
            errorMessage = "UTR and VAT number can be up to \(limit) characters each."
            return false
        }
        // RULEBOOK 1.9.0 §12: the queued document is `taxIdsDocumentFields` (its only fields) plus `updatedAt`.
        let document = CanonicalBusinessEngine.taxIdsDocumentFields(
            utrNumber: utrNumber,
            vatNumber: vatNumber,
            updatedByUserId: signedIn
        )
        var queued: [String: OfflineFieldValue] = [
            "utrNumber": .string(document?["utrNumber"] as? String ?? fields.utrNumber),
            "vatNumber": .string(document?["vatNumber"] as? String ?? fields.vatNumber),
            "updatedByUserId": .string(document?["updatedByUserId"] as? String ?? fields.updatedByUserId),
        ]
        queued["updatedAt"] = .serverTimestamp
        OfflineOutboxStore.shared.enqueueOwnProfileFields(
            userId: signedIn,
            fields: queued,
            organizationId: firebaseBackend.resolvedOrganizationIdForOfflineWrites() ?? "",
            documentPath: path,
            replacesDocument: true,
            stampsWriteMetadata: false,
            entityId: Self.billingOutboxEntityId(userId: signedIn),
            before: read.map { ["utrNumber": .string($0.utrNumber), "vatNumber": .string($0.vatNumber)] }
        )
        return true
    }

    func updateUserTimesheetsEnabled(userId: String, enabled: Bool) async -> Bool {
        guard let firebaseBackend = firebaseBackend else { return false }
        guard let index = rosterIndex(for: userId) else { return false }

        var updated = organizationUsers[index]
        updated.timesheetsEnabled = enabled

        do {
            try await firebaseBackend.patchOwnUserTimesheetsEnabled(userId: userId, enabled: enabled)
            organizationUsers[index] = updated
            if let cu = currentUser, cu.id == userId {
                currentUser = Self.currentUserReplacedByRosterRow(updated, current: cu)
            }
            return true
        } catch {
            errorMessage = "Could not save timesheets setting: \(error.localizedDescription)"
            return false
        }
    }
    
    func canEditProjects() -> Bool {
        canManageWorkCatalogue(.projects) || canManageWorkCatalogue(.smallWorks)
    }
    
    func canViewSiteAudit() -> Bool {
        guard let currentUser = displayUser else { return false }
        if currentUser.permissions.operativeMode {
            return currentUser.effectivePermissions.siteAudit
        }
        return true
    }
    
    func canEditOperatives() -> Bool {
        return canViewOperatives()
    }
    
    /// Managers roster tab / shortcuts (not Manage Users). §35 (owner Q2): admins and super admins only.
    func canViewManagers() -> Bool {
        canOpenPage(.managers)
    }

    /// Help page (§35, owner Q5): everyone except operatives.
    func canViewHelp() -> Bool {
        canOpenPage(.help)
    }
    
    /// Editing the dedicated Managers roster (same gate as `canViewManagers()`).
    func canEditManagers() -> Bool {
        canViewManagers()
    }
    
    func canViewSkills() -> Bool {
        false
    }
    
    func canEditSkills() -> Bool {
        false
    }
    
    func canViewQualifications() -> Bool {
        if isOperativeMode() { return true }
        return canAccessQualificationsHub()
    }
    
    func canEditQualifications() -> Bool {
        if isOperativeMode() { return true }
        return canAccessQualificationsHub()
    }
    
    /// RULEBOOK §2 `canScheduleOperatives` (through `CanonicalBusinessEngine`): may this person schedule at all — every
    /// admin and manager, never an operative. A user not loaded yet reads true, as before (menus and Home); screens that
    /// open a job's scheduling use `canOpenJobScheduling()`. Which jobs stays `canWriteBooking`.
    func canBookWork() -> Bool {
        guard let u = displayUser else { return true }
        return CanonicalBusinessEngine.canScheduleOperatives(u.permissionSubject)
    }

    /// A job's Scheduling (the tile, its week grid, Schedule booking, Quick add) and Book labour: RULEBOOK §2
    /// `canScheduleOperatives`. Operatives never — owner 17 Nov: "They can never schedule so they shouldn't even get to
    /// this stage." A user not loaded yet reads false.
    func canOpenJobScheduling() -> Bool {
        guard let u = displayUser else { return false }
        return CanonicalBusinessEngine.canScheduleOperatives(u.permissionSubject)
    }
    
    /// Directory / menu / home tile for adding and editing sub contractor records.
    /// Booking live subcontractors onto a job is separate and stays available to managers.
    /// §35 Sub Contractors page: `canManageSubcontractors` (§30) on its own (owner Q4: it does not need Wholesalers),
    /// and not while the profile loads (owner Q6).
    func canManageSubcontractors() -> Bool {
        canOpenPage(.subContractors)
    }

    /// Add projects or small works (`canCreateJob`, RULEBOOK 1.10.0 §16 round 2): admins and super admins outside
    /// operative mode always; a manager only with that kind's toggle; operatives never. The same answer as
    /// `canEditWorkCatalogue` and `canChangeJobManagers`. Editing one job is `canEditJob`.
    func canManageWorkCatalogue(_ catalogue: WorkAccess.JobCatalogue) -> Bool {
        switch catalogue {
        case .projects: return canCreateJob(kind: .projects)
        case .smallWorks: return canCreateJob(kind: .smallWorks)
        case .all: return canCreateJob(kind: .projects) && canCreateJob(kind: .smallWorks)
        }
    }

    /// The Weekly report Home tile. RULEBOOK 1.32.0 §7, §11: `canOpenWeeklyReport` (admins and super admins only);
    /// the tile placeholder stays while the profile loads, and opening asks `canOpenWeeklyReport()` again.
    func canViewWeeklyReports() -> Bool {
        if isOperativeMode() { return false }
        if isHomeProfileLoading { return true }
        return canOpenWeeklyReport()
    }

    func canViewDailyOverview() -> Bool {
        if isOperativeMode() { return false }
        if isHomeProfileLoading { return true }
        guard let u = displayUser else { return false }
        return u.effectivePermissions.dailyOverview
    }

    /// Flags for `canViewStaffWarnings`, `isStaffAccount`, and `seesEveryJob`. Operative mode is passed through; the script decides it wins.
    static func staffAccountRole(for user: AppUser) -> CanonicalBusinessEngine.CanonicalStaffAccountRole {
        CanonicalBusinessEngine.CanonicalStaffAccountRole(
            isSuperAdmin: user.isSuperAdmin,
            isAdmin: user.permissions.adminAccess || user.role == .admin,
            isManager: user.permissions.manager || user.role == .manager,
            isOperativeMode: user.permissions.operativeMode || user.role == .operative
        )
    }

    /// Audience for `visibleNotificationPreferenceKeys`. Hide/show stays in the script.
    /// Operatives-on is `canViewOperatives` (super admin stays true). Clients is staff.
    /// Materials is catalogue management: an operative Materials toggle is list access, not this flag.
    func notificationPreferenceAudience() -> CanonicalBusinessEngine.CanonicalNotificationPreferenceAudience? {
        guard let user = displayUser else { return nil }
        return CanonicalBusinessEngine.CanonicalNotificationPreferenceAudience(
            role: Self.staffAccountRole(for: user),
            catalogue: CanonicalBusinessEngine.CanonicalWorkCatalogueToggles(
                projects: user.effectivePermissions.projects,
                smallWorks: user.effectivePermissions.smallWorks
            ),
            canManagePeople: canViewOperatives(),
            canManageClients: !isOperativeMode(),
            canManageMaterials: canManageMaterialCatalogue()
        )
    }

    /// Staff warning rows are the organisation canonical list. The script decides who sees them.
    func canViewStaffWarnings() -> Bool {
        guard let u = displayUser else { return isHomeProfileLoading }
        return CanonicalBusinessEngine.canViewStaffWarnings(Self.staffAccountRole(for: u))
    }

    /// Every admin and every manager sees variations on every job. Operatives do not.
    func canSeeVariations() -> Bool {
        guard let u = displayUser else { return false }
        return CanonicalBusinessEngine.canSeeVariations(Self.staffAccountRole(for: u))
    }

    /// Tracker numbering is admin and super admin only. Managers can see variations without this.
    func canManageVariationTracker() -> Bool {
        guard let u = displayUser else { return false }
        return CanonicalBusinessEngine.canManageVariationTracker(Self.staffAccountRole(for: u))
    }
    
    /// RULEBOOK 1.183.0 §29 `canSetSiteAuditVisibility(user)`: who may set whether a site audit is visible to operatives.
    func canManageSiteAuditOperativeVisibility() -> Bool {
        CanonicalBusinessEngine.canSetSiteAuditVisibility(displayUser?.permissionSubject)
    }
    
    /// Manager account with operative management only (no admin / super admin).
    /// These users can open Manage Operatives, view profiles, edit operative details,
    /// and add a new operative. They cannot add managers or admins.
    func isActingManagerOperativeManagementOnly() -> Bool {
        guard let u = displayUser else { return false }
        // A manager-level account (`permissionLevelOf`) that `canManageOperatives`.
        guard u.permissionLevel == .manager else { return false }
        return CanonicalBusinessEngine.canManageOperatives(u.permissionSubject)
    }

    /// Admins and managers with operative management can open the team annual leave directory.
    func canAccessOperativeAnnualLeaveDirectory() -> Bool {
        if isOperativeMode() { return false }
        if hasAdminAccess() { return true }
        guard let u = displayUser else { return false }
        return CanonicalBusinessEngine.canManageOperatives(u.permissionSubject)
    }
    
    /// Whether the signed-in user may change permissions for `target` in **Manage / edit user**.
    /// Owner issue #17 (17 Nov): whether the profile summary offers "Edit profile" — the same test Edit user uses to
    /// make its fields editable (`EditUserView.canEditPermissionsMatrix`), so the button never opens a read-only form.
    /// The Super Admin's (or the creator's) profile is edited only by that person; everyone else follows
    /// `canEditTargetUserPermissions` (admins; an Operatives manager for operatives). `opened` is the row the screen
    /// was opened with when it can differ from the live roster row. An Operatives manager whose own company is another one
    /// opens it for the name and the qualifications only (`canEditNameAndQualifications`).
    func canOpenEditProfile(_ target: AppUser, opened: AppUser? = nil) -> Bool {
        let openedRow = opened ?? target
        let isSuperAdminProfile = openedRow.isSuperAdmin || target.isSuperAdmin || isOrganizationCreator(userId: openedRow.id)
        if isSuperAdminProfile {
            guard let viewer = currentUser, viewer.id == openedRow.id else { return false }
            return canEditTargetUserPermissions(target)
        }
        return canEditTargetUserPermissions(target) || canEditNameAndQualifications(target, opened: openedRow)
    }

    func canEditTargetUserPermissions(_ target: AppUser) -> Bool {
        guard let acting = currentUser else { return false }
        if target.isSuperAdmin || isOrganizationCreator(userId: target.id) {
            // RULEBOOK 1.31.0 (hand-off): the Super Admin edits their own profile — the rules allow it; only their own
            // self-manage toggles are fixed (`lockedPermissionFields`). Nobody else edits the Super Admin.
            return isSamePerson(acting, target)
        }
        if acting.permissions.operativeMode { return false }
        if hasAdminAccess() { return true }
        if isActingManagerOperativeManagementOnly() {
            if isVisitingOperativesManager { return false }
            return target.permissions.operativeMode || target.role == .operative
        }
        return false
    }
    
    /// 17 Nov (owner bug, Super Admin never PAYE): may the signed-in person save `target`'s employment type and annual
    /// leave allowance from Edit user? Being the Super Admin (or the organisation creator) is never a reason to refuse
    /// (rulebook §4.4, §8); only the Super Admin edits their own profile (`canEditTargetUserPermissions`). Everyone else
    /// is not decided here: `canChangePersonPay` (employment type) and the leave saves' own admin / operatives-manager
    /// checks follow, and the security rules have the last word. Used by `updateUserEmploymentType`,
    /// `updateUserAnnualLeaveEntitlement` and `updateUserAnnualLeaveEnabled`.
    func mayChangeEmploymentAndLeaveFields(of target: AppUser) -> Bool {
        guard currentUser != nil else { return false }
        if isProtectedSuperAdmin(target) { return canEditTargetUserPermissions(target) }
        return true
    }

    /// The signed-in person and `target` are one person (their id or a folded same-email id).
    private func isSamePerson(_ acting: AppUser, _ target: AppUser) -> Bool {
        let ids = Set(([acting.id] + acting.sameEmailUserIds).map { $0.lowercased() })
        return ids.contains(target.id.lowercased())
    }

    func canViewReports() -> Bool {
        if isOperativeMode() { return false }
        return true
    }
    
    /// RULEBOOK 1.10.0 §11: `userDeleteRefusal(actor, target, { roster, creatorUserId })` — only an admin or super
    /// admin outside operative mode deletes; never themselves, the super admin or the company owner; an admin who is
    /// not super admin deletes only people who are not admins. 1.179.0: never somebody whose own company is another one
    /// (`other_company`), because a delete takes their whole account. `homeOrganizationId` is the company their account
    /// names when it was just read, else the one on the list. Nil when the delete may go ahead.
    func userDeleteRefusalMessage(targetUser: AppUser, actingUser: AppUser, homeOrganizationId: String? = nil) -> String? {
        let organization = firebaseBackend?.currentOrganization
        return Self.userDeleteRefusalMessage(
            targetUser: targetUser, actingUser: actingUser,
            homeOrganizationId: homeOrganizationId ?? targetUser.storedOrganizationId,
            options: [
                "roster": RulebookPeople.roster(organizationUsers),
                "creatorUserId": organization?.creatorUserId ?? NSNull(),
                "organizationId": organization?.firestoreDocumentId ?? NSNull(),
                // RULEBOOK 1.31.0 (owner decision 7): a manager with the Operatives permission deletes operatives only.
                "actorManagesOperatives": actorManagesOperativesOnly,
            ]
        )
    }

    /// `userDeleteRefusal`, in the words of `userDeleteRefusalText`.
    static func userDeleteRefusalMessage(
        targetUser: AppUser, actingUser: AppUser, homeOrganizationId: String?, options: [String: Any]
    ) -> String? {
        var target = userDeletePerson(targetUser)
        if let homeOrganizationId { target["homeOrganizationId"] = homeOrganizationId }
        guard let raw = CanonicalBusinessEngine.callJSON(
            "userDeleteRefusal", arguments: [userDeletePerson(actingUser), target, options]
        ) else {
            return "Couldn't check who may delete this person: the rules did not load. Try again."
        }
        guard let code = raw as? String else { return nil }
        return CanonicalBusinessEngine.callJSON("userDeleteRefusalText", arguments: [code, targetUser.firstName]) as? String
            ?? "You do not have permission to delete this user."
    }

    /// The `userDeleteWrites` input, as web `lib/stores/userStore.ts` `deleteUser` builds it. RULEBOOK 1.31.0:
    /// `listedInMembers` is whether `organizations/{orgId}.members` has an entry under the person's id (true when the
    /// map is not loaded) — the plan removes `members.{uid}` only then. An operatives manager's account step runs one
    /// write at a time and the rules let them remove exactly one listed `operative` entry
    /// (`orgRootRemovesOneOperativeMember`), so removing a missing entry stopped the delete halfway.
    static func userDeleteInput(
        organizationId: String,
        user: AppUser,
        actorUserId: String,
        roster: [[String: Any]],
        bookings: [[String: Any]],
        managerSiteBookings: [[String: Any]],
        operativeRows: [[String: Any]],
        managerRows: [[String: Any]],
        invitations: [[String: Any]],
        actorManagesOperatives: Bool,
        members: [String: String]?,
        formerPerson: [String: Any]? = nil,
        formerRows: [String: Any] = [:],
        onEmail: CompanyAccountsOnEmail? = nil,
        passwordSet: Bool? = nil,
        now: Date = Date()
    ) -> [String: Any] {
        var person = userDeletePerson(user)
        if let passwordSet { person["passwordSet"] = passwordSet }
        return [
            // RULEBOOK 1.186.0 §11 (P812): every account of the company, read now, and whose its claim on the person's email
            // is (null when nobody's). What is somebody else's on the address stays: their claim, entries, bookings and
            // invitation.
            "emailClaimUserId": onEmail?.emailClaimUserId ?? NSNull(),
            "accounts": onEmail?.accounts ?? NSNull(),
            // RULEBOOK 1.59.0 §11: the person's own former-person record (written with the users document's delete)
            // and one per deleted Operatives / Managers row (`{collection}/{id}` → record), each optional.
            "formerPerson": formerPerson ?? NSNull(),
            "formerRows": formerRows,
            "orgId": organizationId,
            "user": person,
            "actorUserId": actorUserId,
            "platform": "ios",
            "roster": roster,
            "bookings": bookings,
            "managerSiteBookings": managerSiteBookings,
            "operativeRows": operativeRows,
            "managerRows": managerRows,
            "invitations": invitations,
            "listedInMembers": members.map { $0[user.id] != nil } ?? true,
            "actorManagesOperatives": actorManagesOperatives,
            "nowIso": CanonicalBusinessEngine.isoString(from: now),
            "tz": OrganizationRulebookContext.timeZoneIdentifier,
        ]
    }

    /// The ids a delete reads the person's rows and bookings under, as web `deleteUser` (`[userId, ...formerUserIds]`
    /// of the stored users document): never same-email sibling documents, which are other people's documents.
    static func deleteReadPersonIds(userId: String, stored: [String: Any]) -> [String] {
        var out = [userId]
        for value in (stored["formerUserIds"] as? [Any]) ?? [] {
            guard let id = value as? String, !id.isEmpty, !out.contains(id) else { continue }
            out.append(id)
        }
        return out
    }

    /// RULEBOOK 1.59.0 / 1.82.0 / 1.88.0: after the security rules refuse a `userDeleteWrites` batch, the same batch
    /// without its `optional` writes (the former-person record, the `memberNames` entry, the `memberLineManagers` record)
    /// — the delete still goes ahead. `formerRecordDropped` when an optional `set` (a former-person record) was left out,
    /// so the deleter is told. Nil when the batch has no optional write (the refusal stands).
    static func userDeleteRetryWithoutOptional(_ writes: [[String: Any]]) -> (rest: [[String: Any]], formerRecordDropped: Bool)? {
        let isOptional: ([String: Any]) -> Bool = { ($0["optional"] as? Bool) == true }
        guard writes.contains(where: isOptional) else { return nil }
        let rest = writes.filter { !isOptional($0) }
        let dropped = writes.contains { isOptional($0) && ($0["op"] as? String) == "set" }
        return (rest, dropped)
    }

    /// `UserDeletePerson { id, email, role, formerUserIds, sameEmailUserIds }`.
    static func userDeletePerson(_ user: AppUser) -> [String: Any] {
        let role = staffAccountRole(for: user)
        return [
            "id": user.id,
            "email": user.email,
            "role": [
                "isSuperAdmin": role.isSuperAdmin,
                "isAdmin": role.isAdmin,
                "isManager": role.isManager,
                "isOperativeMode": role.isOperativeMode,
            ],
            "formerUserIds": user.formerUserIds,
            "sameEmailUserIds": user.sameEmailUserIds,
            // RULEBOOK 1.34.0 §11: a ghost has only its users document (no tax ids, membership or members entry).
            "ghost": user.isGhost,
        ]
    }

    /// `canDeleteUser`: `userDeleteRefusal` is null.
    private func canDeleteUser(targetUser: AppUser, actingUser: AppUser) -> Bool {
        userDeleteRefusalMessage(targetUser: targetUser, actingUser: actingUser) == nil
    }

    /// UI-facing wrapper for delete permission checks.
    func canDeleteUser(_ user: AppUser) -> Bool {
        guard let actingUser = currentUser else { return false }
        return canDeleteUser(targetUser: user, actingUser: actingUser)
    }

    func isOrganizationCreator(userId: String) -> Bool {
        guard let creatorUserId = firebaseBackend?.currentOrganization?.creatorUserId else { return false }
        return creatorUserId == userId
    }

    /// `canChangeSuperAdmin`: Change Super Admin on `target`'s profile, for the signed-in person.
    func canChangeSuperAdmin(on target: AppUser) -> Bool {
        guard let viewer = currentUser else { return false }
        return CanonicalBusinessEngine.canChangeSuperAdmin(
            viewer: viewer, target: target,
            creatorUserId: firebaseBackend?.currentOrganization?.creatorUserId,
            organizationId: firebaseBackend?.currentOrganization?.firestoreDocumentId
        )
    }

    /// The organisation creator, or anyone still flagged super admin. Their toggles stay locked.
    func isProtectedSuperAdmin(_ user: AppUser) -> Bool {
        user.isSuperAdmin || isOrganizationCreator(userId: user.id)
    }
    
    /// Summary of what the current user can and cannot see (for debugging / Settings).
    func currentUserAccessSummary() -> String {
        guard let u = displayUser else { return "Not signed in." }
        let previewNote = roleTestingPreset.map { "(Preview: \($0.title)) " } ?? ""
        if u.permissions.operativeMode {
            return """
            \(previewNote)Role: Operative (limited view)
            Can see: Home, Projects (assigned only), Small Works (assigned only), My Schedule (view only), Settings
            Cannot see: Managers, Operatives list, Manage Users, Add User, Qualifications admin, Wholesalers, Help tab, Create project/small works, Book work, Reports, Daily/Weekly overview
            """
        }
        var lines: [String] = [previewNote + "Role: " + (u.isSuperAdmin ? "Super Admin" : (u.permissions.adminAccess ? "Admin" : (u.permissions.manager ? "Manager" : "User")))]
        if hasAdminAccess() {
            lines.append("Can: Manage users, managers list, manage operatives, qualifications, projects/small works, book work, reports")
        } else if canViewOperatives() {
            lines.append("Can: Manage operatives (roster), projects/small works (as permitted), book work")
        } else {
            lines.append("Can: View projects, small works (as permitted)")
        }
        return lines.joined(separator: "\n")
    }
    
    func isOperativeMode() -> Bool {
        // Super admins and users with admin access should never be in operative mode
        if hasAdminAccess() {
            return false
        }
        
        // Operative mode is for actual operatives who log in with their operative email
        // Check if the current user has operativeMode permission
        guard let currentUser = displayUser else {
            return false
        }
        
        // Operative mode flag or explicit role (Firestore may be missing the flag on some legacy docs).
        return currentUser.permissions.operativeMode || currentUser.role == .operative
    }
    
             // MARK: - User Invitation
             
    /// For operative invitations, pass the line manager's Firebase Auth UID (`users` document id).
    func inviteUser(firstName: String, surname: String, email: String, mobileNumber: String?, permissions: UserPermissions, employmentType: EmploymentType = .paye, assignedManagerUserId: String? = nil, assignedManagerUserIds: [String]? = nil, hasNoLineManager: Bool = false, invitedOperativeDayRate: Double? = nil, invitedManagerDayRate: Double? = nil, invitedHourlyRate: Double? = nil, invitedTradeTypePreset: String? = nil, invitedTradeTypeCustom: String? = nil, annualLeaveDaysPerYear: Double? = nil, annualLeaveYearStartMonth: Int? = nil, annualLeaveYearEndMonth: Int? = nil, annualLeaveCarriesOver: Bool? = nil, annualLeaveEnabled: Bool? = nil, annualLeaveYearAllowance: Double? = nil, annualLeaveYearAllowanceKey: String? = nil, timesheetsEnabled: Bool? = nil, vatNumber: String? = nil, utrNumber: String? = nil, afterPersonSaved: ((String) async -> Void)? = nil) async -> Bool {
        print("🔥🔥🔥 DEBUG: inviteUser called with firstName: \(firstName), surname: \(surname), email: \(email)")
        
        errorMessage = nil

        let managerIds = (assignedManagerUserIds ?? assignedManagerUserId.map { [$0] } ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var draftUser = AppUser(
            id: "invite-validation",
            email: email,
            organizationId: firebaseBackend?.currentOrganization?.firestoreDocumentId ?? "",
            role: .manager,
            permissions: permissions,
            hasNoLineManager: hasNoLineManager
        )
        draftUser.setLineManagerUserIds(managerIds)
        if let annualLeaveEnabled { draftUser.annualLeaveEnabled = annualLeaveEnabled }
        // RULEBOOK §8, §11: `lineManagerRequiredError` refuses an invite that cannot self-book and has no line manager.
        if let lineManagerError = AnnualLeaveApproval.lineManagerRequiredError(for: draftUser, users: organizationUsers) {
            errorMessage = lineManagerError
            return false
        }
        
        guard let firebaseBackend = firebaseBackend else {
            print("🔥🔥🔥 DEBUG: No firebaseBackend available")
            errorMessage = "Unable to connect to server. Please check your internet connection and try again."
            return false
        }
        
        guard firebaseBackend.isAuthenticated else {
            print("🔥🔥🔥 DEBUG: User not authenticated")
            errorMessage = "You must be signed in to create users. Please sign in and try again."
            return false
        }
        
        guard let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId else {
            print("🔥🔥🔥 DEBUG: No organization ID available")
            errorMessage = "Organization not loaded. Please wait a moment and try again."
            return false
        }
        
        guard let invitedBy = firebaseBackend.currentUser?.uid else {
            print("🔥🔥🔥 DEBUG: No current user ID available")
            errorMessage = "Unable to identify current user. Please sign in again."
            return false
        }
        
        guard let currentUserId = firebaseBackend.currentUser?.uid else {
            errorMessage = "Unable to identify current user. Please sign in again."
            return false
        }
        // Mass-assignment review of #263 (nit 4): one check, the inviter's level in THIS organisation
        // (`organizationLevelFor`) — never the home company's flags. A non-admin may invite only an operative; the
        // invitation written is checked again (`InvitationDocument.requireAllowed`) and by the security rules.
        guard let inviterIsAdmin = await firebaseBackend.inviterIsAdmin(uid: currentUserId, organizationId: organizationId) else {
            errorMessage = "Couldn't check your permissions. Try again."
            return false
        }
        if !inviterIsAdmin && !permissions.operativeMode {
            errorMessage = "Managers can only add operatives."
            return false
        }
        print("🔥🔥🔥 DEBUG: Calling createUserInvitation with organizationId: \(organizationId), invitedBy: \(invitedBy)")
        print("🔥🔥🔥 DEBUG: Current user ID for rules check: \(currentUserId)")
        
        do {
            try await firebaseBackend.createUserInvitation(
                email: email,
                organizationId: organizationId,
                invitedBy: invitedBy,
                firstName: firstName,
                surname: surname,
                mobileNumber: mobileNumber,
                permissions: permissions,
                employmentType: employmentType,
                assignedManagerUserId: managerIds.first ?? assignedManagerUserId,
                assignedManagerUserIds: managerIds,
                hasNoLineManager: hasNoLineManager,
                invitedOperativeDayRate: invitedOperativeDayRate,
                invitedManagerDayRate: invitedManagerDayRate,
                invitedHourlyRate: invitedHourlyRate,
                invitedTradeTypePreset: invitedTradeTypePreset,
                invitedTradeTypeCustom: invitedTradeTypeCustom,
                annualLeaveDaysPerYear: annualLeaveDaysPerYear,
                annualLeaveYearStartMonth: annualLeaveYearStartMonth,
                annualLeaveYearEndMonth: annualLeaveYearEndMonth,
                annualLeaveCarriesOver: annualLeaveCarriesOver,
                annualLeaveEnabled: annualLeaveEnabled,
                annualLeaveYearAllowance: annualLeaveYearAllowance,
                annualLeaveYearAllowanceKey: annualLeaveYearAllowanceKey,
                timesheetsEnabled: timesheetsEnabled,
                // Only an admin may set another person's tax fields (`canViewSensitiveProfile`).
                vatNumber: canViewSensitiveProfile(of: "") ? vatNumber : nil,
                utrNumber: canViewSensitiveProfile(of: "") ? utrNumber : nil,
                inviterIsAdmin: inviterIsAdmin,
                afterPersonSaved: afterPersonSaved
            )
            print("🔥🔥🔥 DEBUG: createUserInvitation succeeded")
            
            // Reload organization users to show the newly added user
            await loadOrganizationUsers()
            print("🔥🔥🔥 DEBUG: Organization users reloaded")
            
            return true
        } catch let refusal as InvitationNotOperativeOnlyError {
            // RULEBOOK 1.12.0 §11 `invitationIsOperativeOnly`: refused before anything was written.
            errorMessage = refusal.errorDescription
            return false
        } catch let refusal as InviteEmailCheckFailure {
            // Whether the email is already taken could not be checked: refused before anything was written.
            errorMessage = refusal.errorDescription
            return false
        } catch {
            print("🔥🔥🔥 DEBUG: Error inviting user: \(error)")
            print("🔥🔥🔥 DEBUG: Error type: \(type(of: error))")
            if let nsError = error as NSError? {
                print("🔥🔥🔥 DEBUG: Error domain: \(nsError.domain), code: \(nsError.code)")
                print("🔥🔥🔥 DEBUG: Error userInfo: \(nsError.userInfo)")
            }
            
            // Provide more specific error messages with diagnostic info
            if let nsError = error as NSError? {
                if nsError.domain == "FIRFirestoreErrorDomain" {
                    switch nsError.code {
                    case 7: // Permission denied
                        print("🔥🔥🔥 DEBUG: Adding a person was refused by the server. isSuperAdmin: \(currentUser?.isSuperAdmin ?? false), adminAccess: \(currentUser?.permissions.adminAccess ?? false), role: \(currentUser?.role.rawValue ?? "unknown")")
                        errorMessage = "You can't add people in this company. Ask an admin."
                    case 14: // Unavailable
                        errorMessage = "Service temporarily unavailable. Please check your internet connection and try again."
                    default:
                        errorMessage = "Failed to create user: \(error.localizedDescription)"
                    }
                } else {
                    errorMessage = "Failed to create user: \(error.localizedDescription)"
                }
            } else {
                errorMessage = "Failed to create user. Please check your internet connection and try again."
            }
            
            return false
        }
    }

    // MARK: - Ownership transfer (Super Admin reassignment)

    /// Transfers organization ownership (Super Admin) to another administrator.
    /// Updates `organizations/{orgId}.creatorUserId` and the super-admin flags only.
    func transferSuperAdmin(to newOwnerUserId: String) async -> Bool {
        guard let firebaseBackend else { return false }
        guard let currentUser else { return false }
        guard canChangeSuperAdmin(on: currentUser) else {
            errorMessage = "Only the Super Admin can transfer ownership."
            return false
        }
        guard isOrganizationCreator(userId: currentUser.id) || !currentUser.permissions.operativeMode else {
            errorMessage = "Operatives cannot transfer ownership."
            return false
        }
        guard let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId else {
            errorMessage = "Organization not loaded."
            return false
        }
        let newId = newOwnerUserId.trimmingCharacters(in: .whitespacesAndNewlines)
        if newId.isEmpty || newId == currentUser.id {
            errorMessage = "You are already the Super Admin."
            return false
        }
        // Any account of the company, not only the one listed for its email. A user type changed just before is on the listed
        // one first.
        guard let newOwner = superAdminAccounts.first(where: { $0.id == newId }), newOwner.isStoredUserDocument else {
            errorMessage = "User not found."
            return false
        }
        let copies = [newOwner, rosterRow(for: newId) ?? newOwner]
        guard copies.contains(where: { !$0.permissions.operativeMode }) else {
            errorMessage = "Cannot make an operative the Super Admin."
            return false
        }
        guard copies.contains(where: { $0.permissions.adminAccess || $0.role == .admin }) else {
            errorMessage = "Only an Admin can be made Super Admin."
            return false
        }
        guard newOwner.isActive, newOwner.passwordSet else {
            errorMessage = "Choose an active administrator who has finished setting up their account."
            return false
        }

        // RULEBOOK 1.31.0 §11 `superAdminTransferWrites`: one batch — the organisation's creator and members entry, the
        // new Super Admin (both self-manage toggles on), and every outgoing Super Admin (kept self-approved when they
        // have no line manager; owner decision 4 Nov). Before 1.31.0 these were separate writes.
        guard let writes = CanonicalBusinessEngine.superAdminTransferWrites(
            organizationId: organizationId,
            fromUserId: currentUser.id,
            toUserId: newId,
            previousCreatorUserId: firebaseBackend.currentOrganization?.creatorUserId,
            roster: superAdminTransferRoster
        ) else {
            // Refused for this person (a ghost, 1.196.0), or the script did not answer: never shown as passed on.
            errorMessage = "Could not change super admin. Nothing was changed."
            return false
        }

        do {
            let db = Firestore.firestore()
            let batch = db.batch()
            let actor = Auth.auth().currentUser?.uid
            for write in writes {
                let ref = db.document(write.path)
                var fields: [String: Any] = [:]
                for (key, value) in write.fields { fields[key] = value }
                switch write.kind {
                case "membership":
                    // Admins may not read another person's membership: a merge-set of the nested flags (created when
                    // missing), as web `transferSuperAdmin`.
                    var flat: [String: Any] = ["organizationId": organizationId, "updatedAt": FieldValue.serverTimestamp()]
                    var nested: [String: Any] = [:]
                    for (key, value) in fields {
                        if key.hasPrefix("permissions.") { nested[String(key.dropFirst("permissions.".count))] = value } else { flat[key] = value }
                    }
                    flat["permissions"] = nested
                    batch.setData(flat, forDocument: ref, merge: true)
                case "userProfile":
                    batch.updateData(WriteMetadata.stamped(fields, userId: actor), forDocument: ref)
                default:
                    fields["updatedAt"] = FieldValue.serverTimestamp()
                    batch.updateData(fields, forDocument: ref)
                }
            }
            try await batch.commit()
            if organizationIdsMatch(firebaseBackend.currentOrganization?.firestoreDocumentId, organizationId) {
                firebaseBackend.currentOrganization?.creatorUserId = newId
            }
            await loadCurrentUser()
            await loadOrganizationUsers()
            return true
        } catch {
            errorMessage = "Failed to transfer ownership: \(error.localizedDescription)"
            return false
        }
    }
             
             func acceptInvitation(invitationToken: String, password: String) async -> Bool {
                 // This is a placeholder implementation
                 // In a real app, this would validate the invitation token and create the user account
                 print("🔥🔥🔥 DEBUG: Accepting invitation with token: \(invitationToken)")
                 
                 // Simulate success for now
                 return true
             }
             
             // MARK: - User Management
             
             /// Returns what was not removed when the person was deleted but the delete stopped part-way (fault 77), for the
             /// screen to show; nil otherwise. Refused before anything was written: `errorMessage`, as before.
             @discardableResult
             func deleteUser(_ user: AppUser, bookingStore: BookingStore?, operativeStore: OperativeStore?) async -> PersonDeleteStopped? {
                 guard let firebaseBackend = firebaseBackend else {
                     print("🔥🔥🔥 DEBUG: ❌ Cannot delete user - Firebase backend is nil")
                     return nil
                 }
                 
                 let userName = user.fullName
                 let userId = user.id
                 let userEmail = user.email.lowercased()
                 print("🔥🔥🔥 DEBUG: ========== DELETE USER START ==========")
                 print("🔥🔥🔥 DEBUG: Deleting user: \(userName) (ID: \(userId), Email: \(userEmail))")
                 
                 // Check if current user has permission
                 guard let currentUser = currentUser else {
                     print("🔥🔥🔥 DEBUG: ❌ Cannot delete user - current user is nil")
                     return nil
                 }
                 
                let shownName = userName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? user.email : userName
                let runKey = UserDeleteRun.key(
                    actorUserId: Auth.auth().currentUser?.uid ?? "",
                    organizationId: firebaseBackend.currentOrganization?.firestoreDocumentId ?? "", userId: userId
                )
                // RULEBOOK 1.186.0 §11: pressed again after a delete that did not get to its end: the same plan is finished.
                do {
                    if let resumed = try await UserDeleteRun.resume(key: runKey) {
                        return await finishDelete(
                            of: user, shownName: shownName,
                            organizationId: firebaseBackend.currentOrganization?.firestoreDocumentId ?? "",
                            outcome: resumed, roster: unfoldedRosterRows
                        )
                    }
                } catch {
                    errorMessage = "Failed to delete user: \(error.localizedDescription)"
                    return nil
                }
                // RULEBOOK 1.10.0 §11: `canDeleteUser` / `userDeleteRefusal` first — nothing is written when refused.
                if let refusal = userDeleteRefusalMessage(targetUser: user, actingUser: currentUser) {
                    print("🔥🔥🔥 DEBUG: ❌ Delete blocked by userDeleteRefusal: \(refusal)")
                    errorMessage = refusal
                    return nil
                }
                // RULEBOOK 1.31.0 §11 `lineManagerChangeBlock`: a line manager is not deleted while anyone reports to them.
                if let blocked = lineManagerChangeBlockMessage(for: user, change: .delete) {
                    errorMessage = blocked
                    return nil
                }
                guard let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId else {
                    errorMessage = "Organization not loaded."
                    return nil
                }
                let rosterBeforeDelete = unfoldedRosterRows
                guard let actorUid = Auth.auth().currentUser?.uid else {
                    errorMessage = "Sign in again to delete this person."
                    return nil
                }
                let outcome: UserDeleteRun.Outcome
                // Historic bookings keep the stored `bookedBy` name (AGENTS rule 4); deleting the booker never
                // rewrites them.
                do {
                    let db = Firestore.firestore()
                    let orgRef = db.collection("organizations").document(organizationId)
                    let emailNormalized = user.email.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
                    let emailRaw = user.email.trimmingCharacters(in: .whitespacesAndNewlines)
                    // RULEBOOK 1.59.0 §11 (web `userStore.deleteUser`): the stored users document is the source of the
                    // person's former-person record (only what it carries — review of #370 M1). A failed read stops the
                    // delete (web `getDoc` throws); a record is never built from nothing.
                    let storedUser = try await db.collection("users").document(userId).getDocument(source: .server).data() ?? [:]
                    // Asked again with the company the account names now (web `deleteUser`): a list kept on this phone may not
                    // know it, and this company's details of them would go before the server refuses the account.
                    if let refusal = userDeleteRefusalMessage(
                        targetUser: user, actingUser: currentUser,
                        homeOrganizationId: organizationIdFromFirestore(storedUser["organizationId"])
                    ) {
                        errorMessage = refusal
                        return nil
                    }
                    // Web `deleteUser`: the person's ids for the row and booking reads are their own id and the stored
                    // `formerUserIds` (not same-email sibling documents). `userDeleteWrites` still gets the full person.
                    let ids = Self.deleteReadPersonIds(userId: userId, stored: storedUser)
                    // RULEBOOK 1.186.0 §11 (P812): who else in the company has this email, and whose its claim is, read now. As
                    // the other reads of this plan, when it cannot be read nothing is deleted.
                    var onEmail: CompanyAccountsOnEmail?
                    if !emailNormalized.isEmpty {
                        do {
                            onEmail = try await CompanyAccountsReader.read(
                                organizationId: organizationId, email: emailNormalized, everybody: true, personId: userId,
                                reads: .server(db)
                            )
                        } catch {
                            print("🔥🔥🔥 DEBUG: ❌ Delete stopped, accounts on the email not read: \(error.localizedDescription)")
                            errorMessage = CanonicalBusinessEngine.userDeleteEmailUnreadMessage
                            return nil
                        }
                    }
                    // Web `deleteUser` (Data health 2 Dec, review of #490): the person's Operatives / Managers rows,
                    // read from the server by every spelling of their email, by their own ids and by account link,
                    // then kept when they are theirs (`personRosterRowBelongs`). Server rows only; a failed row read
                    // stops the delete rather than guessing which rows are theirs.
                    let emailValues = PersonRosterRows.emailQueryValues([emailRaw, (storedUser["email"] as? String) ?? ""])
                    let linkIds = Array(PersonRosterRows.idSpellings(ids).prefix(30))
                    func rowsFor(_ collectionName: String) async throws -> [(id: String, data: [String: Any])] {
                        let base = orgRef.collection(collectionName)
                        var found: [(id: String, data: [String: Any])] = []
                        func add(_ id: String, _ data: [String: Any]) throws {
                            guard !id.isEmpty, !found.contains(where: { $0.id == id }) else { return }
                            guard let theirs = CanonicalBusinessEngine.personRosterRowBelongs(
                                id: id, data: data, personIds: ids, email: emailNormalized,
                                accounts: onEmail?.accounts, emailClaimUserId: onEmail?.emailClaimUserId
                            ) else { throw EmailClaimUnread() }
                            if theirs { found.append((id, data)) }
                        }
                        var queries: [Query] = []
                        if !emailValues.isEmpty { queries.append(base.whereField("email", in: Array(emailValues.prefix(30)))) }
                        if !linkIds.isEmpty {
                            for field in ["linkedUserId", "userId", "uid"] { queries.append(base.whereField(field, in: linkIds)) }
                        }
                        for query in queries {
                            let snap = try await query.getDocuments(source: .server)
                            for doc in snap.documents { try add(doc.documentID, doc.data()) }
                        }
                        for id in ids where !id.isEmpty && !id.contains("/") {
                            let own = try await base.document(id).getDocument(source: .server)
                            if own.exists { try add(id, own.data() ?? [:]) }
                        }
                        return found
                    }
                    let operativeRowsFound: [(id: String, data: [String: Any])]
                    let managerRowsFound: [(id: String, data: [String: Any])]
                    do {
                        operativeRowsFound = try await rowsFor("operatives")
                        managerRowsFound = try await rowsFor("managers")
                    } catch {
                        // RULEBOOK 1.188.0 (81): a row that is not seen would stay behind with its bookings.
                        print("🔥🔥🔥 DEBUG: ❌ Delete stopped, staff rows not read: \(error.localizedDescription)")
                        errorMessage = CanonicalBusinessEngine.userDeleteRowsUnreadMessage
                        return nil
                    }
                    // Labour and manager site bookings under any of the person's ids and their Operatives and Managers
                    // rows (review of #490: a manager site booking may be filed under a managers row id), in stored,
                    // upper and lower case, read from the server as web `deleteUser` does. The in-memory store may not
                    // hold them (an operatives manager under enforced reads loads only their jobs' bookings), which would
                    // leave future bookings orphaned.
                    let lookup = PersonRosterRows.idSpellings(ids + operativeRowsFound.map(\.id) + managerRowsFound.map(\.id))
                    var labourRows: [[String: Any]] = []
                    var managerRows: [[String: Any]] = []
                    for chunk in stride(from: 0, to: lookup.count, by: 30).map({ Array(lookup[$0..<min($0 + 30, lookup.count)]) }) where !chunk.isEmpty {
                        let labour = try await orgRef.collection("bookings").whereField("operativeId", in: chunk).getDocuments(source: .server)
                        for doc in labour.documents {
                            let date = (doc.data()["date"] as? Timestamp)?.dateValue() ?? .distantPast
                            labourRows.append(["id": doc.documentID, "operativeId": doc.data()["operativeId"] as? String ?? "", "dateMs": date.timeIntervalSince1970 * 1000])
                        }
                        let site = try await orgRef.collection("managerSiteBookings").whereField("userId", in: chunk).getDocuments(source: .server)
                        for doc in site.documents {
                            let date = (doc.data()["date"] as? Timestamp)?.dateValue() ?? .distantPast
                            managerRows.append(["id": doc.documentID, "userId": doc.data()["userId"] as? String ?? "", "dateMs": date.timeIntervalSince1970 * 1000])
                        }
                    }
                    // RULEBOOK 1.31.1 §16 (fourth review B-1): an operatives manager lists only the invitations they
                    // sent, so their query also names `invitedBy` (users id or sign-in email); an admin's names
                    // `organizationId` + `email` only (RULEBOOK 1.32.0 `invitationListConstraints`, the email as stored,
                    // both forms). A query the rules refuse is skipped (`invitationReadErrorIsSkippable`, in
                    // `InvitationDocument.fetch`); any other failure stops the delete before anything is written.
                    // `userDeleteWrites` decides what is removed.
                    let invitationLookups = InvitationDocument.lookupsForSignedInUser(
                        organizationId: organizationId,
                        email: emailRaw,
                        userStore: self
                    )
                    // RULEBOOK 1.34.0 §11: a ghost that was never invited has no email, so no invitation to look up.
                    var invitationRows: [[String: Any]] = []
                    if !emailRaw.isEmpty {
                        invitationRows = try await InvitationDocument
                            .fetch(invitationLookups, db: db, source: .server)
                            .rows
                            .map { ["id": $0.documentID, "email": ($0.data()["email"] as? String) ?? emailNormalized] }
                    }
                    let membersMap = firebaseBackend.organizationMembersSnapshot.flatMap {
                        organizationIdsMatch($0.organizationId, organizationId) ? $0.members : nil
                    }
                    // RULEBOOK 1.59.0 §11 (`formerPersonRecordNeeded`, `formerPersonRecordFields`): keep a former-person
                    // record when the person has bookings, leave, pay history or timesheets, so their old bookings read
                    // "Former: Jane Smith". Review of #370 (S1): only an admin writes the record of an invite placeholder
                    // (not signed up) or of an Operatives / Managers row; an Operatives manager's delete leaves those out
                    // and they are told.
                    let actorManagesOperatives = actorManagesOperativesOnly
                    let adminDelete = !actorManagesOperatives
                    let placeholder = (storedUser["passwordSet"] as? Bool) != true
                    let allPersonIds = PersonRosterRows.idSpellings(ids + operativeRowsFound.map(\.id) + managerRowsFound.map(\.id))
                    let keepFormer = await firebaseBackend.formerPersonNeeded(
                        organizationId: organizationId,
                        ids: allPersonIds,
                        bookings: labourRows.count,
                        managerSiteBookings: managerRows.count,
                        emails: [(storedUser["email"] as? String) ?? ""] + operativeRowsFound.map { ($0.data["email"] as? String) ?? "" }
                    )
                    var formerRecordSkipped = keepFormer && !adminDelete && (placeholder || !(operativeRowsFound.isEmpty && managerRowsFound.isEmpty))
                    let personRecordDue = keepFormer && (adminDelete || !placeholder)
                    let formerPerson: [String: Any]? = personRecordDue
                        ? CanonicalBusinessEngine.formerPersonRecordFields(
                            person: CanonicalBusinessEngine.formerPersonUserSource(id: userId, data: storedUser),
                            deletedBy: actorUid
                        )
                        : nil
                    // A record that was due but could not be built (an unusable id, no deleter, the script not
                    // answering) is not kept either — the deleter is told.
                    if personRecordDue && formerPerson == nil { formerRecordSkipped = true }
                    var formerRows: [String: Any] = [:]
                    if keepFormer && adminDelete {
                        for (collectionName, rows) in [("operatives", operativeRowsFound), ("managers", managerRowsFound)] {
                            for row in rows {
                                if let record = CanonicalBusinessEngine.formerPersonRecordFields(
                                    person: CanonicalBusinessEngine.formerPersonRowSource(id: row.id, data: row.data),
                                    deletedBy: actorUid
                                ) {
                                    formerRows["\(collectionName)/\(row.id)"] = record
                                } else {
                                    formerRecordSkipped = true
                                }
                            }
                        }
                    }
                    let input = Self.userDeleteInput(
                        organizationId: organizationId,
                        user: user,
                        actorUserId: actorUid,
                        roster: RulebookPeople.roster(organizationUsers),
                        bookings: labourRows,
                        managerSiteBookings: managerRows,
                        operativeRows: operativeRowsFound.map { PersonRosterRows.deleteRow(id: $0.id, data: $0.data) },
                        // Review of #490 (finding 3): only admins delete managers rows (firestore.rules), so an operatives
                        // manager's plan leaves them out — otherwise the whole row step is refused after users/{id} is gone.
                        managerRows: actorManagesOperatives ? [] : managerRowsFound.map { PersonRosterRows.deleteRow(id: $0.id, data: $0.data) },
                        invitations: invitationRows,
                        actorManagesOperatives: actorManagesOperatives,
                        members: membersMap,
                        formerPerson: formerPerson,
                        formerRows: formerRows,
                        onEmail: onEmail,
                        passwordSet: (storedUser["passwordSet"] as? Bool) == true
                    )
                    guard let steps = CanonicalBusinessEngine.callJSON("userDeleteWrites", arguments: [input]) as? [[String: Any]],
                          !steps.isEmpty else {
                        errorMessage = "Couldn't delete this person: the rules did not load. Try again."
                        return nil
                    }
                    // `userDeleteWrites`: one batch per step, in order; the account batch before the bookings and rows, so a
                    // refusal there leaves those as they were. A write marked `optional` (this company's `memberDetails` of
                    // them, a step of its own before the account since 1.195.0; the former-person record, the person's
                    // `memberNames` entry, this company's `memberLineManagers` record) never stops the delete, and a
                    // refused step is looked at on the server before it counts as refused (`UserDeleteRun`).
                    outcome = try await UserDeleteRun.start(
                        UserDeleteRun(
                            userId: userId, steps: steps, formerRecordSkipped: formerRecordSkipped, onEmail: onEmail,
                            io: .server(
                                db, organizationId: organizationId, userId: userId,
                                accountOrganizationId: storedUser["organizationId"] as? String
                            )
                        ),
                        key: runKey
                    )
                } catch {
                    print("🔥🔥🔥 DEBUG: ❌ Failed to delete user \(userName) from Firebase: \(error.localizedDescription)")
                    errorMessage = "Failed to delete user: \(error.localizedDescription)"
                    return nil
                }
                return await finishDelete(
                    of: user, shownName: shownName, organizationId: organizationId, outcome: outcome, roster: rosterBeforeDelete
                )
             }
             
    /// Saves display name, profile email, and phone; reconciles org `userEmails`; syncs linked operative / manager roster by **previous** email.
    /// When the signed-in user changes their own email, requests Firebase Auth **verify-before-update** so sign-in can move to the new address after they confirm.
    /// `emailChecked`: the screen asked `newEmailRefusal` for this email already, before its first write.
    func updateUserIdentityProfile(
        userId: String,
        firstName: String,
        surname: String,
        email: String,
        mobileNumber: String?,
        emailChecked: Bool = false,
        operativeStore: OperativeStore?
    ) async -> Bool {
        guard let firebaseBackend = firebaseBackend else { return false }
        guard let index = rosterIndex(for: userId) else { return false }
        // The company owner's name is changed by the owner only (RULEBOOK 1.31.0: the Super Admin edits their own profile).
        if isOrganizationCreator(userId: userId) && Auth.auth().currentUser?.uid != userId {
            errorMessage = "Could not save this name."
            return false
        }

        var updated = organizationUsers[index]
        let oldEmailNorm = updated.email.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedFirst = firstName.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSurname = surname.trimmingCharacters(in: .whitespacesAndNewlines)
        // Review of #442 (item 6): a name change is checked against `canWriteMemberName` before the first write (the
        // Auth email request, the users document, the entry), so a refused name never leaves the rest half saved.
        if (updated.firstName != trimmedFirst || updated.surname != trimmedSurname) && !canEditName(of: updated) {
            errorMessage = CanonicalBusinessEngine.memberNameRefusedMessage
            return false
        }
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let trimmedMobile = mobileNumber?.trimmingCharacters(in: .whitespacesAndNewlines)
        let mobileOut: String? = (trimmedMobile?.isEmpty == false) ? trimmedMobile : nil

        // A ghost (RULEBOOK 1.34.0 §11) has no email: only its names (and optional phone) change, on its own
        // users document and its own operatives row. The email fan-out below (same-email documents, the operatives
        // and managers rows on the previous email, the email claim) would match every no-email row, so it never runs.
        if updated.isGhost {
            return await updateGhostIdentity(
                index: index,
                userId: userId,
                firstName: trimmedFirst,
                surname: trimmedSurname,
                enteredEmail: trimmedEmail,
                mobileNumber: mobileOut,
                operativeStore: operativeStore
            )
        }

        guard !trimmedEmail.isEmpty else {
            errorMessage = "Email cannot be empty."
            return false
        }

        // RULEBOOK 1.12.0 §16: on their own users document a person changes `email` only to their signed-in Auth
        // email. So a self change asks Firebase Auth first (`sendEmailVerification(beforeUpdatingEmail:)`) and every
        // document keeps the current email; it moves to the new address only after Auth has changed
        // (`syncSignedInEmailToProfileIfNeeded` on the next sign-in). A refused request writes nothing.
        let requestedEmailChange = oldEmailNorm != trimmedEmail
        let before = updated
        // RULEBOOK 1.186.0 §11: an email a colleague in this company has is refused, also before a person's own new sign-in
        // address is sent its confirmation.
        if requestedEmailChange, !emailChecked,
           let refusal = await newEmailRefusal(for: before, firstName: trimmedFirst, surname: trimmedSurname, email: trimmedEmail) {
            errorMessage = refusal
            return false
        }
        let isSelf = Auth.auth().currentUser?.uid == userId
        var pendingSelfEmail: String?
        if requestedEmailChange && isSelf {
            // RULEBOOK 1.13.0 §14 `selfEmailChangeAction`: only a well-formed new address asks Auth to verify it.
            if CanonicalBusinessEngine.selfEmailChangeAction(storedEmail: oldEmailNorm, nextEmail: trimmedEmail) == .invalid {
                errorMessage = "Please enter a valid email address."
                return false
            }
            do {
                try await firebaseBackend.sendVerifyBeforeUpdateEmail(to: trimmedEmail)
                pendingSelfEmail = trimmedEmail
            } catch {
                errorMessage = "Could not change your sign-in email: \(error.localizedDescription)"
                print("🔥🔥🔥 DEBUG: verifyBeforeUpdateEmail failed: \(error)")
                return false
            }
        }
        let savedEmail = pendingSelfEmail == nil ? trimmedEmail : oldEmailNorm

        let organizationName = nameEditIsOrganizations(updated)
        updated = Self.withSavedName(updated, firstName: trimmedFirst, surname: trimmedSurname, organizationName: organizationName)
        updated.email = savedEmail
        updated.mobileNumber = mobileOut

        let emailChanged = oldEmailNorm != savedEmail
        let orgId = updated.organizationId
        let previousFirst = before.firstName
        let previousSurname = before.surname
        // What is a colleague's on the address stays as it is (`personIdentityWrites`): read before the first write, while
        // this person's own entries still have the name they had.
        let followers = await identityFollowers(
            of: before, firstName: trimmedFirst, surname: trimmedSurname, savedEmail: savedEmail, organizationId: orgId
        )
        var idsToPatch = Set(organizationUsers.filter { person in
            let email = person.email.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            // An empty email names nobody (ghosts, anonymised profiles; RULEBOOK 1.34.0).
            return !email.isEmpty && (email == oldEmailNorm || email == savedEmail)
        }.map(\.id)).intersection(followers.accountIds)
        idsToPatch.insert(userId)

        do {
            // The person's own users document first: if it is refused the save failed, and nothing else is written
            // (no other same-email document, no email claim, no Operatives row — web copies the row only after the
            // profile write succeeded; review of #349).
            for id in [userId] + idsToPatch.filter({ $0 != userId }).sorted() {
                do {
                    // Only the changed identity fields of each document (`userProfileWriteFields` against the row
                    // this device loaded for that id).
                    try await firebaseBackend.patchUserIdentity(
                        userId: id,
                        firstName: trimmedFirst,
                        surname: trimmedSurname,
                        email: savedEmail,
                        mobileNumber: mobileOut,
                        previous: organizationUsers.first(where: { $0.id == id })
                    )
                } catch {
                    if id == userId {
                        errorMessage = "Could not save profile: \(error.localizedDescription)"
                        print("🔥🔥🔥 DEBUG: identity patch refused for \(id): \(error)")
                        return false
                    }
                    print("🔥🔥🔥 DEBUG: identity patch skipped for \(id): \(error.localizedDescription)")
                }
            }
            if emailChanged {
                try await firebaseBackend.reconcileUserEmailIndex(
                    organizationId: orgId,
                    userId: userId,
                    oldEmailNormalized: oldEmailNorm,
                    newEmail: savedEmail,
                    oldClaimIsTheirs: followers.claimIsTheirs
                )
            }

            lastLinkedRowCopyError = nil
            if let opStore = operativeStore {
                // RULEBOOK 1.113 §11, §16: the saved profile (after the email decision, so a pending self email change
                // never moves the row's email) goes onto the person's own Operatives row only — `linkedRosterRowFor`
                // finds it, `linkedRosterRowProfileFields` says what to write. Never a row matched on the email alone.
                await copyProfileToLinkedOperativeRow(
                    organizationId: firebaseBackend.currentOrganization?.firestoreDocumentId ?? orgId,
                    saved: updated,
                    previousEmail: oldEmailNorm,
                    actor: Self.linkedRowActor(subjectUserId: userId, signedInUserId: Auth.auth().currentUser?.uid),
                    previousMobile: before.mobileNumber,
                    operativeStore: opStore
                )
                // 1.195.0: a number nobody changed stays on the row of somebody of another company: it may be the only one
                // this company has of them.
                let keepsRowMobile = before.otherCompanyDetails != nil && (before.mobileNumber ?? "") == (mobileOut ?? "")
                for mi in opStore.managers.indices where followers.managerRowIds.contains(opStore.managers[mi].firestoreDocumentId) {
                    opStore.managers[mi].email = savedEmail
                    opStore.managers[mi].firstName = trimmedFirst
                    opStore.managers[mi].lastName = trimmedSurname
                    if !keepsRowMobile { opStore.managers[mi].mobileNumber = mobileOut ?? "" }
                    opStore.managers[mi].updatedAt = Date()
                }
                if !followers.managerRowIds.isEmpty { do {
                    try await firebaseBackend.updateManagerIdentityInPlace(
                        organizationId: orgId,
                        rowIds: followers.managerRowIds,
                        firstName: trimmedFirst,
                        lastName: trimmedSurname,
                        email: savedEmail,
                        mobileNumber: keepsRowMobile ? nil : mobileOut ?? ""
                    )
                } catch {
                    print("🔥🔥🔥 DEBUG: manager identity update skipped: \(error.localizedDescription)")
                } }
            }

            var people = organizationUsers
            for offset in people.indices where idsToPatch.contains(people[offset].id) {
                people[offset] = Self.withSavedName(people[offset], firstName: trimmedFirst, surname: trimmedSurname, organizationName: nameEditIsOrganizations(people[offset]))
                people[offset].email = savedEmail
                people[offset].mobileNumber = mobileOut
            }
            // The list can have changed while the save was on its way: found again by the person.
            if let now = rosterIndex(for: userId), people.indices.contains(now) {
                people[now] = updated
            }
            organizationUsers = collapseRosterByEmail(people)
            identityRevision = IdentityRevision(
                userIds: idsToPatch,
                previousFirst: previousFirst,
                previousSurname: previousSurname,
                firstName: trimmedFirst,
                surname: trimmedSurname,
                email: savedEmail,
                mobile: mobileOut,
                savedAt: Date()
            )
            if let orgForRoster = firebaseBackend.currentOrganization?.firestoreDocumentId ?? Optional(updated.organizationId) {
                RosterRetention.save(organizationUsers, organizationId: orgForRoster)
            }
            if var cu = currentUser, cu.id == userId {
                cu = Self.withSavedName(cu, firstName: trimmedFirst, surname: trimmedSurname, organizationName: organizationName)
                cu.email = savedEmail
                cu.mobileNumber = mobileOut
                currentUser = cu
            }

            if let pendingSelfEmail {
                // Not an error: Firebase Auth emailed the confirmation link; the profile email moves after it.
                selfEmailChangeNotice = CanonicalBusinessEngine.selfEmailChangeSentMessage(pendingSelfEmail)
            }

            return true
        } catch {
            errorMessage = "Could not save profile: \(error.localizedDescription)"
            print("🔥🔥🔥 DEBUG: updateUserIdentityProfile error: \(error)")
            return false
        }
    }

    /// RULEBOOK 1.113 §11, §16 (web `userStore.syncLinkedOperative`): copies the saved profile onto the person's own
    /// `operatives` row through `UserStore.linkedRowCopy` with this phone's Firestore reads and write. The result's
    /// message (a failed or unanswered copy) is left in `lastLinkedRowCopyError`; it never undoes the profile save.
    /// `previousMobile` is the number the profile had before this save: taken off, it does not stay on the row (1.195.0).
    func copyProfileToLinkedOperativeRow(
        organizationId: String,
        saved: AppUser,
        previousEmail: String?,
        actor: RulebookLinkedRosterRowActor,
        previousMobile: String? = nil,
        operativeStore: OperativeStore
    ) async {
        guard let firebaseBackend else { return }
        let result = await Self.linkedRowCopy(
            organizationId: organizationId,
            saved: saved,
            // Every users document of the organisation (not the one-per-email fold): a second live account on the
            // same email is what makes the staff fallback refuse a shared-email row (review of #349).
            roster: unfoldedOrganizationUsers,
            rows: LinkedRosterRowContext.rowDocuments(operativeStore.operatives),
            previousEmail: previousEmail,
            actor: actor,
            signedInEmail: Auth.auth().currentUser?.email,
            // Before `platformConfig/app` has answered, as if `privatePay` were on: no pay key is written.
            // 1.189.0: nor for somebody whose own company is another one.
            privatePay: SecuritySwitchContext.privatePay || !SecuritySwitchContext.hasRead
                || OtherCompanyPay.isVisitor(saved, organizationId: organizationId),
            previousMobile: previousMobile,
            // The signed-in person's profile here can be this company's membership, which does not say their own company.
            homeOrganizationId: actor == .selfSave ? firebaseBackend.sharedUserOrganizationId : nil,
            io: Self.linkedRowIO(firebaseBackend)
        )
        if let message = result.message(actor: actor, name: saved.fullName) {
            lastLinkedRowCopyError = message
            print("🔥🔥🔥 DEBUG: linked operatives row copy for \(saved.id): \(result)")
        }
    }

    private static func linkedRowIO(_ firebaseBackend: FirebaseBackend) -> LinkedRowCopyIO {
        LinkedRowCopyIO(
            emailClaims: { org, emails in await firebaseBackend.linkedRowEmailClaims(organizationId: org, emails: emails) },
            storedRow: { org, rowId in try await firebaseBackend.storedOperativeRow(organizationId: org, rowId: rowId) },
            write: { org, rowId, write in
                try await firebaseBackend.applyLinkedOperativeRowWrite(organizationId: org, rowId: rowId, write: write)
            },
            emailsGivenHere: { org, userId in await firebaseBackend.emailsGivenHere(organizationId: org, userId: userId) }
        )
    }

    /// Who saved a profile: the person (My Profile, or their own Edit User) or staff.
    nonisolated static func linkedRowActor(subjectUserId: String, signedInUserId: String?) -> RulebookLinkedRosterRowActor {
        guard let signedInUserId, !signedInUserId.isEmpty else { return .staff }
        return signedInUserId.caseInsensitiveCompare(subjectUserId) == .orderedSame ? .selfSave : .staff
    }

    /// The profile → own Operatives row copy (web `syncLinkedOperative`), with its reads and write passed in. Order:
    /// operative mode only (web guard) → `userEmails` claims for the signed-in email (self), the person's email and
    /// the previous email (staff only) → `linkedRosterRowFor` → the stored row (gone → nothing) →
    /// `linkedRosterRowProfileFields` → one write. Nothing here decides which row or which fields.
    /// Somebody of another company who takes their own number off is asked about as the signed-in person here, as on the
    /// website, so `previousMobile` does not stay on their row; no detail of their account goes onto it.
    /// 1.195.0: a save by staff asks about somebody of another company as one of this company, so that a row linked to them,
    /// or on an email this company gave them, is theirs too. What goes onto the row is what this company keeps of them.
    /// `homeOrganizationId` is the company their account names, where `saved` may not say it (nil: as `saved` says).
    static func linkedRowCopy(
        organizationId: String,
        saved: AppUser,
        roster: [AppUser],
        rows: [[String: Any]],
        previousEmail: String?,
        actor: RulebookLinkedRosterRowActor,
        signedInEmail: String?,
        privatePay: Bool,
        activeHere: Bool? = nil,
        previousMobile: String? = nil,
        homeOrganizationId: String? = nil,
        io: LinkedRowCopyIO
    ) async -> LinkedRowCopyResult {
        guard saved.permissions.operativeMode else { return .notOperative }
        let signedIn: String? = actor == .selfSave
            ? (signedInEmail ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            : nil
        let home = [homeOrganizationId, saved.storedOrganizationId].compactMap { $0 }.first { !$0.isEmpty }
        var profile = LinkedRosterRowContext.profileDocument(saved)
        if actor == .selfSave, OtherCompanyPay.isVisitor(home: home, organizationId: organizationId),
           LinkedRosterRowContext.tookOffTheirNumber(saved, previousMobile: previousMobile) {
            profile = LinkedRosterRowContext.signedInHere(saved, organizationId: organizationId)
        }
        let answer = await linkedRowAnswer(
            organizationId: organizationId, saved: saved, profile: profile, home: home, roster: roster, rows: rows,
            previousEmail: previousEmail, actor: actor, signedInEmail: signedIn, io: io
        )
        let rowId: String
        switch answer {
        case .none: return .noRow
        case .unavailable: return .rulebookUnavailable
        case .row(let id): rowId = id
        }
        do {
            guard let stored = try await io.storedRow(organizationId, rowId) else { return .rowGone(rowId) }
            guard let write = CanonicalBusinessEngine.linkedRosterRowProfileFields(
                user: profile["data"] as? [String: Any] ?? [:],
                row: stored,
                actor: actor,
                privatePay: privatePay,
                organizationId: organizationId,
                homeOrganizationId: home,
                activeHere: activeHere,
                previousMobile: previousMobile
            ) else { return .rulebookUnavailable }
            guard !write.isEmpty else { return .nothingToWrite(rowId) }
            try await io.write(organizationId, rowId, write)
            return .written(rowId)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// Which row is the person's (`linkedRosterRowFor`), with the claims it is asked with: the lookup of every copy of a
    /// saved profile. `profile` is what is known of them, `home` the company their account names.
    static func linkedRowAnswer(
        organizationId: String,
        saved: AppUser,
        profile: [String: Any],
        home: String?,
        roster: [AppUser],
        rows: [[String: Any]],
        previousEmail: String?,
        actor: RulebookLinkedRosterRowActor,
        signedInEmail: String?,
        io: LinkedRowCopyIO
    ) async -> RulebookLinkedRosterRowAnswer {
        // Web passes the previous email on a staff save only (Edit User); My Profile passes none.
        let previous: String? = actor == .staff ? previousEmail : nil
        let staffSavesVisitor = actor == .staff && OtherCompanyPay.isVisitor(home: home, organizationId: organizationId)
        var onEntries: [String?] = []
        if staffSavesVisitor {
            onEntries = await io.emailsGivenHere(organizationId, saved.id)
            onEntries += LinkedRosterRowContext.emailsOnLinkedRows(rows, userId: saved.id)
        }
        let claims = await io.emailClaims(
            organizationId,
            LinkedRosterRowContext.claimEmails([signedInEmail, saved.email, previous] + onEntries)
        )
        var users = roster
            .filter { $0.id.caseInsensitiveCompare(saved.id) != .orderedSame }
            .map(LinkedRosterRowContext.profileDocument)
        var asked = profile
        if staffSavesVisitor, var data = asked["data"] as? [String: Any] {
            data["organizationId"] = organizationId
            asked["data"] = data
        }
        users.append(asked)
        return CanonicalBusinessEngine.linkedRosterRowFor(
            organizationId: organizationId,
            user: asked,
            rows: rows,
            users: users,
            emailClaims: claims,
            actor: actor,
            signedInEmail: signedInEmail,
            previousEmail: previous
        )
    }

    /// The entry a saved trade goes onto. 1.195.0 §11: of somebody of another company the one a saved name or mobile goes
    /// onto, so one linked to them, or on an email this company gave them, too; of everybody else as before.
    static func tradeTargetOperativeRow(
        for user: AppUser,
        organizationId: String,
        roster: [AppUser],
        in rows: [Operative],
        io: LinkedRowCopyIO
    ) async -> Operative? {
        guard OtherCompanyPay.isVisitor(user, organizationId: organizationId) else { return syncTargetOperativeRow(for: user, in: rows) }
        let answer = await linkedRowAnswer(
            organizationId: organizationId, saved: user, profile: LinkedRosterRowContext.profileDocument(user),
            home: user.storedOrganizationId, roster: roster, rows: LinkedRosterRowContext.rowDocuments(rows),
            previousEmail: nil, actor: .staff, signedInEmail: nil, io: io
        )
        guard case .row(let id) = answer else { return nil }
        return rows.first { $0.documentId == id }
    }

    /// My Profile's phone save, as web My Profile: one update of the person's own users document, then — only when it
    /// succeeded — the copy onto their own Operatives row as the person (actor `self`). No other users document and
    /// no managers row is touched. Returns false with `errorMessage` set when the profile was not saved.
    func updateOwnMobileNumber(_ mobileNumber: String, operativeStore: OperativeStore) async -> Bool {
        guard let firebaseBackend, let me = currentUser, !me.id.isEmpty else {
            errorMessage = "Could not save your mobile number. Open the company first, then try again."
            return false
        }
        // The signed-in person's own users document only (`me.id`), never a roster row found by an email fallback.
        let exactRow = organizationUsers.first { $0.id.caseInsensitiveCompare(me.id) == .orderedSame }
        let plan = Self.ownMobilePatch(me: me, exactRosterRow: exactRow, mobileNumber: mobileNumber)
        let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId ?? me.organizationId
        lastLinkedRowCopyError = nil
        let outcome = await Self.saveOwnProfileThenCopy(
            patchProfile: {
                // The account's own stored names and email (`userProfileWriteFields` against the same): only
                // `mobileNumber` changes.
                try await firebaseBackend.patchUserIdentity(
                    userId: plan.userId,
                    firstName: plan.firstName,
                    surname: plan.surname,
                    email: plan.email,
                    mobileNumber: plan.mobileNumber,
                    previous: plan.previous
                )
            },
            copyRow: {
                await self.copyProfileToLinkedOperativeRow(
                    organizationId: orgId,
                    saved: plan.saved,
                    previousEmail: nil,
                    actor: .selfSave,
                    previousMobile: plan.previous.mobileNumber,
                    operativeStore: operativeStore
                )
            }
        )
        if let failure = outcome {
            errorMessage = "Could not save your mobile number: \(failure)"
            return false
        }
        for offset in organizationUsers.indices where organizationUsers[offset].id.caseInsensitiveCompare(me.id) == .orderedSame {
            organizationUsers[offset].mobileNumber = plan.mobileNumber
        }
        if var cu = currentUser, cu.id == me.id {
            cu.mobileNumber = plan.mobileNumber
            currentUser = cu
        }
        identityRevision = IdentityRevision(
            userIds: [me.id],
            previousFirst: me.firstName,
            previousSurname: me.surname,
            firstName: me.firstName,
            surname: me.surname,
            email: me.email,
            mobile: plan.mobileNumber,
            savedAt: Date()
        )
        RosterRetention.save(organizationUsers, organizationId: orgId)
        return true
    }

    /// What My Profile's phone save writes (review of #349). The patch is the signed-in person's own users document
    /// (`me.id`), with the account's own stored names (`MemberNameOverlay.accountName`, never this company's name for
    /// them) and email, so only `mobileNumber` changes. `saved` (the row copy's profile) is `me` with the new phone;
    /// it takes this organisation's level only from the roster row with exactly `me.id`.
    struct OwnMobilePatch {
        var userId: String
        var firstName: String
        var surname: String
        var email: String
        var mobileNumber: String?
        /// `me` with its account name, for `patchUserIdentity`'s field diff.
        var previous: AppUser
        var saved: AppUser
    }

    static func ownMobilePatch(me: AppUser, exactRosterRow: AppUser?, mobileNumber: String) -> OwnMobilePatch {
        let trimmed = mobileNumber.trimmingCharacters(in: .whitespacesAndNewlines)
        let mobileOut: String? = trimmed.isEmpty ? nil : trimmed
        let account = MemberNameOverlay.accountName(me)
        var previous = me
        previous.firstName = account.firstName
        previous.surname = account.surname
        previous.orgNameOverlay = nil
        var saved = me
        saved.mobileNumber = mobileOut
        if let row = exactRosterRow, row.id.caseInsensitiveCompare(me.id) == .orderedSame {
            saved.permissions = row.permissions
            saved.role = row.role
            if saved.storedOrganizationId == nil { saved.storedOrganizationId = row.storedOrganizationId }
        }
        return OwnMobilePatch(
            userId: me.id,
            firstName: account.firstName,
            surname: account.surname,
            email: me.email,
            mobileNumber: mobileOut,
            previous: previous,
            saved: saved
        )
    }

    /// The profile write first; the row copy runs only after it succeeded (web awaits the users update first).
    /// Returns the profile write's error text, or nil when it was saved.
    static func saveOwnProfileThenCopy(
        patchProfile: () async throws -> Void,
        copyRow: () async -> Void
    ) async -> String? {
        do {
            try await patchProfile()
        } catch {
            return error.localizedDescription
        }
        await copyRow()
        return nil
    }

    /// The ghost branch of `updateUserIdentityProfile`: a partial update (`userProfileWriteFields` via
    /// `patchUserIdentity`, with write metadata) of `users/{ghostId}` only — names and phone, never `email` — and the
    /// ghost's own `operatives` row (`OperativeStore.operativeRow(for:)`), never a row matched on an empty email.
    /// A ghost gets an email only through Give app access (`ghostUpgradeWrites`).
    private func updateGhostIdentity(
        index: Int,
        userId: String,
        firstName: String,
        surname: String,
        enteredEmail: String,
        mobileNumber: String?,
        operativeStore: OperativeStore?
    ) async -> Bool {
        guard let firebaseBackend = firebaseBackend, organizationUsers.indices.contains(index) else { return false }
        let previous = organizationUsers[index]
        let storedEmail = previous.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !enteredEmail.isEmpty && enteredEmail != storedEmail {
            errorMessage = "A ghost has no email. Use \u{201C}\(CanonicalBusinessEngine.ghostUpgradeLabel)\u{201D} to invite them."
            return false
        }
        do {
            try await firebaseBackend.patchUserIdentity(
                userId: previous.id,
                firstName: firstName,
                surname: surname,
                email: previous.email,
                mobileNumber: mobileNumber,
                previous: previous
            )
        } catch {
            errorMessage = "Could not save profile: \(error.localizedDescription)"
            print("🔥🔥🔥 DEBUG: ghost identity patch failed for \(userId): \(error)")
            return false
        }
        if let opStore = operativeStore, var op = opStore.operativeRow(for: previous) {
            let phoneChanged = (op.phone ?? "") != (mobileNumber ?? "")
            if op.firstName != firstName || op.lastName != surname || phoneChanged {
                op.firstName = firstName
                op.lastName = surname
                op.phone = mobileNumber
                op.updatedAt = Date()
                await opStore.updateOperative(op, checkDuplicate: false)
            }
        }
        var updated = Self.withSavedName(previous, firstName: firstName, surname: surname, organizationName: nameEditIsOrganizations(previous))
        updated.mobileNumber = mobileNumber
        if organizationUsers.indices.contains(index), organizationUsers[index].id == previous.id {
            organizationUsers[index] = updated
        } else if let current = organizationUsers.firstIndex(where: { $0.id == previous.id }) {
            organizationUsers[current] = updated
        }
        identityRevision = IdentityRevision(
            userIds: [previous.id],
            previousFirst: previous.firstName,
            previousSurname: previous.surname,
            firstName: firstName,
            surname: surname,
            email: previous.email,
            mobile: mobileNumber,
            savedAt: Date()
        )
        if let orgForRoster = firebaseBackend.currentOrganization?.firestoreDocumentId ?? Optional(previous.organizationId) {
            RosterRetention.save(organizationUsers, organizationId: orgForRoster)
        }
        return true
    }

             /// RULEBOOK 1.174.0 §11 `homeCompanyEditRefusal`: what stops this save of a person from the open company, or nil.
             /// Each save asks before it writes. The person's own company is the one their account names, read now when
             /// this device does not hold it.
             /// 1.195.0: a detail the open company keeps of them itself (`memberDetailsWrites`) is no change of their account;
             /// it is refused only while this company's record of them is not read, or by who may not change it here.
             func otherCompanyEditRefusal(of user: AppUser, changedFields: [String]) async -> String? {
                 guard let firebaseBackend, !changedFields.isEmpty else { return nil }
                 // The signed-in person's profile can be the open company's membership, which does not name their own.
                 let own = user.id == currentUser?.id ? firebaseBackend.sharedUserOrganizationId : nil
                 let home = await firebaseBackend.homeOrganizationForNameEdit(userId: user.id, known: own ?? user.storedOrganizationId)
                 var changedFields = changedFields
                 do {
                     let asked = Dictionary(changedFields.map { ($0, true as Any) }, uniquingKeysWith: { first, _ in first })
                     if let split = try firebaseBackend.memberDetailsSplit(userId: user.id, homeOrganizationId: home, payload: asked) {
                         if let refusal = firebaseBackend.memberDetailsRefusal(split, userId: user.id, homeOrganizationId: home) { return refusal }
                         changedFields = split.account.keys.sorted()
                         // The switches an admin changes go on their membership here (`saveSwitchesHere`).
                         if currentUser?.isRosterAdmin == true, ownCompanyIsAnother(user) {
                             changedFields.removeAll { UserPermissions.rulebookFields.contains($0) }
                         }
                     }
                 } catch { return error.localizedDescription }
                 return CanonicalBusinessEngine.homeCompanyEditRefusal(
                     organizationId: firebaseBackend.currentOrganization?.firestoreDocumentId,
                     homeOrganizationId: home,
                     changedFields: changedFields,
                     firstName: user.firstName,
                     privatePay: SecuritySwitchContext.privatePay,
                     isSelf: user.id == currentUser?.id
                 )
             }

             func updateUserPermissions(
                 userId: String,
                 permissions: UserPermissions,
                 holidayStore: HolidayStore? = nil,
                 linkedOperativeUUID: UUID? = nil,
                 role: UserRole? = nil
             ) async -> Bool {
                 guard let firebaseBackend = firebaseBackend else { return false }
                 // A message from an earlier save must not be shown as the reason this one failed.
                 errorMessage = nil
                 // Change user type (`role`) is saved per company already, so only a toggle save is asked about.
                 if role == nil, let row = rosterRow(for: userId),
                    let refusal = await otherCompanyEditRefusal(
                        of: row,
                        changedFields: UserPermissionsDraftMerge.changedFields(from: row.permissions, to: permissions)
                    ) {
                     errorMessage = refusal
                     return false
                 }

                 do {
                     if let index = rosterIndex(for: userId) {
                         var updatedUser = organizationUsers[index]
                         let previousPermissions = updatedUser.permissions

                         if updatedUser.isSuperAdmin || isOrganizationCreator(userId: updatedUser.id) {
                             print("🔥🔥🔥 DEBUG: Cannot update permissions for the Super Admin")
                             errorMessage = "The Super Admin's account type cannot be changed here."
                             return false
                         }

                        // Skills catalogue is retired — never persist the flag as enabled.
                        var sanitized = permissions
                        sanitized.skills = false
                        let isSelfSave = Auth.auth().currentUser?.uid == userId
                        if isSelfSave {
                            sanitized.adminAccess = previousPermissions.adminAccess
                        }
                        // `sanitized.qualifications` is UI access only for the org catalogue.
                        // This method must not load/save organisations/.../qualifications or
                        // rewrite operative.qualifications when that flag changes.
                        updatedUser.permissions = sanitized
                        // Role follows Change user type. A toggle save must not invent a different role.
                        // A self save must not send role or admin privilege fields.
                        let previousRole = updatedUser.role
                        if let role, !isSelfSave {
                            updatedUser.role = role
                        }
                        let staffMaterialsAlwaysOn = updatedUser.isSuperAdmin
                            || sanitized.adminAccess
                            || updatedUser.role == .admin
                            || ((sanitized.manager || updatedUser.role == .manager) && !sanitized.operativeMode)
                        if staffMaterialsAlwaysOn {
                            updatedUser.permissions.materials = true
                            updatedUser.permissions.siteAudit = true
                        }

                        // 1.195.0 §11: somebody of another company keeps their account as it is.
                        let savesHere = role == nil && ownCompanyIsAnother(updatedUser)
                        if savesHere {
                            try await firebaseBackend.saveSwitchesHere(
                                of: organizationUsers[index],
                                changed: UserPermissionsDraftMerge.changedFields(from: previousPermissions, to: updatedUser.permissions),
                                shown: updatedUser.permissions
                            )
                        } else {
                            try await firebaseBackend.patchChangedUserPermissions(
                                userId: userId,
                                previous: previousPermissions,
                                updated: updatedUser.permissions,
                                previousRole: previousRole,
                                nextRole: isSelfSave ? nil : role
                            )
                        }
                         // A roster load that read the server before this write landed must not publish its
                         // older copy over the saved one (the person went back to their old role on screen).
                         invalidateInFlightRosterLoads()

                         let changesAccountType = !isSelfSave && !savesHere && (
                             (role != nil && role != previousRole)
                                 || updatedUser.permissions.adminAccess != previousPermissions.adminAccess
                                 || updatedUser.permissions.manager != previousPermissions.manager
                                 || updatedUser.permissions.operativeMode != previousPermissions.operativeMode
                         )
                         if changesAccountType {
                             // Read the saved document back from the server: the screen shows what was stored,
                             // never the value it asked for.
                             let orgId = normalizedOrganizationId(firebaseBackend.currentOrganization?.firestoreDocumentId ?? "")
                             switch await firebaseBackend.probeOrganizationUser(userId: userId, organizationId: orgId) {
                             case .present(let stored):
                                 var confirmed = stored
                                 confirmed.sameEmailUserIds = updatedUser.sameEmailUserIds
                                 if !UserTypeChangeReadBack.landed(
                                     expectedRole: isSelfSave ? nil : role,
                                     expected: updatedUser.permissions,
                                     stored: stored
                                 ) {
                                     if let current = rosterIndex(for: userId) {
                                         if organizationUsers[current].id == confirmed.id {
                                             organizationUsers[current] = confirmed
                                         } else {
                                             organizationUsers[current].role = confirmed.role
                                             organizationUsers[current].permissions = confirmed.permissions
                                         }
                                     }
                                     errorMessage = UserTypeChangeReadBack.notSavedMessage(stored: stored)
                                     NSLog("ROLE_CHANGE_NOT_STORED id=%@ role=%@ adminAccess=%@", userId, stored.role.rawValue, stored.permissions.adminAccess ? "true" : "false")
                                     return false
                                 }
                                 updatedUser = confirmed
                             case .confirmedMissing:
                                 errorMessage = "This person's profile no longer exists, so their account type was not changed."
                                 return false
                             case .permissionDenied, .unconfirmed:
                                 // The server accepted the write; only the read-back could not be made.
                                 NSLog("ROLE_CHANGE_READBACK_UNCONFIRMED id=%@", userId)
                             }
                             if let role, !isSelfSave {
                                 await patchSameEmailDocuments(
                                     of: updatedUser,
                                     permissions: updatedUser.permissions,
                                     role: role,
                                     organizationId: orgId
                                 )
                             }
                         }

                         // The roster may have been republished while the write was in flight: find the row again.
                         guard let savedIndex = rosterIndex(for: userId) else {
                             return true
                         }
                         // `rosterIndex` finds the person under any of their ids, so the row may be the other same-email
                         // document the fold kept. Replacing it with this document's copy would drop the kept id (and
                         // every booking stored under it would name nobody): only the saved type moves onto that row,
                         // as `changeAccountType` does.
                         if organizationUsers[savedIndex].id == updatedUser.id {
                             organizationUsers[savedIndex] = updatedUser
                         } else {
                             organizationUsers[savedIndex].role = updatedUser.role
                             organizationUsers[savedIndex].permissions = updatedUser.permissions
                         }
                         let saved = organizationUsers[savedIndex]
                         // The copy saved on this phone follows the stored role too: an organisation switch or a cold
                         // start paints this cache first, and a load that missed the person then kept the old role.
                         if let orgId = organizationUsersLoadOrganizationId {
                             RosterRetention.save(organizationUsers, organizationId: orgId)
                         }

                         // Never delete leave (owner decision 4 Nov): the change only affects future leave.

                         return true
                     }
                     errorMessage = "This person is not in the loaded user list. Pull to refresh and try again."
                     return false
                 } catch {
                     print("🔥🔥🔥 DEBUG: Error updating user permissions: \(error)")
                     errorMessage = error is SwitchesHereUnreadError ? error.localizedDescription : UserTypeChangeReadBack.writeRefusedMessage(error)
                     return false
                 }
             }

    /// One account as `accountTypeChangeWrites` reads the roster.
    static func accountTypeRosterRow(_ account: AppUser) -> [String: Any] {
        var row: [String: Any] = [
            "id": account.id, "email": account.email, "organizationId": account.storedOrganizationId ?? account.organizationId,
        ]
        if account.accountNamesNoCompany { row["accountNamesNoCompany"] = true }
        return row
    }

    /// RULEBOOK 1.11.0 / 1.12.2 §11: "Change user type" through `accountTypeChangeWrites` — every document that decides
    /// the type: `users/{uid}`, the same-email `users` documents of this organisation, `members.{uid}` and
    /// `users/{uid}/orgMemberships/{orgId}`, written as **one atomic batch** (`commitAccountTypeChangeWrites`, web
    /// `userStore.changeAccountType`). A profile of another company keeps its own document; only the members entry and
    /// the membership change (`note`). Refused for a Super Admin who would stop being an admin.
    /// `screenPermissions` are the toggles the sheet set; the plan applies `effectivePermissions` for the new level.
    ///
    /// The person is found under any of their ids (`rosterIndex(for:)`): the batch writes every same-email document, so
    /// the `rosterPeople` fold may keep the other document afterwards. After the commit the profile is read back from the
    /// server; a read-back that cannot be made is not an error (the batch was accepted).
    func changeAccountType(
        userId: String,
        kind: RulebookPermissionLevel,
        screenPermissions: UserPermissions,
        sheetToggles: [String: Bool]? = nil,
        holidayStore: HolidayStore? = nil,
        linkedOperativeUUID: UUID? = nil
    ) async -> (ok: Bool, note: String?) {
        errorMessage = nil
        guard let firebaseBackend, let personIndex = rosterIndex(for: userId) else {
            errorMessage = "This person is not in the loaded user list. Pull to refresh and try again."
            return (false, nil)
        }
        let person = organizationUsers[personIndex]
        if (person.isSuperAdmin || isOrganizationCreator(userId: person.id)) && kind != .admin {
            errorMessage = CanonicalBusinessEngine.constant("ACCOUNT_TYPE_SUPER_ADMIN_MESSAGE", as: String.self)
                ?? "The Super Admin's account type cannot be changed here."
            return (false, nil)
        }
        // RULEBOOK 1.31.0 §11 `lineManagerChangeBlock`: a line manager is not made an operative while anyone reports
        // to them; the refusal lists the reports.
        if let blocked = lineManagerChangeBlockMessage(for: person, change: .level(kind)) {
            errorMessage = blocked
            return (false, nil)
        }
        // The roster as it was before the change, for `jobManagerRemovalWrites` after it.
        let rosterBeforeChange = unfoldedRosterRows
        let orgId = normalizedOrganizationId(firebaseBackend.currentOrganization?.firestoreDocumentId ?? "")
        // The person as the plan reads them (web passes the stored document): every stored toggle, top level and nested,
        // so `accountTypeWritePermissions` keeps the saved toggles the new level cannot change.
        var personRow = RulebookPeople.person(person)
        for (key, value) in person.accountTypeSubject { personRow[key] = value }
        personRow["role"] = person.role.rawValue
        // `members.{uid}` and the membership go on the id the organisation's members map knows for this person (the
        // fold may show a same-email document with another id); the shown document is written as a same-email one.
        var membersMap = firebaseBackend.organizationMembersSnapshot.flatMap {
            organizationIdsMatch($0.organizationId, orgId) ? $0.members : nil
        }
        let planId = Self.membersKeyId(for: person, members: membersMap)
        personRow["id"] = planId
        // RULEBOOK 1.191.0 (point 97): the account as it is stored, never with the open company in its place. An account
        // that names no company is left alone: its level is the one on this company's list. A copy kept on this phone does
        // not say which it is, so the account is read then.
        var account = unfoldedOrganizationUsers.first { $0.id.caseInsensitiveCompare(planId) == .orderedSame } ?? person
        if account.storedOrganizationId == nil, !account.accountNamesNoCompany,
           case .present(let stored) = await firebaseBackend.probeOrganizationUser(userId: planId, organizationId: orgId) {
            account = stored
        }
        personRow["organizationId"] = account.accountOrganizationId
        // Somebody whose own company is another one: the switches of their membership here, read now, never the ones of
        // their account. Nothing is changed when it cannot be read.
        let isOfAnotherCompany = ownCompanyIsAnother(account)
        if isOfAnotherCompany {
            guard let held = await firebaseBackend.membershipSwitchesNow(userId: planId, organizationId: orgId) else {
                errorMessage = CanonicalBusinessEngine.companyDetailsUnreadMessage
                return (false, nil)
            }
            personRow = OrgMembershipSwitches.subject(personRow, holding: held)
        }
        // For those, and for somebody of another company, this company's own list and its creator decide: read when this
        // phone does not hold them, and nothing is changed when they cannot be read.
        var creatorUserId = firebaseBackend.currentOrganization?.creatorUserId ?? ""
        if !organizationIdsMatch(account.accountOrganizationId, orgId), membersMap == nil || creatorUserId.isEmpty {
            guard let list = await firebaseBackend.companyMemberListNow(organizationId: orgId) else {
                errorMessage = CanonicalBusinessEngine.companyDetailsUnreadMessage
                return (false, nil)
            }
            membersMap = list.members
            creatorUserId = list.creatorUserId
        }
        // The roster the plan scans for same-email documents of this organisation: RULEBOOK 1.31.0 the UNFOLDED users
        // documents (`unfoldedOrganizationUsers`), never the email fold; a document still missing is read here (its
        // own `organizationId` decides whether it is written).
        // RULEBOOK 1.197.0: a second account that names no company is never written (`accountNamesNoCompany`).
        var roster: [[String: Any]] = unfoldedOrganizationUsers.map { Self.accountTypeRosterRow($0) }
        for aliasId in ([person.id] + person.sameEmailUserIds) where aliasId.caseInsensitiveCompare(planId) != .orderedSame
            && !roster.contains(where: { ($0["id"] as? String)?.caseInsensitiveCompare(aliasId) == .orderedSame }) {
            guard case .present(let alias) = await firebaseBackend.probeOrganizationUser(userId: aliasId, organizationId: orgId),
                  !alias.isSuperAdmin else { continue }
            roster.append(Self.accountTypeRosterRow(alias))
        }
        guard let plan = CanonicalBusinessEngine.accountTypeChangeWrites(
            person: personRow,
            kind: kind,
            organizationId: orgId,
            roster: roster,
            // Only the toggles the sheet shows for the new level (web `changeAccountType` passes the sheet's values).
            // The whole map carried in-effect values for toggles the sheet does not show, so admin → manager wrote
            // `wholesalersOrderHistory: true` (an admin has it in effect) over a stored false.
            permissions: sheetToggles,
            members: membersMap,
            creatorUserId: creatorUserId
        ) else {
            errorMessage = "Could not work out the change. Nothing was changed."
            return (false, nil)
        }
        switch plan {
        case .refused(_, let message):
            errorMessage = message
            return (false, nil)
        case .ok(let role, let effective, let planned, let note):
            let writes = isOfAnotherCompany ? OrgMembershipSwitches.writingOnly(shown: sheetToggles, planned) : planned
            do {
                try await firebaseBackend.commitAccountTypeChangeWrites(
                    writes,
                    organizationId: orgId,
                    actorUserId: Auth.auth().currentUser?.uid
                )
            } catch {
                NSLog("ACCOUNT_TYPE_BATCH_REFUSED id=%@ %@", person.id, error.localizedDescription)
                errorMessage = UserTypeChangeReadBack.writeRefusedMessage(error)
                return (false, nil)
            }
            // A roster load that read the server before this batch landed must not publish its older copy over it.
            invalidateInFlightRosterLoads()

            let nextRole: UserRole = role == .admin ? .admin : role == .manager ? .manager : .operative
            let writesOwnProfile = writes.contains { write in
                if case .userProfile(let path, _) = write { return path.caseInsensitiveCompare("users/\(planId)") == .orderedSame }
                return false
            }
            var saved = person
            if writesOwnProfile {
                saved.role = nextRole
                saved.permissions = screenPermissions.applying(effective)
                // Read the saved document back from the server: the screen shows what was stored. The batch was
                // accepted, so a read-back that cannot be made (or a copy not yet caught up) is not an error.
                if case .present(let stored) = await firebaseBackend.probeOrganizationUser(userId: planId, organizationId: orgId) {
                    if UserTypeChangeReadBack.landed(expectedRole: nextRole, expected: saved.permissions, stored: stored) {
                        var confirmed = stored
                        confirmed.sameEmailUserIds = person.sameEmailUserIds
                        confirmed.formerUserIds = person.formerUserIds
                        saved = confirmed
                    } else {
                        NSLog("ROLE_CHANGE_READBACK_BEHIND id=%@ role=%@", person.id, stored.role.rawValue)
                    }
                }
                // The roster may have been republished (and re-folded) while the batch was in flight.
                if let index = rosterIndex(for: person.id) {
                    if organizationUsers[index].id == saved.id {
                        organizationUsers[index] = saved
                    } else {
                        organizationUsers[index].role = saved.role
                        organizationUsers[index].permissions = saved.permissions
                    }
                    if let rosterOrgId = organizationUsersLoadOrganizationId {
                        RosterRetention.save(organizationUsers, organizationId: rosterOrgId)
                    }
                }
            }

            // RULEBOOK 1.31.0 §11: made an operative → off every job they manage, admins told (`job_manager_removed`).
            // Admin ↔ manager keeps every job (`changeRemovesJobManager` is false).
            await removeFromManagedJobs(person, change: .level(kind), roster: rosterBeforeChange)
            // Never delete leave (owner decision 4 Nov): a type change only affects future leave.
            return (true, note)
        }
    }

    /// The switches "Change user type" starts from: the ones on the account, or, for somebody whose own company is another
    /// one, the ones of their membership here, read now.
    enum UserTypeSwitches: Equatable {
        case onAccount
        case here([String: Bool])
        case unread
    }

    /// Whether `userTypeSwitches` has something to read: their own company is another one, or this phone's copy of them does
    /// not say which company it is.
    func userTypeSwitchesNeedReading(_ person: AppUser) -> Bool {
        ownCompanyIsAnother(person) || (person.storedOrganizationId == nil && !person.accountNamesNoCompany)
    }

    func userTypeSwitches(userId: String) async -> UserTypeSwitches {
        guard let firebaseBackend, let person = rosterRow(for: userId) else { return .onAccount }
        let orgId = normalizedOrganizationId(firebaseBackend.currentOrganization?.firestoreDocumentId ?? "")
        let members = firebaseBackend.organizationMembersSnapshot.flatMap {
            organizationIdsMatch($0.organizationId, orgId) ? $0.members : nil
        }
        // The account `changeAccountType` writes for.
        let planId = Self.membersKeyId(for: person, members: members)
        var account = unfoldedOrganizationUsers.first { $0.id.caseInsensitiveCompare(planId) == .orderedSame } ?? person
        if account.storedOrganizationId == nil, !account.accountNamesNoCompany,
           case .present(let stored) = await firebaseBackend.probeOrganizationUser(userId: planId, organizationId: orgId) {
            account = stored
        }
        guard ownCompanyIsAnother(account) else { return .onAccount }
        return await firebaseBackend.membershipSwitchesNow(userId: planId, organizationId: orgId).map { UserTypeSwitches.here($0) } ?? .unread
    }

    /// The id of `person` that the organisation's `members` map is keyed by: the row's own id when the map has it (or
    /// the map is not loaded), else the first of the person's same-email ids that it has. Only picks which of the
    /// person's own document ids the `accountTypeChangeWrites` plan is built for.
    static func membersKeyId(for person: AppUser, members: [String: String]?) -> String {
        guard let members, !members.isEmpty else { return person.id }
        func isKey(_ candidate: String) -> Bool {
            members.keys.contains { $0.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(candidate) == .orderedSame }
        }
        if isKey(person.id) { return person.id }
        return person.sameEmailUserIds.first(where: isKey) ?? person.id
    }

    /// Ends every roster load already in flight: its result is ignored when it lands. The next load starts afresh.
    private func invalidateInFlightRosterLoads() {
        organizationUsersLoadGeneration += 1
        organizationUsersLoadInProgress = false
        lastOrganizationUsersLoadAt = nil
    }

    /// The person's other `users` documents with the same email in this organisation (`rosterPeople`
    /// `sameEmailUserIds`) get the same account type, so the document their own sign-in reads
    /// (`users/{auth uid}`) is not left on the old one. A document whose `organizationId` is another company is
    /// never written. A failure here is logged; the row the editor saved stays saved.
    private func patchSameEmailDocuments(
        of person: AppUser,
        permissions: UserPermissions,
        role: UserRole,
        organizationId: String
    ) async {
        guard let firebaseBackend, !organizationId.isEmpty else { return }
        for aliasId in person.sameEmailUserIds where aliasId.caseInsensitiveCompare(person.id) != .orderedSame {
            guard case .present(let alias) = await firebaseBackend.probeOrganizationUser(
                userId: aliasId,
                organizationId: organizationId
            ) else { continue }
            guard organizationIdsMatch(alias.organizationId, organizationId), !alias.isSuperAdmin else { continue }
            do {
                try await firebaseBackend.patchChangedUserPermissions(
                    userId: aliasId,
                    previous: alias.permissions,
                    updated: permissions,
                    previousRole: alias.role,
                    nextRole: role
                )
            } catch {
                NSLog("ROLE_CHANGE_ALIAS_SKIPPED id=%@ error=%@", aliasId, error.localizedDescription)
            }
        }
    }

    /// Persists annual leave entitlement on `users/{userId}` as a field-limited patch. The write does not include organizationId.
    func updateUserAnnualLeaveEntitlement(
        userId: String,
        daysPerYear: Double,
        startMonth: Int,
        endMonth: Int,
        carriesOver: Bool,
        yearAllowance: Double? = nil,
        yearAllowanceKey: String? = nil,
        writeYearAllowance: Bool = false,
        fields: Set<String>? = nil
    ) async -> Bool {
        guard let firebaseBackend = firebaseBackend else { return false }
        let changedFields = (fields.map { Array($0) } ?? CanonicalBusinessEngine.userAnnualLeaveFigureFields)
            + (writeYearAllowance ? ["annualLeaveYearAllowance"] : [])
        if let row = rosterRow(for: userId),
           let refusal = await otherCompanyEditRefusal(of: row, changedFields: changedFields) {
            errorMessage = refusal
            return false
        }
        guard let index = rosterIndex(for: userId) else { return false }
        var updated = organizationUsers[index]
        guard mayChangeEmploymentAndLeaveFields(of: updated) else { return false }
        let clampedDays = AnnualLeavePolicy.clampDaysPerYear(daysPerYear)
        let sm = AnnualLeavePolicy.clampMonth(startMonth)
        let em = AnnualLeavePolicy.clampMonth(endMonth)

        updated.annualLeaveDaysPerYear = clampedDays
        updated.annualLeaveYearStartMonth = sm
        updated.annualLeaveYearEndMonth = em
        updated.annualLeaveCarriesOver = carriesOver
        if writeYearAllowance {
            updated.annualLeaveYearAllowance = yearAllowance
            updated.annualLeaveYearAllowanceKey = yearAllowanceKey
        }

        do {
            let canPatchLeave = hasAdminAccess()
                || (isActingManagerOperativeManagementOnly()
                    && (updated.permissions.operativeMode || updated.role == .operative))
            guard canPatchLeave else { return false }
            try await firebaseBackend.updateAnnualLeaveEntitlement(
                userId: userId,
                daysPerYear: clampedDays,
                startMonth: sm,
                endMonth: em,
                carriesOver: carriesOver,
                yearAllowance: yearAllowance,
                yearAllowanceKey: yearAllowanceKey,
                writeYearAllowance: writeYearAllowance,
                fields: fields
            )
            organizationUsers[index] = updated
            if var cu = currentUser, cu.id == userId {
                cu.annualLeaveDaysPerYear = clampedDays
                cu.annualLeaveYearStartMonth = sm
                cu.annualLeaveYearEndMonth = em
                cu.annualLeaveCarriesOver = carriesOver
                if writeYearAllowance {
                    cu.annualLeaveYearAllowance = yearAllowance
                    cu.annualLeaveYearAllowanceKey = yearAllowanceKey
                }
                currentUser = cu
            }
            return true
        } catch {
            print("🔥🔥🔥 DEBUG: updateUserAnnualLeaveEntitlement error: \(error)")
            errorMessage = "Could not save annual leave settings: \(error.localizedDescription)"
            return false
        }
    }

    /// Persists `annualLeaveEnabled` on `users/{userId}` as a field-limited patch. The write does not include organizationId.
    /// RULEBOOK 1.13.0 §4.4: an admin sets or clears `users/{uid}.employmentStartDate` (`YYYY-MM-DD`); the leave year
    /// joined is pro rata from it (`annualLeaveBalance` `employmentStartDayKey`).
    func updateUserEmploymentStartDate(userId: String, dayKey: String?) async -> Bool {
        guard let firebaseBackend, hasAdminAccess() else { return false }
        if let row = rosterRow(for: userId),
           let refusal = await otherCompanyEditRefusal(of: row, changedFields: ["employmentStartDate"]) {
            errorMessage = refusal
            return false
        }
        do {
            try await firebaseBackend.updateEmploymentStartDate(userId: userId, dayKey: dayKey)
            if let index = rosterIndex(for: userId) {
                organizationUsers[index].employmentStartDate = dayKey
            }
            if var me = currentUser, me.id == userId {
                me.employmentStartDate = dayKey
                currentUser = me
            }
            return true
        } catch {
            errorMessage = "Could not save the start date: \(error.localizedDescription)"
            return false
        }
    }

    func updateUserAnnualLeaveEnabled(userId: String, enabled: Bool) async -> Bool {
        guard let firebaseBackend = firebaseBackend else { return false }
        if let row = rosterRow(for: userId),
           let refusal = await otherCompanyEditRefusal(of: row, changedFields: ["annualLeaveEnabled"]) {
            errorMessage = refusal
            return false
        }
        guard let index = rosterIndex(for: userId) else { return false }
        var updated = organizationUsers[index]
        guard mayChangeEmploymentAndLeaveFields(of: updated) else { return false }

        updated.annualLeaveEnabled = enabled

        do {
            let canPatchLeave = hasAdminAccess()
                || (isActingManagerOperativeManagementOnly()
                    && (updated.permissions.operativeMode || updated.role == .operative))
            guard canPatchLeave else { return false }
            try await firebaseBackend.updateAnnualLeaveEnabled(userId: userId, enabled: enabled)
            organizationUsers[index] = updated
            if var cu = currentUser, cu.id == userId {
                cu.annualLeaveEnabled = enabled
                currentUser = cu
            }
            return true
        } catch {
            print("🔥🔥🔥 DEBUG: updateUserAnnualLeaveEnabled error: \(error)")
            errorMessage = "Could not save annual leave access: \(error.localizedDescription)"
            return false
        }
    }

    /// `user` as saving `employmentType` leaves them (`applyEmploymentTypeChange`): Timesheets follows the type.
    private static func withEmploymentType(_ employmentType: EmploymentType, on user: AppUser, effectiveAt: Date?) -> AppUser? {
        guard let change = CanonicalBusinessEngine.applyEmploymentTypeChange(
            previousType: user.employmentType.rawValue,
            nextType: employmentType.rawValue,
            previousTransitionFrom: user.employmentTypeTransitionFrom?.rawValue,
            previousEffectiveAt: user.employmentTypeEffectiveAt,
            effectiveAt: effectiveAt
        ) else { return nil }
        var updated = user
        updated.employmentType = EmploymentType.fromCanonical(change.employmentType)
        updated.employmentTypeTransitionFrom = change.employmentTypeTransitionFrom.map { EmploymentType.fromCanonical($0) }
        updated.employmentTypeEffectiveAt = change.employmentTypeEffectiveAt
        // 1.189.0: of somebody whose own company is another one the type is this company's; Timesheets on or off stays as it
        // is (their account, or since 1.195.0 this company's own record), as on the website.
        guard user.otherCompanyPay == nil else {
            updated.otherCompanyPay?.typeNotChosen = false
            return updated
        }
        updated.timesheetsEnabled = updated.employmentType(on: Date()) == .selfEmployed
        return updated
    }

    /// Whether saving this employment type also switches Timesheets on or off on the person's account (admin saves).
    func employmentTypeChangeSwitchesTimesheets(for user: AppUser, employmentType: EmploymentType, effectiveAt: Date?) -> Bool {
        guard hasAdminAccess(),
              let next = Self.withEmploymentType(employmentType, on: user, effectiveAt: effectiveAt) else { return false }
        return next.timesheetsEnabled != user.timesheetsEnabled
    }

    func updateUserEmploymentType(userId: String, employmentType: EmploymentType, effectiveAt: Date? = nil) async -> Bool {
        guard let firebaseBackend = firebaseBackend else { return false }
        guard let storedRow = rosterRow(for: userId) else { return false }
        // RULEBOOK 1.26.1 §8 `CanonicalBusinessEngine.payEditorStartingValues`: the previous employment type is the
        // pay editor's record (the pay profile while `privatePay` is on; the users document as stored while it is off).
        var updated = await payEditorRecord(for: storedRow)
        let opened = updated
        // 1.189.0: this company's pay for them could not be read, so nothing is saved over it.
        if let refusal = OtherCompanyPay.saveRefusal(opened) {
            errorMessage = refusal
            return false
        }
        guard let index = rosterIndex(for: userId) else { return false }
        guard mayChangeEmploymentAndLeaveFields(of: updated) else { return false }
        // RULEBOOK §8: employment type is pay, so it follows `canChangePersonPay`.
        guard canChangePay(of: updated) else {
            errorMessage = Self.payChangeRefusedMessage
            return false
        }
        guard let changed = Self.withEmploymentType(employmentType, on: updated, effectiveAt: effectiveAt) else {
            errorMessage = "Could not save employment type."
            return false
        }
        updated = changed

        do {
            if hasAdminAccess() {
                let previousTimesheets = organizationUsers[index].timesheetsEnabled
                try await firebaseBackend.updateUserEmploymentType(
                    userId: userId,
                    employmentType: updated.employmentType,
                    transitionFrom: updated.employmentTypeTransitionFrom,
                    effectiveAt: updated.employmentTypeEffectiveAt,
                    timesheetsEnabled: updated.timesheetsEnabled == previousTimesheets ? nil : updated.timesheetsEnabled
                )
            } else if isActingManagerOperativeManagementOnly(),
                      updated.permissions.operativeMode || updated.role == .operative {
                try await firebaseBackend.updateUserEmploymentType(
                    userId: userId,
                    employmentType: employmentType,
                    transitionFrom: updated.employmentTypeTransitionFrom,
                    effectiveAt: updated.employmentTypeEffectiveAt
                )
            } else {
                return false
            }
            organizationUsers[index] = Self.rosterCopy(saved: updated, opened: opened, listed: organizationUsers[index])
            if var cu = currentUser, cu.id == userId {
                cu.employmentType = updated.employmentType
                cu.employmentTypeTransitionFrom = updated.employmentTypeTransitionFrom
                cu.employmentTypeEffectiveAt = updated.employmentTypeEffectiveAt
                cu.timesheetsEnabled = updated.timesheetsEnabled
                currentUser = cu
            }
            return true
        } catch {
            print("🔥🔥🔥 DEBUG: updateUserEmploymentType error: \(error)")
            errorMessage = "Could not save employment type: \(error.localizedDescription)"
            return false
        }
    }

             /// Updates the line manager and the rate on the user account (RULEBOOK §8, §11).
             /// Only someone who may change this person's pay (`canChangePersonPay`) can change either; anyone else
             /// gets a clear error and nothing is written. The rate keeps the person's stored `payBasis`: the single
             /// rate field edits that basis's amount, and the save writes `payBasis` plus that one amount.
             func updateOperativeProfileFields(
                for user: AppUser,
                assignedManagerUserId: String?,
                assignedManagerUserIds: [String]? = nil,
                hasNoLineManager: Bool? = nil,
                dayRate: Double?,
                operativeStore: OperativeStore?,
                dayRateEffectiveAt: Date? = nil,
                updateDayRate: Bool = true,
                mayChangeLineManager: Bool = true
             ) async -> Bool {
                guard let firebaseBackend = firebaseBackend else { return false }
                guard organizationUsers.contains(where: { $0.id == user.id }) else { return false }
                // RULEBOOK 1.26.1 §8 `CanonicalBusinessEngine.payEditorStartingValues`: the save baseline (the "rate
                // changed?" test and the rate-history previous row) is the editor's record, never a stale users rate.
                let original = await payEditorRecord(for: organizationUsers.first(where: { $0.id == user.id }) ?? user)
                guard let index = organizationUsers.firstIndex(where: { $0.id == user.id }) else { return false }
                var updatedUser = original
                guard updatedUser.permissions.operativeMode || updatedUser.role == .operative || updatedUser.permissions.manager || updatedUser.role == .manager || updatedUser.permissions.adminAccess || updatedUser.role == .admin else { return false }
                // RULEBOOK 1.33.0 §11 `canChangeLineManager`: someone who may not change the line manager (an
                // Operatives manager on a signed-up operative) never touches the line-manager fields, so a pay-only save
                // is not refused by the rules' `lineManagersUnchanged` check.
                if mayChangeLineManager {
                    if let hasNoLineManager {
                        updatedUser.setNoLineManager(hasNoLineManager)
                    }
                    let managerIds = (assignedManagerUserIds ?? assignedManagerUserId.map { [$0] } ?? [])
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    if !updatedUser.hasNoLineManager {
                        if managerIds.contains(updatedUser.id) {
                            errorMessage = "A user cannot be their own line manager."
                            return false
                        }
                        // Stored order first, new ids sorted: the rules compare the list element by element.
                        updatedUser.setLineManagerUserIds(
                            original.stableLineManagerOrder(selected: managerIds)
                        )
                    }
                }
                let previousPay = Self.storedPay(of: original)
                let dayRateChanged = updateDayRate && previousPay.amount != dayRate
                let lineManagerChanged = mayChangeLineManager
                    && (Set(updatedUser.lineManagerUserIds) != Set(original.lineManagerUserIds)
                        || updatedUser.hasNoLineManager != original.hasNoLineManager)
                // `user` holds the pay the page opened with (`payBaselineUser`), `original` the pay stored now.
                let basisRefusal = updateDayRate ? Self.payBasisChangedRefusal(opened: user, stored: original) : nil
                guard dayRateChanged || lineManagerChanged || basisRefusal != nil else { return true }
                guard canChangePay(of: original) else {
                    errorMessage = Self.payChangeRefusedMessage
                    return false
                }
                if dayRateChanged, let refusal = OtherCompanyPay.saveRefusal(original) {
                    errorMessage = refusal
                    return false
                }
                if let basisRefusal {
                    errorMessage = basisRefusal
                    return false
                }
                // RULEBOOK 1.88.0 §8, §11 `orgLineManagerEditTarget`: in the person's home company the line manager is
                // saved on their users document (as before); in any other company it is this company's own line
                // manager for them, its record `organizations/{orgId}/memberLineManagers/{uid}` (admins only), never
                // the membership and never the users document. An unknown home refuses the change rather than write it
                // to the wrong company.
                let openOrganizationId = firebaseBackend.currentOrganization?.firestoreDocumentId ?? ""
                let lineManagerTarget: String? = lineManagerChanged
                    ? CanonicalBusinessEngine.orgLineManagerEditTarget(
                        organizationId: openOrganizationId,
                        homeOrganizationId: original.storedOrganizationId
                    )
                    : "users"
                if lineManagerChanged && lineManagerTarget == nil {
                    errorMessage = CanonicalBusinessEngine.orgLineManagerHomeUnknownMessage
                    return false
                }
                let lineManagerOnRecord = lineManagerChanged && lineManagerTarget == "record"
                var lineManagerRecord: [String: Any]?
                if lineManagerOnRecord {
                    let noLineManager = hasNoLineManager ?? updatedUser.hasNoLineManager
                    guard !openOrganizationId.isEmpty,
                          let fields = CanonicalBusinessEngine.memberLineManagerWriteFields(
                              assignedManagerUserIds: noLineManager ? [] : updatedUser.lineManagerUserIds,
                              assignedManagerUserId: noLineManager ? nil : updatedUser.lineManagerUserIds.first,
                              hasNoLineManager: noLineManager,
                              writerUserId: Auth.auth().currentUser?.uid
                          ) else {
                        errorMessage = CanonicalBusinessEngine.orgLineManagerHomeUnknownMessage
                        return false
                    }
                    lineManagerRecord = fields
                }
                if dayRateChanged {
                    Self.applyStoredPay(to: &updatedUser, basis: previousPay.basis, amount: dayRate)
                }

                var historyRows: [CanonicalBusinessEngine.CanonicalPayRateHistoryWrite] = []
                if dayRateChanged, let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId {
                    // The person's own `operatives` row (`personDedupeKey`), never the first no-email row for a
                    // ghost (RULEBOOK 1.34.0); no row → no `operativeId` on the history row (users id only).
                    let linkedOperativeId = operativeStore?.operativeRow(for: updatedUser)?.id
                    let change = await payRateChangeRows(
                        organizationId: orgId,
                        user: updatedUser,
                        operativeId: linkedOperativeId,
                        previous: previousPay,
                        nextAmount: dayRate,
                        nextBasis: previousPay.basis,
                        effectiveAt: dayRateEffectiveAt ?? Date()
                    )
                    if let refusal = change.refusal {
                        errorMessage = refusal
                        return false
                    }
                    historyRows = change.rows
                }
                do {
                    // RULEBOOK 1.10.0 §8: the profile and its `payRateChangeWrites` rows in one batch; RULEBOOK 1.88.0:
                    // a visiting member's line manager here goes in the same batch as its `memberLineManagers` record.
                    try await firebaseBackend.updateOperativeProfileMetadata(
                        userId: updatedUser.id,
                        assignedManagerUserId: updatedUser.assignedManagerUserId,
                        assignedManagerUserIds: updatedUser.lineManagerUserIds,
                        hasNoLineManager: hasNoLineManager ?? updatedUser.hasNoLineManager,
                        dayRate: dayRate,
                        updateDayRate: dayRateChanged,
                        // Unchanged, not ours to change, or saved on this company's record (1.88.0): leave the
                        // line-manager keys out of the users document write entirely.
                        writeLineManager: lineManagerChanged && !lineManagerOnRecord,
                        payBasis: previousPay.basis,
                        historyRows: historyRows,
                        memberLineManagerRecord: lineManagerRecord.map { (organizationId: openOrganizationId, fields: $0) }
                    )
                    if let lineManagerRecord { noteOrgLineManagerSaved(userId: updatedUser.id, record: lineManagerRecord) }
                    // Mirror (web writes the same one). Never read over users/{uid}; best effort.
                    let mirrored = Self.storedPay(of: updatedUser)
                    try? await firebaseBackend.saveOperativeProfileMetadataFallback(
                        // The row of somebody of another company names that company; their pay here is never put there.
                        organizationId: updatedUser.otherCompanyPay == nil ? updatedUser.organizationId : openOrganizationId,
                        userId: updatedUser.id,
                        assignedManagerUserId: updatedUser.assignedManagerUserId,
                        dayRate: mirrored.amount,
                        payBasis: mirrored.basis
                    )
                    organizationUsers[index] = Self.rosterCopy(saved: updatedUser, opened: original, listed: organizationUsers[index])
                    if let operativeStore {
                        await syncActiveOperativesWithUserAccounts(operativeStore: operativeStore)
                    }
                    await loadOrganizationUsers(forceRefresh: true)
                    return true
                } catch {
                    // No fallback write and no on-device copy: the server refused, so nothing changed.
                    errorMessage = Self.isPermissionDenied(error)
                        ? Self.payChangeRefusedMessage
                        : "Failed to update operative profile fields: \(error.localizedDescription)"
                    print("🔥🔥🔥 DEBUG: Error updating operative profile fields: \(error)")
                    return false
                }
             }

    // MARK: - Pay (RULEBOOK §8)

    static let payChangeRefusedMessage = "You don't have permission to change this person's pay or line manager. Nothing was saved."

    /// `canChangePersonPay` for the signed-in account, from its real document (as the security rules see it,
    /// not role testing). `subject` nil is an operative catalogue row with no account.
    func canChangePay(of subject: AppUser?) -> Bool {
        canChangePay(
            subjectUserId: subject?.id,
            subjectIsOperative: subject?.isPaySubjectOperative ?? true,
            otherCompanyPerson: subject.map { ownCompanyIsAnother($0) } ?? false
        )
    }

    /// `canChangePersonPay` for a person Add User is about to create (no id yet; web passes `''`).
    func canChangePayOfNewPerson(isOperative: Bool) -> Bool {
        canChangePay(subjectUserId: "", subjectIsOperative: isOperative)
    }

    private func canChangePay(subjectUserId: String?, subjectIsOperative: Bool, otherCompanyPerson: Bool = false) -> Bool {
        guard let writer = currentUser else { return false }
        return CanonicalBusinessEngine.canChangePersonPay(
            writerUserId: Auth.auth().currentUser?.uid ?? writer.id,
            writerIsPlatformOwner: AppUser.isPlatformOwnerEmail(writer.email),
            writerIsAdmin: writer.isSuperAdmin || writer.permissions.adminAccess
                || (writer.role == .admin && !writer.permissions.operativeMode),
            writerIsManager: writer.permissions.manager || writer.role == .manager,
            // The rules refuse the pay of an Operatives manager whose own company is another one.
            writerHasOperativesAccess: writer.permissions.operatives && !visitsAsOperativesManager(writer),
            writerIsOperativeMode: writer.permissions.operativeMode,
            subjectUserId: subjectUserId,
            subjectIsOperative: subjectIsOperative,
            otherCompanyPerson: otherCompanyPerson
        )
    }

    /// The stored basis (`day` / `hourly`) and its amount, read with `readStoredRates`.
    static func storedPay(of user: AppUser) -> (basis: String, amount: Double?) {
        let stored = CanonicalBusinessEngine.readStoredRates(
            payBasis: user.payBasis,
            dayRate: user.dayRate,
            hourlyRate: user.hourlyRate
        )
        let basis = stored?.payBasis == "hourly" ? "hourly" : "day"
        let amount = basis == "hourly" ? stored?.hourlyRate : stored?.dayRate
        return (basis, amount)
    }

    /// Why a rate typed for `opened`, the person as the page opened with them, is not saved: a colleague has since changed
    /// how they are paid (`stored`), so a day rate would be saved per hour, or an hourly one per day. The sentence is the
    /// website's own in Edit user. Nil when the basis is the same.
    static func payBasisChangedRefusal(opened: AppUser, stored: AppUser) -> String? {
        guard storedPay(of: opened).basis != storedPay(of: stored).basis else { return nil }
        return "Pay settings changed while this form was open and could not be reloaded. Reopen this person before saving."
    }

    /// `amount` as the person's rate, on the basis they have.
    static func applyRate(_ amount: Double?, to user: inout AppUser) {
        applyStoredPay(to: &user, basis: storedPay(of: user).basis, amount: amount)
    }

    /// The in-memory copy after a rate save: `payBasis` plus exactly one amount (`exclusiveRates`).
    static func applyStoredPay(to user: inout AppUser, basis: String, amount: Double?) {
        guard let amount else {
            user.payBasis = nil
            user.dayRate = nil
            user.hourlyRate = nil
            return
        }
        let pay = CanonicalBusinessEngine.exclusiveRates(
            payBasis: basis,
            dayRate: basis == "hourly" ? nil : amount,
            hourlyRate: basis == "hourly" ? amount : nil
        )
        user.payBasis = pay?.payBasis ?? basis
        user.dayRate = (pay?.payBasis ?? basis) == "hourly" ? nil : (pay?.dayRate ?? amount)
        user.hourlyRate = (pay?.payBasis ?? basis) == "hourly" ? (pay?.hourlyRate ?? amount) : nil
    }

    private static func isPermissionDenied(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == "FIRFirestoreErrorDomain" && nsError.code == 7
    }

    /// RULEBOOK 1.10.0 §8 `payRateChangeWrites`: the `operativeDayRateHistory` rows a rate change writes in the
    /// profile's batch (a seed row only when the person's history loaded and is empty; a "rate cleared" row when a
    /// rate is cleared). A failed history load refuses the save (`refusal`), never counted as empty history.
    private func payRateChangeRows(
        organizationId: String,
        user: AppUser,
        operativeId: UUID?,
        previous: (basis: String, amount: Double?),
        nextAmount: Double?,
        nextBasis: String,
        effectiveAt: Date
    ) async -> (rows: [CanonicalBusinessEngine.CanonicalPayRateHistoryWrite], refusal: String?) {
        guard let firebaseBackend else { return ([], nil) }
        var historyIds: [String]?
        if let collection = try? await firebaseBackend.loadOperativeDayRateHistory(organizationId: organizationId) {
            // The person's loaded rows (any of their ids, or their operative row).
            var ids = Set<String>()
            for personId in RulebookPeople.ownerIds(for: user, users: organizationUsers) {
                for entry in collection.mergedEntries(userId: personId, operativeId: nil) { ids.insert(entry.documentId ?? entry.id.uuidString) }
            }
            for entry in collection.mergedEntries(userId: nil, operativeId: operativeId) { ids.insert(entry.documentId ?? entry.id.uuidString) }
            historyIds = Array(ids).sorted()
        }
        guard let result = CanonicalBusinessEngine.payRateChangeWrites(
            userId: user.id,
            operativeId: operativeId.flatMap { Booking.storedOperativeId(for: $0) },
            previous: (previous.amount, previous.basis == "hourly" ? "hourly" : "day"),
            next: (nextAmount, nextBasis == "hourly" ? "hourly" : "day"),
            historyRowIds: historyIds,
            effective: effectiveAt,
            seedEffective: user.createdAt
        ) else {
            return ([], "Couldn't save the rate: the pay rules did not load. Try again.")
        }
        // Not read because of a day no calendar has: say whose rate it is.
        let refusal = result.refusal.map {
            historyIds == nil ? StoredDateReads.adding(to: $0, ["operativeDayRateHistory"], organizationId: organizationId) : $0
        }
        return (result.rows, refusal)
    }
    
    /// Persists trade type on the user document and mirrors it to linked operative or manager roster rows (matched by email).
    /// Uploads a new profile image and writes `profilePhotoURL` on the user document.
    func updateUserProfilePhoto(for user: AppUser, image: UIImage) async -> Bool {
        guard let firebaseBackend = firebaseBackend else { return false }
        guard let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId else {
            errorMessage = "No organization loaded."
            return false
        }
        // Before the picture is sent: details that were not read, or that this person may not change here (1.195.0).
        if let refusal = await otherCompanyEditRefusal(of: user, changedFields: ["profilePhotoURL", "profilePhotoUpdatedAt"]) {
            errorMessage = refusal
            return false
        }
        do {
            let url = try await firebaseBackend.uploadUserProfilePhoto(image, userId: user.id, organizationId: orgId)
            // The picture is in this company's folder: its address goes nowhere else when another company was opened meanwhile.
            try await PersonSave.$organizationId.withValue(orgId) {
                try await firebaseBackend.updateUserProfilePhotoURL(userId: user.id, url: url)
            }
            let changedAt = Date()
            if let idx = organizationUsers.firstIndex(where: { $0.id == user.id }) {
                organizationUsers[idx].profilePhotoURL = url
                organizationUsers[idx].profilePhotoUpdatedAt = changedAt
            }
            if var cu = currentUser, cu.id == user.id {
                cu.profilePhotoURL = url
                cu.profilePhotoUpdatedAt = changedAt
                currentUser = cu
            }
            return true
        } catch {
            errorMessage = "Could not upload profile photo: \(error.localizedDescription)"
            return false
        }
    }
    
    func updateUserStaffTrade(for user: AppUser, tradeTypePreset: String?, tradeTypeCustom: String?, operativeStore: OperativeStore) async -> Bool {
        guard let firebaseBackend = firebaseBackend else { return false }
        if let refusal = await otherCompanyEditRefusal(of: user, changedFields: ["tradeTypePreset", "tradeTypeCustom"]) {
            errorMessage = refusal
            return false
        }
        guard let index = organizationUsers.firstIndex(where: { $0.id == user.id }) else { return false }
        guard user.permissions.operativeMode
            || user.role == .operative
            || user.permissions.manager
            || user.role == .manager
            || user.permissions.adminAccess
            || user.role == .admin
            || user.isSuperAdmin else {
            return false
        }
        var updated = organizationUsers[index]
        updated.tradeTypePreset = tradeTypePreset?.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.tradeTypeCustom = tradeTypeCustom?.trimmingCharacters(in: .whitespacesAndNewlines)
        if updated.tradeTypePreset?.isEmpty == true { updated.tradeTypePreset = nil }
        if updated.tradeTypeCustom?.isEmpty == true { updated.tradeTypeCustom = nil }
        do {
            try await firebaseBackend.updateUserStaffTradeMetadata(
                userId: updated.id,
                tradeTypePreset: updated.tradeTypePreset,
                tradeTypeCustom: updated.tradeTypeCustom
            )
            organizationUsers[index] = updated
            lastLinkedRowCopyError = await syncStaffTradeFromUserToRoster(user: updated, operativeStore: operativeStore)
            await loadOrganizationUsers()
            return true
        } catch {
            errorMessage = "Failed to update trade type: \(error.localizedDescription)"
            return false
        }
    }

    private func tradeRow(of user: AppUser, operativeStore: OperativeStore) async -> Operative? {
        guard let firebaseBackend, let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId else {
            return Self.syncTargetOperativeRow(for: user, in: operativeStore.operatives)
        }
        return await Self.tradeTargetOperativeRow(
            for: user, organizationId: orgId, roster: unfoldedOrganizationUsers, in: operativeStore.operatives, io: Self.linkedRowIO(firebaseBackend)
        )
    }

    /// Nil when the copy succeeded or had nothing to write, else what to show (RULEBOOK 1.159.0 §11
    /// `profileSaveStepFailedText`): the profile itself is saved.
    private func syncStaffTradeFromUserToRoster(user: AppUser, operativeStore: OperativeStore) async -> String? {
        let email = user.email.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !email.isEmpty else { return nil }
        if user.permissions.operativeMode || user.role == .operative,
           var op = await tradeRow(of: user, operativeStore: operativeStore) {
            guard op.tradeTypePreset != user.tradeTypePreset || op.tradeTypeCustom != user.tradeTypeCustom else { return nil }
            op.tradeTypePreset = user.tradeTypePreset
            op.tradeTypeCustom = user.tradeTypeCustom
            op.updatedAt = Date()
            operativeStore.errorMessage = nil
            // A row deleted on another device is never made again: the store then sets
            // `RecordDeletedElsewhereError.message`, which is shown here like any other refusal.
            guard await !operativeStore.updateOperative(op, checkDuplicate: false), let refusal = operativeStore.errorMessage else { return nil }
            return CanonicalBusinessEngine.operativesRecordFailedText(
                actor: .staff,
                name: user.fullName,
                reason: refusal.replacingOccurrences(of: "\(op.name) was not saved. ", with: "")
            )
        }
        if user.permissions.manager || user.role == .manager,
           let idx = operativeStore.managers.firstIndex(where: {
               $0.email.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) == email
           }) {
            var m = operativeStore.managers[idx]
            guard m.tradeTypePreset != user.tradeTypePreset || m.tradeTypeCustom != user.tradeTypeCustom else { return nil }
            m.tradeTypePreset = user.tradeTypePreset
            m.tradeTypeCustom = user.tradeTypeCustom
            m.updatedAt = Date()
            await operativeStore.updateManager(m)
        }
        return nil
    }

    func updateManagerDayRate(
        for user: AppUser,
        dayRate: Double?,
        effectiveAt: Date? = nil
    ) async -> Bool {
        guard let firebaseBackend = firebaseBackend else { return false }
        guard organizationUsers.contains(where: { $0.id == user.id }) else { return false }
        // RULEBOOK 1.26.1 §8 `CanonicalBusinessEngine.payEditorStartingValues`: the previous rate is the editor's record.
        let row = await payEditorRecord(for: organizationUsers.first(where: { $0.id == user.id }) ?? user)
        guard let index = organizationUsers.firstIndex(where: { $0.id == user.id }) else { return false }
        let isStaffDayRate = row.permissions.manager || row.role == .manager || row.permissions.adminAccess || row.role == .admin
        guard isStaffDayRate, !row.permissions.operativeMode else { return false }

        var updatedUser = row
        let previousPay = Self.storedPay(of: updatedUser)
        let basisRefusal = Self.payBasisChangedRefusal(opened: user, stored: row)
        guard previousPay.amount != dayRate || basisRefusal != nil else { return true }
        // A manager's pay is changed by admins only, and nobody but an admin changes their own (§8).
        guard canChangePay(of: row) else {
            errorMessage = Self.payChangeRefusedMessage
            return false
        }
        if let refusal = OtherCompanyPay.saveRefusal(row) {
            errorMessage = refusal
            return false
        }
        if let basisRefusal {
            errorMessage = basisRefusal
            return false
        }
        Self.applyStoredPay(to: &updatedUser, basis: previousPay.basis, amount: dayRate)

        var historyRows: [CanonicalBusinessEngine.CanonicalPayRateHistoryWrite] = []
        if let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId {
            let change = await payRateChangeRows(
                organizationId: orgId,
                user: updatedUser,
                operativeId: nil,
                previous: previousPay,
                nextAmount: dayRate,
                nextBasis: previousPay.basis,
                effectiveAt: effectiveAt ?? Date()
            )
            if let refusal = change.refusal {
                errorMessage = refusal
                return false
            }
            historyRows = change.rows
        }
        do {
            // RULEBOOK 1.10.0 §8: the profile and its `payRateChangeWrites` rows in one batch.
            try await firebaseBackend.updateUserDayRateMetadata(
                userId: updatedUser.id,
                dayRate: dayRate,
                payBasis: previousPay.basis,
                historyRows: historyRows
            )
            // Mirror (web writes the same one). Never read over users/{uid}; best effort.
            try? await firebaseBackend.saveOperativeProfileMetadataFallback(
                organizationId: updatedUser.otherCompanyPay == nil
                    ? updatedUser.organizationId : firebaseBackend.currentOrganization?.firestoreDocumentId ?? "",
                userId: updatedUser.id,
                assignedManagerUserId: updatedUser.assignedManagerUserId,
                dayRate: dayRate,
                payBasis: previousPay.basis
            )
            organizationUsers[index] = updatedUser
            // Point 5 (26 Dec): not copied onto the person's Operatives entry any more, as on the website. The rate a manager
            // is paid is read from their own record first, so no figure changes.
            await loadOrganizationUsers(forceRefresh: true)
            return true
        } catch {
            errorMessage = Self.isPermissionDenied(error)
                ? Self.payChangeRefusedMessage
                : "Failed to update the rate: \(error.localizedDescription)"
            print("🔥🔥🔥 DEBUG: Error updating staff day rate: \(error)")
            return false
        }
    }
             
             // MARK: - User Active Status
             
             /// RULEBOOK 1.31.0 §11 `userActiveWrites`: `isActive` on every users document of the person in this
             /// organisation (their same-email copies included, read from the unfolded roster) and `accountActive` on their
             /// membership, in one batch. A line manager is not deactivated while anyone reports to them
             /// (`lineManagerChangeBlock`); a deactivated manager is taken off their jobs (`jobManagerRemovalWrites`).
             /// Somebody whose own company is another one is turned off or on here only (1.191.0): their membership here and
             /// this company's own entries for them, in the same batch, or nothing at all and the reason.
             func updateUserActiveStatus(for user: AppUser, isActive: Bool) async -> Bool {
                 guard firebaseBackend != nil else {
                     errorMessage = "Unable to connect."
                     return false
                 }
                 guard let organizationId = firebaseBackend?.currentOrganization?.firestoreDocumentId else {
                     errorMessage = "Organization not loaded."
                     return false
                 }
                 if !isActive && isProtectedSuperAdmin(user) {
                     errorMessage = "The Super Admin cannot be deactivated."
                     return false
                 }
                 if !isActive, let blocked = lineManagerChangeBlockMessage(for: user, change: .deactivate) {
                     errorMessage = blocked
                     return false
                 }
                 let rosterBeforeChange = unfoldedRosterRows
                 let homeOrganizationId = user.storedOrganizationId ?? user.organizationId
                 let isOfAnotherCompany = CanonicalBusinessEngine.ownCompanyIsAnother(
                     organizationId: organizationId, homeOrganizationId: homeOrganizationId
                 )
                 let writes = CanonicalBusinessEngine.userActiveWrites(
                     organizationId: organizationId,
                     personId: user.id,
                     email: user.email,
                     // RULEBOOK 1.33.0: the person's own company; another company's users document is never written.
                     personOrganizationId: homeOrganizationId,
                     isActive: isActive,
                     roster: unfoldedOrganizationUsers.map { row in
                         ["id": row.id, "email": row.email, "organizationId": row.storedOrganizationId ?? row.organizationId]
                     }
                 )
                 guard !writes.isEmpty else {
                     errorMessage = "Couldn't work out the change: the rules did not load. Nothing was changed."
                     return false
                 }
                 // Memberships are admin writes (web `setUserActive`): a manager with the Operatives permission writes the
                 // users documents only. A membership is updated only when it already exists (`writeOrgMembership`,
                 // never a bare `{ accountActive }` document: a session reads any membership as the person's level here).
                 let actorIsAdmin = currentUser.map { Self.staffAccountRole(for: $0) }.map { ($0.isAdmin || $0.isSuperAdmin) && !$0.isOperativeMode } ?? false
                 let db = Firestore.firestore()
                 let batch = db.batch()
                 let actor = Auth.auth().currentUser?.uid
                 var memberships: [(userId: String, fields: [String: Any])] = []
                 var writesAnAccount = false
                 for write in writes {
                     var fields: [String: Any] = [:]
                     for (key, value) in write.fields { fields[key] = value }
                     if write.kind == "membership" {
                         let parts = write.path.split(separator: "/").map(String.init)
                         if actorIsAdmin, !isOfAnotherCompany, parts.count == 4 { memberships.append((parts[1], fields)) }
                         continue
                     }
                     batch.updateData(WriteMetadata.stamped(fields, userId: actor), forDocument: db.document(write.path))
                     writesAnAccount = true
                 }
                 guard writesAnAccount || actorIsAdmin else {
                     errorMessage = "This account belongs to another company. Only an admin can change whether it is active here."
                     return false
                 }
                 do {
                     if isOfAnotherCompany, actorIsAdmin {
                         try await firebaseBackend?.addStatusHere(
                             of: user,
                             homeOrganizationId: homeOrganizationId,
                             isActive: isActive,
                             users: rosterDocuments(organizationId: organizationId)
                                 .filter { !ownCompanyIsAnother($0) }.map(LinkedRosterRowContext.profileDocument),
                             organizationId: organizationId,
                             to: batch
                         )
                     }
                     try await batch.commit()
                 } catch {
                     errorMessage = "Failed to update active status: \(error.localizedDescription)"
                     print("🔥🔥🔥 DEBUG: ❌ Error updating user active status: \(error)")
                     return false
                 }
                 for membership in memberships {
                     do {
                         _ = try await firebaseBackend?.writeOrgMembership(
                             userId: membership.userId,
                             organizationId: organizationId,
                             next: membership.fields,
                             writer: "admin"
                         )
                     } catch {
                         print("🔥🔥🔥 DEBUG: [OrgMembership] accountActive patch skipped: \(error.localizedDescription)")
                     }
                 }
                 let emailNormalized = user.email.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
                 for i in organizationUsers.indices {
                     if organizationUsers[i].id == user.id
                         || (!emailNormalized.isEmpty && organizationUsers[i].email.lowercased() == emailNormalized) {
                         organizationUsers[i].isActive = isActive
                     }
                 }
                 errorMessage = nil
                 if !isActive {
                     await removeFromManagedJobs(user, change: .deactivate, roster: rosterBeforeChange)
                 }
                 // A read of the list that started before this change says the status they had: nobody hears it change.
                 if isOfAnotherCompany { invalidateInFlightRosterLoads() }
                 await loadOrganizationUsers()
                 return true
             }
             
             // MARK: - Resend Invitation Email
             
             /// Resends the set-up email for `invitationId` of `organizationId`. Nil when sent, else why not.
             @discardableResult
             func resendInvitationEmail(email: String, firstName: String, surname: String, invitationId: String, organizationId: String? = nil) async -> String? {
                 guard let firebaseBackend = firebaseBackend else { return "the app is still loading" }
                 return await firebaseBackend.sendInvitationEmail(
                     email: email,
                     firstName: firstName,
                     surname: surname,
                     invitationId: invitationId,
                     organizationId: organizationId
                 )
             }
             
             /// The sign-up (set-up) email for a new invitation. Nil when sent, else why not.
             func sendSignUpEmailWithVerification(email: String, firstName: String, surname: String, invitationId: String, organizationId: String? = nil) async -> String? {
                 guard let firebaseBackend = firebaseBackend else { return "the app is still loading" }
                 return await firebaseBackend.sendInvitationEmail(
                     email: email,
                     firstName: firstName,
                     surname: surname,
                     invitationId: invitationId,
                     organizationId: organizationId
                 )
             }
             
             /// The organisation open on this device — every invitation Manage Users writes is for it (AGENTS rule 2;
             /// never `user.organizationId`, the person's home company). Throws when none is open.
             /// Mass-assignment review of #263: whether the signed-in user is an admin of `organizationId`, read for that
             /// organisation (`FirebaseBackend.inviterIsAdmin`). Throws when it cannot be read: no invitation is written then.
             func requireInviterIsAdmin(organizationId: String) async throws -> Bool {
                 guard let firebaseBackend, let uid = firebaseBackend.currentUser?.uid,
                       let isAdmin = await firebaseBackend.inviterIsAdmin(uid: uid, organizationId: organizationId)
                 else { throw InvitationCheckUnavailableError() }
                 return isAdmin
             }

             func requireOpenOrganizationId() throws -> String {
                 let id = firebaseBackend?.currentOrganization?.firestoreDocumentId.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                 guard !id.isEmpty else {
                     throw NSError(
                         domain: "UserStore",
                         code: 400,
                         userInfo: [NSLocalizedDescriptionKey: "Organization not loaded. Please wait a moment and try again."]
                     )
                 }
                 return id
             }
             
             /// Sends a password reset email (new verification code) to the user. Use for active/verified users.
             /// Nil when sent, else why not.
             func sendPasswordResetEmail(to email: String) async -> String? {
                 guard let firebaseBackend = firebaseBackend else { return "the app is still loading" }
                 do {
                     try await firebaseBackend.resetPassword(email: email)
                     return nil
                 } catch {
                     print("🔥🔥🔥 DEBUG: Error sending password reset email: \(error)")
                     return error.localizedDescription
                 }
             }
    
    /// Sends **Firebase Authentication's** password-reset email (standard OOB link). Use for pending users who already have
    /// an Auth account so invitation setup fails with "email already in use".
    func sendFirebaseAuthPasswordResetEmail(to email: String) async -> Bool {
        guard let firebaseBackend = firebaseBackend else { return false }
        do {
            try await firebaseBackend.resetUserPassword(email: email)
            return true
        } catch {
            print("🔥🔥🔥 DEBUG: Firebase Auth password reset failed: \(error)")
            return false
        }
    }
    
    /// `ownCompanyIsAnother` for the open company: the rate on this person's account is another company's.
    private func ownCompanyIsAnother(_ user: AppUser) -> Bool {
        CanonicalBusinessEngine.ownCompanyIsAnother(
            organizationId: firebaseBackend?.currentOrganization?.firestoreDocumentId,
            homeOrganizationId: user.storedOrganizationId
        )
    }

    /// The `operatives` row `syncActiveOperativesWithUserAccounts` and the trade copy write a person onto: of their own
    /// rows (`OperativeStore.operativeRow(for:in:)`, never a row matched on an empty email), RULEBOOK 1.161.0 §11
    /// `preferredOperativeRow`, so a row switched off on the website is not switched on beside an active one. Only
    /// these copies: a screen still opens the row `operativeRow(for:in:)` finds.
    static func syncTargetOperativeRow(for user: AppUser, in rows: [Operative]) -> Operative? {
        CanonicalBusinessEngine.preferredOperativeRow(rows.filter { OperativeStore.operativeRow(for: user, in: [$0]) != nil })
    }

    /// Whose account the copy after launch puts on their `operatives` row: active operatives of the open company. Never
    /// somebody whose own company is another one: what a company says of a person is its own (1.195.0 §11), and their row here
    /// is turned off and on by Deactivate and Reactivate only (`staffRowsActiveWrites`), so it stays as it is.
    static func usersCopiedOntoTheirRow(_ users: [AppUser], organizationId: String?) -> [AppUser] {
        users.filter { user in
            user.permissions.operativeMode && user.isActive && !CanonicalBusinessEngine.ownCompanyIsAnother(
                organizationId: organizationId, homeOrganizationId: user.storedOrganizationId
            )
        }
    }

    /// Keeps roster `Operative.isActive` in sync with active operative app-user accounts so scheduling pickers include them.
    func syncActiveOperativesWithUserAccounts(operativeStore: OperativeStore) async {
        if WarningsRefreshHelper.isHomeWarningsWarmInFlight {
            print("🔥🔥🔥 DEBUG: Skipping operative roster sync — Home warnings warm in flight")
            return
        }
        let organizationId = firebaseBackend?.currentOrganization?.firestoreDocumentId
        for user in Self.usersCopiedOntoTheirRow(organizationUsers, organizationId: organizationId) {
            let em = user.email.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            // The person's own row only (`operativeRow(for:)`, `personDedupeKey`): an empty email (a ghost, RULEBOOK
            // 1.34.0) never matches the first no-email row, so a ghost's rate, trade and active flag never land on
            // another person's row. A ghost reaches only the row kept under its own id (converted ghosts).
            guard let row = Self.syncTargetOperativeRow(for: user, in: operativeStore.operatives),
                  let idx = operativeStore.operatives.firstIndex(where: { $0.documentId == row.documentId })
            else { continue }
            var op = operativeStore.operatives[idx]
            var changed = false
            if !op.isActive {
                op.isActive = true
                changed = true
            }
            // Pay on `operatives/{id}` is mirrored only by someone who may change this person's pay
            // (`canChangePersonPay`). Everyone else sends only the changed non-pay fields. The rate on the account of
            // somebody whose own company is another one is that company's: it never lands on a row here (1.184.0).
            let mayMirrorPay = canChangePay(of: user) && !ownCompanyIsAnother(user)
            let stored = Self.storedPay(of: user)
            if !mayMirrorPay {
                // Leave the row's pay as it is.
            } else if stored.basis == "day", let dr = stored.amount {
                if op.dayRate != dr {
                    op.dayRate = dr
                    changed = true
                }
                if op.hourlyRate != nil {
                    op.hourlyRate = nil
                    changed = true
                }
            } else if stored.basis == "hourly", let hr = stored.amount {
                if op.hourlyRate != hr {
                    op.hourlyRate = hr
                    changed = true
                }
                if op.dayRate != nil {
                    op.dayRate = nil
                    changed = true
                }
            }
            // A blank account rate leaves the row's rate alone: `payRateOnDay` falls back to the operative
            // row when users/{uid} has none (RULEBOOK §8), and a local copy never deletes a stored field.
            if op.tradeTypePreset != user.tradeTypePreset || op.tradeTypeCustom != user.tradeTypeCustom {
                op.tradeTypePreset = user.tradeTypePreset
                op.tradeTypeCustom = user.tradeTypeCustom
                changed = true
            }
            if changed {
                op.updatedAt = Date()
                await operativeStore.updateOperative(op, checkDuplicate: false)
                print("🔥🔥🔥 DEBUG: ✅ Synced operative roster for linked user \(em)")
                await Task.yield()
            }
        }
    }
}
