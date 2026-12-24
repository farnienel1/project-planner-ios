import XCTest
@testable import Project_Planner

/// RULEBOOK 1.160.0 §4.3 `editHoursOnlySave` (owner 23 Dec): Edit booking on a sub contractor booking keeps its slot,
/// times and break when the times were left as they opened. TEST data only.
@MainActor
final class SubcontractorBookingEditTests: XCTestCase {
    private let policy = OrgPayrollTimePolicy.default

    private func booking(
        _ slot: TimeSlot, start: String? = nil, end: String? = nil, breakRemoved: Bool = false
    ) throws -> SubcontractorBooking {
        SubcontractorBooking(
            subcontractorId: UUID(),
            projectId: UUID(),
            date: try XCTUnwrap(CanonicalBusinessEngine.date(fromDayKey: "2026-11-02")),
            timeSlot: slot,
            workStartTime: start,
            workEndTime: end,
            isBreakRemoved: breakRemoved,
            bookedBy: "TEST"
        )
    }

    private func opened(_ booking: SubcontractorBooking) -> (start: String, end: String) {
        OperativeCustomHoursSheet.openingTimes(
            policy: policy,
            referenceDay: Date(),
            initialChoice: OperativeDayBookingChoice(
                timeSlot: booking.timeSlot,
                workStartTime: booking.workStartTime,
                workEndTime: booking.workEndTime,
                isBreakRemoved: true,
                otMultiplierOverride: nil
            )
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

    func testAChangeOnTheWheelsIsCustomHoursWithNoUnpaidBreak() throws {
        let morning = try booking(.morning)
        let times = opened(morning)
        let saved = SubcontractorBookingHoursEdit.edited(morning, start: times.start, end: "18:00", openedTimes: times)
        XCTAssertEqual(saved.timeSlot, .customHours)
        XCTAssertEqual(saved.workStartTime, times.start)
        XCTAssertEqual(saved.workEndTime, "18:00")
        XCTAssertTrue(saved.isBreakRemoved, "as a new sub contractor booking")
    }

    // MARK: People (`subcontractorBookingPeopleWriteFields`)

    private let firm = [(id: "A", name: "Ann"), (id: "B", name: "Bob")]

    /// Owner 23 Dec, "keep the names": the same people picked writes neither the ids nor the names, in any order, before
    /// the firm has loaded, for names stored with no ids and for a person the firm no longer lists.
    func testTheSamePeopleAreNotWritten() throws {
        let cases: [(picked: [String], firm: [(id: String, name: String)]?, ids: [String], names: [String])] = [
            (["B", "A"], firm, ["A", "B"], ["Ann", "Bob"]),
            (["A"], nil, ["A"], ["Ann"]),
            ([], firm, [], ["Ann"]),
            (["G"], firm, ["G"], ["Gail"]),
        ]
        for one in cases {
            let answer = CanonicalBusinessEngine.subcontractorBookingPeopleNames(
                contactIds: one.picked, firmContacts: one.firm, stored: (contactIds: one.ids, operativeNames: one.names)
            )
            let names = try XCTUnwrap(answer, "the script answered")
            XCTAssertNil(names, "\(one.picked)")
        }
    }

    func testOtherPeopleAreWrittenWithTheirNames() throws {
        let added = try XCTUnwrap(CanonicalBusinessEngine.subcontractorBookingPeopleNames(
            contactIds: ["A", "B"], firmContacts: firm, stored: (contactIds: ["A"], operativeNames: ["Ann"])
        ))
        XCTAssertEqual(added, ["Ann", "Bob"])
        let nobody = try XCTUnwrap(CanonicalBusinessEngine.subcontractorBookingPeopleNames(
            contactIds: [], firmContacts: firm, stored: (contactIds: ["A"], operativeNames: ["Ann"])
        ))
        XCTAssertEqual(nobody, [])
        let created = try XCTUnwrap(CanonicalBusinessEngine.subcontractorBookingPeopleNames(
            contactIds: ["A"], firmContacts: firm, stored: nil
        ))
        XCTAssertEqual(created, ["Ann"])
    }
}
