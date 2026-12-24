import XCTest
@testable import Project_Planner

/// RULEBOOK 1.149.0 §21 (owner 23 Dec, C-Q3): a sub contractor on a job's day list shows start to finish only and never
/// counts in the day's overtime (`jobScheduleDayList`).
@MainActor
final class JobScheduleDayFirmTests: XCTestCase {
    private let policy = LogicFixtures.policy

    func testTheDaysOvertimeIsTheRulebooksWithoutFirms() throws {
        let key = "2026-11-17"
        let day = try XCTUnwrap(CanonicalBusinessEngine.date(fromDayKey: key))
        let labour = LogicFixtures.booking(on: day, slot: .customHours, start: "07:30", end: "18:00")
        let manager = ManagerSiteBooking(
            userId: "TEST-MAX", date: day, timeSlot: .customHours, locationType: .project, locationId: UUID(),
            workStartTime: "07:30", workEndTime: "19:00"
        )
        func row(_ id: String, _ start: String, _ end: String, _ extra: [String: Any]) -> [String: Any] {
            var row: [String: Any] = [
                "id": id, "dayKey": key, "timeSlot": "CUSTOM_HOURS", "workStartTime": start, "workEndTime": end, "status": "Confirmed",
            ]
            row.merge(extra) { $1 }
            return row
        }
        let policyJSON = try XCTUnwrap(CanonicalBusinessEngine.payrollPolicyJSON(policy))
        let answer = CanonicalBusinessEngine.callJSON("jobScheduleDayList", arguments: [[
            "dayKeys": [key],
            "bookings": [row("L1", "07:30", "18:00", ["operativeId": "TEST-A", "projectId": "TEST-JOB"])],
            "managerSiteBookings": [row("M1", "07:30", "19:00", ["userId": "TEST-MAX", "locationType": "project", "locationId": "TEST-JOB"])],
            "subcontractorBookings": [row("F1", "07:30", "18:00", ["subcontractorId": "TEST-F", "projectId": "TEST-JOB"])],
            "settings": ["payrollPolicy": policyJSON],
            "timeZone": OrganizationRulebookContext.timeZoneIdentifier,
        ] as [String: Any]]) as? [[String: Any]]
        let rule = try XCTUnwrap((answer?.first?["overtimeHours"] as? NSNumber)?.doubleValue)
        XCTAssertGreaterThan(rule, 0)
        XCTAssertEqual(
            JobScheduleDayOvertime.hours(bookings: [labour], managerBookings: [manager], policy: policy), rule, accuracy: 0.01
        )
    }

    func testAFirmShowsStartToFinishOnly() throws {
        let day = try XCTUnwrap(CanonicalBusinessEngine.date(fromDayKey: "2026-11-17"))
        let firm = SubcontractorBooking(
            subcontractorId: UUID(), projectId: UUID(), date: day, timeSlot: .customHours,
            workStartTime: "07:30", workEndTime: "18:00", isBreakRemoved: true, bookedBy: "unit-test"
        )
        XCTAssertEqual(JobScheduleDayFirm.timesText(firm, policy: policy), "07:30–18:00")
    }
}
