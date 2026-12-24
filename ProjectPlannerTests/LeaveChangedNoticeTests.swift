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

/// "Also off" beside a leave request (register 23 Dec: leave with a cancellation still waiting counts, RULEBOOK §9).
final class LeaveAlsoOffTests: XCTestCase {
    func testLeaveWithACancellationStillWaitingCounts() throws {
        func leave(_ userId: String, _ from: String, _ to: String, status: HolidayStatus = .approved, cancelling: Bool = false) throws -> HolidayBooking {
            HolidayBooking(
                organizationId: "TEST-org", userId: userId,
                startDate: try XCTUnwrap(OrganizationRulebookContext.date(fromDayKey: from)),
                endDate: try XCTUnwrap(OrganizationRulebookContext.date(fromDayKey: to)),
                status: status, cancellationRequestedAt: cancelling ? Date(timeIntervalSince1970: 1_800_000_000) : nil
            )
        }
        let request = try leave("TEST-SAM", "2026-12-07", "2026-12-09", status: .pending)
        XCTAssertTrue(LeaveAlsoOff.counts(try leave("TEST-ANN", "2026-12-08", "2026-12-08", cancelling: true), beside: request))
        XCTAssertTrue(LeaveAlsoOff.counts(try leave("TEST-BO", "2026-12-09", "2026-12-11"), beside: request))
        XCTAssertFalse(LeaveAlsoOff.counts(try leave("TEST-CAT", "2026-12-08", "2026-12-08", status: .pending), beside: request))
        XCTAssertFalse(LeaveAlsoOff.counts(try leave("TEST-DEE", "2026-12-10", "2026-12-11"), beside: request))
        XCTAssertFalse(LeaveAlsoOff.counts(request, beside: request))
    }
}
