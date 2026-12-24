import XCTest
@testable import Project_Planner

/// RULEBOOK 1.153.0 §10 (owner 23 Dec, P430): "Add this week to Calendar" is `scheduleCalendarEvents`.
@MainActor
final class ScheduleCalendarTests: XCTestCase {
    private func day(_ key: String) throws -> Date {
        try XCTUnwrap(CanonicalBusinessEngine.date(fromDayKey: key))
    }

    /// Failure before: a booking whose job had not loaded was missing from the calendar.
    func testABookingWhoseJobHasNotLoadedIsStillAdded() throws {
        let booking = LogicFixtures.booking(on: try day("2026-12-21"), slot: .customHours, start: "08:00", end: "17:00")
        let week = try XCTUnwrap(ScheduleCalendarInput.week(bookings: [booking], managerBookings: [], jobs: []))
        XCTAssertEqual(week.events.map(\.title), ["Scheduled work – 08:00–17:00"])
        XCTAssertEqual(week.events.first?.startLocal, "2026-12-21T08:00")
        XCTAssertEqual(week.leftOutMessage, "")
        let start = try XCTUnwrap(week.events.first?.start)
        XCTAssertEqual(start, booking.calendarBlock(on: booking.date, policy: LogicFixtures.policy).start)
    }

    /// Failure before: a booking with no usable times was put in the calendar with hours nobody booked.
    func testABookingWithNoUsableTimesIsLeftOutAndNamed() throws {
        let office = ManagerSiteBooking(
            userId: "TEST-MAX", date: try day("2026-12-22"), timeSlot: .customHours, locationType: .office,
            workStartTime: "08:00", workEndTime: "08:00"
        )
        let week = try XCTUnwrap(ScheduleCalendarInput.week(bookings: [], managerBookings: [office], jobs: []))
        XCTAssertTrue(week.events.isEmpty)
        XCTAssertEqual(
            ScheduleCalendarWeek.nothingToAddMessage(week),
            "No bookings this week to add. 1 booking was left out because its day or times cannot be used: Tue 22 Dec, Office."
        )
    }

    private func instants(_ key: String) throws -> [String?] {
        let booking = LogicFixtures.booking(on: try day(key), slot: .customHours, start: "07:30", end: "16:00")
        let week = try XCTUnwrap(ScheduleCalendarInput.week(bookings: [booking], managerBookings: [], jobs: []))
        let event = try XCTUnwrap(week.events.first)
        XCTAssertEqual(event.startLocal, "\(key)T07:30")
        XCTAssertEqual(event.endLocal, "\(key)T16:00")
        return [event.start, event.end].map { $0.map { ISO8601DateFormatter().string(from: $0) } }
    }

    /// 07:30 to 16:00 on both clock-change Sundays, and the days either side, in a UK company.
    func testTheClockChangeDays() throws {
        XCTAssertEqual(try instants("2026-03-28"), ["2026-03-28T07:30:00Z", "2026-03-28T16:00:00Z"])
        XCTAssertEqual(try instants("2026-03-29"), ["2026-03-29T06:30:00Z", "2026-03-29T15:00:00Z"])
        XCTAssertEqual(try instants("2026-10-24"), ["2026-10-24T06:30:00Z", "2026-10-24T15:00:00Z"])
        XCTAssertEqual(try instants("2026-10-25"), ["2026-10-25T07:30:00Z", "2026-10-25T16:00:00Z"])
    }

    /// The company's own time zone, not London's or the phone's: Sydney is 11 hours ahead in December.
    func testACompanyOutsideTheUK() throws {
        OrganizationRulebookContext.update(from: Organization(firestoreDocumentId: "TEST-ORG-AU", name: "TEST-Company AU", countryCode: "AU"))
        defer { OrganizationRulebookContext.update(from: nil) }
        XCTAssertEqual(OrganizationRulebookContext.timeZoneIdentifier, "Australia/Sydney")
        XCTAssertEqual(try instants("2026-12-21"), ["2026-12-20T20:30:00Z", "2026-12-21T05:00:00Z"])
    }

    /// With no script answer the button says so, never "No bookings this week to add."
    func testNoScriptAnswerIsNotAnEmptyWeek() {
        XCTAssertNil(CanonicalBusinessEngine.scheduleCalendarEvents(["timeZone": Date()])) // not JSON: never asked
        XCTAssertEqual(ScheduleCalendarWeek.nothingToAddMessage(nil), "The rulebook did not answer. Try again.")
        XCTAssertEqual(
            ScheduleCalendarWeek.nothingToAddMessage(ScheduleCalendarWeek(events: [], leftOutMessage: "")),
            "No bookings this week to add."
        )
    }

    /// The Google and Outlook event: the first booking's time, every booking listed, in the organisation's zone.
    func testTheWeekAsOneEvent() throws {
        let first = LogicFixtures.booking(on: try day("2026-12-21"), slot: .customHours, start: "08:00", end: "17:00")
        let second = LogicFixtures.booking(on: try day("2026-12-24"), slot: .customHours, start: "22:00", end: "06:00")
        let week = try XCTUnwrap(ScheduleCalendarInput.week(bookings: [second, first], managerBookings: [], jobs: []))
        XCTAssertNil(ScheduleCalendarWeek.nothingToAddMessage(week))
        let packed = try XCTUnwrap(CanonicalBusinessEngine.scheduleCalendarPackedEvent(week.events))
        XCTAssertEqual(packed.title, "Project Planner — 21 Dec–24 Dec")
        XCTAssertTrue(packed.details.contains("Thu 24 Dec  22:00–06:00  Scheduled work – 22:00–06:00"))
        XCTAssertEqual(packed.googleAppDates, "20261221T080000/20261221T170000")
        XCTAssertEqual(packed.timeZone, OrganizationRulebookContext.timeZoneIdentifier)
        XCTAssertEqual(
            ScheduleCalendarExport.googleWeekURL(from: week.events.first)?.absoluteString,
            "https://calendar.google.com/calendar/r/week/2026/12/21"
        )
        XCTAssertNil(CanonicalBusinessEngine.scheduleCalendarPackedEvent([]))
    }

    /// The picker's words are the rulebook's (`SCHEDULE_CALENDAR_COPY`).
    func testThePickersWordsAreTheRulebooks() throws {
        struct Copy: Decodable {
            struct Row: Decodable { let title: String; let subtitle: String }
            let destinations: [String: Row]
        }
        let copy = try XCTUnwrap(CanonicalBusinessEngine.constant("SCHEDULE_CALENDAR_COPY", as: Copy.self))
        for destination in ScheduleCalendarDestination.allCases {
            XCTAssertEqual(copy.destinations[destination.rawValue]?.title, destination.title)
            XCTAssertEqual(copy.destinations[destination.rawValue]?.subtitle, destination.subtitle)
        }
    }
}
