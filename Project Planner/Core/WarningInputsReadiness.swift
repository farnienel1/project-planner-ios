//
//  WarningInputsReadiness.swift
//  Project Planner
//
//  Whether every input the shared warning functions read has loaded for the open organisation:
//  organisation settings (warning detection, working hours, material cut-off), payment runs, bookings,
//  manager bookings, people (operatives and the users roster), annual leave and jobs. Until it has,
//  the Warnings screen and Home show "loading", never "0 active", "All clear" or a payment-run notice.
//  This is load state only; the warnings themselves are `warningScanWindow` / `generateWarnings` in the
//  packed rulebook (`CanonicalBusinessEngine`).
//

import Foundation

nonisolated struct WarningInputsReadiness: Equatable, Sendable {
    nonisolated enum Input: String, CaseIterable, Sendable {
        case organisationSettings
        case paymentRuns
        case bookings
        case managerBookings
        case people
        case annualLeave
        case jobs
        /// The signed-in person's profile (their warning scope). Review of #242: a scan before it loads would show the
        /// empty scope as a real "all clear".
        case viewer

        var label: String {
            switch self {
            case .organisationSettings: return "organisation settings"
            case .paymentRuns: return "payment runs"
            case .bookings: return "bookings"
            case .managerBookings: return "manager schedules"
            case .people: return "people"
            case .annualLeave: return "annual leave"
            case .jobs: return "jobs"
            case .viewer: return "your profile"
            }
        }
    }

    /// `organizations/{orgId}` has been read for this organisation (live listener or server read).
    var organisationSettingsLoaded: Bool
    /// The payment runs were read from the server in this scan. Only the Invoicing period mode needs them.
    var paymentRunsLoaded: Bool
    var usesInvoicingPeriod: Bool
    var bookingsLoaded: Bool
    var managerBookingsLoaded: Bool
    var operativesLoaded: Bool
    var rosterLoaded: Bool
    var annualLeaveLoaded: Bool
    var jobsLoaded: Bool
    /// The signed-in person's profile has loaded (`JobAccessContext.viewerPending` false). True when nobody is signed
    /// in (nothing to wait for).
    var viewerLoaded: Bool = true

    /// Inputs still loading, in a fixed order.
    var missing: [Input] {
        var out: [Input] = []
        if !organisationSettingsLoaded { out.append(.organisationSettings) }
        if usesInvoicingPeriod && !paymentRunsLoaded { out.append(.paymentRuns) }
        if !bookingsLoaded { out.append(.bookings) }
        if !managerBookingsLoaded { out.append(.managerBookings) }
        if !operativesLoaded || !rosterLoaded { out.append(.people) }
        if !annualLeaveLoaded { out.append(.annualLeave) }
        if !jobsLoaded { out.append(.jobs) }
        if !viewerLoaded { out.append(.viewer) }
        return out
    }

    var isReady: Bool { missing.isEmpty }

    /// The inputs held in this app's stores (bookings, manager bookings, people, leave, jobs). A scan may
    /// start once they have loaded: it reads the organisation document from the server itself, then
    /// publishes only when `isReady` (settings and, for Invoicing period, the payment runs) holds too.
    var missingStoreInputs: [Input] {
        missing.filter { $0 != .organisationSettings && $0 != .paymentRuns }
    }

    var storeInputsReady: Bool { missingStoreInputs.isEmpty }

    /// The invoicing-period summary (`activePaymentRunSummary`) is shown only from loaded payment runs.
    var canShowInvoicingSummary: Bool {
        organisationSettingsLoaded && (!usesInvoicingPeriod || paymentRunsLoaded)
    }

    /// Short line for the loading state, e.g. "Waiting for bookings and annual leave."
    var waitingMessage: String? {
        let labels = missing.map(\.label)
        guard let last = labels.last else { return nil }
        if labels.count == 1 { return "Waiting for \(last)." }
        return "Waiting for \(labels.dropLast().joined(separator: ", ")) and \(last)."
    }

    static let allLoaded = WarningInputsReadiness(
        organisationSettingsLoaded: true,
        paymentRunsLoaded: true,
        usesInvoicingPeriod: false,
        bookingsLoaded: true,
        managerBookingsLoaded: true,
        operativesLoaded: true,
        rosterLoaded: true,
        annualLeaveLoaded: true,
        jobsLoaded: true
    )
}

/// Weak signal on the Warnings screen (owner report 24 Nov, 7 Dec). The live scan waits for every input
/// (`WarningInputsReadiness`). The last complete scan saved on this device is shown at once with a quiet "Updating"
/// note, and the live scan keeps trying and replaces it; "Weak signal" is said only when the server has not answered.
nonisolated enum WarningsWeakSignal {
    /// How long the first scan may wait on the server before "Weak signal" is said. The saved results are shown at
    /// once (owner report 7 Dec), not after this wait.
    static let waitSeconds: TimeInterval = 10

    /// "Weak signal — showing saved warnings. Last updated 24 Nov 2026, 14:05" (the time from the rulebook's
    /// `offlineLastUpdatedLabel`, organisation zone).
    static func savedNote(lastUpdated: String?) -> String {
        guard let lastUpdated, !lastUpdated.isEmpty else { return "Weak signal — showing saved warnings." }
        return "Weak signal — showing saved warnings. \(lastUpdated)"
    }

    /// Shown under the spinner while waiting with nothing saved to show.
    static let waitingNote = "Weak signal — still loading. Warnings appear when the connection catches up."

    /// Owner report 7 Dec ("weak signal warning on warnings … this seems to keep happening"): the note above was
    /// decided by the clock alone, so a first scan that was slow for local reasons (the stores reading from this
    /// phone, the scan itself working through hundreds of bookings, a scan restarted by a burst of listener
    /// deliveries) said "Weak signal" on a good connection. "Weak signal" is now said only when the phone is online
    /// and something is really still coming from the server: an input the scan needs has not loaded
    /// (`WarningInputsReadiness.missingStoreInputs`), or the scan's bounded server read of the organisation went
    /// unanswered. Anything else is the quiet "Updating" line. Offline has its own "Last updated" label.
    nonisolated enum Note: Equatable, Sendable {
        /// A live scan has published, or the phone is offline (the offline label says so).
        case none
        /// Inputs are in hand and the scan is working: a quiet line, never a connection warning.
        case updating
        /// Online, waited `waitSeconds`, and still waiting for the server.
        case weakSignal
    }

    static func note(
        isOnline: Bool,
        hasCompletedLiveDetection: Bool,
        waitingSince: Date,
        now: Date,
        waitingForServer: Bool
    ) -> Note {
        guard isOnline, !hasCompletedLiveDetection else { return .none }
        if waitingForServer, now.timeIntervalSince(waitingSince) >= waitSeconds { return .weakSignal }
        return .updating
    }

    /// True while the scan is waiting on the server rather than on this phone: an input not yet loaded, or the
    /// organisation read (`WarningOrganizationReadState.isWaitingForServer`) unanswered or still out.
    static func isWaitingForServer(readiness: WarningInputsReadiness, organisationReadTimedOut: Bool) -> Bool {
        !readiness.storeInputsReady || organisationReadTimedOut
    }

    /// Review of #344: after `waitSeconds` the note is looked at again on its own every this many seconds, not only
    /// between the scan's server reads (which can take 30 s and more on a weak signal).
    static let recheckSeconds: TimeInterval = 1

    /// The quiet line over saved warnings while the live scan works.
    static func updatingNote(lastUpdated: String?) -> String {
        guard let lastUpdated, !lastUpdated.isEmpty else { return "Updating warnings…" }
        return "Updating warnings… \(lastUpdated)"
    }
}

/// The warnings scan's bounded server read of `organizations/{orgId}` (`FirebaseBackend.refreshWarningDetectionFromServer`),
/// as the Warnings screen's "Weak signal" note sees it (review of #344). Only a read that gave no answer counts: the
/// bounded wait ran out, or Firestore said unavailable or deadline exceeded. A refusal, a cancelled scan or any other
/// error is not a connection problem. A read that has been out for `pendingPatienceSeconds` also counts. An answer
/// for an organisation that is no longer open is ignored, and so is an older read's answer once a newer read has
/// started (`start` returns a token that `finish` must give back). Load state only, not a rule.
nonisolated struct WarningOrganizationReadState: Equatable, Sendable {
    /// A read out this long, with no answer yet, counts as waiting for the server.
    static let pendingPatienceSeconds: TimeInterval = 2

    /// Which read a `finish` belongs to.
    struct Token: Equatable, Sendable {
        fileprivate let value: UInt64
    }

    private(set) var organizationId: String?
    private(set) var pendingSince: Date?
    private(set) var unanswered = false
    private var latestToken: UInt64 = 0

    /// A new read: the previous result no longer stands. Give the token back to `finish`.
    @discardableResult
    mutating func start(organizationId: String, at now: Date) -> Token {
        latestToken &+= 1
        self.organizationId = organizationId
        pendingSince = now
        unanswered = false
        return Token(value: latestToken)
    }

    /// The read `token` finished (`error` nil when it answered). Ignored when a newer read has started since (an
    /// overlapping or cancelled older read never clears or sets the newer one's state), or when the open
    /// organisation is no longer the read's.
    mutating func finish(token: Token, currentOrganizationId: String?, error: Error?) {
        guard token.value == latestToken,
              Self.sameId(currentOrganizationId, organizationId) else { return }
        pendingSince = nil
        unanswered = error.map(Self.meansNoAnswer) ?? false
    }

    /// Whether the open organisation's read is unanswered, or has been out for `pendingPatienceSeconds`.
    func isWaitingForServer(currentOrganizationId: String?, now: Date) -> Bool {
        guard Self.sameId(organizationId, currentOrganizationId) else { return false }
        if unanswered { return true }
        guard let pendingSince else { return false }
        return now.timeIntervalSince(pendingSince) >= Self.pendingPatienceSeconds
    }

    /// The bounded wait ran out (`FirestoreWriteAck.ReadTimedOut`), or Firestore unavailable (14) / deadline
    /// exceeded (4). Never a cancellation, a refusal or another error.
    static func meansNoAnswer(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if error is FirestoreWriteAck.ReadTimedOut { return true }
        let nsError = error as NSError
        guard nsError.domain == "FIRFirestoreErrorDomain" else { return false }
        return nsError.code == 14 || nsError.code == 4
    }

    private static func sameId(_ lhs: String?, _ rhs: String?) -> Bool {
        let left = lhs?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let right = rhs?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return !left.isEmpty && left == right
    }
}

/// What the Warnings screen and the Home pill show for the live list.
nonisolated enum WarningsDisplayPhase: Equatable, Sendable {
    /// No complete scan of loaded inputs yet: a loading state, never a count.
    case loading
    /// A booking read failed: the reason is shown, never an all-clear.
    case incomplete(String)
    /// The last scan ran on loaded inputs; its count is the real count (0 is a real all-clear).
    case ready(activeCount: Int)
    /// Owner report 24 Nov (weak signal): the first scan is still waiting for its inputs, so the last complete scan
    /// saved on this device is shown, labelled with when it ran, until the live scan replaces it.
    case saved(activeCount: Int, savedAt: Date)

    static func phase(
        hasCompletedLiveDetection: Bool,
        incompleteDataMessage: String?,
        activeCount: Int,
        showingSavedResultsFrom savedAt: Date? = nil
    ) -> WarningsDisplayPhase {
        if let incompleteDataMessage, !incompleteDataMessage.isEmpty, activeCount == 0 {
            return .incomplete(incompleteDataMessage)
        }
        guard hasCompletedLiveDetection else {
            if let savedAt { return .saved(activeCount: activeCount, savedAt: savedAt) }
            return .loading
        }
        return .ready(activeCount: activeCount)
    }

    /// Home pill value: "Checking…" until a scan of loaded inputs has published.
    static func homePillValue(hasCompletedLiveDetection: Bool, activeCount: Int) -> String {
        guard hasCompletedLiveDetection else { return "Checking…" }
        return activeCount == 0 ? "All clear" : "\(activeCount) active"
    }

    /// Home overview metric value: a dash until a scan of loaded inputs has published.
    static func homeMetricValue(hasCompletedLiveDetection: Bool, activeCount: Int) -> String {
        hasCompletedLiveDetection ? "\(activeCount)" : "–"
    }
}
