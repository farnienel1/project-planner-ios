import XCTest
@testable import Project_Planner

/// Point 48 of the owner's list: a Custom day for a sub contractor asks for its times. It was saved without any, so its
/// hours were unknown until somebody edited it.
@MainActor
final class Point48SubcontractorCustomTimesTests: XCTestCase {
    private func day(_ key: String) throws -> Date {
        try XCTUnwrap(OrganizationRulebookContext.date(fromDayKey: key))
    }

    override func setUp() {
        super.setUp()
        OrganizationRulebookContext.update(from: nil)
    }

    func testACustomDayOpensOnTheDaysOwnHours() throws {
        XCTAssertEqual(
            SubcontractorCustomTimes.opening(on: try day("2026-12-22"), policy: .default),
            SubcontractorCustomTimes(start: 7 * 60 + 30, end: 16 * 60)
        )
        XCTAssertEqual(
            SubcontractorCustomTimes.opening(on: try day("2027-01-09"), policy: .default),
            SubcontractorCustomTimes(start: 7 * 60 + 30, end: 13 * 60), "a Saturday opens on its own window"
        )
    }

    func testOnlyACustomDayStoresTimes() {
        let times = SubcontractorCustomTimes(start: 9 * 60 + 15, end: 14 * 60)
        XCTAssertEqual(times.stored(for: .customHours), ScheduleClockRange(start: "09:15", end: "14:00"))
        for slot in [TimeSlot.fullDay, .morning, .afternoon] {
            XCTAssertNil(times.stored(for: slot))
        }
    }

    /// Edit booking opens on the times that were chosen.
    func testEditBookingOpensOnTheChosenTimes() throws {
        let stored = try XCTUnwrap(SubcontractorCustomTimes(start: 9 * 60 + 15, end: 14 * 60).stored(for: .customHours))
        let booking = SubcontractorBooking(
            subcontractorId: UUID(), projectId: UUID(), date: try day("2026-12-22"), timeSlot: .customHours,
            workStartTime: stored.start, workEndTime: stored.end, bookedBy: "unit-test"
        )
        let choice = SubcontractorBookingHoursEdit.openingChoice(for: booking, policy: .default)
        XCTAssertEqual(choice.workStartTime, "09:15")
        XCTAssertEqual(choice.workEndTime, "14:00")
    }

    func testTheScreenSavesTheTimes() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let screen = try String(
            contentsOf: root.appendingPathComponent("Project Planner/Views/ScheduleSubcontractorView.swift"), encoding: .utf8
        )
        XCTAssertTrue(screen.contains("let times = shownTimes(for: date).stored(for: slot)"))
        XCTAssertTrue(screen.contains("workStartTime: times?.start,"))
        XCTAssertTrue(screen.contains("workEndTime: times?.end,"))
    }
}
