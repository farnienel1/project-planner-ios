import FirebaseFirestore
import XCTest
@testable import Project_Planner

/// RULEBOOK 1.190.0 §9 (owner 26 Dec): two managers decide the same leave request. The first decision stands; the second one is
/// not written and says so.
@MainActor
final class LeaveDecisionSaveTests: XCTestCase {
    private func instant(_ dayKey: String) throws -> Timestamp {
        Timestamp(date: try XCTUnwrap(OrganizationRulebookContext.date(fromDayKey: dayKey)))
    }

    private func document(_ status: String, end: String = "2026-12-08", _ more: [String: Any] = [:]) throws -> [String: Any] {
        let row: [String: Any] = [
            "userId": "TEST-U", "status": status, "timeSlot": "FULL DAY",
            "startDate": try instant("2026-12-07"), "endDate": try instant(end),
        ]
        return row.merging(more) { _, new in new }
    }

    private func state(
        _ action: LeaveDecisionSave.Action, _ stored: [String: Any]?, sentBefore: Bool = false
    ) -> LeaveDecisionSave.State? {
        LeaveDecisionSave.state(
            action, approverUid: "TEST-ME", documentId: "TEST-L1", stored: stored,
            seen: ["startDayKey": "2026-12-07", "endDayKey": "2026-12-08", "timeSlot": "FULL DAY"], sentBefore: sentBefore
        )
    }

    override func setUp() async throws {
        OrganizationRulebookContext.update(from: nil)
    }

    func testTheFirstDecisionStands() throws {
        XCTAssertEqual(state(.approve, try document("pending")), .open)
        XCTAssertEqual(state(.decline, try document("approved", ["approvedByUserId": "TEST-OTHER"])), .closed)
        XCTAssertEqual(state(.approve, try document("approved", ["approvedByUserId": "TEST-ME"])), .made, "their own, whose answer was lost")
        XCTAssertEqual(state(.approve, nil), .closed, "withdrawn")
        XCTAssertEqual(state(.approve, try document("pending", end: "2026-12-09")), .closed, "other days than on the screen")
    }

    func testAnAnswerToACancellationNeedsOneThatStillWaits() throws {
        let asked = try document("approved", ["cancellationRequestedAt": Timestamp(seconds: 1_790_000_000, nanoseconds: 0)])
        XCTAssertEqual(state(.approveCancellation, asked), .open)
        XCTAssertEqual(state(.keepBooking, asked), .open)
        XCTAssertEqual(state(.keepBooking, try document("approved")), .closed)
        XCTAssertEqual(state(.approveCancellation, nil), .closed)
        XCTAssertEqual(state(.approveCancellation, nil, sentBefore: true), .made)
    }

    func testTheSecondManagerIsToldAndTheDaysOnTheScreenAreCompared() throws {
        XCTAssertEqual(
            LeaveDecisionSave.closedMessage,
            "This request was already decided or changed by somebody else. Your decision was not saved. Look at it again."
        )
        let day = try XCTUnwrap(OrganizationRulebookContext.date(fromDayKey: "2026-12-07"))
        let booking = HolidayBooking(organizationId: "TEST-ORG", userId: "TEST-U", startDate: day, endDate: day, status: .pending)
        XCTAssertEqual(LeaveDecisionSave.seen(booking), ["startDayKey": "2026-12-07", "endDayKey": "2026-12-07", "timeSlot": "FULL DAY"])
    }

    /// Online only: offline nothing is written or kept for later, and the request stays as it was.
    func testOfflineADecisionIsRefused() async throws {
        XCTAssertFalse(OfflinePolicy.isEnabled(.annualLeaveApproval, isOnline: false))
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let views = ["HolidayView", "TasksDetailView", "OperativeAnnualLeaveViews"]
        for name in views {
            let text = try String(contentsOf: root.appendingPathComponent("Project Planner/Views/\(name).swift"), encoding: .utf8)
            // Each decision that was not saved stops before anybody is told of it.
            let decisions = text.components(separatedBy: "holidayStore.approveBooking(").count + text.components(separatedBy: "holidayStore.rejectBooking(").count - 2
            XCTAssertGreaterThan(decisions, 0)
            XCTAssertGreaterThanOrEqual(text.components(separatedBy: "if case .refused(let message) = result {").count - 1, decisions, name)
        }
    }
}
