import FirebaseFirestore
import XCTest
@testable import Project_Planner

/// RULEBOOK 1.178.0 and two faults of the iPhone's own, fixed with it (owner, 24 Dec).
@MainActor
final class Rulebook1178Tests: XCTestCase {
    private func leave(_ id: UUID = UUID(), cancelling: Bool = false) -> HolidayBooking {
        let day = Date(timeIntervalSince1970: 1_788_825_600)
        return HolidayBooking(
            id: id, organizationId: "TEST-ORG", userId: "TEST-u", startDate: day, endDate: day,
            cancellationRequestedAt: cancelling ? day : nil)
    }

    private func key(_ booking: HolidayBooking, _ verb: String) -> String? {
        CanonicalBusinessEngine.lineManagerPeerNoticeKey(
            actorName: "Lee", actionSummary: AnnualLeaveNoticeText.decisionDateText(booking), peerId: "lm-2",
            actionVerb: verb, leave: AnnualLeaveNoticeText.peerDecision(booking, actionVerb: verb))
    }

    /// Two people approved for the same dates, and a request and then its cancellation, are different notices.
    func testEveryLeaveDecisionHasItsOwnPeerNotice() throws {
        let one = UUID()
        let first = try XCTUnwrap(key(leave(one), "approved"))
        XCTAssertTrue(first.hasSuffix("|approved|approved|\(one.uuidString.lowercased())"), first)
        XCTAssertNotEqual(first, key(leave(), "approved"))
        XCTAssertNotEqual(first, key(leave(one, cancelling: true), "approved"))
        XCTAssertEqual(first, key(leave(one), "approved"))
        XCTAssertEqual(AnnualLeaveNoticeText.peerDecision(leave(one, cancelling: true), actionVerb: "declined").kind, "cancellationDeclined")
        XCTAssertEqual(AnnualLeaveNoticeText.peerDecision(leave(one), actionVerb: "declined").kind, "declined")
    }

    /// "My projects and small works" on Book yourself in: a project is saved as a project.
    func testAProjectFromMyProjectsIsAProject() {
        XCTAssertEqual(ManagerSelfBookingTargetKind.locationType(forTargetPrefix: "project"), .project)
        XCTAssertEqual(ManagerSelfBookingTargetKind.locationType(forTargetPrefix: "managed-project"), .project)
        XCTAssertEqual(ManagerSelfBookingTargetKind.locationType(forTargetPrefix: "small"), .smallWork)
        XCTAssertEqual(ManagerSelfBookingTargetKind.locationType(forTargetPrefix: "managed-small"), .smallWork)
    }

    /// An entry's time survives being read and saved again, so the line manager's decision on it still counts.
    func testAnEntryKeepsItsTimeWhenSavedAgain() {
        for ms in stride(from: Int64(1_766_600_000_000), to: 1_766_600_002_000, by: 1) {
            let stored = Timestamp(seconds: ms / 1000, nanoseconds: Int32(ms % 1000) * 1_000_000)
            XCTAssertEqual(TimesheetDraftStore.entryTimestamp(stored.dateValue()), stored)
        }
        let early = Date(timeIntervalSince1970: -1.5)
        XCTAssertEqual(TimesheetDraftStore.entryTimestamp(early), Timestamp(seconds: -2, nanoseconds: 500_000_000))
    }
}
