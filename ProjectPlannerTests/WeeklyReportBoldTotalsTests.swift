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

    /// RULEBOOK 1.143.0 changelog, owner 20 Dec row 17: "one Project Breakdown section per project plus "All Project Work"".
    /// Each "Project Total" is a total row (web tone 'total'), bold in the PDF and Excel, and so is "All Project Work".
    /// Figures are the sums passed in, unchanged.
    func testEachProjectHasItsOwnBreakdownAndItsTotalIsBold() throws {
        let sections = WeeklyReportView.projectBreakdownSections([
            .init(projectName: "TEST-Kitchen refit", lines: [["TEST-Kitchen refit", "J-1", "Alice Fixture", "", "Operative", "8.5h", "1.00"],
                          ["TEST-Kitchen refit", "J-1", "Bob Fixture", "", "Operative", "8.5h", "1.00"]], hours: 17, days: 2),
            .init(projectName: "TEST-Bathroom", lines: [["TEST-Bathroom", "J-2", "Cara Fixture", "", "Manager", "4h", "0.50"]], hours: 4, days: 0.5),
        ])
        XCTAssertEqual(sections.map(\.title), [
            "🏗  Project Breakdown — TEST-Kitchen refit", "🏗  Project Breakdown — TEST-Bathroom", "🏗  All Project Work",
        ])
        XCTAssertEqual(sections.map(\.totalRows), [[2], [1], [0]])
        XCTAssertEqual(sections[0].rows[2][4...], ["Project Total", WeeklyReportView.reportHoursText(17), WeeklyReportView.reportDaysText(2)])
        XCTAssertEqual(sections[1].rows[1][4...], ["Project Total", WeeklyReportView.reportHoursText(4), WeeklyReportView.reportDaysText(0.5)])
        XCTAssertEqual(sections[2].rows, [["All Project Work", WeeklyReportView.reportHoursText(21), WeeklyReportView.reportDaysText(2.5)]])
        for section in sections {
            for index in section.rows.indices {
                XCTAssertEqual(WeeklyReportExportBuilder.rowFont(section: section, rowIndex: index).fontDescriptor.symbolicTraits.contains(.traitBold), section.totalRows.contains(index))
            }
        }

        let entries = WeeklyReportExportBuilder.workbookEntries(context: context(sections))
        let sheet = try XCTUnwrap(entries["xl/worksheets/sheet1.xml"].flatMap { String(data: $0, encoding: .utf8) })
        let rows = sheet.components(separatedBy: "<row ").dropFirst().map { String($0) }
        let bold = rows.filter { $0.contains(" s=\"1\"") }.map { row in
            row.components(separatedBy: "<t>").dropFirst().map { $0.components(separatedBy: "</t>")[0] }.first ?? ""
        }
        XCTAssertEqual(bold, ["Project Total", "Project Total", "All Project Work"])

        let none = WeeklyReportView.projectBreakdownSections([])
        XCTAssertEqual(none.map(\.title), ["🏗  Project Breakdown", "🏗  All Project Work"])
    }

    /// Owner 20 Dec, row 17: the file is named after the report's first day, the header reads the company's days wherever
    /// the phone is, and the Sub Contractors table names the people booked.
    @MainActor
    func testTheFileNameTheHeaderAndThePeopleFollowTheRulebook() throws {
        defer { OrganizationRulebookContext.update(from: nil) }
        var organization = Organization(firestoreDocumentId: "TEST-ORG-WEEKLY", name: "TEST-Org")
        organization.countryCode = "NZ"
        OrganizationRulebookContext.update(from: organization)
        let start = try XCTUnwrap(OrganizationRulebookContext.date(fromDayKey: "2026-11-16"))
        let end = try XCTUnwrap(OrganizationRulebookContext.date(fromDayKey: "2026-11-22"))
        let context = WeeklyReportExportBuilder.Context(
            organizationName: "TEST-Org", periodStart: start, periodEnd: end, invoicingPeriodLabel: nil, logoImage: nil, sections: []
        )
        let urls = try WeeklyReportExportBuilder.makeExports(context: context)
        XCTAssertEqual([urls.xlsx.lastPathComponent, urls.pdf.lastPathComponent], ["WeeklyReport-20261116.xlsx", "WeeklyReport-20261116.pdf"])
        let entries = WeeklyReportExportBuilder.workbookEntries(context: context)
        let sheet = try XCTUnwrap(entries["xl/worksheets/sheet1.xml"].flatMap { String(data: $0, encoding: .utf8) })
        XCTAssertTrue(sheet.contains("16 Nov 2026 – 22 Nov 2026"))

        let contacts = [(id: "C1", name: "Dan Fixture"), (id: "C2", name: "Eve Fixture")]
        XCTAssertEqual(CanonicalBusinessEngine.subcontractorBookingPeopleText(contactIds: ["c2"], operativeNames: [], firmContacts: contacts), "Eve Fixture")
        XCTAssertEqual(CanonicalBusinessEngine.subcontractorBookingPeopleText(contactIds: [], operativeNames: ["Dan Fixture", "Gus Fixture"], firmContacts: contacts), "Dan Fixture, Gus Fixture")
        XCTAssertEqual(CanonicalBusinessEngine.subcontractorBookingPeopleText(contactIds: [], operativeNames: [], firmContacts: contacts), "—")
    }

    /// With seven columns "Sub Contractor Total" was wider than its column and lost its last word.
    func testTheSubContractorTotalPrintsWhole() throws {
        let section = WeeklyReportExportBuilder.Section(
            title: "TEST-Firms",
            headers: ["Project", "Job No.", "Sub Contractor", "People", "Type", "Time", "Days"],
            rows: [["TEST-Site", "J-1", "TEST-Firm", "Dan Fixture", "Electrical", "Full day", "1"]],
            totalRow: ["", "", "", "", "", "Sub Contractor Total", "1"]
        )
        let data = try XCTUnwrap(WeeklyReportExportBuilder.makePDF(context: context([section])))
        let text = try XCTUnwrap(PDFDocument(data: data)?.string)
        XCTAssertTrue(text.contains("Sub Contractor Total"))
        XCTAssertEqual(text.components(separatedBy: "Sub Contractor").count, 3, "the heading and the total")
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
