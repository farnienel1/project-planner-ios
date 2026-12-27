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
            referenceDay: booking.date,
            initialChoice: SubcontractorBookingHoursEdit.openingChoice(for: booking, policy: policy)
        )
    }

    // MARK: A refusal that comes after the wait

    /// A new booking the server refuses after the wait leaves the list (`onSettledAfterTimeout`). A change to a booking
    /// waits with `BoundedWait.TimedOut`, whose late refusal never reaches that: its row stays as the server has it.
    func testALateRefusalNeverTakesAnEditedBookingOffTheList() async throws {
        final class Server { var answers = false; var answered = false; var heard = false }
        let waits: [(error: Error, takesTheRowOff: Bool)] = [
            (BoundedWait.TimedOut(seconds: 0), false), (FirestoreWriteAck.TimedOut(), true)
        ]
        for wait in waits {
            let server = Server()
            do {
                try await FirestoreWriteAck.run(
                    timeoutSeconds: 0, timeoutError: wait.error, onSettledAfterTimeout: { _ in server.heard = true }
                ) {
                    while !server.answers { try await Task.sleep(nanoseconds: 5_000_000) }
                    server.answered = true
                    throw NSError(domain: "FIRFirestoreErrorDomain", code: 7)
                }
                XCTFail("the wait ended without an answer")
            } catch {}
            server.answers = true
            for _ in 0..<400 where !server.answered { try await Task.sleep(nanoseconds: 5_000_000) }
            try await Task.sleep(nanoseconds: 50_000_000)
            XCTAssertTrue(server.answered)
            XCTAssertEqual(server.heard, wait.takesTheRowOff)
        }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let store = try String(
            contentsOf: root.appendingPathComponent("Project Planner/Core/SubcontractorStore.swift"), encoding: .utf8
        )
        XCTAssertTrue(store.contains("timeoutError: isEdit ? BoundedWait.TimedOut(seconds: waitSeconds) : FirestoreWriteAck.TimedOut()"))
    }

    // MARK: Hours

    /// Fault 5 (owner 24 Dec): an AM or PM booking opened on the whole day; it opens on its own half, as the website's
    /// `editSlotChoices`. Every other booking opens as before.
    func testAHalfDayOpensOnItsOwnHalf() throws {
        OrganizationRulebookContext.update(from: nil)
        XCTAssertEqual([policy.standardDayStart, policy.standardDayEnd], ["07:30", "16:00"], "the day these times are for")
        let morning = opened(try booking(.morning))
        XCTAssertEqual([morning.start, morning.end], ["07:30", "12:00"])
        let afternoon = opened(try booking(.afternoon))
        XCTAssertEqual([afternoon.start, afternoon.end], ["12:30", "16:00"])
        let withTimes = opened(try booking(.afternoon, start: "13:00", end: "15:00"))
        XCTAssertEqual([withTimes.start, withTimes.end], ["13:00", "15:00"], "its own times stay")
        for slot in [TimeSlot.fullDay, .evening, .customHours] {
            let choice = SubcontractorBookingHoursEdit.openingChoice(for: try booking(slot), policy: policy)
            XCTAssertNil(choice.workStartTime, slot.rawValue)
            XCTAssertNil(choice.workEndTime, slot.rawValue)
            XCTAssertEqual(choice.timeSlot, slot)
        }
    }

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

    // MARK: A colleague's change while the sheet was open

    /// Before, the sheet was compared with the booking as the phone held it at Save, and the job, day and status it had
    /// opened with were always sent: a booking a colleague had moved or cancelled meanwhile was put back.
    func testOnlyWhatTheSheetChangedIsLaidOnTheBookingNow() throws {
        let kept = UUID(), added = UUID()
        var opened = try booking(.customHours, start: "08:00", end: "12:00")
        opened.bookedContactIds = [kept]
        var live = opened
        live.projectId = UUID()
        live.date = opened.date.addingTimeInterval(86_400)
        live.status = .cancelled
        live.bookedContactIds = [kept, added]

        var hours = opened
        hours.workEndTime = "14:00"
        let savedHours = hours.editLaid(over: live, openedAs: opened)
        XCTAssertEqual(savedHours.workEndTime, "14:00")
        XCTAssertEqual(savedHours.projectId, live.projectId)
        XCTAssertEqual(savedHours.date, live.date)
        XCTAssertEqual(savedHours.status, .cancelled)
        XCTAssertEqual(savedHours.bookedContactIds, [kept, added])

        live.workEndTime = "15:00"
        var people = opened
        people.bookedContactIds = []
        let savedPeople = people.editLaid(over: live, openedAs: opened)
        XCTAssertEqual(savedPeople.bookedContactIds, [])
        XCTAssertTrue(savedPeople.hasSameHours(as: live), "the colleague's hours stay")
    }

    func testNothingArrivedMeanwhileSavesTheSheetAsItIs() throws {
        let opened = try booking(.customHours, start: "08:00", end: "12:00")
        var edited = opened
        edited.workEndTime = "14:00"
        edited.bookedContactIds = [UUID()]
        edited.updatedAt = Date()
        XCTAssertEqual(edited.editLaid(over: opened, openedAs: opened), edited)
        XCTAssertEqual(edited.editLaid(over: nil, openedAs: opened), edited, "no longer on this phone: the server decides")
        XCTAssertEqual(edited.editLaid(over: opened, openedAs: nil), edited, "a new booking is saved as it is")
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
