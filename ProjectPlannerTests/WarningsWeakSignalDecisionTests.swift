import XCTest
@testable import Project_Planner

/// Owner report 7 Dec ("weak signal warning on warnings and warnings not loading on iPhone very well … this seems to
/// keep happening"). "Weak signal" was said 10 s after Warnings opened whatever the reason for the wait, so a slow scan
/// on a good connection said it. It is now said only when the phone is online, has waited, and is still waiting on
/// the server; otherwise the screen shows a quiet "Updating" line over the saved warnings.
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
}
