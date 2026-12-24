import XCTest
@testable import Project_Planner

/// "Booking not saved" on My Schedule and Daily Overview: a save refused on the phone answers while its Edit booking sheet
/// is still closing, when SwiftUI drops an alert. The message is held until nothing covers the screen.
@MainActor
final class BookingNotSavedAlertTests: XCTestCase {
    func testTheMessageWaitsForTheScreenAndForTheOneBeingRead() {
        func due(_ message: String?, shown: String? = nil, covered: Bool) -> String? {
            BookingNotSavedOnceUncovered.due(message: message, shown: shown, screenCovered: covered)
        }
        XCTAssertNil(due("Not yours", covered: true), "a sheet is up")
        XCTAssertEqual(due("Not yours", covered: false), "Not yours", "still held, so it shows once the sheet has gone")
        XCTAssertNil(due("Second", shown: "First", covered: false), "one at a time")
        XCTAssertEqual(due("Second", covered: false), "Second", "and the second is not lost")
        XCTAssertNil(due(nil, covered: false))
    }

    func testTheMessageNamesItsBooking() throws {
        let day = try XCTUnwrap(OrganizationRulebookContext.calendar.date(from: DateComponents(year: 2026, month: 11, day: 7, hour: 12)))
        XCTAssertEqual(
            BookingNotSavedOnceUncovered.text("Not yours", person: "Sam Lee", day: day),
            "Sam Lee, \(ScheduleConflictRow.dayTitle(day))\nNot yours"
        )
    }

    func testBothScreensHoldTheMessageWhileTheirSheetsAreUp() throws {
        for (file, states) in [
            ("MyScheduleView.swift", ["managerBookingEditTarget != nil", "operativeBookingEditTarget != nil", "leaveGate.pending != nil"]),
            ("DailyOverviewView.swift", ["bookingEditTarget != nil", "showingPastBookings", "leaveGate.pending != nil"]),
        ] {
            let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Project Planner/Views").appendingPathComponent(file)
            let text = try String(contentsOf: url, encoding: .utf8)
            XCTAssertTrue(text.contains(".bookingNotSavedAlert($bookingEditRefusalMessage, screenCovered: bookingRefusalCovered)"), file)
            let named = "bookingEditRefusalMessage = BookingNotSavedOnceUncovered.text(message, person: personName, day: booking.date)"
            XCTAssertEqual(text.components(separatedBy: named).count - 1, 2, "\(file): a labour and a manager's booking")
            XCTAssertFalse(text.contains("bookingEditRefusalMessage = message"), file)
            let start = try XCTUnwrap(text.range(of: "private var bookingRefusalCovered: Bool {"))
            let end = try XCTUnwrap(text.range(of: "\n    }", range: start.upperBound..<text.endIndex))
            for state in states {
                XCTAssertTrue(text[start.upperBound..<end.lowerBound].contains(state), "\(file): \(state)")
            }
        }
    }
}
