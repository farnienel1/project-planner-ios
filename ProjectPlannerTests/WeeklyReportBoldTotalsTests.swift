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
            sections: sections, figures: WeeklyReportView.workbookFigures(WeeklyReportView.exportSections(rows).figures)
        )
    }

    /// A report with one project, a sub contractor, an open and an approved warning, and three people's pay.
    private var rows: WeeklyReportView.ExportRows {
        var rows = WeeklyReportView.ExportRows(pay: PaySummarySpacingTests.sample)
        rows.warnings = [
            ["Open", "High", "Unbooked labour", "16 Sept 2026", "Unbooked labour", "TEST detail", "Alice Fixture"],
            [WeeklyReportView.approvedClashStatus, "Medium", "Booking clash", "17 Sept 2026", "Clash", "TEST clash", "Bob Fixture"],
        ]
        rows.projects = [.init(projectName: "TEST-Kitchen refit", lines: [
            ["TEST-Kitchen refit", "J-1", "Alice Fixture", "", "Operative", "8.5h", "1.00"], ["TEST-Kitchen refit", "J-1", "=Bob", "", "Operative", "8.5h", "1.00"],
        ], hours: 17, days: 2)]
        rows.subContractors = [["TEST-Kitchen refit", "J-1", "TEST-Firm", "Dan Fixture", "Electrical", "FULL DAY", "1.00"]]
        rows.subContractorDays = 1
        rows.payeOvertime = [["Pia Fixture", "J-1", "TEST-Kitchen refit", "2h at ×1.5 = 3h"]]
        rows.payeOvertimeRowHours = [3]
        rows.payeOvertimeHours = 3
        return rows
    }

    /// The rows of a sheet: their first text, whether every cell is bold, and their numbers.
    private func drawn(_ entries: [String: Data], sheet: Int = 1) throws -> [(first: String, bold: Bool, numbers: [Double])] {
        func part(_ name: String) throws -> String { try XCTUnwrap(entries[name].flatMap { String(data: $0, encoding: .utf8) }) }
        func pieces(_ text: String, _ open: String, _ close: String) -> [String] {
            text.components(separatedBy: open).dropFirst().map { $0.components(separatedBy: close)[0] }
        }
        let styles = try part("xl/styles.xml")
        let boldFonts = pieces(styles, "<font>", "</font>").map { $0.contains("<b/>") }
        let cellStyles = pieces(styles, "<cellXfs", "</cellXfs>")[0].components(separatedBy: "fontId=\"").dropFirst().compactMap { Int($0.prefix { $0.isNumber }) }
        return try part("xl/worksheets/sheet\(sheet).xml").components(separatedBy: "<row ").dropFirst().map { row in
            let used = pieces(row, " s=\"", "\"").compactMap(Int.init)
            return (
                pieces(row, "<t xml:space=\"preserve\">", "</t>").first ?? "", used.allSatisfy { boldFonts[cellStyles[$0]] },
                pieces(row, "<v>", "</v>").compactMap(Double.init)
            )
        }
    }

    func testPaySummaryMarksEachPersonsTotalRow() {
        let section = WeeklyReportView.paySummarySection(PaySummarySpacingTests.sample)
        XCTAssertEqual(section.totalRows.sorted().map { section.rows[$0][3] }, ["Alice Fixture total", "Bob Fixture total", "Cara Fixture total"])
        // Lines, check lines and blank rows are not totals.
        XCTAssertTrue(section.totalRows.isDisjoint(with: section.spanRows))
        XCTAssertEqual(section.totalRow?[3], "Grand Total")
    }

    /// RULEBOOK 1.205.0 §7 (owner 30 Dec: "clear with totals for projects, then the users at the bottom"): the Excel file is
    /// the rulebook's, as on the website.
    @MainActor
    func testTheWorkbookHasProjectsFirstPeopleLastAndBoldTotals() throws {
        let entries = try WeeklyReportExportBuilder.workbookEntries(context: context([]))
        let report = try drawn(entries)
        func at(_ text: String) throws -> Int { try XCTUnwrap(report.firstIndex { $0.first == text }, text) }
        let order = try [
            "TEST-Org", "Project Breakdown — TEST-Kitchen refit", "Project Total", "All Project Work", "Sub Contractor total",
            "Pay Summary — Alice Fixture", "Alice Fixture total", "Timesheet: Signed · Timesheet £400.00 ✓", "Pay Summary — Bob Fixture", "Bob Fixture total",
            "Pay Summary — Cara Fixture", "Cara Fixture total", "Grand Total",
        ].map(at)
        XCTAssertEqual(order, order.sorted())
        for (name, numbers) in [
            ("Project Total", [17, 2]), ("All Project Work", [17, 2]), ("Sub Contractor total", [1]),
            ("Alice Fixture total", [17, 2, 400]), ("Bob Fixture total", [8.5, 1, 180]), ("Cara Fixture total", [8.5, 1, 250]), ("Grand Total", [34, 4, 830]),
        ] as [(String, [Double])] {
            let row = report[try at(name)]
            XCTAssertTrue(row.bold, name)
            XCTAssertEqual(row.numbers, numbers, name)
        }
        XCTAssertFalse(report[try at("Alice Fixture")].bold)
        XCTAssertEqual(report[try at("Pia Fixture")].numbers, [3])
        // The warnings have a sheet of their own, the approved clash in its own list.
        let warnings = try drawn(entries, sheet: 2).map(\.first)
        XCTAssertEqual(warnings.filter { ["Warnings Summary", "Open", "Approved clashes", "Medium"].contains($0) }, ["Warnings Summary", "Open", "Approved clashes", "Medium"])
        // Text is never a formula, and no part of the file is missing.
        let sheet = try XCTUnwrap(entries["xl/worksheets/sheet1.xml"].flatMap { String(data: $0, encoding: .utf8) })
        XCTAssertTrue(sheet.contains(">&#39;=Bob</t>"))
        XCTAssertFalse(sheet.contains("<f>"))
        XCTAssertEqual(entries.keys.sorted(), [
            "[Content_Types].xml", "_rels/.rels", "xl/_rels/workbook.xml.rels", "xl/styles.xml", "xl/workbook.xml", "xl/worksheets/sheet1.xml", "xl/worksheets/sheet2.xml",
        ])
    }

    /// A figure the rulebook did not give is never written as a wrong one.
    func testACellThatIsNoTextAndNoNumberStopsTheFile() {
        let sheet: [String: Any] = ["name": "S", "widths": [10], "rows": [["style": "row", "cells": [["value": NSNull(), "format": "hours"] as [String: Any]]] as [String: Any]]]
        XCTAssertNil(WeeklyReportWorkbookXML.sheets([sheet]))
        XCTAssertNil(WeeklyReportWorkbookXML.sheets([]))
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
            organizationName: "TEST-Org", periodStart: start, periodEnd: end, invoicingPeriodLabel: nil, logoImage: nil, sections: [],
            figures: WeeklyReportView.workbookFigures(WeeklyReportView.exportSections(rows).figures)
        )
        let urls = try WeeklyReportExportBuilder.makeExports(context: context)
        XCTAssertEqual([urls.xlsx.lastPathComponent, urls.pdf.lastPathComponent], ["WeeklyReport-20261116.xlsx", "WeeklyReport-20261116.pdf"])
        let entries = try WeeklyReportExportBuilder.workbookEntries(context: context)
        let sheet = try XCTUnwrap(entries["xl/worksheets/sheet1.xml"].flatMap { String(data: $0, encoding: .utf8) })
        XCTAssertTrue(sheet.contains("16 – 22 November 2026"))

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
