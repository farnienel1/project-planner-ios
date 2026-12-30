import PDFKit
import XCTest
@testable import Project_Planner

/// Owner list of 26 Dec, point 149: the timesheet PDF and the Weekly report PDF have the website's blocks, order and words
/// (`timesheetDocument`, `timesheetDocumentLines`, `weeklyReportSections`). The figures are the ones given. Expected words
/// were checked in node against the packed script.
@MainActor
final class PDFLayout149Tests: XCTestCase {
    /// Wed 16 September 2026, 12:00 in London.
    private let day = Date(timeIntervalSince1970: 1_789_556_400)

    override func setUp() {
        super.setUp()
        OrganizationRulebookContext.update(from: Organization(firestoreDocumentId: "TEST-ORG-149", name: "TEST-Org"))
    }

    override func tearDown() {
        OrganizationRulebookContext.update(from: nil)
        super.tearDown()
    }

    /// How far down its page the first `text` is printed.
    private func top(_ text: String, in document: PDFDocument) throws -> CGFloat {
        let found = try XCTUnwrap(document.findString(text, withOptions: []).first, "\(text) is printed")
        let page = try XCTUnwrap(found.pages.first)
        return page.bounds(for: .mediaBox).height - found.bounds(for: page).midY
    }

    // MARK: Timesheet

    private func timesheetContext(_ rows: [InvoiceLineItem]? = nil) -> InvoicePDFBuilder.Context {
        var worded = InvoiceLineItem(
            lineId: "op-A-normal", date: day, jobNumber: "J-1", projectName: "TEST-Site", details: "07:30–16:00", paidHours: 8,
            payrollBasis: .dayRate, dayRate: 225, hourlyRate: nil, amount: 225
        )
        worded.documentDetails = "07:30–16:00 · 1.00 day × £225.00/day = £225.00"
        return InvoicePDFBuilder.Context(
            organizationName: "TEST-Org", userName: "Kit Test", vatNumber: "GB1", utrNumber: nil,
            generatedAt: Date(timeIntervalSince1970: 1_790_755_500), periodTitle: "Current", periodDateRange: "16 – 30 September 2026",
            lineItems: rows ?? [worded], totalAmount: 225, rateChangeNotes: ["First note.", "Last note."], invoiceNumber: "TS-1"
        )
    }

    func testTheTimesheetHasTheWebsitesBlocksAndWords() throws {
        let document = try XCTUnwrap(InvoicePDFBuilder.makeDocument(for: timesheetContext()))
        XCTAssertEqual(document.title, "Timesheet")
        XCTAssertEqual(document.metaRows.map { pair in pair.map { $0.map { "\($0.label): \($0.value)" } ?? "" } }, [
            ["Company: TEST-Org", "Name: Kit Test"],
            ["Generated: 30 Sept 2026, 09:05", "TIMESHEET PERIOD: 16 – 30 September 2026"],
            ["Timesheet no.: TS-1", ""],
            ["VAT number: GB1", ""],
        ])
        XCTAssertEqual(document.columns, ["Date / Project", "Details", "Amount"])
        XCTAssertEqual(document.rows, [TimesheetDocument.Row(
            date: "Wed 16 Sept", jobNumber: "J-1", name: "TEST-Site",
            details: "07:30–16:00 · 1.00 day × £225.00/day = £225.00", amountText: "£225.00"
        )])
        XCTAssertEqual([document.totalLabel, document.totalText], ["Total timesheet amount", "£225.00"])
        XCTAssertEqual(document.notes, ["First note.", "Last note."])
    }

    func testTheTimesheetPrintsItsBlocksInOrder() throws {
        let url = try XCTUnwrap(InvoicePDFBuilder.makePDF(context: timesheetContext()))
        let document = try XCTUnwrap(PDFDocument(url: url))
        XCTAssertEqual(document.pageCount, 1)
        let places = try [
            "COMPANY", "GENERATED", "TIMESHEET NO.", "VAT NUMBER", "Date / Project", "Wed 16 Sept", "Total timesheet amount",
            "Notes", "First note.", "Last note.",
        ].map { try top($0, in: document) }
        XCTAssertEqual(places, places.sorted())
    }

    private func liveLine(_ id: String, details: String = "07:30–16:00", dayRate: Double = 0, hourlyRate: Double? = nil, amount: Double) -> TimesheetPayrollLineItem {
        var line = TimesheetPayrollLineItem(
            id: id, date: day, jobNumber: "J-1", projectName: "TEST-Site", details: details, paidHours: 8,
            payrollBasis: hourlyRate == nil ? .dayRate : .hourly, dayRate: dayRate, hourlyRate: hourlyRate, amount: amount,
            isPayeDay: false, isOvertimeLine: false
        )
        line.standardDayHours = 8
        return line
    }

    /// The rows as the export prints them, checked to be the same rows with the same amounts as before their words.
    private func printedRows(_ lines: [TimesheetPayrollLineItem], draft: TimesheetDraft = TimesheetDraft()) throws -> [InvoiceLineItem] {
        let user = LogicFixtures.selfEmployedUser(id: "TEST-user-149", email: "test-149@example.com", dayRate: 225)
        let summary = TimesheetPayrollSummary(totalHours: 8, overtimeHours: 0, shiftCount: 1, baseAmount: 0, overtimeAmount: 0, lineItems: lines)
        let start = try XCTUnwrap(OrganizationRulebookContext.date(fromDayKey: "2026-09-16"))
        let end = try XCTUnwrap(OrganizationRulebookContext.date(fromDayKey: "2026-09-30"))
        let rows = TimesheetInvoiceRows.rows(for: user, summary: summary, draft: draft, extrasMode: .decided, period: start...end)
        let worded = TimesheetInvoiceRows.withDocumentDetails(rows, for: user, summary: summary, draft: draft, extrasMode: .decided, period: start...end)
        XCTAssertEqual(worded.map(\.lineId), rows.map(\.lineId))
        XCTAssertEqual(worded.map(\.amount), rows.map(\.amount))
        return worded
    }

    /// Each row's PDF words by its id; "own words" when the iPhone words the row itself.
    private func words(_ lines: [TimesheetPayrollLineItem], draft: TimesheetDraft = TimesheetDraft()) throws -> [String: String] {
        let rows = try printedRows(lines, draft: draft)
        return Dictionary(rows.map { ($0.lineId, $0.documentDetails ?? "own words") }, uniquingKeysWith: { first, _ in first })
    }

    /// Review of 149: no signed copy, but an old stored "edited" review of the line. The live hours and rate do not make the
    /// edited amount, so the row never prints them as a sum ("1.00 day × £225.00/day = £200.00").
    func testAnEditedAmountIsNeverPrintedAsAFalseSum() throws {
        var draft = TimesheetDraft()
        draft.payrollLineReviews = ["op-A-normal": TimesheetPayrollLineReview(decision: .edited, revisedAmount: 200)]
        let rows = try printedRows([liveLine("op-A-normal", dayRate: 225, amount: 225)], draft: draft)
        XCTAssertEqual(rows.map(\.amount), [200], "the edited amount is still what the row pays")
        XCTAssertEqual(rows.map(\.documentDetails), [nil])
        let document = try XCTUnwrap(InvoicePDFBuilder.makeDocument(for: timesheetContext(rows)))
        let row = try XCTUnwrap(document.rows.first)
        XCTAssertEqual(row.amountText, "£200.00")
        XCTAssertTrue(row.details.contains("07:30–16:00"), row.details)
        XCTAssertFalse(row.details.contains("="), row.details)

        // An edit to the same amount to the penny is still that sum.
        draft.payrollLineReviews = ["op-A-normal": TimesheetPayrollLineReview(decision: .edited, revisedAmount: 225)]
        XCTAssertEqual(try words([liveLine("op-A-normal", dayRate: 225, amount: 225)], draft: draft)["op-A-normal"], "07:30–16:00 · 1.00 day × £225.00/day = £225.00")
    }

    /// Each overtime row has two rates: the one it pays (the day rate at the multiplier) and the person's own day rate. The
    /// words use the person's own, at the row's multiplier.
    func testOvertimeRowsPrintTheirOwnRates() throws {
        func overtime(_ id: String, _ details: String, hours: Double, multiplier: Double, amount: Double) -> TimesheetPayrollLineItem {
            var line = TimesheetPayrollLineItem(
                id: id, date: day, jobNumber: "J-1", projectName: "TEST-Site", details: details, paidHours: hours,
                payrollBasis: .dayRate, dayRate: 225 * multiplier, hourlyRate: nil, amount: amount, isPayeDay: false, isOvertimeLine: true
            )
            line.otMultiplier = multiplier
            line.otBaseDayRate = 225
            line.standardDayHours = 8
            return line
        }
        let out = try words([
            overtime("op-D-ot", "16:00–19:00 · OT 3h × 1.5 = 4.5h", hours: 3, multiplier: 1.5, amount: 126.56),
            overtime("op-E-ot", "17:00–23:30 · OT 6.5h × 2 − 0.5h break = 12.5h", hours: 6.25, multiplier: 2, amount: 351.56),
        ])
        XCTAssertEqual(out["op-D-ot"], "16:00–19:00 · 3h × 1.5 = 4.5h · 4.5h × £28.13/h (rounded) = £126.56 (£225.00/day ÷ 8h)")
        XCTAssertEqual(out["op-E-ot"], "17:00–23:30 · 6.5h × 2 − 0.5h break = 12.5h · 12.5h × £28.13/h (rounded) = £351.56 (£225.00/day ÷ 8h)")
    }

    /// The finished PDF's pages as text.
    private func pages(_ document: PDFDocument) -> [String] {
        (0..<document.pageCount).map { document.page(at: $0)?.string ?? "" }
    }

    func testSixtyTimesheetRowsAllPrintBeforeTheTotal() throws {
        let rows = (1...60).map { index in
            var row = timesheetContext().lineItems[0]
            row.documentDetails = "Row \(index)."
            return row
        }
        let url = try XCTUnwrap(InvoicePDFBuilder.makePDF(context: timesheetContext(rows)))
        let texts = pages(try XCTUnwrap(PDFDocument(url: url)))
        XCTAssertGreaterThan(texts.count, 3)
        for index in 1...60 { XCTAssertEqual(texts.filter { $0.contains("Row \(index).") }.count, 1, "row \(index) prints once") }
        XCTAssertTrue(try XCTUnwrap(texts.last).contains("Total timesheet amount"))
        XCTAssertFalse(texts.joined().contains("(cont.)"), "a row that fits a page is never split")
    }

    /// A row taller than a page carries on over it, with its date and job number again. As on the website it starts on a
    /// page of its own, under its date and job number and with no "(cont.)" yet.
    func testATimesheetRowTallerThanAPageCarriesOn() throws {
        var row = timesheetContext().lineItems[0]
        row.documentDetails = (1...1500).map { "word\($0)." }.joined(separator: " ")
        let url = try XCTUnwrap(InvoicePDFBuilder.makePDF(context: timesheetContext([row])))
        let texts = pages(try XCTUnwrap(PDFDocument(url: url)))
        let printed = texts.filter { $0.contains("word") }
        XCTAssertGreaterThan(printed.count, 1)
        for (index, text) in printed.enumerated() {
            XCTAssertTrue(text.contains("Wed 16 Sept") && text.contains("J-1"), "page \(index + 1) of the row")
            XCTAssertEqual(text.contains("(cont.)"), index > 0, "page \(index + 1) of the row")
        }
        let all = texts.joined(separator: " ")
        for index in 1...1500 { XCTAssertTrue(all.contains("word\(index)."), "word \(index) is printed") }
    }

    func testARowPrintsItsWholeSum() throws {
        let out = try words([
            liveLine("op-A-normal", dayRate: 225, amount: 225), liveLine("op-B-normal", hourlyRate: 20, amount: 160), liveLine("op-C-normal", amount: 0),
        ])
        XCTAssertEqual(out["op-A-normal"], "07:30–16:00 · 1.00 day × £225.00/day = £225.00")
        XCTAssertEqual(out["op-B-normal"], "07:30–16:00 · 8.00 hours × £20.00/hr = £160.00")
        XCTAssertEqual(out["op-C-normal"], "own words", "no rate: the iPhone's own words (\"rate not set\")")
    }

    /// A signed line reads as it was signed, whatever has happened to its booking since.
    func testASignedRowNeverReadsFromAChangedBooking() throws {
        func signed(_ payBasis: String?) -> TimesheetDraft {
            var draft = TimesheetDraft()
            draft.managerSignedAt = day
            draft.weeklyReportOverride = TimesheetWeeklyReportOverride(
                approvedAt: day, approvedByUserId: "TEST-manager", approvedByName: "TEST-Manager", selfSigned: false,
                lines: [TimesheetWeeklyReportLabourLine(
                    id: "op-A-normal", date: day, jobNumber: "J-1", projectName: "TEST-Site", locationKind: "project", details: "07:30–16:00",
                    paidHours: 8, days: 1, amount: 225, isOvertime: false, decision: .approved, bookingId: nil, payBasis: payBasis,
                    bookingFingerprint: nil, isPayeDay: false, isLeave: false
                )],
                priceWork: [], expenses: []
            )
            return draft
        }
        let changed = [liveLine("op-A-normal", details: "09:00–17:30", dayRate: 300, amount: 300)]
        XCTAssertEqual(try words(changed, draft: signed("day"))["op-A-normal"], "07:30–16:00 · 1.00 day × £225.00/day = £225.00")
        XCTAssertEqual(try words(changed, draft: signed(nil))["op-A-normal"], "own words")
    }

    func testTheNotesReadAsOnTheWebsite() {
        XCTAssertEqual(
            CanonicalBusinessEngine.timesheetSignatureNotes(
                operative: (name: "Ada Booked", at: Date(timeIntervalSince1970: 1_790_845_200)), manager: (name: nil, at: nil)
            ),
            ["Operative signed by Ada Booked on 1 Oct 2026, 10:00."]
        )
        XCTAssertEqual(CanonicalBusinessEngine.timesheetRateChangeNotes([
            "history": [
                ["id": "h1", "userId": "u1", "dayRate": 250, "payBasis": "day", "effectiveAtMs": 1_790_074_800_000],
                ["id": "h2", "userId": "u1", "dayRate": NSNull(), "payBasis": NSNull(), "effectiveAtMs": 1_790_247_600_000],
            ] as [[String: Any]],
            "person": ["id": "u1", "email": "a@example.com"], "operatives": [[String: Any]](),
            "startDayKey": "2026-09-16", "endDayKey": "2026-09-30", "timeZone": "Europe/London", "currency": "GBP",
        ]), ["Rate cleared from Thu 24 Sept.", "Rate updated to £250.00/day from Tue 22 Sept."])
    }

    // MARK: Weekly report

    /// The report's real sections and figures (`WeeklyReportView.exportSections`) for rows as the stores give them.
    private func export(_ change: (inout WeeklyReportView.ExportRows) -> Void = { _ in }) -> (sections: [WeeklyReportExportBuilder.Section], figures: [String: Any]) {
        var rows = WeeklyReportView.ExportRows(pay: PaySummarySpacingTests.sample)
        rows.projects = [WeeklyReportView.ProjectBreakdownGroup(
            projectName: "TEST-Site", lines: [["TEST-Site", "J-1", "Kit Test", "Fixer", "Operative", "8.5h", "1.06"]], hours: 8.5, days: 1.06
        )]
        rows.schedule = [["Al Test", "Manager", "Office", "09:00–17:00", "8h", "1.00"]]
        rows.scheduleHours = 8
        rows.scheduleDays = 1
        rows.priceWork = [WeeklyReportView.ExportMoneyRow(cells: ["Kit Test", "Wall", "J-1", "16 Nov 2026", ""], amount: 50)]
        change(&rows)
        return WeeklyReportView.exportSections(rows)
    }

    /// Rows in every table: every section matches. When a key or a cell of `exportSections` slips, its section falls back
    /// to the iPhone's version and is named here.
    func testEverySectionOfTheReportMatchesTheRulebooks() {
        let full = export { rows in
            rows.warnings = [["Open", "High", "Unbooked", "16 Nov 2026", "Not booked", "Kit Test has no booking", "Max Test"]]
            rows.unreadNotice = "TEST-Notice"
            rows.projects.append(WeeklyReportView.ProjectBreakdownGroup(
                projectName: "TEST-Mill", lines: [
                    ["TEST-Mill", "J-2", "Kit Test", "", "Operative", "3.25h", "0.41"], ["TEST-Mill", "J-2", "Al Test", "", "Manager", "8h", "1.00"],
                ], hours: 11.25, days: 1.41
            ))
            rows.subContractors = [["TEST-Site", "—", "TEST-Firm", "—", "—", "Full Day", "1.00"]]
            rows.subContractorDays = 1
            rows.leave = [["Kit Test", "Operative", "0.50", "Holiday"]]
            rows.leaveDays = 0.5
            rows.payeOvertime = [["Kit Test", "J-1", "TEST-Site", "2h at ×1.5 = 3h"]]
            rows.payeOvertimeHours = 3
            rows.expenses = [WeeklyReportView.ExportMoneyRow(cells: ["Kit Test", "Fuel", "J-1", "17 Nov 2026", "Van"], amount: 12.5)]
        }
        for (name, output) in [("rows in every table", full), ("few rows", export()), ("no project", export { $0.projects = [] })] {
            let match = WeeklyReportExportBuilder.matchedSections(own: output.sections, figures: output.figures)
            XCTAssertEqual(match.fallbacks, [], name)
            XCTAssertEqual(match.sections?.count, output.sections.count, name)
        }
        let sections = WeeklyReportExportBuilder.pdfSections(own: full.sections, figures: full.figures) ?? []
        XCTAssertFalse(sections.contains { $0.rows.isEmpty })
        XCTAssertEqual(sections.first?.note, "TEST-Notice")
    }

    func testTheWeeklyReportHasTheWebsitesSections() throws {
        let output = export()
        let sections = try XCTUnwrap(WeeklyReportExportBuilder.pdfSections(own: output.sections, figures: output.figures))
        XCTAssertEqual(sections.map(\.title), [
            "Warnings Summary", "Project Breakdown — TEST-Site", "All Project Work", "Sub Contractors", "Annual Leave",
            "Manager / Admin Additional Schedule", "PAYE overtime", "Price Work", "Expenses", "Pay Summary",
        ])
        XCTAssertEqual(sections.filter(\.rows.isEmpty).map(\.emptyText), [
            "No warnings in period", "No sub contractor bookings in this period", "No annual leave in this period",
            "No PAYE overtime in this period", "No expenses in this period",
        ])
        XCTAssertTrue(sections.allSatisfy { $0.totalRow == nil }, "a total is one of the rows, as on the website")
        XCTAssertEqual(sections[1].rows.last, ["", "", "", "", "Project Total", "8.5h", "1.06"])
        XCTAssertEqual(sections[5].rows.last, ["", "", "", "Total", "8h", "1.00"], "the iPhone's hours total stays")
        XCTAssertEqual(sections[6].headers, ["Person", "Job Number", "Job", "Overtime (hours × rate)"])
        let pay = sections[9]
        XCTAssertEqual(pay.totalRows, [2, 6, 9, 12])
        XCTAssertEqual([pay.goodRows, pay.warnRows, pay.spanRows], [[3], [10], [3, 10]])
        XCTAssertEqual(pay.rows[2].first, "Alice Fixture total")
        XCTAssertEqual(pay.rows.last, ["", "", "", "", "", "", "Grand Total", OrgMoney.format(830)])
        XCTAssertEqual(pay.weights.count, pay.headers.count)
    }

    /// Words only: a section whose figures are not the report's own is printed as the report has it.
    func testAFigureThatDiffersIsNeverPrinted() throws {
        var (own, other) = export()
        other["managerScheduleTotal"] = 2
        let match = WeeklyReportExportBuilder.matchedSections(own: own, figures: other)
        XCTAssertEqual(match.fallbacks, ["managerSchedule"], "the log names the section, never a person, a job or a figure")
        let sections = try XCTUnwrap(match.sections)
        XCTAssertEqual(sections[5].title, own[5].title)
        XCTAssertEqual(sections[5].totalRow, own[5].totalRow)
        XCTAssertEqual(sections[6].title, "PAYE overtime")

        own.removeLast()
        let none = WeeklyReportExportBuilder.matchedSections(own: own, figures: other)
        XCTAssertNil(none.sections)
        XCTAssertEqual(none.fallbacks, ["report"])
    }

    private func weeklyPages(_ section: WeeklyReportExportBuilder.Section) throws -> [String] {
        let context = WeeklyReportExportBuilder.Context(
            organizationName: "TEST-Org", periodStart: day, periodEnd: day, invoicingPeriodLabel: nil, logoImage: nil, sections: [section], figures: [:]
        )
        return pages(try XCTUnwrap(WeeklyReportExportBuilder.makePDF(context: context).flatMap { PDFDocument(data: $0) }))
    }

    func testSixtyWeeklyRowsAllPrintUnderTheirColumnNames() throws {
        let texts = try weeklyPages(WeeklyReportExportBuilder.Section(
            title: "TEST-Rows", headers: ["TEST-Name", "TEST-Text"], rows: (1...60).map { ["Kit Test", "Row \($0)."] }, totalRow: ["", "All rows"]
        ))
        XCTAssertGreaterThan(texts.count, 1)
        for index in 1...60 { XCTAssertEqual(texts.filter { $0.contains("Row \(index).") }.count, 1, "row \(index) prints once") }
        XCTAssertTrue(texts.allSatisfy { $0.contains("TEST-Name") }, "the column names are on every page")
        XCTAssertTrue(try XCTUnwrap(texts.last).contains("All rows"))
        XCTAssertFalse(texts.joined().contains("(cont.)"))
    }

    /// Review of 149: a row taller than a page lost its end.
    func testAWeeklyRowTallerThanAPageCarriesOn() throws {
        let long = (1...1500).map { "word\($0)." }.joined(separator: " ")
        let texts = try weeklyPages(WeeklyReportExportBuilder.Section(
            title: "TEST-Rows", headers: ["TEST-Name", "TEST-Text", "", "", ""], rows: [["Kit Test", long, "", "", ""], ["Al Test", "After it", "", "", ""]], totalRow: nil
        ))
        XCTAssertGreaterThan(texts.count, 2)
        XCTAssertFalse(texts[0].contains("(cont.)"))
        for text in texts.dropFirst() { XCTAssertTrue(text.contains("(cont.)") && text.contains("Kit Test")) }
        let all = texts.joined(separator: " ")
        for index in 1...1500 { XCTAssertTrue(all.contains("word\(index)."), "word \(index) is printed") }
        XCTAssertTrue(try XCTUnwrap(texts.last).contains("After it"))
    }

    func testTheWeeklyReportPrintsItsBlocksInOrder() throws {
        let start = try XCTUnwrap(OrganizationRulebookContext.date(fromDayKey: "2026-11-16"))
        let end = try XCTUnwrap(OrganizationRulebookContext.date(fromDayKey: "2026-11-22"))
        let output = export()
        var context = WeeklyReportExportBuilder.Context(
            organizationName: "TEST-Org", periodStart: start, periodEnd: end, invoicingPeriodLabel: "16 Nov – 30 Nov", logoImage: nil, sections: output.sections,
            figures: output.figures
        )
        context.pdfSections = WeeklyReportExportBuilder.pdfSections(own: output.sections, figures: output.figures)
        context.pdfInvoicingPeriod = "16 – 30 November 2026"
        context.generatedAt = Date(timeIntervalSince1970: 1_794_819_900)
        let document = try XCTUnwrap(WeeklyReportExportBuilder.makePDF(context: context).flatMap { PDFDocument(data: $0) })
        let page = try XCTUnwrap(document.page(at: 0)).bounds(for: .mediaBox)
        XCTAssertGreaterThan(page.width, page.height, "landscape, as on the website")
        let places = try [
            "PROJECT PLANNER", "TEST-Org", "WEEKLY REPORT", "Period: 16 – 22 November 2026", "Generated 16 Nov 2026 at 09:05",
            "Warnings Summary", "Project Breakdown — TEST-Site", "Project Total",
        ].map { try top($0, in: document) }
        XCTAssertEqual(places, places.sorted())
        let text = document.string ?? ""
        for words in ["Invoicing period: 16 – 30 November 2026", "No expenses in this period", "Price Work Total", "Grand Total"] {
            XCTAssertTrue(text.contains(words), words)
        }
        XCTAssertFalse(text.contains("Expenses Total"), "an empty section says so instead of a zero total")
    }
}
