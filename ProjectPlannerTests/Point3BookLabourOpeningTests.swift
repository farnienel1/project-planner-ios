import XCTest
@testable import Project_Planner

/// Point 3 of the owner's list: Book labour's clock page starts after the person's last booking, and the unpaid break
/// stays on until somebody switches it off (`bookLabourOperativeDraft`).
@MainActor
final class Point3BookLabourOpeningTests: XCTestCase {
    private let zone = "Europe/London"

    private func day(_ key: String) throws -> Date {
        try XCTUnwrap(OrganizationRulebookContext.date(fromDayKey: key))
    }

    private func opening(_ dayKey: String, _ bookings: [Booking]) -> (start: Int, end: Int, isBreakRemoved: Bool) {
        CanonicalBusinessEngine.bookLabourOpening(dayKey: dayKey, bookings: bookings, policy: .default, timeZone: zone)
    }

    func testAnEmptyDayOpensOnTheDaysHoursWithTheBreakOn() {
        let opened = opening("2026-12-22", [])
        XCTAssertEqual(opened.start, 7 * 60 + 30)
        XCTAssertEqual(opened.end, 16 * 60)
        XCTAssertFalse(opened.isBreakRemoved)
    }

    func testItStartsAfterTheLastBooking() throws {
        let morning = LogicFixtures.booking(on: try day("2026-12-22"), slot: .customHours, start: "07:30", end: "12:00")
        let opened = opening("2026-12-22", [morning])
        XCTAssertEqual(opened.start, 12 * 60)
        XCTAssertEqual(opened.end, 16 * 60)
        XCTAssertFalse(opened.isBreakRemoved)
    }

    /// The default Sunday is paid all at overtime: the break went off by itself there.
    func testADayPaidAllAtOvertimeKeepsTheBreakOn() {
        XCTAssertTrue(OrgPayrollTimePolicy.default.sunday.allHoursAtMultiplierMode)
        XCTAssertFalse(opening("2026-12-27", []).isBreakRemoved)
    }

    func testAfterALateBookingTheNextHourEndsByMidnight() throws {
        let late = LogicFixtures.booking(on: try day("2026-12-22"), slot: .customHours, start: "16:00", end: "23:00")
        let opened = opening("2026-12-22", [late])
        XCTAssertEqual(opened.start, 23 * 60)
        XCTAssertEqual(opened.end, 24 * 60)
    }

    func testANightShiftOfTheDayBeforeCounts() throws {
        let night = LogicFixtures.booking(on: try day("2026-12-21"), slot: .customHours, start: "22:00", end: "09:00")
        XCTAssertEqual(opening("2026-12-22", [night]).start, 9 * 60)
    }
}
