import PDFKit
import XCTest
@testable import Project_Planner

/// Owner request 8 Dec 2026 (checklist 1.214; web `weeklyReportWorkbook.ts`, tone `'total'`): in the weekly report
/// each Pay Summary "<name> total" row and the Grand Total are bold in the Excel file and the PDF, as every section's
/// total row already is in the PDF. Layout only — `weeklyReportPayRows` and every figure unchanged.
final class WeeklyReportBoldTotalsTests: XCTestCase {
    private func context(_ sections: [WeeklyReportExportBuilder.Section]) -> WeeklyReportExportBuilder.Context {
        WeeklyReportExportBuilder.Context(
            organizationName: "TEST-Org", periodStart: Date(timeIntervalSince1970: 1_789_344_000),
            periodEnd: Date(timeIntervalSince1970: 1_789_862_400), invoicingPeriodLabel: nil, logoImage: nil,
            sections: sections
        )
    }

    func testPaySummaryMarksEachPersonsTotalRow() {
        let section = WeeklyReportView.paySummarySection(PaySummarySpacingTests.sample)
        XCTAssertEqual(section.totalRows.sorted().map { section.rows[$0][3] }, ["Alice Fixture total", "Bob Fixture total", "Cara Fixture total"])
        // Lines, check lines and blank rows are not totals.
        XCTAssertTrue(section.totalRows.isDisjoint(with: section.spanRows))
        XCTAssertEqual(section.totalRow?[3], "Grand Total")
    }

    func testWorkbookBoldsPersonTotalsGrandTotalAndSectionTotalsOnly() throws {
        let subcontractors = WeeklyReportExportBuilder.Section(
            title: "Sub Contractors", headers: ["Project", "Days"], rows: [["TEST-Job", "1.00"]],
            totalRow: ["Sub Contractor Total", "1.00"]
        )
        let pay = WeeklyReportView.paySummarySection(PaySummarySpacingTests.sample)
        let entries = WeeklyReportExportBuilder.workbookEntries(context: context([subcontractors, pay]))

        // Style 1 is a bold font, style 0 is not.
        let styles = try XCTUnwrap(entries["xl/styles.xml"].flatMap { String(data: $0, encoding: .utf8) })
        let fonts = styles.components(separatedBy: "<font>").dropFirst().map { $0.components(separatedBy: "</font>")[0] }
        XCTAssertEqual(fonts.map { $0.contains("<b/>") }, [false, true])
        XCTAssertTrue(styles.contains("<xf numFmtId=\"0\" fontId=\"1\" fillId=\"0\" borderId=\"0\" xfId=\"0\" applyFont=\"1\"/>"))
        let rels = try XCTUnwrap(entries["xl/_rels/workbook.xml.rels"].flatMap { String(data: $0, encoding: .utf8) })
        XCTAssertTrue(rels.contains("Target=\"styles.xml\""))
        let types = try XCTUnwrap(entries["[Content_Types].xml"].flatMap { String(data: $0, encoding: .utf8) })
        XCTAssertTrue(types.contains("/xl/styles.xml"))

        let sheet = try XCTUnwrap(entries["xl/worksheets/sheet1.xml"].flatMap { String(data: $0, encoding: .utf8) })
        let rows = sheet.components(separatedBy: "<row ").dropFirst().map { String($0) }
        func texts(_ row: String) -> [String] {
            row.components(separatedBy: "<t>").dropFirst().map { $0.components(separatedBy: "</t>")[0] }
        }
        let boldRows = rows.filter { $0.contains(" s=\"1\"") }.map { texts($0).joined(separator: "|") }
        XCTAssertEqual(boldRows, [
            "Sub Contractor Total|1.00",
            "Alice Fixture total|\(OrgMoney.format(400))",
            "Bob Fixture total|\(OrgMoney.format(180))",
            "Cara Fixture total|\(OrgMoney.format(250))",
            "Grand Total|\(OrgMoney.format(830))",
        ])
        // Every cell of a bold row is bold; no other row has a style.
        for row in rows where row.contains(" s=\"1\"") {
            XCTAssertEqual(row.components(separatedBy: "<c ").count, row.components(separatedBy: " s=\"1\"").count)
        }
        XCTAssertEqual(rows.filter { $0.contains(" s=") }.count, boldRows.count)
    }

    /// Each "Project Total" in the Project Breakdown is a total row (web tone 'total'), bold in the PDF and Excel;
    /// "All Project Work Total" stays the section total row. Figures are the sums passed in, unchanged.
    func testProjectBreakdownProjectTotalsAreBold() throws {
        let section = WeeklyReportView.projectBreakdownSection([
            .init(lines: [["TEST-Kitchen refit", "J-1", "Alice Fixture", "", "Operative", "8.5h", "1.00"],
                          ["TEST-Kitchen refit", "J-1", "Bob Fixture", "", "Operative", "8.5h", "1.00"]], hours: 17, days: 2),
            .init(lines: [["TEST-Bathroom", "J-2", "Cara Fixture", "", "Manager", "4h", "0.50"]], hours: 4, days: 0.5),
        ])
        XCTAssertEqual(section.totalRows, [2, 4])
        XCTAssertEqual(section.totalRows.sorted().map { section.rows[$0][4] }, ["Project Total", "Project Total"])
        XCTAssertEqual(section.rows[2][5...], [WeeklyReportView.reportHoursText(17), WeeklyReportView.reportDaysText(2)])
        XCTAssertEqual(section.rows[4][5...], [WeeklyReportView.reportHoursText(4), WeeklyReportView.reportDaysText(0.5)])
        XCTAssertEqual(section.totalRow, ["", "", "", "", "All Project Work Total", WeeklyReportView.reportHoursText(21), WeeklyReportView.reportDaysText(2.5)])
        for index in section.rows.indices {
            XCTAssertEqual(WeeklyReportExportBuilder.rowFont(section: section, rowIndex: index).fontDescriptor.symbolicTraits.contains(.traitBold), section.totalRows.contains(index))
        }

        let entries = WeeklyReportExportBuilder.workbookEntries(context: context([section]))
        let sheet = try XCTUnwrap(entries["xl/worksheets/sheet1.xml"].flatMap { String(data: $0, encoding: .utf8) })
        let rows = sheet.components(separatedBy: "<row ").dropFirst().map { String($0) }
        let bold = rows.filter { $0.contains(" s=\"1\"") }.map { row in
            row.components(separatedBy: "<t>").dropFirst().map { $0.components(separatedBy: "</t>")[0] }.first ?? ""
        }
        XCTAssertEqual(bold, ["Project Total", "Project Total", "All Project Work Total"])
    }

    /// The PDF draws each "<name> total" row with the bold font, lines and check lines with the regular one.
    func testPDFDrawsPersonTotalsInBold() throws {
        let section = WeeklyReportView.paySummarySection(PaySummarySpacingTests.sample)
        for index in section.rows.indices {
            let bold = WeeklyReportExportBuilder.rowFont(section: section, rowIndex: index).fontDescriptor.symbolicTraits.contains(.traitBold)
            XCTAssertEqual(bold, section.rows[index][3].hasSuffix(" total"), "row \(index): \(section.rows[index])")
        }
        // The PDF still builds; a rendered first page is kept in the temporary folder for a visual check.
        let data = try XCTUnwrap(WeeklyReportExportBuilder.makePDF(context: context([section])))
        let page = try XCTUnwrap(PDFDocument(data: data)?.page(at: 0))
        let image = page.thumbnail(of: CGSize(width: 1190, height: 1684), for: .mediaBox)
        try image.pngData()?.write(to: FileManager.default.temporaryDirectory.appendingPathComponent("weekly-report-bold-totals-proof.png"))
    }
}
