import XCTest
@testable import Project_Planner

/// A booking page or sheet that is open at midnight keeps the day it was opened for, and a new booking that is refused is
/// said with the page still open.
@MainActor
final class BookingPageDayAndRefusalTests: XCTestCase {
    private func source(_ path: String) throws -> String {
        try String(
            contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Project Planner").appendingPathComponent(path),
            encoding: .utf8
        )
    }

    private func part(from start: String, to end: String, in text: String) throws -> String {
        let from = try XCTUnwrap(text.range(of: start), start)
        let to = try XCTUnwrap(text.range(of: end, range: from.upperBound..<text.endIndex), end)
        return String(text[from.lowerBound..<to.lowerBound])
    }

    // MARK: The day it was opened for

    /// Daily Overview and Date Overview move their day on at midnight and pass it to the open page again; Book labour
    /// takes it once, when it opens.
    func testBookLabourKeepsTheDayItWasOpenedFor() throws {
        let page = try part(from: "struct BookLabourFlowView: View {", to: "var body: some View {", in: source("Views/BookLabourFlowView.swift"))
        XCTAssertTrue(page.contains("@State private var bookDate: Date\n"))
        XCTAssertTrue(page.contains("_bookDate = State(initialValue: bookDate)"))
        XCTAssertTrue(page.contains("private var day: Date { calendar.startOfDay(for: bookDate) }"), "the day of every booking made here")
        XCTAssertFalse(page.contains("let bookDate: Date"))
    }

    /// My Schedule: the day shown on "Add booking" and the day booked on the press are the one it was opened for.
    func testAddBookingOnMyScheduleKeepsTheDayItWasOpenedFor() throws {
        let screen = try source("Views/MyScheduleView.swift")
        XCTAssertTrue(screen.contains("addBookingDay = AddBookingDay(date: selectedDate ?? Date())"))
        let sheet = try part(from: ".sheet(item: $addBookingDay) { opened in", to: ".bookingConflictSheet(leaveGate)", in: screen)
        XCTAssertTrue(sheet.contains("let bookingDay = opened.date\n"))
        XCTAssertTrue(sheet.contains("return [calendar.startOfDay(for: bookingDay)]"))
        XCTAssertFalse(sheet.contains("selectedDate ??"), "the page's own day moves on at midnight")
    }
}
