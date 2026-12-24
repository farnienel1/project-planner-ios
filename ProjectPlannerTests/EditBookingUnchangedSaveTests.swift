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
            // Not on a quarter hour: the wheels show 08:00 to 16:30, which must not be written.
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

    /// My Schedule: no slot chips, so every booking comes back through the wheels, an AM on the whole day's times.
    func testMyScheduleKeepsAnUntouchedBookingAndSavesAChange() throws {
        let monday = try day("2026-11-02")
        let policy = OrgPayrollTimePolicy.default
        func save(_ stored: Booking, breakRemoved: Bool, end: String? = nil) -> Booking {
            let choice = OperativeDayBookingChoice(from: stored)
            let wheels = OperativeCustomHoursSheet.openingTimes(policy: policy, referenceDay: monday, initialChoice: choice)
            return ScheduleBookingEditSave.labour(
                stored, start: wheels.start, end: end ?? wheels.end, isBreakRemoved: breakRemoved,
                otMultiplierOverride: stored.otMultiplierOverride,
                openedTimes: ScheduleBookingEditSave.openedTimesWithoutChips(
                    stored: stored.timeSlot, breakChanged: breakRemoved != stored.isBreakRemoved,
                    policy: policy, referenceDay: monday, initialChoice: choice
                )
            )
        }
        for slot in TimeSlot.allCases {
            for breakRemoved in [false, true] {
                let stored = LogicFixtures.booking(on: monday, slot: slot, breakRemoved: breakRemoved)
                XCTAssertEqual(
                    BookingWritePatch.changedLabourFields(from: stored, to: save(stored, breakRemoved: breakRemoved)), [], slot.rawValue
                )
            }
        }
        let morning = LogicFixtures.booking(on: monday, slot: .morning)
        // A break or a time changed on an AM is saved as the times on screen, as before.
        XCTAssertEqual(save(morning, breakRemoved: true).timeSlot, .customHours)
        XCTAssertTrue(save(morning, breakRemoved: true).isBreakRemoved)
        XCTAssertEqual(save(morning, breakRemoved: false, end: "18:00").timeSlot, .customHours)
        XCTAssertEqual(save(morning, breakRemoved: false, end: "18:00").workEndTime, "18:00")
    }

    /// Leave on the day is asked about whenever a person changed something, as when the times on the wheels were always
    /// written; only a save with nothing changed skips it.
    func testAnyChangeStillAsksAboutLeave() throws {
        let monday = try day("2026-11-02")
        let policy = OrgPayrollTimePolicy.default
        func asks(_ stored: Booking, breakRemoved: Bool? = nil, rate: Double? = nil, slotsOnWheels: Bool) -> Bool {
            let wheels = OperativeCustomHoursSheet.openingTimes(
                policy: policy, referenceDay: monday, initialChoice: OperativeDayBookingChoice(from: stored)
            )
            var saved = stored
            saved.isBreakRemoved = breakRemoved ?? stored.isBreakRemoved
            saved.otMultiplierOverride = rate ?? stored.otMultiplierOverride
            saved.updatedAt = Date()
            return ScheduleBookingEditSave.asksAboutLeave(
                stored, saved: saved, start: wheels.start, end: wheels.end, slotsOnWheels: slotsOnWheels
            )
        }
        // My Schedule: a Full day, AM, PM, Evening or Overtime with only its break or rate changed.
        for slot in TimeSlot.allCases where slot != .customHours {
            let stored = LogicFixtures.booking(on: monday, slot: slot)
            XCTAssertTrue(asks(stored, breakRemoved: true, slotsOnWheels: true), slot.rawValue)
            XCTAssertTrue(asks(stored, rate: 2, slotsOnWheels: true), slot.rawValue)
            XCTAssertFalse(asks(stored, slotsOnWheels: true), "nothing changed: \(slot.rawValue)")
            // Daily Overview and Scheduling ask nothing when the slot stays (RULEBOOK 1.16.0 §5, §9), as before.
            XCTAssertFalse(asks(stored, breakRemoved: true, slotsOnWheels: false), slot.rawValue)
        }
        // Custom hours off the quarter hour opened, and were saved, on other times: every screen asked.
        for slotsOnWheels in [true, false] {
            let offQuarter = LogicFixtures.booking(on: monday, slot: .customHours, start: "07:40", end: "16:10")
            XCTAssertTrue(asks(offQuarter, breakRemoved: true, slotsOnWheels: slotsOnWheels))
            XCTAssertFalse(asks(offQuarter, slotsOnWheels: slotsOnWheels), "nothing changed")
            let onQuarter = LogicFixtures.booking(on: monday, slot: .customHours, start: "08:00", end: "12:00")
            XCTAssertFalse(asks(onQuarter, breakRemoved: true, slotsOnWheels: slotsOnWheels), "the same times, as before")
        }
        let manager = ManagerSiteBooking(userId: "TEST-manager", date: monday, timeSlot: .fullDay, locationType: .project, locationId: UUID())
        var saved = manager
        saved.updatedAt = Date()
        XCTAssertFalse(ScheduleBookingEditSave.asksAboutLeave(manager, saved: saved, start: "07:30", end: "16:00", slotsOnWheels: true))
        saved.isBreakRemoved.toggle()
        XCTAssertTrue(ScheduleBookingEditSave.asksAboutLeave(manager, saved: saved, start: "07:30", end: "16:00", slotsOnWheels: true))
        XCTAssertFalse(ScheduleBookingEditSave.asksAboutLeave(manager, saved: saved, start: "07:30", end: "16:00"))
    }

    func testEveryEditBookingSaveAsksThroughTheSharedCheck() throws {
        let mySchedule = try source("Views/MyScheduleView.swift")
        XCTAssertEqual(mySchedule.components(
            separatedBy: "|| ScheduleBookingEditSave.asksAboutLeave(booking, saved: updated, start: start, end: end, slotsOnWheels: true)"
        ).count - 1, 2)
        for file in ["Views/DailyOverviewView.swift", "Views/ProjectDetailView.swift"] {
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
        XCTAssertEqual(longer.workStartTime, opened.start)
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
