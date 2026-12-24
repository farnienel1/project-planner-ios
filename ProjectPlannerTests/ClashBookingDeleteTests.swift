import XCTest

/// Owner 20 Dec, row 16: "deleting a booking from a Warnings clash card deletes only that booking" — never the whole
/// clash, and not when the delete was refused.
final class ClashBookingDeleteTests: XCTestCase {
    func testDeletingABookingFromAClashCardNeverDismissesTheClash() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Project Planner/Views/WarningsDetailView.swift")
        let text = try String(contentsOf: url, encoding: .utf8)
        let start = try XCTUnwrap(text.range(of: "private func removeClashEntry("))
        let end = try XCTUnwrap(text.range(of: "// MARK: - Clash approval", range: start.upperBound..<text.endIndex))
        let body = text[start.upperBound..<end.lowerBound]
        XCTAssertFalse(body.contains("dismissWarning"))
        XCTAssertEqual(body.components(separatedBy: ".deleteBooking(").count - 1, 3)
        XCTAssertTrue(body.contains("if case .refused(let message) = result { refreshMessage = message }"), "a refused delete says why")
    }
}
