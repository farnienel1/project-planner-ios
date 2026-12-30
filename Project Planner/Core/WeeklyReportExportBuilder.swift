//
//  WeeklyReportExportBuilder.swift
//  Project Planner
//
//  Generates styled Weekly Report .xlsx and .pdf exports.
//

import UIKit

enum WeeklyReportExportBuilder {
    struct Section {
        let title: String
        let headers: [String]
        let rows: [[String]]
        let totalRow: [String]?
        /// A line under the section (RULEBOOK 1.32.0: `PAY_HIDDEN_NOTE` under the Pay Summary when some people's pay is
        /// hidden). Shown as given.
        var note: String? = nil
        /// RULEBOOK 1.51.0 §7: rows drawn in amber (a Pay Summary check line whose invoice does not match, `tone: warn`).
        var warnRows: Set<Int> = []
        /// Rows whose one text runs across the table (a Pay Summary check line).
        var spanRows: Set<Int> = []
        /// Rows drawn bold, like `totalRow` (web tone `'total'`): each Pay Summary "<name> total". Owner request
        /// 8 Dec 2026 (checklist 1.214), layout only.
        var totalRows: Set<Int> = []
        /// Rows drawn in green (a Pay Summary check line that agrees, web tone `'good'`). PDF only.
        var goodRows: Set<Int> = []
        /// Relative column widths of the PDF (`weeklyReportSections` `weights`); empty: equal columns.
        var weights: [Double] = []
        /// What the PDF says in place of the rows when there are none.
        var emptyText = "—"
    }

    struct Context {
        let organizationName: String
        let periodStart: Date
        let periodEnd: Date
        let invoicingPeriodLabel: String?
        let logoImage: UIImage?
        let sections: [Section]
        /// The same report as figures (`WeeklyReportView.workbookFigures`), for the Excel file.
        let figures: [String: Any]
        /// Owner 26 Dec, point 149: the same sections in the website's words, for the PDF (`pdfSections`). Nil: `sections`.
        var pdfSections: [Section]? = nil
        /// The invoicing period in the website's words, for the PDF. Nil: `invoicingPeriodLabel`.
        var pdfInvoicingPeriod: String? = nil
        var generatedAt = Date()
    }

    struct ExportURLs {
        let xlsx: URL
        let pdf: URL
    }

    static func makeExports(context: Context) throws -> ExportURLs {
        // RULEBOOK 1.143.0 §7 (owner 20 Dec, row 17 c): "WeeklyReport-20261116.pdf", the report's first day.
        let firstDay = OrganizationRulebookContext.dayKey(context.periodStart)
        guard let xlsxName = CanonicalBusinessEngine.weeklyReportFileName(periodStartDayKey: firstDay, fileExtension: "xlsx"),
              let pdfName = CanonicalBusinessEngine.weeklyReportFileName(periodStartDayKey: firstDay, fileExtension: "pdf") else {
            throw CanonicalWriteUnavailableError(function: "weeklyReportFileName")
        }
        let base = FileManager.default.temporaryDirectory
        let xlsxURL = base.appendingPathComponent(xlsxName)
        let pdfURL = base.appendingPathComponent(pdfName)
        try writeXLSX(context: context, to: xlsxURL)
        guard let pdf = makePDF(context: context) else {
            throw NSError(domain: "WeeklyReportExportBuilder", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Failed to generate PDF",
            ])
        }
        try pdf.write(to: pdfURL, options: .atomic)
        return ExportURLs(xlsx: xlsxURL, pdf: pdfURL)
    }

    // MARK: - XLSX

    private static func writeXLSX(context: Context, to url: URL) throws {
        try SimpleZipWriter.writeArchive(entries: try workbookEntries(context: context), to: url)
    }

    /// The .xlsx parts (RULEBOOK 1.205.0 §7, owner 30 Dec): the sheets of `weeklyReportWorkbookSheets`, the same file as the
    /// website's. Throws when the rulebook did not answer, so half a report is never shared.
    static func workbookEntries(context: Context) throws -> [String: Data] {
        var figures = context.figures
        figures["organizationName"] = context.organizationName
        figures["invoicingPeriodLabel"] = context.pdfInvoicingPeriod ?? context.invoicingPeriodLabel ?? ""
        guard let answer = CanonicalBusinessEngine.weeklyReportWorkbookSheets(
            figures: figures,
            periodText: CanonicalBusinessEngine.paymentRunPeriodText(start: context.periodStart, end: context.periodEnd) ?? formatPeriod(context.periodStart, context.periodEnd),
            generatedText: CanonicalBusinessEngine.weeklyReportGeneratedLabel(context.generatedAt) ?? ""
        ), let sheets = WeeklyReportWorkbookXML.sheets(answer),
        let moneyFormat = CanonicalBusinessEngine.weeklyReportWorkbookMoneyFormat(OrganizationRulebookContext.currencyCode) else {
            throw CanonicalWriteUnavailableError(function: "weeklyReportWorkbookSheets")
        }
        return WeeklyReportWorkbookXML.entries(sheets, moneyFormat: moneyFormat)
    }

    // MARK: - PDF (owner 26 Dec, point 149: the website's layout, `lib/weekly-report/weeklyReportPdf.ts`)

    /// RULEBOOK 1.143.0 §7 `weeklyReportSections(figures)`: the report's own sections (`own`) with the website's titles,
    /// columns, column widths, total rows and empty words. Words and places only: a section whose figures, names or rows are
    /// not exactly the report's own is printed as the report has it. Nil: the whole report is.
    static func pdfSections(own: [Section], figures: [String: Any]) -> [Section]? {
        let match = matchedSections(own: own, figures: figures)
        if !match.fallbacks.isEmpty {
            // Which sections only: no name and no figure is ever logged.
            print("⚠️ [WeeklyReportPDF] Printed in the iPhone's own version: \(match.fallbacks.joined(separator: ", "))")
        }
        return match.sections
    }

    /// `pdfSections`, with the `weeklyReportSections` keys of the sections that did not match ("report": none was compared).
    static func matchedSections(own: [Section], figures: [String: Any]) -> (sections: [Section]?, fallbacks: [String]) {
        // "Approved clashes" has no section of its own on the iPhone: its approved clashes are rows of Warnings Summary.
        guard let answer = CanonicalBusinessEngine.weeklyReportSections(figures) else { return (nil, ["report"]) }
        let shown = answer.filter { ($0["key"] as? String) != "approvedClashes" }
        guard shown.count == own.count else { return (nil, ["report"]) }
        var fallbacks: [String] = []
        // An empty cell is "—" in some of the website's columns.
        func words(_ rows: [[String]]) -> [String] { rows.flatMap { $0 }.filter { !$0.isEmpty && $0 != "—" }.map { $0.lowercased() }.sorted() }
        let sections = zip(own, shown).map { mine, row -> Section in
            func ownVersion() -> Section {
                fallbacks.append(row["key"] as? String ?? "unknown")
                return mine
            }
            guard let title = row["title"] as? String, let columns = row["columns"] as? [String], columns.count == mine.headers.count,
                  var rows = row["rows"] as? [[String]] else { return ownVersion() }
            // A total the iPhone prints and the website does not (the hours of the additional schedule) keeps its place.
            if let total = mine.totalRow, let last = rows.indices.last, rows[last].count == total.count {
                for index in total.indices where rows[last][index].isEmpty && !words([rows[last]]).contains(total[index].lowercased()) {
                    rows[last][index] = total[index]
                }
            }
            let empty = row["empty"] as? String ?? mine.emptyText
            guard rows.isEmpty ? mine.rows.allSatisfy({ $0.contains(empty) }) : words(rows) == words(mine.rows + [mine.totalRow ?? []]) else { return ownVersion() }
            let tones = row["tones"] as? [Any] ?? []
            func toned(_ tone: String) -> Set<Int> { Set(tones.indices.filter { (tones[$0] as? String) == tone && rows.indices.contains($0) }) }
            var section = Section(title: title, headers: columns, rows: rows, totalRow: nil, note: row["note"] as? String ?? mine.note)
            section.totalRows = toned("total")
            section.warnRows = toned("warn")
            section.goodRows = toned("good")
            section.spanRows = mine.spanRows
            section.weights = row["weights"] as? [Double] ?? []
            section.emptyText = empty
            return section
        }
        return (sections, fallbacks)
    }

    private static let page = CGRect(x: 0, y: 0, width: 842, height: 595)
    private static let margin: CGFloat = 28
    private static let rowStep: CGFloat = 14
    private static let navy = UIColor(red: 0.059, green: 0.153, blue: 0.267, alpha: 1)
    private static let ink = UIColor(red: 0.08, green: 0.11, blue: 0.16, alpha: 1)

    static func makePDF(context: Context) -> Data? {
        UIGraphicsPDFRenderer(bounds: page).pdfData { pdf in
            pdf.beginPage()
            var y = drawPDFHeader(context: context)
            for section in context.pdfSections ?? context.sections {
                y = drawSection(section, pdf: pdf, startY: y)
            }
        }
    }

    /// The navy band (company, "WEEKLY REPORT", the periods), then when the report was made. Returns where the sections start.
    private static func drawPDFHeader(context: Context) -> CGFloat {
        fill(navy, CGRect(x: 0, y: 0, width: page.width, height: 78))
        // RULEBOOK 1.112.0 §29.1: the logo on a white tile at the right, so a dark or transparent one shows on the band. The
        // company name is at the left, as on the website, so it is not written beside the logo a second time.
        var nameWidth = page.width - margin * 2
        if let logo = context.logoImage {
            func row(_ y: CGFloat) -> DocumentBrandRow? {
                DocumentBrandRow.layout(y: y, right: page.width - margin, maxWidth: 160, name: "", logo: logo, logoPadding: 4)
            }
            let height = row(0)?.height ?? 0
            if let brand = row((78 - height) / 2) {
                brand.draw(logo: logo, nameColor: .white, tileColor: .white)
                nameWidth -= brand.width + 16
            }
        }
        let name = context.organizationName.isEmpty ? "Weekly report" : context.organizationName
        PDFFittedText.draw("PROJECT PLANNER", x: margin, baseline: 22, font: PDFFittedText.helvetica(8, bold: true), color: UIColor(red: 0.58, green: 0.77, blue: 0.99, alpha: 1))
        PDFFittedText.draw(name, x: margin, baseline: 40, font: PDFFittedText.font(name, startingAt: PDFFittedText.helvetica(16, bold: true), width: nameWidth), color: .white)
        PDFFittedText.draw("WEEKLY REPORT", x: margin, baseline: 56, font: PDFFittedText.helvetica(9, bold: true), color: UIColor(red: 0.75, green: 0.86, blue: 0.99, alpha: 1))
        var periods = "Period: \(CanonicalBusinessEngine.paymentRunPeriodText(start: context.periodStart, end: context.periodEnd) ?? formatPeriod(context.periodStart, context.periodEnd))"
        if let invoicing = context.pdfInvoicingPeriod ?? context.invoicingPeriodLabel, !invoicing.isEmpty {
            periods += "    Invoicing period: \(invoicing)"
        }
        PDFFittedText.draw(periods, x: margin, baseline: 70, font: PDFFittedText.helvetica(8), color: .white)
        if let generated = CanonicalBusinessEngine.weeklyReportGeneratedLabel(context.generatedAt) {
            PDFFittedText.draw("Generated \(generated)", x: margin, baseline: 96, font: PDFFittedText.helvetica(8), color: ink)
        }
        return 104
    }

    private static func fill(_ color: UIColor, _ rect: CGRect) {
        color.setFill()
        UIRectFill(rect)
    }

    /// The PDF font of a table row: bold for a total row (`Section.totalRows`), regular otherwise.
    static func rowFont(section: Section, rowIndex: Int) -> UIFont {
        PDFFittedText.helvetica(8, bold: section.totalRows.contains(rowIndex))
    }

    /// `y` is the website's: the next line of text is drawn just under it.
    private static func drawSection(_ section: Section, pdf: UIGraphicsPDFRendererContext, startY: CGFloat) -> CGFloat {
        var y = startY
        // The title, the column names and the first row stay together.
        if y + 22 + 16 + rowStep * 2 > page.height - margin {
            pdf.beginPage()
            y = margin
        }
        y += 22
        fill(UIColor(red: 0.114, green: 0.306, blue: 0.847, alpha: 1), CGRect(x: margin, y: y - 14, width: page.width - margin * 2, height: 18))
        // The sections' own titles start with an emoji (they are the Excel file's); the PDF's do not.
        let title = String(section.title.drop { !$0.isLetter })
        let titleFont = PDFFittedText.font(title, startingAt: PDFFittedText.helvetica(10, bold: true), width: page.width - margin * 2 - 16)
        PDFFittedText.draw(title, x: margin + 8, baseline: y, font: titleFont, color: .white)
        y += 16

        var table = section
        if let total = section.totalRow {
            table = Section(title: section.title, headers: section.headers, rows: section.rows + [total], totalRow: nil)
            table.warnRows = section.warnRows
            table.goodRows = section.goodRows
            table.spanRows = section.spanRows
            table.totalRows = section.totalRows.union([section.rows.count])
            table.weights = section.weights
        } else if section.rows.isEmpty {
            table = Section(title: section.title, headers: section.headers, rows: [[section.emptyText]], totalRow: nil)
            table.spanRows = [0]
            table.weights = section.weights
        }
        y = drawTable(table, pdf: pdf, startY: y)
        if let note = section.note, !note.isEmpty {
            let lines = PDFFittedText.lines(note, font: PDFFittedText.helvetica(8), width: page.width - margin * 2 - 6)
            y = drawTable(Section(title: "", headers: [""], rows: lines.map { [$0] }, totalRow: nil), pdf: pdf, startY: y)
        }
        return y
    }

    /// How many lines of one table row fit between `y` and the foot of the page.
    private static func linesThatFit(from y: CGFloat) -> Int {
        let room = page.height - margin - y - rowStep
        return room < 0 ? 0 : 1 + Int(room / 10)
    }

    private static func drawTable(_ table: Section, pdf: UIGraphicsPDFRendererContext, startY: CGFloat) -> CGFloat {
        var y = startY
        let width = page.width - margin * 2
        let weights = table.weights.count == table.headers.count ? table.weights.map { CGFloat($0) } : table.headers.map { _ in CGFloat(1) }
        let widths = weights.map { width * $0 / max(weights.reduce(0, +), 1) }
        let xs = widths.indices.map { margin + widths[..<$0].reduce(0, +) }

        func drawHeader() {
            fill(navy, CGRect(x: margin, y: y - 4, width: width, height: rowStep))
            for (index, header) in table.headers.enumerated() {
                let font = PDFFittedText.font(header, startingAt: PDFFittedText.helvetica(7, bold: true), width: widths[index] - 6)
                PDFFittedText.draw(header, x: xs[index] + 3, baseline: y + 7, font: font, color: .white)
            }
            y += rowStep
        }

        drawHeader()
        // Stripes count drawn rows only, so a gap between people never flips the pattern.
        var stripe = 0
        for (rowIndex, row) in table.rows.enumerated() {
            // An all-blank row (the Pay Summary gap between people): a 10pt space.
            if row.allSatisfy(\.isEmpty) {
                y += 10
                continue
            }
            stripe += 1
            let total = table.totalRows.contains(rowIndex)
            let warn = table.warnRows.contains(rowIndex)
            let font = warn ? PDFFittedText.helvetica(8, bold: true) : rowFont(section: table, rowIndex: rowIndex)
            // A check line, or a section's empty words, runs across the table from its cell.
            let spans = table.spanRows.contains(rowIndex)
            let cells = row.prefix(widths.count).enumerated().map { index, cell -> [String] in
                cell.isEmpty ? [] : PDFFittedText.lines(cell, font: font, width: spans ? page.width - margin - xs[index] - 6 : widths[index] - 6)
            }
            let color = warn ? UIColor(red: 0.57, green: 0.25, blue: 0.05, alpha: 1)
                : total || table.goodRows.contains(rowIndex) ? UIColor(red: 0.08, green: 0.33, blue: 0.18, alpha: 1) : ink
            // The website cuts a cell that is too long ("..."); here the row grows, so nothing that was printed is lost. A row
            // that fits a page is kept whole; a taller one carries on over the page, as a row of the timesheet does.
            let count = max(cells.map(\.count).max() ?? 1, 1)
            var first = 0
            while first < count {
                if linesThatFit(from: y) < (count > linesThatFit(from: margin + rowStep) ? min(count - first, 3) : count) {
                    pdf.beginPage()
                    y = margin
                    drawHeader()
                }
                let shown = min(count - first, linesThatFit(from: y))
                var part = cells.map { Array($0.dropFirst(first).prefix(shown)) }
                // Whose row it is again, marked "(cont.)".
                if first > 0, part[0].isEmpty { part[0] = Array(cells[0].prefix(3)) + ["(cont.)"] }
                let height = rowStep + 10 * CGFloat(max(part.map(\.count).max() ?? 1, 1) - 1)
                if warn || total || stripe % 2 == 0 {
                    let background = warn ? UIColor(red: 0.996, green: 0.953, blue: 0.78, alpha: 1)
                        : total ? UIColor(red: 0.9, green: 0.97, blue: 0.93, alpha: 1) : UIColor(red: 0.973, green: 0.98, blue: 0.988, alpha: 1)
                    fill(background, CGRect(x: margin, y: y - 4, width: width, height: height))
                }
                for (index, lines) in part.enumerated() {
                    for (line, text) in lines.enumerated() {
                        PDFFittedText.draw(text, x: xs[index] + 3, baseline: y + 7 + 10 * CGFloat(line), font: font, color: color)
                    }
                }
                fill(UIColor(red: 0.86, green: 0.89, blue: 0.93, alpha: 1), CGRect(x: margin, y: y + height - 4.2, width: width, height: 0.4))
                y += height
                first += shown
            }
        }
        return y
    }

    private static func formatPeriod(_ start: Date, _ end: Date) -> String {
        // RULEBOOK 1.143.0 §7 (owner 20 Dec, row 17 d): the company's days, never the phone's time zone.
        let formatter = DateFormatter()
        formatter.timeZone = OrganizationRulebookContext.timeZone
        formatter.dateFormat = "d MMM yyyy"
        return "\(formatter.string(from: start)) – \(formatter.string(from: end))"
    }
}
