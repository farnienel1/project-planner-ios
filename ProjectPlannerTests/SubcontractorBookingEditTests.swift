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
            referenceDay: booking.date,
            initialChoice: SubcontractorBookingHoursEdit.openedChoice(booking, policy: policy)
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

    func testAnAmOpensOnItsOwnHalfSoTheWholeDayIsAChange() throws {
        let morning = try booking(.morning)
        let half = opened(morning)
        let day = opened(try booking(.fullDay))
        XCTAssertEqual(half.start, day.start)
        XCTAssertLessThan(half.end, day.end)

        let saved = SubcontractorBookingHoursEdit.edited(morning, start: day.start, end: day.end, openedTimes: half)
        XCTAssertEqual(saved.timeSlot, .customHours)
        XCTAssertEqual(saved.workStartTime, day.start)
        XCTAssertEqual(saved.workEndTime, day.end)
        XCTAssertTrue(saved.isBreakRemoved, "a sub contractor's custom hours have no unpaid break, as a new booking")
    }

    /// The wheels open on the nearest quarter hour; 08:00 and 16:30 are only for a text that is no clock time.
    func testAnOddTimeOpensOnTheNearestQuarterHour() {
        let start = BookingHMTimePickerSupport.clampToQuarterHour("07:40", fallbackHour: 8, fallbackMinute: 0)
        XCTAssertEqual(BookingHMTimePickerSupport.format(hour: start.hour, minute: start.minute), "07:45")
        let late = BookingHMTimePickerSupport.clampToQuarterHour("23:58", fallbackHour: 8, fallbackMinute: 0)
        XCTAssertEqual(BookingHMTimePickerSupport.format(hour: late.hour, minute: late.minute), "23:45")
        let blank = BookingHMTimePickerSupport.clampToQuarterHour("", fallbackHour: 16, fallbackMinute: 30)
        XCTAssertEqual(BookingHMTimePickerSupport.format(hour: blank.hour, minute: blank.minute), "16:30")
    }
}
