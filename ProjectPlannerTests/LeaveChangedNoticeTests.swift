import XCTest
@testable import Project_Planner

/// RULEBOOK 1.152.0 §13 (owner 21 Dec, P410): the notice when a manager books or removes someone's annual leave.
final class LeaveChangedNoticeTests: XCTestCase {
    private func input(_ extra: [String: Any]) -> [String: Any] {
        var input: [String: Any] = [
            "holidayId": "6f1c2a9e-0000-4000-8000-000000000001", "recipientUserId": "TEST-SAM",
            "startDayKey": "2026-12-08", "endDayKey": "2026-12-08", "timeSlot": "FULL DAY",
        ]
        input.merge(extra) { $1 }
        return input
    }

    func testLeaveBookedForSomeoneNamesWhoBookedIt() throws {
        func message(_ firstName: String, _ surname: String, _ email: String) -> String? {
            CanonicalBusinessEngine.leaveChangedNotice("holidayBookedForYouNotice", input: input([
                "bookedBy": ["firstName": firstName, "surname": surname, "email": email],
            ]))?.message
        }
        let tail = " booked your annual leave for 8 Dec 2026 (FULL DAY). Tap to view your annual leave."
        XCTAssertEqual(message("Pat", "Lee", "pat@site.test"), "Pat Lee" + tail)
        XCTAssertEqual(message("", "", "pat@site.test"), "pat@site.test" + tail)
        XCTAssertEqual(message("", "", ""), "Your manager" + tail)
    }

    func testLeaveRemovedByAManagerWithNoNameReadsManager() throws {
        let row = try XCTUnwrap(CanonicalBusinessEngine.leaveChangedNotice(
            "holidayCancelledByManagerNotice", input: input(["managerName": "", "endDayKey": "2026-12-10"])
        ))
        XCTAssertEqual(row.type, "holiday_cancelled_by_manager")
        XCTAssertEqual(row.message, "Manager has cancelled your annual leave request for 8 Dec 2026 – 10 Dec 2026 (FULL DAY).")
        // The same row id the app already used, so a notice sent before the update is not sent again.
        XCTAssertEqual(
            UUID(uuidString: row.id),
            NotificationService.syntheticNotificationId(fromKey: "annualLeaveCancelled|6F1C2A9E-0000-4000-8000-000000000001|TEST-SAM")
        )
    }

    func testAGhostIsNeverTold() {
        XCTAssertNil(CanonicalBusinessEngine.leaveChangedNotice("holidayBookedForYouNotice", input: input(["person": ["ghost": true]])))
    }
}
