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

    /// The website's words (`partialSaveMessage`).
    func testThoseWhoAreBookedAreNamedToo() {
        let said = ScheduleBookingSaveOutcome.partlySavedMessage
        XCTAssertEqual(said("TEST-Bob: Not yours.", []), "TEST-Bob: Not yours.")
        XCTAssertEqual(
            said("TEST-Bob: Not yours.", ["TEST-Ann", "TEST-Cy"]),
            "TEST-Bob: Not yours. Already saved: TEST-Ann; TEST-Cy. The rest were not saved."
        )
        XCTAssertEqual(
            said("TEST-Bob: It could not replace the existing one. Nothing was saved.", ["TEST-Ann"]),
            "TEST-Bob: It could not replace the existing one. Already saved: TEST-Ann. The rest were not saved."
        )
        XCTAssertEqual(
            said("TEST-Bob: Cancelled — nothing was saved.", ["TEST-Ann"]),
            "TEST-Bob: Cancelled. Already saved: TEST-Ann. The rest were not saved."
        )
        XCTAssertEqual(
            said("TEST-Bob: \(OfflinePolicy.onlineOnlyMessage)", ["TEST-Ann"]),
            "TEST-Bob: \(OfflinePolicy.onlineOnlyMessage). Already saved: TEST-Ann. The rest were not saved."
        )
        // A Replace without an answer may have gone through: only what is known is said.
        XCTAssertEqual(
            said("TEST-Bob: \(BookingReplaceMessages.notConfirmed)", ["TEST-Ann"]),
            "TEST-Bob: \(BookingReplaceMessages.notConfirmed) Already saved: TEST-Ann."
        )
    }

    /// One saved and one refused: with both still in the group the next press was stopped by the saved one's own new
    /// booking, so the refused one was never booked. The saved one has left the group by then.
    func testThePersonWhoIsBookedDoesNotStopTheNextPress() throws {
        func person(_ id: String) -> RulebookMultiPersonSelection { RulebookMultiPersonSelection(personKey: id, name: id, ids: [id]) }
        func blocks(_ people: [RulebookMultiPersonSelection]) -> [String]? {
            CanonicalBusinessEngine.multiPersonBookingBlocks(
                people: people, dayKeys: ["2026-12-28"],
                bookings: [RulebookMultiPersonBooking(id: "B1", personId: "TEST-Ann", dayKey: "2026-12-28", status: "Confirmed")]
            )?.map(\.personKey)
        }
        XCTAssertEqual(blocks([person("TEST-Ann"), person("TEST-Ben")]), ["TEST-Ann"])
        XCTAssertEqual(blocks([person("TEST-Ben")]), [])
        XCTAssertEqual(blocks([person("TEST-Ben"), person("TEST-Cy")]), [], "two refused, still a group")
        let labour = try source("Views/BookLabourFlowView.swift")
        let press = try part(from: "private func savePartyBookings(", to: "private func commitPartyBookings(", in: labour)
        XCTAssertTrue(press.contains("let people = activeParty(fallback: fallbackPerson)"))
        XCTAssertTrue(press.contains("guard let blocks = multiPersonBlocks(for: people) else {"))
        let kept = try part(from: "private func keepOnlyInParty(", to: "private var partyLeaveCoverGap", in: labour)
        let hours = try XCTUnwrap(kept.range(of: "setOperativeDraft(for: project.id"))
        let left = try XCTUnwrap(kept.range(of: "bookingParty = refused\n"))
        XCTAssertLessThan(hours.lowerBound, left.lowerBound, "the hours on screen are kept before the first person changes")
        XCTAssertTrue(kept.contains("if isMultiSelectMode { selectedPersonIds = Set(refused.map(\\.id)) }"))
        XCTAssertTrue(kept.contains("phase = phase.standing(on: first)"))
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

    /// Custom hours: a second press while the first save was running met this phone's own new booking, closed the page as
    /// "there already", and a refusal after that was said to nobody. Cancel only goes back a step; the page stays to say it.
    func testSaveOnCustomHoursWaitsForTheSaveThatIsRunning() throws {
        let labour = try source("Views/BookLabourFlowView.swift")
        for (start, end) in [
            ("private func pickCustomManagerHoursView(", "private func pickCustomOperativeHoursView("),
            ("private func pickCustomOperativeHoursView(", "private func pickSlotOperativeView("),
        ] {
            XCTAssertTrue(try part(from: start, to: end, in: labour).contains(".withSaving(isSaving)"), start)
        }
        let sheet = try source("Views/BookingHoursEditSheet.swift")
        XCTAssertTrue(sheet.contains("isEnabled: !isSaving,\n                    isBusy: isSaving,\n                    accessibilityIdentifier: \"operativeCustomHours.save\""))
        let top = try part(from: "Button(saveTitleOverride ?? \"Save\") { validateAndSave() }", to: "\"operativeCustomHours.saveTop\"", in: sheet)
        XCTAssertTrue(top.contains(".disabled(isSaving)"))
        XCTAssertTrue(sheet.contains("var isSaving: Bool = false\n"), "every other use is as before")
    }

    /// Several people: every refusal is said, only the refused stay picked, and the page closes when there is none. A
    /// booking kept on this phone (Pending sync) is not a refusal.
    func testBookLabourStaysOpenWhenSomebodyIsRefused() throws {
        XCTAssertTrue(BookingSaveResult.queued(BookingStore.pendingSyncMessage).keepsBooking)
        let labour = try source("Views/BookLabourFlowView.swift")
        let party = try part(from: "private func commitPartyBookings(", to: "private func saveOperativeBooking(", in: labour)
        XCTAssertEqual(
            party.components(separatedBy: "if case .refused(let reason) = result {").count - 1, 2, "a labour booking and a manager's"
        )
        XCTAssertEqual(party.components(separatedBy: "refused.append((person, reason))").count - 1, 3, "and nobody to book it for")
        XCTAssertTrue(party.contains("let booked = people.filter { person in !notBooked.contains { $0.id == person.id } }.map(\\.displayName)"))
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

    /// Monday saved, Tuesday refused, both still ticked: the next press with other times booked Monday a second time.
    func testMyScheduleKeepsOnlyTheRefusedDaysTicked() throws {
        let days = try ["2026-12-28", "2026-12-29", "2026-12-30"].map { try XCTUnwrap(CanonicalBusinessEngine.date(fromDayKey: $0)) }
        XCTAssertEqual(MyScheduleTickedDays.afterSave(Set(days), asked: days, refused: [days[1]]), [days[1]])
        XCTAssertEqual(MyScheduleTickedDays.afterSave(Set(days), asked: days, refused: days), Set(days), "nothing saved: as chosen")
        XCTAssertEqual(
            MyScheduleTickedDays.afterSave(Set(days), asked: [days[0], days[1]], refused: [days[1]]), [days[1], days[2]], "ticked meanwhile"
        )
        XCTAssertEqual(MyScheduleTickedDays.afterSave([], asked: [days[0]], refused: [days[0]]), [], "one day, nothing was ticked")
        let flow = try part(from: "private func runBookingFlow(", to: "private func shiftSelectedDay(", in: source("Views/MyScheduleView.swift"))
        XCTAssertTrue(flow.contains("refused: zip(savedDays, saveResults).filter { !$0.1.keepsBooking }.map { $0.0 }"), "a day kept on this phone is booked")
    }

    /// Schedule booking books several people on several days: the refused are named, with their days when only some of
    /// them were refused, and so is who is booked. It said one reason and no name.
    func testScheduleBookingNamesTheRefusedAndTheSaved() throws {
        let ann = UUID(), ben = UUID(), cy = UUID(), gone = UUID()
        let names = [ann: "TEST-Ann", ben: "TEST-Ben", cy: "TEST-Cy"]
        let monday = try XCTUnwrap(CanonicalBusinessEngine.date(fromDayKey: "2026-12-28"))
        let tuesday = try XCTUnwrap(CanonicalBusinessEngine.date(fromDayKey: "2026-12-29"))
        let mon = ScheduleConflictRow.dayTitle(monday), tue = ScheduleConflictRow.dayTitle(tuesday)
        let no = BookingSaveResult.refused("Not yours."), kept = BookingSaveResult.queued(BookingStore.pendingSyncMessage)
        func said(_ rows: [(UUID, Date?, BookingSaveResult)]) -> String? {
            ScheduleBookingAnswer.refusalMessage(rows.map { ScheduleBookingAnswer(person: $0.0, day: $0.1, result: $0.2) }) { names[$0] }
        }
        XCTAssertNil(said([]))
        XCTAssertNil(said([(ann, monday, .saved), (ben, monday, kept)]), "kept on this phone is booked")
        XCTAssertEqual(said([(ann, monday, no), (ann, tuesday, no)]), "Not yours.", "one person, nothing saved: as before")
        XCTAssertEqual(
            said([(ann, monday, .saved), (ann, tuesday, no)]), "Not yours. Already saved: \(mon). The rest were not saved."
        )
        XCTAssertEqual(
            said([(ann, monday, .saved), (ann, tuesday, kept), (ben, monday, no), (ben, tuesday, no)]),
            "TEST-Ben: Not yours. Already saved: TEST-Ann. The rest were not saved."
        )
        XCTAssertEqual(
            said([(ann, monday, .saved), (ann, tuesday, no), (ben, monday, no), (cy, nil, no)]),
            "TEST-Ann (\(tue)), TEST-Ben, TEST-Cy: Not yours. Already saved: TEST-Ann (\(mon)). The rest were not saved."
        )
        XCTAssertEqual(said([(ann, monday, no), (gone, nil, .refused("Pick again."))]), "TEST-Ann: Not yours.\nPick again.")

        let save = try part(
            from: "private func proceedWithBooking()", to: "struct BookingClash: Identifiable", in: source("Views/ScheduleOperativeView.swift")
        )
        XCTAssertEqual(save.components(separatedBy: "answers.append(").count - 1, 10, "every answer has its person")
        XCTAssertTrue(save.contains("message: refusal ?? message)"))
        // Those already saved are not booked again: a partly saved Confirm ends with this notice and the page closes.
        XCTAssertTrue(ScheduleBookingSaveOutcome.savedWithProblem("x").clearsSelection)
        XCTAssertTrue(ScheduleBookingSaveOutcome.savedWithProblem("x").closesScreen)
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
