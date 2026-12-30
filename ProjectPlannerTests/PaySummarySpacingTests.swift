import PDFKit
import XCTest
@testable import Project_Planner

/// Owner request (test week, 7 Dec; web `weeklyReportSections`, PR "Pay Summary: a blank row between people"): the
/// weekly report's Pay Summary puts one blank row after each person's total and check line, so the total stands out
/// before the next person and before the Grand Total. Layout only — `weeklyReportPayRows` and every figure unchanged.
final class PaySummarySpacingTests: XCTestCase {
    static func line(_ pay: Double, dates: String = "14 Sep") -> RulebookWeeklyReportPayRow {
        RulebookWeeklyReportPayRow(
            kind: "weekdayStandard", dates: dates, line: "Weekday standard", hours: 8.5, days: 1, daysExact: 1,
            rateText: "£\(Int(pay)).00/day", pay: pay, payLabel: nil, source: "live"
        )
    }

    static let sample = RulebookWeeklyReportPay(
        people: [
            RulebookWeeklyReportPayPerson(
                personId: "a", person: "Alice Fixture", role: "Operative", lines: [line(200), line(200, dates: "15 Sep")],
                personTotal: 400, personTotalLabel: nil,
                check: RulebookWeeklyReportCheckLine(label: "Timesheet: Signed · Timesheet £400.00 ✓", tone: "good")
            ),
            RulebookWeeklyReportPayPerson(
                personId: "b", person: "Bob Fixture", role: "Operative", lines: [line(180)],
                personTotal: 180, personTotalLabel: nil, check: nil
            ),
            RulebookWeeklyReportPayPerson(
                personId: "c", person: "Cara Fixture", role: "Manager", lines: [line(250)],
                personTotal: 250, personTotalLabel: nil,
                check: RulebookWeeklyReportCheckLine(label: "Timesheet: Signed · Timesheet £200.00 · report £250.00", tone: "warn")
            ),
        ],
        grandTotal: 830,
        hiddenPeople: 0,
        paidDays: [],
        unmatchedBookingIds: []
    )

    func testABlankRowFollowsEachPersonsTotalAndCheckLine() {
        let section = WeeklyReportView.paySummarySection(Self.sample)
        let shape = section.rows.map { row -> String in
            if row.allSatisfy(\.isEmpty) { return "blank" }
            if !row[0].isEmpty { return "line \(row[0])" }
            if row[3].hasSuffix(" total") { return row[3] }
            return "check"
        }
        XCTAssertEqual(shape, [
            "line Alice Fixture", "line Alice Fixture", "Alice Fixture total", "check", "blank",
            "line Bob Fixture", "Bob Fixture total", "blank",
            "line Cara Fixture", "Cara Fixture total", "check", "blank",
        ])
        // The Grand Total follows the last blank row (it is the section's total row).
        XCTAssertEqual(section.totalRow?[3], "Grand Total")
        // Every blank row has all eight columns; the amber and spanning rows are still the check lines.
        XCTAssertTrue(section.rows.filter { $0.allSatisfy(\.isEmpty) }.allSatisfy { $0.count == section.headers.count })
        XCTAssertEqual(section.spanRows, [3, 10])
        XCTAssertEqual(section.warnRows, [10])
        // No figure moves.
        XCTAssertEqual(section.rows.filter { $0[3].hasSuffix(" total") }.map { $0[7] }, [400, 180, 250].map { OrgMoney.format($0) })
        XCTAssertEqual(section.totalRow?.last, OrgMoney.format(830))
    }

    /// RULEBOOK 1.205.0 §7: in the Excel file each person has their own section with a blank row after it.
    func testTheWorkbookHasABlankRowAfterEachPerson() throws {
        let figures = WeeklyReportView.workbookFigures(WeeklyReportView.exportSections(.init(pay: Self.sample)).figures)
        let answer = try XCTUnwrap(CanonicalBusinessEngine.weeklyReportWorkbookSheets(
            figures: figures.merging(["organizationName": "TEST-Org", "invoicingPeriodLabel": ""]) { mine, _ in mine }, periodText: "P", generatedText: "G"
        ))
        let rows = try XCTUnwrap(WeeklyReportWorkbookXML.sheets(answer)?.first).rows
        let first = try XCTUnwrap(rows.firstIndex { $0.cells.first == .text("Pay Summary — Alice Fixture") })
        XCTAssertEqual(rows[first...].map(\.style), [
            "heading", "columns", "row", "row", "total", "check", "blank",
            "heading", "columns", "row", "total", "blank",
            "heading", "columns", "row", "total", "check", "blank",
            "grandTotal", "note",
        ])
    }

    /// The PDF draws a gap as a 10pt space (no separator) and never starts a page with one: a Pay Summary long enough
    /// to run over several pages still builds, and its text keeps every person in order.
    func testThePDFBuildsAcrossPagesWithGaps() throws {
        let people = (1...40).map { index in
            RulebookWeeklyReportPayPerson(
                personId: "p\(index)", person: "Person \(index)", role: "Operative", lines: [Self.line(100)],
                personTotal: 100, personTotalLabel: nil,
                check: RulebookWeeklyReportCheckLine(label: "Timesheet: Signed · Timesheet £100.00 ✓", tone: "good")
            )
        }
        let pay = RulebookWeeklyReportPay(people: people, grandTotal: 4000, hiddenPeople: 0, paidDays: [], unmatchedBookingIds: [])
        let context = WeeklyReportExportBuilder.Context(
            organizationName: "TEST-Org", periodStart: Date(timeIntervalSince1970: 1_789_344_000),
            periodEnd: Date(timeIntervalSince1970: 1_789_862_400), invoicingPeriodLabel: nil, logoImage: nil,
            sections: [WeeklyReportView.paySummarySection(pay)],
            figures: WeeklyReportView.workbookFigures(WeeklyReportView.exportSections(.init(pay: pay)).figures)
        )
        let urls = try WeeklyReportExportBuilder.makeExports(context: context)
        let document = try XCTUnwrap(PDFDocument(url: urls.pdf))
        XCTAssertGreaterThan(document.pageCount, 1)
        // A narrow column wraps "Person N total" in the PDF text, so look for the names in the line rows.
        let text = document.string ?? ""
        let first = try XCTUnwrap(text.range(of: "Person 1"))
        let last = try XCTUnwrap(text.range(of: "Person 40"))
        XCTAssertLessThan(first.lowerBound, last.lowerBound)
        XCTAssertTrue(text.contains("Grand Total"))
    }
}
