import XCTest
@testable import Project_Planner

/// Owner report (17 Nov 2026, UI only): the Daily Overview "Other" and "Site survey" rows read like a job's row —
/// "Custom 06:00–17:30" and the pay rule's hours pill, never a stored slot word or the clock range twice. Since P16 the
/// rows are the rulebook's (`dailyOverviewDay` `otherGroups` / `siteSurveyRows`, RULEBOOK 1.118.0–1.120.0 §6); these
/// tests send the screen's own input (`DailyOverviewInput`) and lock what the rows say.
@MainActor
final class DailyOverviewOtherRowTests: XCTestCase {
    nonisolated override func setUp() {
        super.setUp()
        MainActor.assumeIsolated {
            JobAccessContext.updateViewer(nil)
            JobAccessContext.updateSignedIn(false)
            OrganizationBankHolidays.update([])
        }
    }

    nonisolated override func tearDown() {
        MainActor.assumeIsolated {
            JobAccessContext.updateViewer(nil)
            JobAccessContext.updateSignedIn(false)
        }
        super.tearDown()
    }

    private let day = LogicFixtures.day(2026, 11, 17, hour: 8)

    private func placeBooking(
        _ slot: ManagerTimeSlot,
        location: ManagerLocationType = .office,
        userId: String = "TEST-admin",
        start: String? = nil,
        end: String? = nil
    ) -> ManagerSiteBooking {
        ManagerSiteBooking(
            userId: userId,
            date: OrganizationRulebookContext.date(fromDayKey: OrganizationRulebookContext.dayKey(day)) ?? day,
            timeSlot: slot,
            locationType: location,
            workStartTime: start,
            workEndTime: end
        )
    }

    private func admin() -> AppUser {
        var user = LogicFixtures.selfEmployedUser(id: "TEST-admin", email: "test.admin@example.com")
        user.firstName = "Test"
        user.surname = "Admin"
        return user
    }

    private func overview(_ bookings: [ManagerSiteBooking], users: [AppUser]) throws -> CanonicalDailyOverviewDay {
        let input = DailyOverviewInput.make(
            dayKey: OrganizationRulebookContext.dayKey(day),
            now: day,
            timeZone: OrganizationRulebookContext.timeZoneIdentifier,
            documents: .init(
                jobs: [],
                bookings: [],
                managerBookings: bookings,
                holidays: [],
                users: users,
                userIdAliases: [:],
                operatives: [],
                subcontractorBookings: [],
                subcontractors: []
            ),
            settings: .init(bankHolidayDayKeys: []),
            viewer: nil,
            enforcedReads: false
        )
        return try XCTUnwrap(CanonicalBusinessEngine.dailyOverviewDay(input))
    }

    func testACustomHoursOfficeRowReadsLikeAJobRow() throws {
        let booking = placeBooking(.customHours, start: "06:00", end: "17:30")
        let day = try overview([booking], users: [admin()])
        let row = try XCTUnwrap(day.otherGroups.first?.rows.first)
        XCTAssertEqual(day.otherGroups.first?.name, "Office")
        XCTAssertEqual(row.name, "Test Admin")
        XCTAssertTrue(row.subtitle.hasPrefix("06:00–17:30") || row.subtitle.hasPrefix("Custom 06:00–17:30"), row.subtitle)
        XCTAssertFalse(row.subtitle.contains("CUSTOM_HOURS"))
        // The pill is the pay rule's hours for the row, never the clock range again.
        XCTAssertEqual(row.pillText, "\(CanonicalBusinessEngine.formatOverviewHours(row.hours) ?? "")h")
        XCTAssertNotEqual(row.pillText, "06:00–17:30")
    }

    func testNoRowShowsAStoredSlotWord() throws {
        let bookings = [
            placeBooking(.customHours, userId: "TEST-a", start: "06:00", end: "17:30"),
            placeBooking(.fullDay, location: .workingFromHome, userId: "TEST-b"),
            placeBooking(.morning, location: .siteSurvey, userId: "TEST-c"),
            placeBooking(.afternoon, location: .custom, userId: "TEST-d"),
        ]
        let day = try overview(bookings, users: [])
        let rows = day.otherGroups.flatMap(\.rows) + day.siteSurveyRows
        XCTAssertEqual(rows.count, 4)
        for row in rows {
            let chip = DailyOverviewTypeChip.kind(for: row.cell)
            for text in [row.subtitle, row.pillText, chip.label] {
                // A stored slot word, underscored ("CUSTOM_HOURS") or spaced ("FULL DAY", "CUSTOM HOURS").
                XCTAssertNil(
                    text.range(of: "[A-Z]+_[A-Z_]+|\\bFULL DAY\\b|\\bCUSTOM HOURS\\b|\\bCUSTOM\\b", options: .regularExpression),
                    "raw slot word in \"\(text)\""
                )
            }
        }
    }

    /// Owner answer 17 Nov: the Type chip on the By project and Other rows is the rulebook's `scheduleCellKind`
    /// (the row's `cell`), worded with `JOB_SCHEDULE_LEGEND` — the chip web shows.
    func testTypeChipIsTheRulebookKindInTheLegendWords() throws {
        XCTAssertEqual(DailyOverviewTypeChip.label(forTone: "standard"), "Standard")
        XCTAssertEqual(DailyOverviewTypeChip.label(forTone: "split"), "Std + OT")
        XCTAssertEqual(DailyOverviewTypeChip.label(forTone: "otOnly"), "OT only")
        XCTAssertEqual(DailyOverviewTypeChip.label(forTone: "halfDay"), "Half day")

        let day = try overview([placeBooking(.morning)], users: [admin()])
        let row = try XCTUnwrap(day.otherGroups.first?.rows.first)
        XCTAssertEqual(DailyOverviewTypeChip.kind(for: row.cell).label, "Half day")
        XCTAssertEqual(DailyOverviewTypeChip.kind(for: row.cell).tone, row.cell.tone)
    }

    /// Owner decision 8 Dec (item 8): only an "OT only" row is in the overtime colour.
    func testOvertimeColourIsTheRulebooksFlag() throws {
        let day = try overview([placeBooking(.customHours, start: "06:00", end: "17:30")], users: [admin()])
        let row = try XCTUnwrap(day.otherGroups.first?.rows.first)
        XCTAssertEqual(row.overtimeColour, row.cell.tone == "otOnly")
    }

    /// Owner rule 17 Nov (both apps match): a row whose person has no account reads "Unknown person", never the
    /// stored id; a named account its name.
    func testAPersonWithNoAccountReadsUnknownPerson() throws {
        let unknown = try overview([placeBooking(.fullDay, userId: "NoSuchUid123")], users: [])
        XCTAssertEqual(unknown.otherGroups.first?.rows.first?.name, "Unknown person")
        let named = try overview([placeBooking(.fullDay)], users: [admin()])
        XCTAssertEqual(named.otherGroups.first?.rows.first?.name, "Test Admin")
    }
}
