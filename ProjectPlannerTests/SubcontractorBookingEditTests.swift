import XCTest
@testable import Project_Planner

/// RULEBOOK 1.160.0 §4.3 `editHoursOnlySave` (owner 23 Dec): Edit booking on a sub contractor booking keeps its slot,
/// times and break when the times were left as they opened. TEST data only.
@MainActor
final class SubcontractorBookingEditTests: XCTestCase {
    private let policy = OrgPayrollTimePolicy.default

    private func booking(
        _ slot: TimeSlot, start: String? = nil, end: String? = nil, breakRemoved: Bool = false, contacts: [UUID] = []
    ) throws -> SubcontractorBooking {
        SubcontractorBooking(
            subcontractorId: UUID(),
            projectId: UUID(),
            date: try XCTUnwrap(CanonicalBusinessEngine.date(fromDayKey: "2026-11-02")),
            timeSlot: slot,
            workStartTime: start,
            workEndTime: end,
            isBreakRemoved: breakRemoved,
            bookedBy: "TEST",
            bookedContactIds: contacts
        )
    }

    private func opened(_ booking: SubcontractorBooking) -> (start: String, end: String) {
        OperativeCustomHoursSheet.openingTimes(
            policy: policy,
            referenceDay: Date(),
            initialChoice: OperativeDayBookingChoice(
                timeSlot: booking.timeSlot,
                workStartTime: booking.workStartTime,
                workEndTime: booking.workEndTime,
                isBreakRemoved: true,
                otMultiplierOverride: nil
            )
        )
    }

    // MARK: Hours

    func testAnUntouchedBookingKeepsItsHours() throws {
        let bookings = [
            try booking(.morning),
            try booking(.afternoon),
            try booking(.fullDay),
            try booking(.fullDay, breakRemoved: true),
            try booking(.evening),
            try booking(.customHours, start: "08:00", end: "12:00", breakRemoved: true),
            // Off the quarter hour, and stored with its break on: neither is rewritten.
            try booking(.customHours, start: "07:40", end: "16:10"),
        ]
        for stored in bookings {
            let times = opened(stored)
            let saved = SubcontractorBookingHoursEdit.edited(stored, start: times.start, end: times.end, openedTimes: times)
            XCTAssertTrue(saved.hasSameHours(as: stored), "\(stored.timeSlot.rawValue) \(stored.workStartTime ?? "-")")
        }
    }

    func testAChangeOnTheWheelsIsCustomHoursWithNoUnpaidBreak() throws {
        let morning = try booking(.morning)
        let times = opened(morning)
        let saved = SubcontractorBookingHoursEdit.edited(morning, start: times.start, end: "18:00", openedTimes: times)
        XCTAssertEqual(saved.timeSlot, .customHours)
        XCTAssertEqual(saved.workStartTime, times.start)
        XCTAssertEqual(saved.workEndTime, "18:00")
        XCTAssertTrue(saved.isBreakRemoved, "as a new sub contractor booking")
    }
}
