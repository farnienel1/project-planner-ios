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
        /// The PDF's rows grow to their tallest cell, so a long list of names is never cut.
        var growsRows = false
    }

    struct Context {
        let organizationName: String
        let periodStart: Date
        let periodEnd: Date
        let invoicingPeriodLabel: String?
        let logoImage: UIImage?
        let sections: [Section]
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
        try SimpleZipWriter.writeArchive(entries: workbookEntries(context: context), to: url)
    }

    /// The .xlsx parts. Every section's total row and each Pay Summary "<name> total" row are bold (cell style 1),
    /// as in the PDF and on web (owner request 8 Dec 2026, checklist 1.214). Layout only: the cells are unchanged.
    static func workbookEntries(context: Context) -> [String: Data] {
        var rows: [[String]] = []
        var boldRows = Set<Int>()
        rows.append(["⬛ PROJECT PLANNER", "", "", "", "WEEKLY REPORT", "", "", ""])
        rows.append(["", "", "", "", "Period:  \(formatPeriod(context.periodStart, context.periodEnd))", "", "", ""])
        if let invoicing = context.invoicingPeriodLabel, !invoicing.isEmpty {
            rows.append(["", "", "", "", "Invoicing period: \(invoicing)", "", "", ""])
        }
        rows.append([""])

        for section in context.sections {
            rows.append([section.title, "", "", "", "", "", "", ""])
            rows.append(section.headers)
            if section.rows.isEmpty {
                rows.append(Array(repeating: "", count: max(section.headers.count, 1)))
            } else {
                for (index, row) in section.rows.enumerated() {
                    if section.totalRows.contains(index) { boldRows.insert(rows.count) }
                    rows.append(row)
                }
            }
            if let totalRow = section.totalRow {
                boldRows.insert(rows.count)
                rows.append(totalRow)
            }
            if let note = section.note, !note.isEmpty {
                rows.append([note])
            }
            rows.append([""])
        }

        let sheetXML = worksheetXML(rows: rows, boldRows: boldRows)
        let workbookXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
          <sheets><sheet name="Weekly Report" sheetId="1" r:id="rId1"/></sheets>
        </workbook>
        """
        let relsXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>
          <Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>
        </Relationships>
        """
        let rootRels = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>
        </Relationships>
        """
        let contentTypes = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
          <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
          <Default Extension="xml" ContentType="application/xml"/>
          <Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>
          <Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>
          <Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>
        </Types>
        """

        return [
            "[Content_Types].xml": Data(contentTypes.utf8),
            "_rels/.rels": Data(rootRels.utf8),
            "xl/workbook.xml": Data(workbookXML.utf8),
            "xl/_rels/workbook.xml.rels": Data(relsXML.utf8),
            "xl/styles.xml": Data(stylesXML.utf8),
            "xl/worksheets/sheet1.xml": Data(sheetXML.utf8),
        ]
    }

    /// Cell style 1 is bold (`VariationWorkbookBuilder` uses the same layout).
    static let boldCellStyle = 1

    static let stylesXML = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>"
        + "<styleSheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\">"
        + "<fonts count=\"2\"><font><sz val=\"11\"/><name val=\"Calibri\"/></font><font><b/><sz val=\"11\"/><name val=\"Calibri\"/></font></fonts>"
        + "<fills count=\"2\"><fill><patternFill patternType=\"none\"/></fill><fill><patternFill patternType=\"gray125\"/></fill></fills>"
        + "<borders count=\"1\"><border><left/><right/><top/><bottom/><diagonal/></border></borders>"
        + "<cellStyleXfs count=\"1\"><xf numFmtId=\"0\" fontId=\"0\" fillId=\"0\" borderId=\"0\"/></cellStyleXfs>"
        + "<cellXfs count=\"2\"><xf numFmtId=\"0\" fontId=\"0\" fillId=\"0\" borderId=\"0\" xfId=\"0\"/>"
        + "<xf numFmtId=\"0\" fontId=\"1\" fillId=\"0\" borderId=\"0\" xfId=\"0\" applyFont=\"1\"/></cellXfs>"
        + "<cellStyles count=\"1\"><cellStyle name=\"Normal\" xfId=\"0\" builtinId=\"0\"/></cellStyles>"
        + "</styleSheet>"

    static func worksheetXML(rows: [[String]], boldRows: Set<Int> = []) -> String {
        var xml = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
          <sheetData>
        """
        for (rowIndex, row) in rows.enumerated() {
            let style = boldRows.contains(rowIndex) ? " s=\"\(boldCellStyle)\"" : ""
            xml += "<row r=\"\(rowIndex + 1)\">"
            for (colIndex, value) in row.enumerated() {
                let cellRef = columnName(colIndex + 1) + "\(rowIndex + 1)"
                let escaped = ExportTextEscaping.escapeHTML(ExportTextEscaping.spreadsheetFormulaPrefix(value))
                if value.isEmpty {
                    xml += "<c r=\"\(cellRef)\"\(style)/>"
                } else {
                    xml += "<c r=\"\(cellRef)\"\(style) t=\"inlineStr\"><is><t>\(escaped)</t></is></c>"
                }
            }
            xml += "</row>"
        }
        xml += """
          </sheetData>
        </worksheet>
        """
        return xml
    }

    private static func columnName(_ index: Int) -> String {
        var n = index
        var name = ""
        while n > 0 {
            let rem = (n - 1) % 26
            name = String(UnicodeScalar(65 + rem)!) + name
            n = (n - 1) / 26
        }
        return name
    }

    // MARK: - PDF

    static func makePDF(context: Context) -> Data? {
        let pageRect = CGRect(x: 0, y: 0, width: 595, height: 842)
        let renderer = UIGraphicsPDFRenderer(bounds: pageRect)
        let margin: CGFloat = 28
        let contentWidth = pageRect.width - margin * 2
        let navy = UIColor(red: 0.043, green: 0.071, blue: 0.125, alpha: 1)
        let cyan = UIColor(red: 0.055, green: 0.647, blue: 0.914, alpha: 1)
        let slate = UIColor(red: 0.392, green: 0.455, blue: 0.545, alpha: 1)

        return renderer.pdfData { pdf in
            pdf.beginPage()
            var y = drawPDFHeader(
                context: context,
                pdf: pdf,
                originY: margin,
                margin: margin,
                contentWidth: contentWidth,
                pageRect: pageRect,
                navy: navy,
                cyan: cyan
            )

            if let invoicing = context.invoicingPeriodLabel, !invoicing.isEmpty {
                y += 8
                y = drawLabelValue(
                    label: "INVOICING PERIOD",
                    value: invoicing,
                    at: CGPoint(x: margin, y: y),
                    width: contentWidth,
                    labelColor: slate,
                    valueColor: navy
                )
                y += 8
            }

            for section in context.sections {
                if y > pageRect.height - 120 {
                    pdf.beginPage()
                    y = margin
                }
                y = drawSection(
                    section: section,
                    pdf: pdf,
                    startY: y + 10,
                    margin: margin,
                    contentWidth: contentWidth,
                    pageRect: pageRect,
                    navy: navy,
                    slate: slate
                )
            }
        }
    }

    private static func drawPDFHeader(
        context: Context,
        pdf: UIGraphicsPDFRendererContext,
        originY: CGFloat,
        margin: CGFloat,
        contentWidth: CGFloat,
        pageRect: CGRect,
        navy: UIColor,
        cyan: UIColor
    ) -> CGFloat {
        let headerHeight: CGFloat = 72
        let headerRect = CGRect(x: margin, y: originY, width: contentWidth, height: headerHeight)
        let path = UIBezierPath(roundedRect: headerRect, cornerRadius: 12)
        navy.setFill()
        path.fill()

        // RULEBOOK 1.112.0 §29.1 (owner 7 Dec): the shared brand row — the logo (within 150 × 44) on a white tile, so a
        // dark or transparent logo shows on the navy band as on the site audit report, and the company name beside it,
        // vertically centred in the band, ending 14 points inside its right edge (`documentBrandRow`).
        // Row 1.215 (render check 8 Dec): the row may use the whole band to the right of the "PROJECT PLANNER" /
        // "WEEKLY REPORT" lines (16 points clear of them), not a fixed 45 % — with a wide logo the 45 % left about 70
        // points for the name, so an ordinary name such as "Raccord MEP Ltd" ended "…" after one word.
        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 16, weight: .black),
            .foregroundColor: UIColor.white,
        ]
        var plannerAttrs = titleAttrs
        plannerAttrs[.foregroundColor] = cyan
        let weeklyAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 10, weight: .heavy),
            .foregroundColor: cyan,
        ]
        let projectWidth = ("PROJECT" as NSString).size(withAttributes: titleAttrs).width
        let leftTextWidth = max(
            projectWidth - 4 + (" PLANNER" as NSString).size(withAttributes: plannerAttrs).width,
            ("WEEKLY REPORT" as NSString).size(withAttributes: weeklyAttrs).width
        )
        let brandRight = headerRect.maxX - 14
        let brandMax = (brandRight - (headerRect.minX + 14 + leftTextWidth) - 16).rounded(.down)
        let tilePadding: CGFloat = 4
        let measured = DocumentBrandRow.layout(y: 0, right: brandRight, maxWidth: brandMax, name: context.organizationName, logo: context.logoImage, logoPadding: tilePadding)
        let brandTop = headerRect.minY + (headerHeight - (measured?.height ?? 0)) / 2
        DocumentBrandRow.layout(y: brandTop, right: brandRight, maxWidth: brandMax, name: context.organizationName, logo: context.logoImage, logoPadding: tilePadding)?
            .draw(logo: context.logoImage, nameColor: .white, tileColor: .white)

        ("PROJECT" as NSString).draw(at: CGPoint(x: headerRect.minX + 14, y: headerRect.minY + 14), withAttributes: titleAttrs)
        (" PLANNER" as NSString).draw(at: CGPoint(x: headerRect.minX + 14 + projectWidth - 4, y: headerRect.minY + 14), withAttributes: plannerAttrs)

        ("WEEKLY REPORT" as NSString).draw(
            at: CGPoint(x: headerRect.minX + 14, y: headerRect.minY + 40),
            withAttributes: weeklyAttrs
        )

        let period = "Period: \(formatPeriod(context.periodStart, context.periodEnd))"
        (period as NSString).draw(
            at: CGPoint(x: headerRect.minX + 14, y: headerRect.maxY + 10),
            withAttributes: [.font: UIFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: navy]
        )

        return headerRect.maxY + 28
    }

    private static func drawLabelValue(
        label: String,
        value: String,
        at origin: CGPoint,
        width: CGFloat,
        labelColor: UIColor,
        valueColor: UIColor
    ) -> CGFloat {
        (label as NSString).draw(at: origin, withAttributes: [
            .font: UIFont.systemFont(ofSize: 9, weight: .bold),
            .foregroundColor: labelColor,
        ])
        (value as NSString).draw(
            in: CGRect(x: origin.x, y: origin.y + 14, width: width, height: 36),
            withAttributes: [
                .font: UIFont.systemFont(ofSize: 12, weight: .semibold),
                .foregroundColor: valueColor,
            ]
        )
        return origin.y + 44
    }

    /// The PDF font of a table row: bold for a total row (`Section.totalRows`), regular otherwise.
    static func rowFont(section: Section, rowIndex: Int) -> UIFont {
        section.totalRows.contains(rowIndex) ? UIFont.systemFont(ofSize: 8.5, weight: .bold) : UIFont.systemFont(ofSize: 8.5)
    }

    private static func drawSection(
        section: Section,
        pdf: UIGraphicsPDFRendererContext,
        startY: CGFloat,
        margin: CGFloat,
        contentWidth: CGFloat,
        pageRect: CGRect,
        navy: UIColor,
        slate: UIColor
    ) -> CGFloat {
        var y = startY
        (section.title as NSString).draw(at: CGPoint(x: margin, y: y), withAttributes: [
            .font: PDFFittedText.font(section.title, startingAt: .systemFont(ofSize: 12, weight: .bold), width: contentWidth),
            .foregroundColor: navy,
        ])
        y += 18

        let headerRect = CGRect(x: margin, y: y, width: contentWidth, height: 20)
        navy.setFill()
        UIRectFill(headerRect)
        let colWidth = contentWidth / CGFloat(max(section.headers.count, 1))
        for (index, header) in section.headers.enumerated() {
            (header as NSString).draw(
                in: CGRect(x: margin + CGFloat(index) * colWidth + 4, y: y + 4, width: colWidth - 6, height: 14),
                withAttributes: [.font: UIFont.systemFont(ofSize: 8, weight: .bold), .foregroundColor: UIColor.white]
            )
        }
        y += 22

        let dataRows = section.rows.isEmpty ? [Array(repeating: "—", count: section.headers.count)] : section.rows
        let amber = UIColor(red: 0.71, green: 0.42, blue: 0.0, alpha: 1)
        for (rowIndex, row) in dataRows.enumerated() {
            // An all-blank row (the Pay Summary gap between people, web `weeklyReportPdf`): a 10pt space with no
            // separator, and never the first thing on a new page (dropped when the page is full).
            if row.allSatisfy(\.isEmpty) {
                if y <= pageRect.height - 60 { y += 10 }
                continue
            }
            let font = rowFont(section: section, rowIndex: rowIndex)
            let textHeight = section.growsRows ? row.map { PDFFittedText.height($0, font: font, width: colWidth - 6) }.max() ?? 0 : 0
            let rowHeight = max(30, textHeight + 8)
            if y > pageRect.height - 60 || (y + rowHeight > pageRect.height - margin && y > margin) {
                pdf.beginPage()
                y = margin
            }
            UIColor(white: 0.94, alpha: 1).setFill()
            UIRectFill(CGRect(x: margin, y: y, width: contentWidth, height: 0.6))
            let color = section.warnRows.contains(rowIndex) ? amber : slate
            if section.spanRows.contains(rowIndex), let index = row.firstIndex(where: { !$0.isEmpty }) {
                let x = margin + CGFloat(index) * colWidth + 4
                (row[index] as NSString).draw(
                    in: CGRect(x: x, y: y + 4, width: margin + contentWidth - x - 4, height: 28),
                    withAttributes: [.font: UIFont.systemFont(ofSize: 8.5, weight: .semibold), .foregroundColor: color]
                )
            } else {
                // A total row inside the table (each Pay Summary "<name> total"; web tone 'total') is bold, like the
                // section's own total row. Owner request 8 Dec 2026 (checklist 1.214), layout only.
                let rowColor = section.totalRows.contains(rowIndex) && !section.warnRows.contains(rowIndex) ? navy : color
                for (index, cell) in row.enumerated() {
                    (cell as NSString).draw(
                        in: CGRect(x: margin + CGFloat(index) * colWidth + 4, y: y + 4, width: colWidth - 6, height: rowHeight - 2),
                        withAttributes: [.font: font, .foregroundColor: rowColor]
                    )
                }
            }
            y += rowHeight
        }

        if let totalRow = section.totalRow {
            for (index, cell) in totalRow.enumerated() where !cell.isEmpty {
                // One line, smaller when its column is too narrow ("Sub Contractor Total" lost its last word).
                let font = PDFFittedText.font(cell, startingAt: .systemFont(ofSize: 9, weight: .bold), width: colWidth - 6)
                (cell as NSString).draw(
                    in: CGRect(x: margin + CGFloat(index) * colWidth + 4, y: y + 2, width: colWidth - 6, height: 16),
                    withAttributes: [.font: font, .foregroundColor: navy]
                )
            }
            y += 20
        }

        if let note = section.note, !note.isEmpty {
            let attributes: [NSAttributedString.Key: Any] = [.font: UIFont.italicSystemFont(ofSize: 8.5), .foregroundColor: slate]
            // As tall as its lines: the line naming people who could not be read can be long.
            let measured = (note as NSString).boundingRect(
                with: CGSize(width: contentWidth - 8, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: attributes,
                context: nil
            )
            let height = max(28, ceil(measured.height))
            if y > pageRect.height - 32 - height {
                pdf.beginPage()
                y = margin
            }
            (note as NSString).draw(
                in: CGRect(x: margin + 4, y: y + 2, width: contentWidth - 8, height: height),
                withAttributes: attributes
            )
            y += height + 2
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
