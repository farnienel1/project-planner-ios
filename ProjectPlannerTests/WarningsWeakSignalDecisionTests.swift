import XCTest
@testable import Project_Planner

/// Owner report 7 Dec ("weak signal warning on warnings and warnings not loading on iPhone very well … this seems to
/// keep happening"). "Weak signal" was said 10 s after Warnings opened whatever the reason for the wait, so a slow scan
/// on a good connection said it. It is now said only when the phone is online, has waited, and is still waiting on
/// the server; otherwise the screen shows a quiet "Updating" line over the saved warnings.
@MainActor
final class WarningsWeakSignalDecisionTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 10_000)

    private func note(
        online: Bool = true,
        completed: Bool = false,
        after seconds: TimeInterval,
        waitingForServer: Bool
    ) -> WarningsWeakSignal.Note {
        WarningsWeakSignal.note(
            isOnline: online,
            hasCompletedLiveDetection: completed,
            waitingSince: start,
            now: start.addingTimeInterval(seconds),
            waitingForServer: waitingForServer
        )
    }

    /// The false positive: every input loaded, the scan is just slow on the phone. Never "Weak signal".
    func testSlowLocalScanIsUpdatingNotWeakSignal() {
        XCTAssertEqual(note(after: 0, waitingForServer: false), .updating)
        XCTAssertEqual(note(after: 10, waitingForServer: false), .updating)
        XCTAssertEqual(note(after: 120, waitingForServer: false), .updating)
    }

    func testServerWaitIsWeakSignalOnlyAfterTheWait() {
        XCTAssertEqual(note(after: 0, waitingForServer: true), .updating)
        XCTAssertEqual(note(after: WarningsWeakSignal.waitSeconds - 0.1, waitingForServer: true), .updating)
        XCTAssertEqual(note(after: WarningsWeakSignal.waitSeconds, waitingForServer: true), .weakSignal)
    }

    func testOfflineAndCompletedSayNothingHere() {
        // Offline has its own "Last updated" label.
        XCTAssertEqual(note(online: false, after: 60, waitingForServer: true), .none)
        // A live scan has published: no note.
        XCTAssertEqual(note(completed: true, after: 60, waitingForServer: true), .none)
    }

    func testWaitingForServerIsAMissingInputOrAnUnansweredOrganisationRead() {
        var readiness = WarningInputsReadiness.allLoaded
        XCTAssertFalse(WarningsWeakSignal.isWaitingForServer(readiness: readiness, organisationReadTimedOut: false))
        XCTAssertTrue(WarningsWeakSignal.isWaitingForServer(readiness: readiness, organisationReadTimedOut: true))
        readiness.bookingsLoaded = false
        XCTAssertTrue(WarningsWeakSignal.isWaitingForServer(readiness: readiness, organisationReadTimedOut: false))
        // Settings and payment runs are read by the scan itself (the organisation read covers them).
        var settingsOnly = WarningInputsReadiness.allLoaded
        settingsOnly.organisationSettingsLoaded = false
        XCTAssertFalse(WarningsWeakSignal.isWaitingForServer(readiness: settingsOnly, organisationReadTimedOut: false))
    }

    func testUpdatingNoteText() {
        XCTAssertEqual(
            WarningsWeakSignal.updatingNote(lastUpdated: "Last updated 7 Dec 2026, 09:05"),
            "Updating warnings… Last updated 7 Dec 2026, 09:05"
        )
        XCTAssertEqual(WarningsWeakSignal.updatingNote(lastUpdated: nil), "Updating warnings…")
    }

    // MARK: - The organisation read (review of #344)

    private struct OtherError: Error {}

    func testOnlyNoAnswerCountsAsUnanswered() {
        XCTAssertTrue(WarningOrganizationReadState.meansNoAnswer(FirestoreWriteAck.ReadTimedOut()))
        XCTAssertTrue(WarningOrganizationReadState.meansNoAnswer(NSError(domain: "FIRFirestoreErrorDomain", code: 14)))
        XCTAssertTrue(WarningOrganizationReadState.meansNoAnswer(NSError(domain: "FIRFirestoreErrorDomain", code: 4)))
        XCTAssertFalse(WarningOrganizationReadState.meansNoAnswer(NSError(domain: "FIRFirestoreErrorDomain", code: 7)))
        XCTAssertFalse(WarningOrganizationReadState.meansNoAnswer(CancellationError()))
        XCTAssertFalse(WarningOrganizationReadState.meansNoAnswer(OtherError()))
    }

    func testAReadOutAWhileIsWaitingAndAnAnswerClearsIt() {
        var read = WarningOrganizationReadState()
        let token = read.start(organizationId: "org-A", at: start)
        XCTAssertFalse(read.isWaitingForServer(currentOrganizationId: "org-A", now: start.addingTimeInterval(1)))
        XCTAssertTrue(read.isWaitingForServer(
            currentOrganizationId: "org-A",
            now: start.addingTimeInterval(WarningOrganizationReadState.pendingPatienceSeconds)
        ))
        read.finish(token: token, currentOrganizationId: "org-A", error: nil)
        XCTAssertFalse(read.isWaitingForServer(currentOrganizationId: "org-A", now: start.addingTimeInterval(60)))
    }

    func testATimeoutStaysUntilTheNextReadStarts() {
        var read = WarningOrganizationReadState()
        var token = read.start(organizationId: "org-A", at: start)
        read.finish(token: token, currentOrganizationId: "org-A", error: FirestoreWriteAck.ReadTimedOut())
        XCTAssertTrue(read.isWaitingForServer(currentOrganizationId: "org-A", now: start))
        // The next read clears it at its start.
        token = read.start(organizationId: "org-A", at: start.addingTimeInterval(5))
        XCTAssertFalse(read.isWaitingForServer(currentOrganizationId: "org-A", now: start.addingTimeInterval(5.5)))
        // A refusal or a cancelled scan is not a connection problem.
        read.finish(token: token, currentOrganizationId: "org-A", error: CancellationError())
        XCTAssertFalse(read.isWaitingForServer(currentOrganizationId: "org-A", now: start.addingTimeInterval(60)))
    }

    func testAnotherOrganisationsResultIsIgnored() {
        var read = WarningOrganizationReadState()
        let token = read.start(organizationId: "org-A", at: start)
        // The person switched company before the read answered: the result is dropped.
        read.finish(token: token, currentOrganizationId: "org-B", error: FirestoreWriteAck.ReadTimedOut())
        XCTAssertFalse(read.isWaitingForServer(currentOrganizationId: "org-B", now: start.addingTimeInterval(60)))
        // And org-A's state never speaks for org-B.
        var timedOut = WarningOrganizationReadState()
        let timedOutToken = timedOut.start(organizationId: "org-A", at: start)
        timedOut.finish(token: timedOutToken, currentOrganizationId: "org-A", error: FirestoreWriteAck.ReadTimedOut())
        XCTAssertFalse(timedOut.isWaitingForServer(currentOrganizationId: "org-B", now: start))
    }

    /// Re-check of #344: an older read that answers (or is cancelled) after a newer one started never touches the
    /// newer read's state.
    func testOverlappingReadsOnlyTheNewestCounts() {
        var read = WarningOrganizationReadState()
        let older = read.start(organizationId: "org-A", at: start)
        let newer = read.start(organizationId: "org-A", at: start.addingTimeInterval(1))
        // The older one times out after the newer started: ignored.
        read.finish(token: older, currentOrganizationId: "org-A", error: FirestoreWriteAck.ReadTimedOut())
        XCTAssertFalse(read.isWaitingForServer(currentOrganizationId: "org-A", now: start.addingTimeInterval(1.5)))
        // The older one is cancelled: it does not clear the newer read being out.
        read.finish(token: older, currentOrganizationId: "org-A", error: CancellationError())
        XCTAssertTrue(read.isWaitingForServer(currentOrganizationId: "org-A", now: start.addingTimeInterval(4)))
        // The newer one's own answer counts.
        read.finish(token: newer, currentOrganizationId: "org-A", error: NSError(domain: "FIRFirestoreErrorDomain", code: 14))
        XCTAssertTrue(read.isWaitingForServer(currentOrganizationId: "org-A", now: start.addingTimeInterval(4)))
        read.finish(token: older, currentOrganizationId: "org-A", error: nil)
        XCTAssertTrue(read.isWaitingForServer(currentOrganizationId: "org-A", now: start.addingTimeInterval(5)),
                      "an older read answering late never clears the newer read's timeout")
    }

    // MARK: - Saved warnings at launch (review of #344)

    private func savedCache(organizationId: String, rows: [Warning]) -> WarningsDiskCache {
        WarningsDiskCache(
            organizationId: organizationId,
            savedAt: start,
            hasCompletedLiveDetection: true,
            allGeneratedWarnings: rows,
            activeWarnings: rows,
            warningCount: rows.count,
            highCount: rows.count,
            mediumCount: 0,
            lowCount: 0,
            userId: "TEST-USER"
        )
    }

    private var oldRow: Warning {
        let yesterday = CanonicalBusinessEngine.businessCalendar.date(byAdding: .day, value: -1, to: Date())!
        return Warning(resolutionKey: "old", type: .unbookedLabour, title: "TEST", message: "TEST", severity: .high,
                       occurrenceDate: yesterday)
    }

    /// Blocker in review: the open company differs from the one whose saved list this service holds.
    func testAnotherCompanysSavedWarningsAreNeverShown() {
        let cache = savedCache(organizationId: "org-A", rows: [oldRow])
        XCTAssertNil(WarningsService.savedRowsToShow(
            cache: cache, heldOrganizationId: "org-A", currentOrganizationId: "org-B",
            signedInUserId: "TEST-USER", settingsLoaded: false, detection: nil, invoicing: nil
        ))
        XCTAssertNil(WarningsService.savedRowsToShow(
            cache: cache, heldOrganizationId: "org-A", currentOrganizationId: nil,
            signedInUserId: "TEST-USER", settingsLoaded: false, detection: nil, invoicing: nil
        ))
        XCTAssertNil(WarningsService.savedRowsToShow(
            cache: savedCache(organizationId: "org-B", rows: [oldRow]), heldOrganizationId: "org-A",
            currentOrganizationId: "org-A", signedInUserId: "TEST-USER", settingsLoaded: false,
            detection: nil, invoicing: nil
        ))
        // Another account on the same company.
        XCTAssertNil(WarningsService.savedRowsToShow(
            cache: cache, heldOrganizationId: "org-A", currentOrganizationId: "org-A",
            signedInUserId: "SOMEONE-ELSE", settingsLoaded: false, detection: nil, invoicing: nil
        ))
    }

    private var todayRow: Warning {
        Warning(resolutionKey: "today", type: .unbookedLabour, title: "TEST", message: "TEST", severity: .high,
                occurrenceDate: CanonicalBusinessEngine.businessCalendar.startOfDay(for: Date()))
    }

    /// Re-check of #344: before this company's settings load, rows dated before today still go (Friday's rows are not
    /// shown on Monday); today's stay.
    func testSavedRowsBeforeSettingsLoadDropDaysBeforeToday() {
        let cache = savedCache(organizationId: "org-A", rows: [oldRow, todayRow])
        let rows = WarningsService.savedRowsToShow(
            cache: cache, heldOrganizationId: "org-A", currentOrganizationId: "ORG-A",
            signedInUserId: "TEST-USER", settingsLoaded: false, detection: .default, invoicing: .default
        )
        XCTAssertEqual(rows?.map(\.resolutionKey), ["today"])
        // Only past rows saved: nothing left, so no saved list (the loading state stays, never a saved all-clear).
        let onlyOld = WarningsService.savedRowsToShow(
            cache: savedCache(organizationId: "org-A", rows: [oldRow]), heldOrganizationId: "org-A",
            currentOrganizationId: "org-A", signedInUserId: "TEST-USER", settingsLoaded: false,
            detection: nil, invoicing: nil
        )
        XCTAssertEqual(onlyOld?.map(\.resolutionKey), [])
    }

    /// Re-check of #344: approving or dismissing while a saved list is on screen (no live scan yet) never writes over
    /// the last good scan saved on this device.
    func testResolutionsBeforeALiveScanDoNotOverwriteTheSavedScan() throws {
        let service = WarningsService.shared
        let organizationId = "TEST-org-persist-\(UUID().uuidString)"
        service.adoptOrganization(organizationId)
        XCTAssertFalse(service.hasCompletedLiveDetection)
        WarningsDiskCacheStore.save(savedCache(organizationId: organizationId, rows: [todayRow]))
        WarningsDiskCacheStore.flushPendingWritesForTesting()
        service.reapplyResolutions()
        WarningsDiskCacheStore.flushPendingWritesForTesting()
        let after = WarningsDiskCacheStore.load(organizationId: organizationId)
        XCTAssertTrue(after.hasCompletedLiveDetection, "the last good scan is kept")
        XCTAssertEqual(after.allGeneratedWarnings.map(\.resolutionKey), ["today"])
    }

    /// Sign-out empties the list and the count; the next sign-in in the same company starts empty and waits for its own scan.
    func testSignOutEmptiesTheListAndTheSameCompanyStartsAnew() {
        let service = WarningsService.shared
        let organizationId = "TEST-org-sign-out-\(UUID().uuidString)"
        service.adoptOrganization(organizationId)
        WarningsDiskCacheStore.save(savedCache(organizationId: organizationId, rows: [todayRow]))
        WarningsDiskCacheStore.flushPendingWritesForTesting()
        func show(_ userId: String) -> Bool {
            service.showSavedWarningsWhileWaiting(
                signedInUserId: userId, currentOrganizationId: organizationId, settingsLoaded: false, detection: nil, invoicing: nil
            )
        }
        XCTAssertTrue(show("TEST-USER"))
        XCTAssertEqual(service.activeWarnings.count, 1)
        service.clearOnSignOut()
        XCTAssertTrue(service.activeWarnings.isEmpty)
        XCTAssertTrue(service.allGeneratedWarnings.isEmpty)
        XCTAssertEqual(service.warningCount, 0)
        XCTAssertFalse(show("TEST-USER"), "no company is held")
        service.adoptOrganization(organizationId)
        XCTAssertFalse(service.hasCompletedLiveDetection)
        XCTAssertFalse(show("ANOTHER-USER"), "another person never sees it")
        XCTAssertTrue(service.activeWarnings.isEmpty)
        service.clearOnSignOut()
    }
}
