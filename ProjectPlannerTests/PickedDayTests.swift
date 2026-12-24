import XCTest
@testable import Project_Planner

/// A task's due date and a site audit's date are days in the organisation's zone, saved as midnight there (web
/// `dateFromDayKeyInZone`). With no organisation the zone is Europe/London, whatever zone the phone is in.
@MainActor
final class PickedDayTests: XCTestCase {
    override func setUp() async throws {
        OrganizationRulebookContext.update(from: nil)
    }

    private func instant(_ text: String) throws -> Date {
        try XCTUnwrap(ISO8601DateFormatter().date(from: text))
    }

    /// The picker shows and changes the day in the organisation zone and keeps the time of day, so any time of the
    /// picked day is saved as that day's midnight: winter, summer, and the two nights the clocks change.
    func testThePickedDayIsSavedAsItsMidnight() throws {
        for (picked, day, midnight) in [
            ("2026-12-18T22:00:00Z", "2026-12-18", "2026-12-18T00:00:00Z"),
            ("2026-12-18T00:00:00Z", "2026-12-18", "2026-12-18T00:00:00Z"),
            ("2026-07-14T23:30:00Z", "2026-07-15", "2026-07-14T23:00:00Z"),
            ("2026-03-29T12:00:00Z", "2026-03-29", "2026-03-29T00:00:00Z"),
            ("2026-10-25T12:00:00Z", "2026-10-25", "2026-10-24T23:00:00Z"),
        ] {
            let saved = OrganizationRulebookContext.pickedDay(try instant(picked), stored: nil)
            XCTAssertEqual(saved, try instant(midnight), picked)
            XCTAssertEqual(OrganizationRulebookContext.dayKey(saved), day, picked)
        }
    }

    /// 02:00 on 18 December in Dubai is still 17 December in London. The picker opens on the company's day, and
    /// tapping the 18th saves the 18th (it saved the 17th).
    func testAPhoneAbroadSavesTheDayItPicked() throws {
        let opened = try instant("2026-12-17T22:00:00Z")
        XCTAssertEqual(OrganizationRulebookContext.dayKey(opened), "2026-12-17")
        let tapped = try XCTUnwrap(OrganizationRulebookContext.calendar.date(byAdding: .day, value: 1, to: opened))
        XCTAssertEqual(OrganizationRulebookContext.dayKey(OrganizationRulebookContext.pickedDay(tapped, stored: nil)), "2026-12-18")
    }

    /// A phone in the company's own zone: the day saved is the day it saved before, for every hour of two years.
    func testAPhoneInTheCompanysZoneSavesTheSameDayAsBefore() throws {
        var date = try instant("2026-01-01T00:30:00Z")
        for _ in 0..<(2 * 365 * 24) {
            let before = OrganizationRulebookContext.dayKey(date)
            XCTAssertEqual(OrganizationRulebookContext.dayKey(OrganizationRulebookContext.pickedDay(date, stored: nil)), before)
            date.addTimeInterval(3600)
        }
    }

    /// Opened and saved untouched, the stored value goes back exactly, time of day included.
    func testAnUnchangedDayKeepsItsStoredValue() throws {
        let stored = try instant("2026-12-18T14:37:21Z")
        XCTAssertEqual(OrganizationRulebookContext.pickedDay(stored, stored: stored), stored)
        // Moved away and back again: still the same day, so still the stored value.
        XCTAssertEqual(OrganizationRulebookContext.pickedDay(try instant("2026-12-18T09:00:00Z"), stored: stored), stored)
        XCTAssertEqual(
            OrganizationRulebookContext.pickedDay(try instant("2026-12-19T14:37:21Z"), stored: stored),
            try instant("2026-12-19T00:00:00Z")
        )
    }

    /// The deadline form's audit line reads the same words as before, in the organisation zone.
    func testAnAuditDayReadsInTheOrganisationZone() throws {
        XCTAssertTrue(DLFormat.organisationDay(try instant("2026-07-14T23:30:00Z")).hasPrefix("15 "))
    }

    /// Both task pickers and the site audit picker show the organisation's day.
    func testThePickersUseTheOrganisationZone() throws {
        let views = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Project Planner/Views")
        for (file, identifier) in [
            ("ProjectDetailView.swift", "addProjectTask.datePicker"),
            ("ProjectDetailView.swift", "editProjectTask.schedule"),
            ("SiteAudit/SiteAuditRevampViews.swift", "siteAuditDetailsStep.datePicker"),
        ] {
            let text = try String(contentsOf: views.appendingPathComponent(file), encoding: .utf8)
            let at = try XCTUnwrap(text.range(of: identifier), identifier)
            let picker = try XCTUnwrap(text.range(of: "DatePicker(", options: .backwards, range: text.startIndex..<at.lowerBound), identifier)
            XCTAssertTrue(
                text[picker.lowerBound..<at.lowerBound].contains(".environment(\\.timeZone, OrganizationRulebookContext.timeZone)"),
                identifier
            )
        }
    }
}
