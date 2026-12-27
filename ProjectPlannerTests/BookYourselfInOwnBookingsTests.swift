import XCTest
@testable import Project_Planner

/// "Book yourself in" asks about every booking the person already has at that time (RULEBOOK §5 "labour or manager
/// schedule"), also one they have as an operative. Before, only their manager schedule was read, so an admin or a manager
/// who was booked on a job as an operative was booked twice without a word.
@MainActor
final class BookYourselfInOwnBookingsTests: XCTestCase {
    override func setUp() {
        super.setUp()
        OrganizationRulebookContext.update(from: nil)
    }

    private func day(_ key: String) throws -> Date { try XCTUnwrap(OrganizationRulebookContext.date(fromDayKey: key)) }

    private func manager(_ key: String, _ start: String, _ end: String) throws -> ManagerSiteBooking {
        ManagerSiteBooking(
            userId: "TEST-me", date: try day(key), timeSlot: .customHours, locationType: .office, locationId: nil,
            workStartTime: start, workEndTime: end
        )
    }

    private func labour(_ key: String, _ start: String, _ end: String, status: BookingStatus = .confirmed) throws -> Booking {
        Booking(
            operativeId: UUID(), projectId: UUID(), date: try day(key), timeSlot: .customHours, bookedBy: "", status: status,
            workStartTime: start, workEndTime: end
        )
    }

    func testAnOperativeBookingAtTheSameTimeIsAskedAbout() throws {
        let probe = try manager("2027-01-12", "08:00", "12:00")
        let overlapping = try labour("2027-01-12", "10:00", "14:00")
        let after = try labour("2027-01-12", "12:00", "16:00")
        let cancelled = try labour("2027-01-12", "08:00", "12:00", status: .cancelled)
        let own = BookingClashWindow.ownOverlaps(
            with: probe, manager: [], operative: [overlapping, after, cancelled], policy: .default
        )
        XCTAssertEqual(own.operative.map(\.id), [overlapping.id])
        XCTAssertTrue(own.manager.isEmpty)
    }

    func testTheManagerScheduleIsAskedAboutAsBeforeAndANightShiftReachesTheMorning() throws {
        let probe = try manager("2027-01-12", "00:30", "06:00")
        let office = try manager("2027-01-12", "05:00", "09:00")
        let night = try labour("2027-01-11", "22:00", "02:00")
        let own = BookingClashWindow.ownOverlaps(with: probe, manager: [office], operative: [night], policy: .default)
        XCTAssertEqual(own.manager.map(\.id), [office.id])
        XCTAssertEqual(own.operative.map(\.id), [night.id])
    }

    func testTheScreenAsksForBoth() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Project Planner/Views/MyScheduleView.swift"), encoding: .utf8)
        XCTAssertEqual(source.components(separatedBy: "BookingClashWindow.ownOverlaps(").count - 1, 2)
        XCTAssertTrue(source.contains("operative: days.flatMap { myOperativeBookings(on: $0) }"))
    }
}
