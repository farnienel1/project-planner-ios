import XCTest
@testable import Project_Planner

/// A job's start and end are the company's days (guardrail 2), saved as the company's midnight, as the website saves them.
/// Before, the forms used the phone's calendar and the moment the form was opened: on a phone in another time zone, or late
/// in the evening, the job began a day earlier or later on the website.
@MainActor
final class JobDatesCompanyZoneTests: XCTestCase {
    private var companyCalendar: Calendar { OrganizationRulebookContext.calendar }

    override func tearDown() {
        OrganizationRulebookContext.update(from: nil)
        super.tearDown()
    }

    /// 23:30 UTC in June is already the next day in London.
    func testANewJobOpensOnTheCompanysToday() throws {
        OrganizationRulebookContext.update(from: nil)
        let late = try XCTUnwrap(CanonicalBusinessEngine.date(fromIso: "2026-06-14T23:30:00Z"))
        let start = BookingDay.organizationToday(now: late)
        XCTAssertEqual(OrganizationRulebookContext.dayKey(start), "2026-06-15")
        XCTAssertEqual(companyCalendar.startOfDay(for: start), start)
        XCTAssertEqual(OrganizationRulebookContext.dayKey(BookingDay.organizationToday(plus: 30, now: late)), "2026-07-15")
        // Over the end of summer time it is still that day's midnight.
        let october = try XCTUnwrap(CanonicalBusinessEngine.date(fromIso: "2026-10-20T10:00:00Z"))
        let end = BookingDay.organizationToday(plus: 7, now: october)
        XCTAssertEqual(OrganizationRulebookContext.dayKey(end), "2026-10-27")
        XCTAssertEqual(companyCalendar.startOfDay(for: end), end)
    }

    func testAnUntouchedDayStaysAsStoredAndAPickedDayIsTheCompanysMidnight() throws {
        OrganizationRulebookContext.update(from: nil)
        // As an older version of this app stored it: the moment the form was opened.
        let stored = try XCTUnwrap(CanonicalBusinessEngine.date(fromIso: "2026-06-15T14:20:00Z"))
        XCTAssertEqual(EditProjectView.savedDay(stored, opened: stored), stored)
        let back = try XCTUnwrap(CanonicalBusinessEngine.date(fromIso: "2026-06-15T09:00:00Z"))
        XCTAssertEqual(EditProjectView.savedDay(back, opened: stored), stored, "another day and back again is no change")
        let picked = try XCTUnwrap(CanonicalBusinessEngine.date(fromIso: "2026-06-17T14:20:00Z"))
        let saved = EditProjectView.savedDay(picked, opened: stored)
        XCTAssertEqual(OrganizationRulebookContext.dayKey(saved), "2026-06-17")
        XCTAssertEqual(companyCalendar.startOfDay(for: saved), saved)
    }

    func testTheFormsShowAndSaveTheCompanysDays() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        for name in ["CreateProjectView", "CreateSmallWorksView", "EditProjectView"] {
            let source = try String(
                contentsOf: root.appendingPathComponent("Project Planner/Views/\(name).swift"), encoding: .utf8
            )
            XCTAssertFalse(source.contains("Calendar.current"), name)
            XCTAssertEqual(
                source.components(separatedBy: "displayedComponents: .date)").count,
                source.components(separatedBy: ".environment(\\.timeZone, OrganizationRulebookContext.timeZone)").count,
                "\(name): every date picker is in the company's time zone"
            )
        }
    }
}
