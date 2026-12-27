import XCTest
@testable import Project_Planner

/// Dates are written in the company's time zone (RULEBOOK §1, guardrail 2). A booking, a day of leave and a timesheet day
/// are midnights there, so a date written in the phone's zone showed the day before on a phone west of the company.
@MainActor
final class OrganizationDateTextTests: XCTestCase {
    private var savedDefaultZone: TimeZone!

    override func setUp() async throws {
        savedDefaultZone = NSTimeZone.default
        OrganizationRulebookContext.update(from: Organization(firestoreDocumentId: "TEST-ORG-US", name: "TEST-Company US", countryCode: "US"))
    }

    override func tearDown() async throws {
        NSTimeZone.default = savedDefaultZone
        OrganizationRulebookContext.update(from: nil)
    }

    /// The same check with the phone west of the company, in its zone, and east of it.
    private func onPhones(_ body: (String) throws -> Void) rethrows {
        for zone in ["America/Los_Angeles", "America/Chicago", "America/New_York", "Pacific/Auckland"] {
            NSTimeZone.default = TimeZone(identifier: zone)!
            try body(zone)
        }
    }

    func testACompanysMidnightShowsItsDayOnEveryPhone() throws {
        XCTAssertEqual(OrganizationRulebookContext.timeZoneIdentifier, "America/New_York")
        let midnight = try XCTUnwrap(OrganizationRulebookContext.date(fromDayKey: "2026-07-15"))
        let lateEvening = midnight.addingTimeInterval(23.5 * 3600)
        let english = Locale(identifier: "en_GB")
        onPhones { zone in
            for moment in [midnight, lateEvening] {
                let day = Date.FormatStyle.organization.weekday(.wide).day().month(.wide).locale(english)
                let words = moment.formatted(day)
                XCTAssertTrue(words.contains("Wednesday") && words.contains("15 July"), "\(zone): \(words)")
                // The phone's own language, so only the day's number is compared.
                let text = moment.organizationText(date: .abbreviated, time: .omitted)
                XCTAssertTrue(text.contains("15"), "\(zone): \(text)")
                XCTAssertFalse(text.contains("14") || text.contains("16"), "\(zone): \(text)")
            }
            XCTAssertEqual(HSTalkSignatureTimestamp.dateLine(midnight), "15 Jul 2026", zone)
            XCTAssertEqual(HSTalkSignatureTimestamp.timeLine(midnight.addingTimeInterval(14.5 * 3600)), "14:30", zone)
        }
    }

    /// A pay run is named by its first and last day.
    func testAPayRunIsNamedByItsOwnDays() throws {
        let start = try XCTUnwrap(OrganizationRulebookContext.date(fromDayKey: "2026-07-16"))
        let end = try XCTUnwrap(OrganizationRulebookContext.date(fromDayKey: "2026-07-31"))
        onPhones { zone in
            let title = WeekRange.titled(start: start, end: end, calendar: CanonicalBusinessEngine.businessCalendar).title
            XCTAssertEqual(
                title,
                "\(start.organizationText(date: .abbreviated, time: .omitted)) - \(end.organizationText(date: .abbreviated, time: .omitted))",
                zone
            )
        }
    }

    /// A `DateFormatter` writes in the phone's zone until it is given one. Only the month names need none.
    func testEveryDateFormatterIsGivenATimeZone() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Project Planner")
        let walker = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        var found = 0
        var zoneless: [String] = []
        for case let url as URL in walker where url.pathExtension == "swift" {
            let lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: "\n")
            for (index, line) in lines.enumerated() where line.contains("= DateFormatter()") {
                found += 1
                let following = lines[index..<min(index + 6, lines.count)]
                if !following.contains(where: { $0.contains(".timeZone = ") || $0.contains(".shortMonthSymbols") }) {
                    zoneless.append("\(url.lastPathComponent):\(index + 1)")
                }
            }
        }
        XCTAssertGreaterThan(found, 30, "the scan found the app sources")
        XCTAssertEqual(zoneless, [], "give the formatter the company's time zone (OrganizationRulebookContext.timeZone)")
    }
}
