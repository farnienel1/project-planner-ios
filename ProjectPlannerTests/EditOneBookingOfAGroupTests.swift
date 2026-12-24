import XCTest
@testable import Project_Planner

/// Owner 23 Dec: "editing one booking of a group takes it out of the group only when the edit is saved"
/// (RULEBOOK 1.160.0 §21 `bookingLeaveGroupWriteFields`). The iPhone took it out before the editor opened.
@MainActor
final class EditOneBookingOfAGroupTests: XCTestCase {
    func testTheSavedEditTakesTheBookingOutOfItsGroup() throws {
        var stored = LogicFixtures.booking(on: Date(), slot: .fullDay)
        stored.bookingGroupId = "TEST-group"
        let saved = ProjectDetailView.withoutGroup(stored)
        XCTAssertNil(saved.bookingGroupId)
        XCTAssertEqual(BookingWritePatch.changedLabourFields(from: stored, to: saved), ["bookingGroupId"])
        XCTAssertFalse(CanonicalBusinessEngine.bookingLeavesGroupOnSave(bookingGroupId: nil))
        XCTAssertFalse(CanonicalBusinessEngine.bookingLeavesGroupOnSave(bookingGroupId: "  "))
    }

    /// Opening the editor writes nothing: the row only opens the sheet, and only Save goes through `withoutGroup`.
    func testOpeningTheEditorWritesNothing() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Project Planner/Views/ProjectDetailView.swift")
        let text = try String(contentsOf: root, encoding: .utf8)
        let start = try XCTUnwrap(text.range(of: "private func editGroupMember(_ booking: Booking) {"))
        let end = try XCTUnwrap(text.range(of: "private func schedulingOperativeBookingRow", range: start.upperBound..<text.endIndex))
        let body = text[start.upperBound..<end.lowerBound]
        XCTAssertFalse(body.contains("updateBooking"))
        XCTAssertTrue(body.contains("groupMemberEditId = booking.id"))
        XCTAssertEqual(text.components(separatedBy: "Self.withoutGroup(").count - 1, 1)
    }
}
