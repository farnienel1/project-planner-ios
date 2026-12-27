//
//  PayInputsLoad.swift
//  Project Planner
//
//  Pay is worked out from the organisation's working-hours policy and payment runs (`organizations/{orgId}`) and the
//  pay-rate history (`operativeDayRateHistory`, RULEBOOK §8). A failed history read is a failure, never an empty
//  history (which would price every day at the live rate or £0), and nothing is signed, frozen
//  (`weeklyReportOverride`), invoiced or exported until both are loaded. App plumbing; the pay rules stay in the
//  packed script.
//

import SwiftUI

/// Whether the pay-rate history for the open organisation has been read.
enum PayInputsLoadState: Equatable {
    case loading
    case loaded
    case failed(String)
}

/// What each person's query of the pay-rate history last answered, for one company and one person signed in (`scope`), as
/// web `watchWholeDayRateHistory`. Somebody whose line manager changes is no longer asked for, or is refused, while their
/// sheet is still open: they keep the rates that were read. Without them every day of that sheet would show their present
/// rate.
nonisolated struct PayHistoryRead {
    typealias Row = (id: String, data: [String: Any])
    private var scope = ""
    private var byQuery: [String: [Row]] = [:]

    /// This phone's own copy may be only some of the rows: it never replaces what the server gave.
    mutating func answered(_ key: String, rows: [Row], fromCache: Bool, scope: String) {
        if self.scope != scope {
            self.scope = scope
            byQuery = [:]
        }
        if fromCache, byQuery[key] != nil { return }
        byQuery[key] = rows
    }

    func held(_ key: String, scope: String) -> [Row]? {
        self.scope == scope ? byQuery[key] : nil
    }

    func noLongerAsked(keys: [String], scope: String) -> [Row] {
        guard self.scope == scope else { return [] }
        return byQuery.filter { !keys.contains($0.key) }.sorted { $0.key < $1.key }.flatMap(\.value)
    }
}

@MainActor
enum PayInputsLoad {
    static let historyFailedMessage = "Pay history could not be loaded, so pay cannot be worked out. Check your connection and tap Retry."
    static let historyLoadingMessage = "Loading pay history…"
    static let organisationNotLoadedMessage = "Organisation settings are still loading, so pay cannot be worked out yet."

    /// Reads the history. `nil` and the message on failure; never `.empty` for a failed read.
    static func loadHistory(_ firebaseBackend: FirebaseBackend) async -> (history: OperativeDayRateHistoryCollection?, state: PayInputsLoadState) {
        guard let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId else {
            return (nil, .failed(organisationNotLoadedMessage))
        }
        do {
            let history = try await firebaseBackend.loadOperativeDayRateHistory(organizationId: orgId, keepsRead: true)
            return (history, .loaded)
        } catch {
            NSLog("PAY_HISTORY_LOAD_FAILED org=%@ %@", orgId, error.localizedDescription)
            return (nil, .failed(FigureDates.message(historyFailedMessage, error)))
        }
    }

    /// Why pay cannot be worked out yet (history not loaded, or the organisation's policy and payment runs not
    /// loaded), else nil. Sign-off, freezing the agreed snapshot, invoices and exports wait while this is not nil.
    /// `scope`: whose pay the screen prices — the viewer's own (My Timesheets) or other people's (User Timesheets, the
    /// review, Export, the weekly report). Only the overlay that screen needs is waited for, so an admin whose own read
    /// failed can still counter-sign others' sheets.
    static func blockMessage(state: PayInputsLoadState, organization: Organization?, scope: PayOverlayScope = .ownPay) -> String? {
        guard organization != nil else { return organisationNotLoadedMessage }
        switch state {
        // RULEBOOK §8 (privatePay on): rates and employment types come from the pay profiles; nothing is priced,
        // signed, invoiced, exported or reported until those overlays have finished (`PrivatePayOverlayReadiness`),
        // nor before `platformConfig/app` has said whether `privatePay` is on.
        case .loaded: return PrivatePayOverlayReadiness.blockMessage(scope: scope)
        case .loading: return historyLoadingMessage
        case .failed(let message): return message
        }
    }

    // MARK: RULEBOOK 1.43.0 §8 — the period's bookings (`timesheetSnapshotReady`)

    /// Whether the period's labour and manager site bookings have arrived: both stores finished a read for the open
    /// organisation, every query of which the SERVER answered (`serverCoverage`, review r318 — never the cache's copy, a
    /// cache fallback or a partial plan), and that read reaches back to `periodStart` (nil = the whole archive) — never
    /// rows from a narrower, earlier window. A counter-signature made before they arrived froze a snapshot with no
    /// labour lines (owner report, 14 Nov).
    static func periodBookings(
        firebaseBackend: FirebaseBackend,
        bookingStore: BookingStore,
        managerScheduleStore: ManagerScheduleStore,
        from periodStart: Date?
    ) -> (loaded: Bool, failed: Bool) {
        guard let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId else { return (false, false) }
        // RULEBOOK 1.190.0 §1: a booking whose day is on no calendar could be in the period or not: not read.
        let failed = bookingStore.lastLoadFailed || managerScheduleStore.lastLoadFailed || bookingDatesUnread(organizationId: orgId)
        let finished = !bookingStore.isLoading
            && !managerScheduleStore.isLoading
            && bookingStore.finishedLoadOrganizationId == orgId
            && managerScheduleStore.finishedLoadOrganizationId == orgId
        let covered = bookingStore.serverCoverage?.covers(organizationId: orgId, from: periodStart) == true
            && managerScheduleStore.serverCoverage?.covers(organizationId: orgId, from: periodStart) == true
        return (finished && covered && !failed, finished && failed)
    }

    /// One of the company's bookings or managers' days has a day no calendar has.
    static func bookingDatesUnread(organizationId: String?) -> Bool {
        bookingLists.contains { StoredDateReads.hasUnread($0, organizationId: organizationId) }
    }

    static let bookingLists = ["bookings", "managerSiteBookings"]

    /// Asks the stores for the period's bookings when the download does not reach `periodStart` (nil = the whole
    /// archive), or — on a retry — when the last read failed. Plumbing only.
    static func ensurePeriodBookings(
        firebaseBackend: FirebaseBackend,
        bookingStore: BookingStore,
        managerScheduleStore: ManagerScheduleStore,
        from periodStart: Date?,
        retryFailed: Bool = false
    ) {
        var reload: Bool
        if let periodStart {
            reload = firebaseBackend.noteScheduleNeedsDate(periodStart)
        } else {
            reload = firebaseBackend.noteScheduleNeedsFullHistory()
        }
        let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId
        if retryFailed, bookingStore.lastLoadFailed || managerScheduleStore.lastLoadFailed || bookingDatesUnread(organizationId: organizationId) {
            reload = true
        }
        // No server-answered read covers the period yet (the last one came from cache or a narrower window): read again.
        if let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId,
           !bookingStore.isLoading, !managerScheduleStore.isLoading,
           bookingStore.serverCoverage?.covers(organizationId: orgId, from: periodStart) != true
            || managerScheduleStore.serverCoverage?.covers(organizationId: orgId, from: periodStart) != true {
            reload = true
        }
        // Review r318: a read already in flight (the launch / bootstrap one, which may ignore a reload request and may
        // read a narrower window) is waited for, then this check runs again, so an older period still gets covered.
        // No second load is started meanwhile: the re-check reloads once, after the read in flight (the window it needs
        // was already moved by `noteScheduleNeedsDate`, so the coverage test asks for it).
        if bookingStore.isLoading || managerScheduleStore.isLoading {
            scheduleRerunAfterLoads(
                firebaseBackend: firebaseBackend,
                bookingStore: bookingStore,
                managerScheduleStore: managerScheduleStore,
                from: periodStart,
                retryFailed: retryFailed
            )
            return
        }
        guard reload else { return }
        bookingStore.loadData()
        managerScheduleStore.loadData(force: true)
    }

    /// Both booking lists read again from the server, and waited for (a report, never a signature).
    static func reloadBookings(bookingStore: BookingStore, managerScheduleStore: ManagerScheduleStore) async {
        func waitForLoads() async {
            for _ in 0..<Int(reloadWaitSeconds / 0.1) {
                if !bookingStore.isLoading && !managerScheduleStore.isLoading { return }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        // A read already running may have started before the last change, so it is not the one that counts.
        await waitForLoads()
        bookingStore.loadData()
        managerScheduleStore.loadData(force: true)
        await waitForLoads()
    }

    /// The longest each wait above lasts.
    nonisolated static let reloadWaitSeconds: Double = 30

    /// The periods with a queued re-check (review r318: per period, so a second period's request is never dropped),
    /// each with whether the re-check must re-run a failed load (`retryFailed`, kept while it waits — review #231).
    private static var queuedRerunPeriods: [String: Bool] = [:]

    /// How long one wait for a read in flight lasts before the check is queued again (review #231: a slow read is
    /// waited for again, never given up on).
    nonisolated static let rerunWaitSeconds: Double = 60

    static func rerunKey(_ periodStart: Date?) -> String {
        periodStart.map { String($0.timeIntervalSince1970) } ?? "all"
    }

    /// Records a queued re-check for `key`. Returns true when a new wait must start (none was queued); a second request
    /// for a queued period only adds `retryFailed`, so a Retry made while a read is in flight is never lost.
    static func queueRerun(key: String, retryFailed: Bool) -> Bool {
        if let queued = queuedRerunPeriods[key] {
            queuedRerunPeriods[key] = queued || retryFailed
            return false
        }
        queuedRerunPeriods[key] = retryFailed
        return true
    }

    /// Ends the wait for `key`: whether the re-check re-runs a failed load.
    static func takeQueuedRerun(key: String) -> Bool {
        queuedRerunPeriods.removeValue(forKey: key) ?? false
    }

    private static func scheduleRerunAfterLoads(
        firebaseBackend: FirebaseBackend,
        bookingStore: BookingStore,
        managerScheduleStore: ManagerScheduleStore,
        from periodStart: Date?,
        retryFailed: Bool
    ) {
        let key = rerunKey(periodStart)
        guard queueRerun(key: key, retryFailed: retryFailed) else { return }
        Task { @MainActor [weak firebaseBackend, weak bookingStore, weak managerScheduleStore] in
            let steps = Int(rerunWaitSeconds / 0.5)
            for _ in 0..<steps {
                guard let bookingStore, let managerScheduleStore else { break }
                if !bookingStore.isLoading && !managerScheduleStore.isLoading { break }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            let retry = takeQueuedRerun(key: key)
            guard let firebaseBackend, let bookingStore, let managerScheduleStore else { return }
            // Still reading after a minute: wait again (review #231) rather than give up, keeping `retryFailed`.
            // `ensurePeriodBookings` queues the next wait itself while a read is in flight.
            ensurePeriodBookings(
                firebaseBackend: firebaseBackend,
                bookingStore: bookingStore,
                managerScheduleStore: managerScheduleStore,
                from: periodStart,
                retryFailed: retry
            )
        }
    }

    /// `blockMessage` plus RULEBOOK 1.43.0 §8 `timesheetSnapshotReady`: sign-off, counter-signature, the agreed snapshot
    /// and invoices also wait for the period's bookings ("Loading bookings…"), or say they could not be loaded.
    static func blockMessage(
        state: PayInputsLoadState,
        organization: Organization?,
        bookings: (loaded: Bool, failed: Bool),
        scope: PayOverlayScope = .ownPay
    ) -> String? {
        if let blocked = blockMessage(state: state, organization: organization, scope: scope) { return blocked }
        guard let ready = CanonicalBusinessEngine.timesheetSnapshotReady(
            bookingsLoaded: bookings.loaded,
            bookingsFailed: bookings.failed
        ) else {
            return "The rulebook did not answer. Try again."
        }
        guard !ready.ready else { return nil }
        let message = ready.message ?? "Loading bookings…"
        guard bookings.failed else { return message }
        return StoredDateReads.adding(to: message, bookingLists, organizationId: organization?.firestoreDocumentId)
    }
}

/// RULEBOOK 1.47.0 §8 (review of #234, B): a signed sheet's booking-change check needs the pay run's bookings and the
/// operatives list. When a read failed (offline) or the operatives load stopped without finishing, the screen says so
/// with Retry — never "Checking…" for ever. Screen state only; the rule is still `signedTimesheetBookingChanges`.
enum SignedTimesheetCheckAvailability {
    static var unavailableMessage: String {
        StoredDateReads.adding(
            to: "Can't check the bookings on this timesheet right now — you may be offline. Check your connection and tap Retry.",
            PayInputsLoad.bookingLists, organizationId: OrganizationRulebookContext.organizationId
        )
    }
    static let checkingMessage = "Checking the bookings on this timesheet…"

    /// The operatives list will not finish on its own: not loading and never finished for this organisation, or its
    /// load gave up (`OperativeStore`'s own timeout sets `errorMessage`).
    static func operativesStalled(isLoading: Bool, finishedLoadOrganizationId: String?, errorMessage: String?, organizationId: String?) -> Bool {
        guard let organizationId, !isLoading else { return false }
        return errorMessage != nil || finishedLoadOrganizationId != organizationId
    }

    @MainActor
    static func operativesStalled(_ store: OperativeStore, organizationId: String?) -> Bool {
        operativesStalled(
            isLoading: store.isLoading,
            finishedLoadOrganizationId: store.finishedLoadOrganizationId,
            errorMessage: store.errorMessage,
            organizationId: organizationId
        )
    }

    /// Whether to show `unavailableMessage` (with Retry) instead of `checkingMessage`: the bookings read failed, or the
    /// operatives list is not loaded and will not finish without a retry.
    static func unavailable(bookingsFailed: Bool, operativesLoaded: Bool, operativesStalled: Bool) -> Bool {
        bookingsFailed || (!operativesLoaded && operativesStalled)
    }
}

/// The "pay could not be worked out" notice with a Retry button.
struct PayInputsFailureBanner: View {
    let message: String
    let retry: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 8) {
                Text(message)
                    .font(.footnote)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Retry", action: retry)
                    .font(.footnote.weight(.semibold))
                    .accessibilityIdentifier("payInputs.retry")
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(Color.orange.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityIdentifier("payInputs.failure")
    }
}

/// RULEBOOK 1.43.0 (review r318, 3rd round): the period's timesheet could not be read. It covers the whole sheet, so
/// there is no blank sheet to edit, sign or add to — only the message and Retry, until it loads.
struct TimesheetPeriodLoadFailedView: View {
    let retry: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.icloud.fill")
                .font(.largeTitle)
                .foregroundStyle(.red)
            Text(TimesheetDraftStore.periodReadFailedMessage)
                .font(.body.weight(.semibold))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button("Retry", action: retry)
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("timesheets.periodLoadRetry")
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .accessibilityIdentifier("timesheets.periodLoadFailed")
    }
}

/// RULEBOOK 1.43.0 (review r318): the wording of a User Timesheets export (web `lib/timesheets/timesheetExportRun.ts`
/// `exportSummaryMessage`, `EXPORT_RECOVER_HINT`) and of the Exported tab's rebuilt Download PDF. Copy only.
enum TimesheetExportMessages {
    /// Web `EXPORT_RECOVER_HINT`.
    static let exportRecoverHint = "Open Exported to download any timesheet again."

    /// True for a message about an export or a download that did not happen: shown in red.
    static func isProblem(_ message: String) -> Bool {
        message.contains("Failed")
            || ["Pay history could not", "Couldn't", "Can't", "Export stopped"].contains { message.hasPrefix($0) }
    }

    /// RULEBOOK 1.43.0 (review r318): the Exported tab's Download PDF of a sheet exported before signed copies were kept
    /// (no stored `weeklyReportOverride`) is rebuilt from today's bookings and rates; asked first and marked on the PDF.
    static let rebuiltExportConfirmMessage = "This timesheet was exported before signed copies were kept, so this PDF is rebuilt from today's bookings and rates and may differ from the one sent at the time."

    static func rebuiltExportNote(on date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_GB")
        formatter.timeZone = OrganizationRulebookContext.calendar.timeZone
        formatter.dateFormat = "d MMM yyyy, HH:mm"
        return "Rebuilt on \(formatter.string(from: date)) — may differ from the original export."
    }

    /// RULEBOOK 1.190.0 §8 `timesheetExportSkipLines`: the people whose timesheet was no longer signed, or no longer there,
    /// when it was read to be exported. One line per reason; none is left out in silence.
    static func skipLines(notSigned: [String], missing: [String]) -> [String] {
        let rows = notSigned.map { ["name": $0, "reason": "notSigned"] } + missing.map { ["name": $0, "reason": "missing"] }
        guard !rows.isEmpty else { return [] }
        return CanonicalBusinessEngine.callJSON("timesheetExportSkipLines", arguments: [rows]) as? [String]
            ?? ["Not exported (\((notSigned + missing).joined(separator: ", ")))."]
    }

    /// RULEBOOK 1.142.0 §8 `timesheetExportSummaryMessage`: what was exported, what was sent, what could not be sent and
    /// why — never "Export failed" once anything was stamped. Owner 21 Dec ("keep all 7", choice 5): when one pay run's
    /// email fails the message names that run and lists the runs that were sent. While every email went, the message is
    /// the one the iPhone has always shown (web also lists the runs then: a question for the owner).
    static func summaryMessage(
        stamped: [String],
        notSent: [String],
        emailProblem: String?,
        recipientEmail: String?,
        sentCount: Int,
        backupSkipped: [String],
        skipped: [String],
        stampError: String?,
        emailRuns: [TimesheetExportEmailRun] = [],
        taxNumbersUnread: [String] = []
    ) -> String {
        let runs = emailRuns.contains { !$0.sent } ? emailRuns : []
        let runRows: [[String: Any]] = runs.map { run in
            ["run": run.run, "sent": run.sent, "count": run.count, "reason": RulebookJSON.orNull(run.reason)]
        }
        let input: [String: Any] = [
            "stamped": stamped,
            "notSent": notSent,
            "emailProblem": RulebookJSON.orNull(emailProblem),
            "recipientEmail": RulebookJSON.orNull(recipientEmail),
            "sentCount": sentCount,
            "backupSkipped": backupSkipped,
            "skipped": skipped,
            "stampError": RulebookJSON.orNull(stampError),
            "emailRuns": runRows,
            "taxNumbersUnread": taxNumbersUnread,
        ]
        if let message = CanonicalBusinessEngine.callJSON("timesheetExportSummaryMessage", arguments: [input]) as? String {
            return message
        }
        // The script did not answer: still say how many were exported and everything that went wrong.
        var sentences = ["\(stamped.count) exported."]
        sentences.append(contentsOf: notSent)
        sentences.append(contentsOf: runs.compactMap { $0.reason })
        if let emailProblem { sentences.append(emailProblem) }
        if let stampError { sentences.append(stampError) }
        return sentences.joined(separator: " ")
    }

}
