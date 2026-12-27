import XCTest
@testable import Project_Planner

/// A note written in Quick Add is for the booked person: My Schedule shows it on the booking, read only, as the website
/// does. It is not put in calendar events (P430).
@MainActor
final class BookingNoteOnMyScheduleTests: XCTestCase {
    private func booking(notes: String?) -> Booking {
        Booking(operativeId: UUID(), projectId: UUID(), date: Date(), timeSlot: .fullDay, bookedBy: "TEST-booker", notes: notes)
    }

    private func source(_ rel: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Project Planner")
        return try String(contentsOf: root.appendingPathComponent(rel), encoding: .utf8)
    }

    func testTheNoteIsShownOnlyWhenThereIsOne() {
        XCTAssertEqual(booking(notes: "  TEST-Gate code at reception\n").noteForPerson, "TEST-Gate code at reception")
        XCTAssertNil(booking(notes: nil).noteForPerson)
        XCTAssertNil(booking(notes: "  \n").noteForPerson)
    }

    func testBothMySchedulePagesShowItOnThePersonsOwnBooking() throws {
        let page = try source("Views/MyScheduleView.swift")
        XCTAssertEqual(page.components(separatedBy: "note: b.noteForPerson").count - 1, 2)
        XCTAssertTrue(page.contains("myScheduleBookingStripe.note"))
    }

    func testTheCalendarDoesNotCarryIt() throws {
        for file in ["Core/Rulebook+ScheduleCalendar.swift", "Views/MyScheduleView.swift"] {
            let text = try source(file)
            XCTAssertFalse(text.contains(".notes"), file)
        }
    }
}
