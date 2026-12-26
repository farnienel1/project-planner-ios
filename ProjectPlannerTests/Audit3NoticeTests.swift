import UserNotifications
import XCTest
@testable import Project_Planner

/// Audit 3 (26 Dec), notifications: who is told, and when this phone rings.
@MainActor
final class Audit3NoticeTests: XCTestCase {
    private func source(_ rel: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Project Planner")
        return try String(contentsOf: root.appendingPathComponent(rel), encoding: .utf8)
    }

    /// The text between `start` and the first `end` after it.
    private func part(from start: String, to end: String, in text: String) throws -> String {
        let from = try XCTUnwrap(text.range(of: start), start)
        let to = try XCTUnwrap(text.range(of: end, range: from.upperBound..<text.endIndex), end)
        return String(text[from.lowerBound..<to.lowerBound])
    }

    // MARK: 1. "You've Been Booked" only for a booking that was kept

    /// RULEBOOK §37 (owner decision P184): a booking kept without a signal still tells the person; a refused one never.
    func testOnlyARefusedBookingTellsNobody() {
        XCTAssertTrue(BookingSaveResult.saved.keepsBooking)
        XCTAssertTrue(BookingSaveResult.queued("Pending sync").keepsBooking)
        XCTAssertFalse(BookingSaveResult.refused("Not allowed").keepsBooking)
    }

    func testBookLabourAndQuickAddAskTheSaveBeforeTelling() throws {
        let labour = try source("Views/BookLabourFlowView.swift")
        let party = try part(from: "private func commitPartyBookings(", to: "private func saveOperativeBooking(", in: labour)
        let asked = try XCTUnwrap(party.range(of: "guard result.keepsBooking else { continue }"))
        let told = try XCTUnwrap(party.range(of: "await notificationService.notifyBookedUsers("))
        XCTAssertLessThan(asked.lowerBound, told.lowerBound)
        let single = try part(from: "private func saveOperativeBooking(", to: "let finalResult = saveResult", in: labour)
        XCTAssertTrue(single.contains("if saveResult.keepsBooking {\n                await notificationService.notifyBookedUsers("))
        XCTAssertEqual(labour.components(separatedBy: "notifyBookedUsers(").count - 1, 2, "every notice of this page is asked for above")

        let detail = try source("Views/ProjectDetailView.swift")
        XCTAssertTrue(detail.contains("if saveResult.keepsBooking {\n                Task {\n                    await service.notifyBookedUsers("))
        XCTAssertEqual(detail.components(separatedBy: "notifyBookedUsers(").count - 1, 1)
    }

    // MARK: 3. The phone's own alerts go with the person and the company

    /// An alert whose person signed out, or whose company was closed, while it was being set is not set.
    func testARefreshFromBeforeASignOutSetsNothingAfterIt() async {
        let alerts = LocalNotificationService.shared
        let before = alerts.alertSession
        alerts.removeAllPendingAlerts()
        XCTAssertNotEqual(alerts.alertSession, before)
        await alerts.scheduleQualificationExpiryOneShot(
            identifier: "deadline.TEST-late.due", title: "TEST", body: "TEST", fireAt: Date().addingTimeInterval(3_600), session: before
        )
        let pending = await UNUserNotificationCenter.current().pendingNotificationRequests()
        XCTAssertFalse(pending.contains { $0.identifier == "deadline.TEST-late.due" })
    }

    func testEverySignOutAndCompanySwitchTakesTheAlertsAway() throws {
        let service = try source("Core/NotificationService.swift")
        let observers = try part(from: "    init() {", to: "    func setFirebaseBackend(", in: service)
        XCTAssertTrue(observers.contains("forName: .userDidSignOut"), "also when Firebase ended the session itself")
        XCTAssertTrue(observers.contains("self?.removeOwnAlerts()"))
        let reset = try part(from: "func resetInbox(clearIconBadge: Bool = false) {", to: "\n    }\n", in: service)
        XCTAssertTrue(reset.contains("removeOwnAlerts()"), "the app's sign-out and a company switch")
        let removal = try part(from: "private func removeOwnAlerts() {", to: "\n    }\n", in: service)
        XCTAssertTrue(removal.contains("pendingScheduledDeadlineNotifications = []"))
        XCTAssertTrue(removal.contains("LocalNotificationService.shared.removeAllPendingAlerts()"))
        // The company just opened gets its own.
        let opened = try part(from: "func discardForOrganizationSwitch() {", to: "\n    }\n", in: service)
        XCTAssertTrue(opened.contains("refreshDailyMaterialCutOffReminder()"))
        XCTAssertTrue(opened.contains("refreshQualificationExpiryReminders()"))
    }
}
