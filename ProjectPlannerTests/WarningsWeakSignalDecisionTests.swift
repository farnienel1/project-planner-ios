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
        read.start(organizationId: "org-A", at: start)
        XCTAssertFalse(read.isWaitingForServer(currentOrganizationId: "org-A", now: start.addingTimeInterval(1)))
        XCTAssertTrue(read.isWaitingForServer(
            currentOrganizationId: "org-A",
            now: start.addingTimeInterval(WarningOrganizationReadState.pendingPatienceSeconds)
        ))
        read.finish(organizationId: "org-A", currentOrganizationId: "org-A", error: nil)
        XCTAssertFalse(read.isWaitingForServer(currentOrganizationId: "org-A", now: start.addingTimeInterval(60)))
    }

    func testATimeoutStaysUntilTheNextReadStarts() {
        var read = WarningOrganizationReadState()
        read.start(organizationId: "org-A", at: start)
        read.finish(organizationId: "org-A", currentOrganizationId: "org-A", error: FirestoreWriteAck.ReadTimedOut())
        XCTAssertTrue(read.isWaitingForServer(currentOrganizationId: "org-A", now: start))
        // The next read clears it at its start.
        read.start(organizationId: "org-A", at: start.addingTimeInterval(5))
        XCTAssertFalse(read.isWaitingForServer(currentOrganizationId: "org-A", now: start.addingTimeInterval(5.5)))
        // A refusal or a cancelled scan is not a connection problem.
        read.finish(organizationId: "org-A", currentOrganizationId: "org-A", error: CancellationError())
        XCTAssertFalse(read.isWaitingForServer(currentOrganizationId: "org-A", now: start.addingTimeInterval(60)))
    }

    func testAnotherOrganisationsResultIsIgnored() {
        var read = WarningOrganizationReadState()
        read.start(organizationId: "org-A", at: start)
        // The person switched company before the read answered: the result is dropped.
        read.finish(organizationId: "org-A", currentOrganizationId: "org-B", error: FirestoreWriteAck.ReadTimedOut())
        XCTAssertFalse(read.isWaitingForServer(currentOrganizationId: "org-B", now: start.addingTimeInterval(60)))
        // And org-A's state never speaks for org-B.
        var timedOut = WarningOrganizationReadState()
        timedOut.start(organizationId: "org-A", at: start)
        timedOut.finish(organizationId: "org-A", currentOrganizationId: "org-A", error: FirestoreWriteAck.ReadTimedOut())
        XCTAssertFalse(timedOut.isWaitingForServer(currentOrganizationId: "org-B", now: start))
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

    /// Before this company's settings load the saved rows are shown as saved; after, trimmed to today's window.
    func testSavedRowsAreTrimmedOnlyOnceSettingsHaveLoaded() {
        let cache = savedCache(organizationId: "org-A", rows: [oldRow])
        let untrimmed = WarningsService.savedRowsToShow(
            cache: cache, heldOrganizationId: "org-A", currentOrganizationId: "ORG-A",
            signedInUserId: "TEST-USER", settingsLoaded: false, detection: nil, invoicing: nil
        )
        XCTAssertEqual(untrimmed?.map(\.resolutionKey), ["old"])
        let trimmed = WarningsService.savedRowsToShow(
            cache: cache, heldOrganizationId: "org-A", currentOrganizationId: "org-A",
            signedInUserId: "TEST-USER", settingsLoaded: true, detection: nil, invoicing: nil
        )
        XCTAssertEqual(trimmed?.map(\.resolutionKey), [])
    }
}
