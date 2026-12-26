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

    // MARK: A refused new booking

    func testTheRefusedAreNamed() {
        func said(_ rows: [(String, String)], several: Bool) -> String {
            BookLabourRefusals.message(rows.map { BookLabourRefusals.Row(name: $0.0, reason: $0.1) }, severalPicked: several)
        }
        XCTAssertEqual(said([("TEST-Ann", "Not yours")], several: false), "Not yours", "one person: the reason alone")
        XCTAssertEqual(said([("TEST-Ann", "Not yours")], several: true), "TEST-Ann: Not yours", "the others were booked")
        XCTAssertEqual(
            said([("TEST-Ann", "Not yours"), ("TEST-Bob", "Gone"), ("TEST-Cy", "Not yours")], several: true),
            "TEST-Ann, TEST-Cy: Not yours\nTEST-Bob: Gone"
        )
    }

    /// The step, the job and the place stay; only the person it stands on changes.
    func testThePageStaysOnTheStepForThoseLeft() throws {
        func person(_ id: String) -> BookLabourCandidate {
            BookLabourCandidate(
                user: AppUser(
                    id: id, email: "\(id)@x.test".lowercased(), organizationId: "TEST-org", role: .operative,
                    firstName: id, surname: "Person", isActive: true, passwordSet: true, permissions: UserPermissions(operativeMode: true)
                ),
                linkedOperative: nil, usesOperativeProjectBookings: true
            )
        }
        let job = UUID()
        let step = BookLabourFlowView.Phase.pickCustomManager(
            person("TEST-booked"), locationType: .smallWork, locationId: job, customLocationName: nil,
            returnRoute: .projectList(smallWorks: true)
        )
        guard case .pickCustomManager(let left, let type, let id, let name, let route) = step.standing(on: person("TEST-refused")) else {
            return XCTFail("another step")
        }
        XCTAssertEqual(left.id, "TEST-refused")
        XCTAssertEqual(type, .smallWork)
        XCTAssertEqual(id, job)
        XCTAssertNil(name)
        XCTAssertEqual(route, .projectList(smallWorks: true))
    }

    /// Several people: every refusal is said, only the refused stay picked, and the page closes when there is none. A
    /// booking kept on this phone (Pending sync) is not a refusal.
    func testBookLabourStaysOpenWhenSomebodyIsRefused() throws {
        XCTAssertTrue(BookingSaveResult.queued(BookingStore.pendingSyncMessage).keepsBooking)
        let labour = try source("Views/BookLabourFlowView.swift")
        let party = try part(from: "private func commitPartyBookings(", to: "private func saveOperativeBooking(", in: labour)
        XCTAssertEqual(
            party.components(separatedBy: "if case .refused(let reason) = result { refused.append((person, reason)) }").count - 1, 2,
            "a labour booking and a manager's"
        )
        XCTAssertEqual(party.components(separatedBy: "refused.append((person, problem))").count - 1, 2, "Replace, both kinds")
        XCTAssertTrue(party.contains("if notBooked.isEmpty {\n                    dismiss()\n                } else {\n                    keepOnlyInParty(notBooked)"))
        XCTAssertEqual(party.components(separatedBy: "dismiss()").count - 1, 1)
        let kept = try part(from: "private func keepOnlyInParty(", to: "private var partyLeaveCoverGap", in: labour)
        XCTAssertTrue(kept.contains("bookingParty = refused\n"), "whoever was booked is not booked again by the next press")
        let single = try part(from: "private func saveOperativeBooking(", to: "private func replaceCandidates(", in: labour)
        XCTAssertTrue(single.contains("if case .refused(let reason) = finalResult { refusedMessage = reason } else { dismiss() }"))
        XCTAssertEqual(single.components(separatedBy: "dismiss()").count - 1, 1)
        XCTAssertTrue(labour.contains("$refusedMessage,\n                screenCovered: leaveGate.pending != nil"))
    }

    /// My Schedule: the list a booking was picked from has closed by then, so the days that were refused are said on the page.
    func testMyScheduleSaysWhichDaysWereRefused() throws {
        let flow = try part(from: "private func runBookingFlow(", to: "private func shiftSelectedDay(", in: source("Views/MyScheduleView.swift"))
        XCTAssertTrue(flow.contains("zip(savedDays, saveResults)"))
        XCTAssertTrue(flow.contains("guard case .refused(let reason) = result else { return nil }"), "Pending sync is not a refusal")
        XCTAssertTrue(flow.contains("self.bookingEditRefusalMessage = BookLabourRefusals.message(refused, severalPicked: true)"))
        XCTAssertTrue(flow.contains("saves.append(save)\n                        savedDays.append(day)"), "each answer with its day")
    }

    /// Quick Add shows what `commitQuickAdd` returns, and stays open while it returns something.
    func testQuickAddStaysOpenWhenRefused() throws {
        let quickAdd = try part(from: "private func commitQuickAdd(", to: "private var schedulingListWeekOverview", in: source("Views/ProjectDetailView.swift"))
        let refused = try XCTUnwrap(quickAdd.range(of: "if case .refused(let reason) = saveResult {\n            Feedback.play(.actionRefused)\n            return reason\n        }"))
        let closes = try XCTUnwrap(quickAdd.range(of: "quickAddRequest = nil"))
        XCTAssertLessThan(refused.lowerBound, closes.lowerBound)
        XCTAssertTrue(try source("Views/ScheduleQuickAddSheet.swift").contains("if let message {\n                    errorMessage = message"))
    }
}
