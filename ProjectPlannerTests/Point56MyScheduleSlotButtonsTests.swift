import XCTest
@testable import Project_Planner

/// Point 56 of the owner's list: Edit booking in My Schedule has the AM, PM, Full day and Custom buttons. It had time
/// wheels only, so an AM changed to a whole day was saved as custom hours.
@MainActor
final class Point56MyScheduleSlotButtonsTests: XCTestCase {
    private func monday() throws -> Date {
        try XCTUnwrap(CanonicalBusinessEngine.date(fromDayKey: "2026-11-02"))
    }

    func testAnAmChangedToAWholeDayIsSavedAsAFullDay() throws {
        let monday = try monday()
        let labour = ScheduleBookingEditSave.labourNamedSlot(
            LogicFixtures.booking(on: monday, slot: .morning), slot: .fullDay, isBreakRemoved: false, otMultiplierOverride: nil
        )
        XCTAssertEqual(labour.timeSlot, .fullDay)
        XCTAssertNil(labour.workStartTime)
        XCTAssertNil(labour.workEndTime)

        let stored = ManagerSiteBooking(userId: "TEST-manager", date: monday, timeSlot: .morning, locationType: .office)
        let manager = ScheduleBookingEditSave.managerSiteNamedSlot(stored, slot: .fullDay, isBreakRemoved: false)
        XCTAssertEqual(manager.timeSlot, .fullDay)
        XCTAssertNil(manager.workStartTime)
        XCTAssertNil(manager.workEndTime)
    }

    /// The buttons are the website's: AM and PM only on a booking that is one already.
    func testTheButtonsOfferedOnAWeekday() throws {
        let monday = try monday()
        func offered(_ stored: TimeSlot) -> [RulebookBookingSlot] {
            RulebookBookingSlot.allCases.filter {
                CanonicalBusinessEngine.slotOffered($0, on: monday, storedTimeSlot: stored.rawValue)
            }
        }
        XCTAssertEqual(Set(offered(.fullDay)), [.fullDay, .custom])
        XCTAssertEqual(Set(offered(.morning)), [.am, .fullDay, .custom])
        XCTAssertEqual(Set(offered(.afternoon)), [.pm, .fullDay, .custom])
    }

    func testBothEditSheetsOfMyScheduleOfferTheButtons() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let screen = try String(contentsOf: root.appendingPathComponent("Project Planner/Views/MyScheduleView.swift"), encoding: .utf8)
        XCTAssertEqual(screen.components(separatedBy: ".withSlotChoice(stored: ").count - 1, 2)
        XCTAssertEqual(screen.components(separatedBy: "namedSlot: slot\n").count - 1, 2)
    }
}
