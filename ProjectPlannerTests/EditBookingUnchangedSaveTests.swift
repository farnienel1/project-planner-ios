import XCTest
@testable import Project_Planner

/// RULEBOOK 1.160.0 §4.3 (owner 23 Dec), `editSlotSave`: a booking saved without changing its hours keeps its stored
/// slot, start, finish and "No unpaid break", whichever screen it was opened from. My Schedule wrote every save as custom
/// hours, so on a 07:30–16:00 day an untouched AM went from 4 to 8 paid hours.
@MainActor
final class EditBookingUnchangedSaveTests: XCTestCase {
    private func day(_ key: String) throws -> Date {
        try XCTUnwrap(CanonicalBusinessEngine.date(fromDayKey: key))
    }

    private func source(_ rel: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Project Planner")
        return try String(contentsOf: root.appendingPathComponent(rel), encoding: .utf8)
    }

    /// What the sheet hands back when Save is pressed with nothing touched: its chip for Full day / AM / PM, the wheels
    /// for the rest.
    private func untouchedSave(_ stored: Booking, policy: OrgPayrollTimePolicy) -> Booking {
        let choice = OperativeDayBookingChoice(from: stored)
        switch stored.timeSlot {
        case .fullDay, .morning, .afternoon:
            return ScheduleBookingEditSave.labourNamedSlot(
                stored, slot: stored.timeSlot, isBreakRemoved: stored.isBreakRemoved, otMultiplierOverride: stored.otMultiplierOverride
            )
        default:
            let wheels = OperativeCustomHoursSheet.openingTimes(policy: policy, referenceDay: stored.date, initialChoice: choice)
            let opened = ScheduleBookingEditSave.openedTimes(
                storedTimeSlot: stored.timeSlot.rawValue, policy: policy, referenceDay: stored.date, initialChoice: choice
            )
            return ScheduleBookingEditSave.labour(
                stored, start: wheels.start, end: wheels.end, isBreakRemoved: stored.isBreakRemoved,
                otMultiplierOverride: stored.otMultiplierOverride, openedTimes: opened
            )
        }
    }

    func testAnUntouchedBookingWritesNothingAndPaysTheSame() throws {
        let monday = try day("2026-11-02")
        let policy = OrgPayrollTimePolicy.default
        let bookings: [Booking] = [
            LogicFixtures.booking(on: monday, slot: .morning),
            LogicFixtures.booking(on: monday, slot: .afternoon),
            LogicFixtures.booking(on: monday, slot: .fullDay),
            LogicFixtures.booking(on: monday, slot: .fullDay, breakRemoved: true),
            LogicFixtures.booking(on: monday, slot: .fullDay, start: "07:30", end: "18:00"),
            LogicFixtures.booking(on: monday, slot: .customHours, start: "08:00", end: "12:00"),
            // Not on a quarter hour: the wheels draw 07:45 to 16:15, which must not be written.
            LogicFixtures.booking(on: monday, slot: .customHours, start: "07:40", end: "16:10"),
            LogicFixtures.booking(on: monday, slot: .customHours),
            LogicFixtures.booking(on: monday, slot: .evening),
            LogicFixtures.booking(on: monday, slot: .overtime),
        ]
        for stored in bookings {
            let saved = untouchedSave(stored, policy: policy)
            let name = "\(stored.timeSlot.rawValue) \(stored.workStartTime ?? "-")"
            XCTAssertEqual(BookingWritePatch.changedLabourFields(from: stored, to: saved), [], name)
            XCTAssertEqual(
                PayrollHoursEngine.compute(booking: saved, day: monday, policy: policy).totalPaidHours,
                PayrollHoursEngine.compute(booking: stored, day: monday, policy: policy).totalPaidHours,
                name
            )
        }
    }

    func testAnUntouchedManagerBookingWritesNothing() throws {
        let monday = try day("2026-11-02")
        let policy = OrgPayrollTimePolicy.default
        for slot in [ManagerTimeSlot.morning, .afternoon, .fullDay] {
            let stored = ManagerSiteBooking(userId: "TEST-manager", date: monday, timeSlot: slot, locationType: .office)
            let saved = ScheduleBookingEditSave.managerSiteNamedSlot(
                stored, slot: ScheduleBookingEditSave.labourTimeSlot(slot), isBreakRemoved: stored.isBreakRemoved
            )
            XCTAssertEqual(BookingWritePatch.changedManagerFields(from: stored, to: saved), [], slot.rawValue)
        }
        let custom = ManagerSiteBooking(
            userId: "TEST-manager", date: monday, timeSlot: .customHours, locationType: .office,
            workStartTime: "07:40", workEndTime: "16:10"
        )
        let choice = custom.hoursEditChoice(policy: policy)
        let opened = try XCTUnwrap(ScheduleBookingEditSave.openedTimes(
            storedTimeSlot: TimeSlot.customHours.rawValue, policy: policy, referenceDay: monday, initialChoice: choice
        ))
        let saved = ScheduleBookingEditSave.managerSite(
            custom, start: opened.start, end: opened.end, isBreakRemoved: custom.isBreakRemoved, openedTimes: opened
        )
        XCTAssertEqual(BookingWritePatch.changedManagerFields(from: custom, to: saved), [])
    }

    /// Only new times ask about leave: custom hours off the quarter hour open on their own times since 27 Dec, so a change
    /// of the break or the rate alone asks nothing, as on a quarter hour.
    func testOnlyNewTimesAskAboutLeave() throws {
        let monday = try day("2026-11-02")
        let policy = OrgPayrollTimePolicy.default
        func asks(_ stored: Booking, breakRemoved: Bool? = nil, rate: Double? = nil) -> Bool {
            let wheels = OperativeCustomHoursSheet.openingTimes(
                policy: policy, referenceDay: monday, initialChoice: OperativeDayBookingChoice(from: stored)
            )
            var saved = stored
            saved.isBreakRemoved = breakRemoved ?? stored.isBreakRemoved
            saved.otMultiplierOverride = rate ?? stored.otMultiplierOverride
            saved.updatedAt = Date()
            return ScheduleBookingEditSave.asksAboutLeave(
                stored, saved: saved, start: wheels.start, end: wheels.end
            )
        }
        // Every Edit booking asks nothing when a named slot stays (RULEBOOK 1.16.0 §5, §9).
        for slot in TimeSlot.allCases where slot != .customHours {
            XCTAssertFalse(asks(LogicFixtures.booking(on: monday, slot: slot), breakRemoved: true), slot.rawValue)
        }
        let offQuarter = LogicFixtures.booking(on: monday, slot: .customHours, start: "07:40", end: "16:10")
        XCTAssertFalse(asks(offQuarter, breakRemoved: true))
        XCTAssertFalse(asks(offQuarter, rate: 2))
        XCTAssertFalse(asks(offQuarter), "nothing changed")
        var later = offQuarter
        later.workEndTime = "18:00"
        XCTAssertTrue(ScheduleBookingEditSave.asksAboutLeave(offQuarter, saved: later, start: "07:40", end: "18:00"))
        let onQuarter = LogicFixtures.booking(on: monday, slot: .customHours, start: "08:00", end: "12:00")
        XCTAssertFalse(asks(onQuarter, breakRemoved: true), "the same times, as before")
        let manager = ManagerSiteBooking(userId: "TEST-manager", date: monday, timeSlot: .fullDay, locationType: .project, locationId: UUID())
        var saved = manager
        saved.updatedAt = Date()
        XCTAssertFalse(ScheduleBookingEditSave.asksAboutLeave(manager, saved: saved, start: "07:30", end: "16:00"))
        saved.isBreakRemoved.toggle()
        XCTAssertFalse(ScheduleBookingEditSave.asksAboutLeave(manager, saved: saved, start: "07:30", end: "16:00"))
    }

    func testEveryEditBookingSaveAsksThroughTheSharedCheck() throws {
        for file in ["Views/DailyOverviewView.swift", "Views/ProjectDetailView.swift", "Views/MyScheduleView.swift"] {
            let text = try source(file)
            XCTAssertEqual(text.components(separatedBy: "ScheduleBookingEditSave.asksAboutLeave(booking, saved: updated,").count - 1, 2, file)
            XCTAssertEqual(text.components(separatedBy: "|| asksOnWheels\n").count - 1, 2, file)
        }
        let scheduling = try source("Views/ProjectDetailView.swift")
        XCTAssertEqual(scheduling.components(separatedBy: "personName: personName, wheels: (start: start, end: end))").count - 1, 2)
    }

    func testARealChangeIsStillWritten() throws {
        let monday = try day("2026-11-02")
        let policy = OrgPayrollTimePolicy.default
        let custom = LogicFixtures.booking(on: monday, slot: .customHours, start: "07:40", end: "16:10")
        let opened = try XCTUnwrap(ScheduleBookingEditSave.openedTimes(
            storedTimeSlot: custom.timeSlot.rawValue, policy: policy, referenceDay: monday, initialChoice: OperativeDayBookingChoice(from: custom)
        ))
        // Only the break: the stored times stay.
        let breakOff = ScheduleBookingEditSave.labour(
            custom, start: opened.start, end: opened.end, isBreakRemoved: true, otMultiplierOverride: nil, openedTimes: opened
        )
        XCTAssertEqual(BookingWritePatch.changedLabourFields(from: custom, to: breakOff), ["isBreakRemoved"])
        // The times.
        let longer = ScheduleBookingEditSave.labour(
            custom, start: opened.start, end: "18:00", isBreakRemoved: false, otMultiplierOverride: nil, openedTimes: opened
        )
        XCTAssertEqual(longer.timeSlot, .customHours)
        XCTAssertEqual(longer.workStartTime, "07:40", "the start nobody touched is kept as stored")
        XCTAssertEqual(longer.workEndTime, "18:00")
        // Another slot: an AM made a Full day, and an Evening made a Full day.
        for slot in [TimeSlot.morning, .evening] {
            let stored = LogicFixtures.booking(on: monday, slot: slot)
            let fullDay = ScheduleBookingEditSave.labourNamedSlot(stored, slot: .fullDay, isBreakRemoved: false, otMultiplierOverride: nil)
            XCTAssertEqual(fullDay.timeSlot, .fullDay, slot.rawValue)
            XCTAssertNil(fullDay.workStartTime)
        }
        // A Full day opened, then Custom picked with the times left alone, is the person's choice of custom hours.
        XCTAssertNil(ScheduleBookingEditSave.openedTimes(
            storedTimeSlot: TimeSlot.fullDay.rawValue, policy: policy, referenceDay: monday, initialChoice: nil
        ))
    }

    /// RULEBOOK §37 `bookingWheelTimes`: the wheels draw the nearest quarter hour and a wheel nobody touched keeps the
    /// stored time. 07:40 opened on 08:00 and 18:10 on 16:30, so changing one of them, or the rate, rewrote the other.
    func testATimeOffTheQuarterHourIsKeptAndDrawnOnTheNearestOne() throws {
        // The 07:20 day below is the fallback policy; an organisation left open by another test overrules it.
        OrganizationRulebookContext.update(from: nil)
        let monday = try day("2026-11-02")
        let policy = OrgPayrollTimePolicy.default
        func opened(_ start: String?, _ end: String?) -> [String] {
            let times = OperativeCustomHoursSheet.openingTimes(
                policy: policy, referenceDay: monday,
                initialChoice: OperativeDayBookingChoice(timeSlot: .customHours, workStartTime: start, workEndTime: end)
            )
            return [times.start, times.end]
        }
        XCTAssertEqual(opened("07:40", "18:10"), ["07:40", "18:10"])
        XCTAssertEqual(opened("20:00", "24:00"), ["20:00", "24:00"])
        XCTAssertEqual(opened("7:30 AM", "4:10 PM"), ["07:30", "16:10"])
        XCTAssertEqual(opened("later", "?"), ["08:00", "16:30"])
        func row(_ hour: Int, _ minute: Int) -> [Int] {
            let shown = BookingHMTimePickerSupport.onWheel(hour: hour, minute: minute)
            return [shown.hour, shown.minute]
        }
        XCTAssertEqual(row(7, 40), [7, 45])
        XCTAssertEqual(row(18, 10), [18, 15])
        XCTAssertEqual(row(7, 55), [8, 0])
        XCTAssertEqual(row(24, 0), [23, 45])
        XCTAssertEqual(row(8, 30), [8, 30])
        // Working hours from 07:20: the sheet opens on the company's own day.
        var early = policy
        early.standardDayStart = "07:20"
        early.standardDayEnd = "15:50"
        let day = OperativeCustomHoursSheet.openingTimes(policy: early, referenceDay: monday, initialChoice: nil)
        XCTAssertEqual([day.start, day.end], ["07:20", "15:50"])
    }

    /// The wheels' bindings show the nearest row and leave the time alone while that row stays.
    func testAWheelThatIsNotTurnedChangesNothing() throws {
        let sheet = try source("Views/BookingHoursEditSheet.swift")
        for wheel in ["startOnWheel.hour", "startOnWheel.minute", "endOnWheel.hour", "endOnWheel.minute"] {
            XCTAssertTrue(sheet.contains("get: { \(wheel) }"), wheel)
            XCTAssertTrue(sheet.contains("set: { if $0 != \(wheel) {"), wheel)
        }
    }

    /// Timesheet Edit Hours on a booking of 07:40 to 18:10: a new rate is all that is written.
    func testARateChangedOnATimesheetKeepsTheTimesOffTheQuarterHour() throws {
        let monday = try day("2026-11-02")
        let policy = OrgPayrollTimePolicy.default
        let opened = OperativeCustomHoursSheet.openingTimes(
            policy: policy, referenceDay: monday,
            initialChoice: OperativeDayBookingChoice(timeSlot: .customHours, workStartTime: "07:40", workEndTime: "18:10")
        )
        guard case let .write(_, _, set, remove, changed)? = CanonicalBusinessEngine.timesheetReviewBookingEditWrites(
            booking: [
                "id": "B1", "collection": "bookings", "timeSlot": "CUSTOM_HOURS", "workStartTime": "07:40", "workEndTime": "18:10",
                "isBreakRemoved": false, "date": "2026-11-02", "status": "Confirmed",
            ],
            startTime: opened.start, endTime: opened.end, isBreakRemoved: false,
            overtimeRate: (typed: 2, opened: 1.5, organizationMultiplier: 1.5), slotWindow: opened
        ) else { return XCTFail("expected a write") }
        XCTAssertTrue(changed)
        XCTAssertEqual(Array(set.keys), ["otMultiplierOverride"])
        XCTAssertEqual(remove, [])
    }

    /// A stored AM or PM with no times opens on its own half on a timesheet as well; it opened on the whole day, so a
    /// later finish wrote a day from 07:30.
    func testAStoredHalfDayOpensOnItsHalfOnATimesheet() throws {
        let monday = try day("2026-11-02")
        let policy = OrgPayrollTimePolicy.default
        for slot in [TimeSlot.morning, .afternoon] {
            let booking = LogicFixtures.booking(on: monday, slot: slot)
            let half = try XCTUnwrap(CanonicalBusinessEngine.editSlotOpenedTimes(
                storedTimeSlot: slot.rawValue, workStartTime: nil, workEndTime: nil, on: monday, fallbackPolicy: policy
            ))
            let choice = OperativeCustomHoursSheet.openedOnItsHalf(
                OperativeDayBookingChoice(from: booking), stored: slot, on: monday, policy: policy
            )
            XCTAssertEqual([choice.workStartTime, choice.workEndTime], [half.start, half.end], slot.rawValue)
            XCTAssertNotEqual([half.start, half.end], [policy.standardDayStart, policy.standardDayEnd])
        }
        let fullDay = OperativeDayBookingChoice(from: LogicFixtures.booking(on: monday, slot: .fullDay))
        XCTAssertEqual(OperativeCustomHoursSheet.openedOnItsHalf(fullDay, stored: .fullDay, on: monday, policy: policy), fullDay)
        let support = try source("Views/TimesheetManagerReviewSupport.swift")
        XCTAssertEqual(support.components(separatedBy: "OperativeCustomHoursSheet.openedOnItsHalf(").count - 1, 2)
    }

    /// An old AM or PM is paid as its half (4 of 8 hours). While Save leaves it that half the figures are the half's; they
    /// were the length of its window, 4.5 and 3.5 hours. Other times are custom hours; a changed break is not.
    func testAnUntouchedHalfDayShowsWhatTheHalfIsPaid() throws {
        OrganizationRulebookContext.update(from: nil)
        let monday = try day("2026-11-02")
        let policy = OrgPayrollTimePolicy.default
        func hours(_ slot: TimeSlot, _ start: String, _ end: String, breakIncluded: Bool = true) throws -> [Double] {
            let probe = OperativeDayBookingChoice(
                timeSlot: slot, workStartTime: start, workEndTime: end, isBreakRemoved: !breakIncluded
            ).bookingProbe(operativeId: UUID(), projectId: UUID(), date: monday, bookedBy: "")
            let header = BookingEditHoursBreakdown.compute(booking: probe, policy: policy, day: monday, breakIncluded: breakIncluded)
            let card = try XCTUnwrap(CanonicalBusinessEngine.hoursBreakdown(
                on: [monday], timeSlot: slot.rawValue, start: start, end: end, isBreakRemoved: !breakIncluded, fallbackPolicy: policy
            ))
            return [header.totalHours, try XCTUnwrap(card.groups.first).totalPaidHours]
        }
        for (stored, start, end, asCustom) in [(TimeSlot.morning, "07:30", "12:00", 4.5), (.afternoon, "12:30", "16:00", 3.5)] {
            let opened = OperativeCustomHoursSheet.openedOnItsHalf(
                OperativeDayBookingChoice(from: LogicFixtures.booking(on: monday, slot: stored)), stored: stored, on: monday, policy: policy
            )
            XCTAssertEqual([opened.timeSlot.rawValue, opened.workStartTime, opened.workEndTime], [stored.rawValue, start, end])
            func slot(_ start: String, _ end: String, openedTimes: (start: String, end: String)) -> TimeSlot {
                OperativeCustomHoursSheet.figuresSlot(
                    saved: OperativeCustomHoursSheet.untouchedHalf(of: opened, openedTimes: openedTimes, start: start, end: end)
                )
            }
            let untouched = slot(start, end, openedTimes: (start: start, end: end))
            XCTAssertEqual(untouched, stored)
            XCTAssertEqual(try hours(untouched, start, end), [4, 4])
            XCTAssertEqual(try hours(untouched, start, end, breakIncluded: false), [4, 4], "a half is paid the same without its break")
            XCTAssertEqual(try hours(.customHours, start, end), [asCustom, asCustom], "what the sheet showed")
            XCTAssertEqual(slot(start, "17:00", openedTimes: (start: start, end: end)), .customHours)
            // The tile under the header says the same hours as the header.
            let tiles = CanonicalBusinessEngine.bookingHoursTiles(
                on: monday, timeSlot: untouched.rawValue, start: start, end: end, isBreakRemoved: false, fallbackPolicy: policy
            )
            XCTAssertEqual(tiles.map(\.value), ["4"])
            // A manager's own booking comes to a timesheet as custom hours and names its half here.
            let manager = OperativeCustomHoursSheet.openedOnItsHalf(
                OperativeDayBookingChoice(timeSlot: .customHours, workStartTime: start, workEndTime: end),
                stored: stored, on: monday, policy: policy
            )
            XCTAssertEqual(manager.timeSlot, stored)
        }
        // A Full day and Custom are asked as the times on screen, as before.
        XCTAssertEqual(OperativeCustomHoursSheet.figuresSlot(saved: .fullDay), .customHours)
        XCTAssertEqual(OperativeCustomHoursSheet.figuresSlot(saved: .customHours), .customHours)
        XCTAssertNil(OperativeCustomHoursSheet.untouchedHalf(
            of: OperativeDayBookingChoice(timeSlot: .fullDay, workStartTime: "07:30", workEndTime: "16:00"),
            openedTimes: (start: "07:30", end: "16:00"), start: "07:30", end: "16:00"
        ))
        XCTAssertEqual(try hours(.customHours, "07:30", "16:00"), [8, 8])
    }

    /// Every figure on the sheet is asked with the slot Save leaves, and so is the amount on a timesheet.
    func testTheSheetAsksEveryFigureWithTheSlotSaveLeaves() throws {
        let sheet = try source("Views/BookingHoursEditSheet.swift")
        let start = try XCTUnwrap(sheet.range(of: "struct OperativeCustomHoursSheet: View {"))
        let end = try XCTUnwrap(sheet.range(of: "// MARK: - Overtime rate sheet", range: start.upperBound..<sheet.endIndex))
        let body = String(sheet[start.lowerBound..<end.lowerBound])
        XCTAssertFalse(body.contains("timeSlot: .customHours"))
        XCTAssertFalse(body.contains("CUSTOM_HOURS"))
        XCTAssertEqual(body.components(separatedBy: "timeSlot: figuresSlot").count - 1, 6)
        XCTAssertEqual(body.components(separatedBy: "\"\\(figuresSlot.rawValue)|").count - 1, 2, "the figures are asked again when the slot changes")
        XCTAssertTrue(try source("Views/TimesheetManagerReviewSupport.swift").contains("OperativeCustomHoursSheet.untouchedHalf(of: initialChoice"))
    }

    /// Working hours 07:20 to 15:50, a Full day, only the finish moved to 17:00: the start stays 07:20, never 07:15.
    func testOnlyTheFinishMovedKeepsAStartOffTheQuarterHour() throws {
        OrganizationRulebookContext.update(from: nil)
        let monday = try day("2026-11-02")
        var policy = OrgPayrollTimePolicy.default
        policy.standardDayStart = "07:20"
        policy.standardDayEnd = "15:50"
        let stored = LogicFixtures.booking(on: monday, slot: .fullDay)
        let choice = OperativeDayBookingChoice(from: stored)
        let wheels = OperativeCustomHoursSheet.openingTimes(policy: policy, referenceDay: monday, initialChoice: choice)
        XCTAssertEqual([wheels.start, wheels.end], ["07:20", "15:50"])
        // The Full day chip puts the same times on the wheels.
        let chip = try XCTUnwrap(CanonicalBusinessEngine.halfDayWindows(CanonicalStandardDayInput(policy: policy))).day
        let shown = BookingHMTimePickerSupport.clocks(
            start: ManagerScheduleInterval.formatMinutes(chip.start), end: ManagerScheduleInterval.formatMinutes(chip.end)
        )
        XCTAssertEqual([shown.start.hour, shown.start.minute, shown.end.hour, shown.end.minute], [7, 20, 15, 50])
        let saved = ScheduleBookingEditSave.labour(
            stored, start: wheels.start, end: "17:00", isBreakRemoved: stored.isBreakRemoved,
            otMultiplierOverride: stored.otMultiplierOverride,
            openedTimes: ScheduleBookingEditSave.openedTimes(
                storedTimeSlot: stored.timeSlot.rawValue, policy: policy, referenceDay: monday, initialChoice: choice
            )
        )
        XCTAssertEqual(saved.timeSlot, .customHours)
        XCTAssertEqual([saved.workStartTime, saved.workEndTime], ["07:20", "17:00"])
    }

    /// Every Edit booking screen saves through `ScheduleBookingEditSave`, and none writes custom hours itself.
    func testEveryEditBookingScreenUsesTheSharedSave() throws {
        for file in ["Views/MyScheduleView.swift", "Views/DailyOverviewView.swift", "Views/ProjectDetailView.swift"] {
            let text = try source(file)
            XCTAssertEqual(text.components(separatedBy: "ScheduleBookingEditSave.labour(").count - 1, 1, file)
            XCTAssertEqual(text.components(separatedBy: "ScheduleBookingEditSave.managerSite(").count - 1, 1, file)
            XCTAssertFalse(text.contains("updated.timeSlot = .customHours"), file)
        }
    }
}
