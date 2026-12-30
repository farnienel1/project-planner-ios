//
//  WeeklyReportWorkbookXML.swift
//  Project Planner
//
//  Writes the Weekly report's Excel file from the rulebook's sheets.
//

import Foundation

/// RULEBOOK 1.205.0 §7 `weeklyReportWorkbookSheets`: the rulebook says which cell holds what and how each row looks; this
/// draws it as web `lib/weekly-report/weeklyReportWorkbook.ts` does, so the website and the iPhone write the same file.
/// Hours, days and money are numbers Excel can add up. Text is never read as a formula.
nonisolated enum WeeklyReportWorkbookXML {
    enum Cell: Equatable {
        /// Tone `right`: stands with the numbers. `good` / `warn`: what the person's timesheet says, over the whole row.
        /// `wraps`: too long for its cell and the empty ones beside it.
        case text(String, tone: String? = nil, wraps: Bool = false)
        case number(Double, format: String)

        var isBlank: Bool { self == .text("") }
    }

    struct Row {
        let style: String
        let cells: [Cell]
    }

    struct Sheet {
        let name: String
        let widths: [Double]
        let rows: [Row]
    }

    /// The rulebook's answer as sheets. Nil when a cell is neither text nor a number, so a wrong file is never written.
    static func sheets(_ answer: [[String: Any]]) -> [Sheet]? {
        var out: [Sheet] = []
        for sheet in answer {
            guard let name = sheet["name"] as? String, let widths = sheet["widths"] as? [NSNumber],
                  let rows = sheet["rows"] as? [[String: Any]] else { return nil }
            var read: [Row] = []
            for row in rows {
                guard let style = row["style"] as? String, let cells = row["cells"] as? [Any] else { return nil }
                let parsed = cells.compactMap(cell)
                guard parsed.count == cells.count else { return nil }
                read.append(Row(style: style, cells: parsed))
            }
            out.append(Sheet(name: name, widths: widths.map(\.doubleValue), rows: read))
        }
        return out.isEmpty ? nil : out
    }

    private static func cell(_ value: Any) -> Cell? {
        if let text = value as? String { return .text(text) }
        guard let parts = value as? [String: Any] else { return nil }
        if let number = parts["value"] as? NSNumber, let format = parts["format"] as? String { return .number(number.doubleValue, format: format) }
        guard let text = parts["text"] as? String else { return nil }
        return .text(text, tone: parts["tone"] as? String, wraps: parts["wrap"] as? Bool == true)
    }

    /// The parts of the .xlsx file.
    static func entries(_ sheets: [Sheet], moneyFormat: String) -> [String: Data] {
        var styles = Styles(moneyFormat: moneyFormat)
        let head = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>"
        let relationships = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
        let package = "http://schemas.openxmlformats.org/package/2006"
        let types = "application/vnd.openxmlformats-officedocument.spreadsheetml"
        var parts: [String: String] = [:]
        for (index, sheet) in sheets.enumerated() {
            parts["xl/worksheets/sheet\(index + 1).xml"] = head + worksheet(sheet, styles: &styles, isFirst: index == 0)
        }
        func each(_ write: (Sheet, Int) -> String) -> String {
            sheets.enumerated().map { write($0.element, $0.offset + 1) }.joined()
        }
        let stylesId = sheets.count + 1
        parts["[Content_Types].xml"] = head + "<Types xmlns=\"\(package)/content-types\">"
            + "<Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/>"
            + "<Default Extension=\"xml\" ContentType=\"application/xml\"/>"
            + "<Override PartName=\"/xl/workbook.xml\" ContentType=\"\(types).sheet.main+xml\"/>"
            + each { "<Override PartName=\"/xl/worksheets/sheet\($1).xml\" ContentType=\"\(types).worksheet+xml\"/>" }
            + "<Override PartName=\"/xl/styles.xml\" ContentType=\"\(types).styles+xml\"/></Types>"
        parts["_rels/.rels"] = head + "<Relationships xmlns=\"\(package)/relationships\">"
            + "<Relationship Id=\"rId1\" Type=\"\(relationships)/officeDocument\" Target=\"xl/workbook.xml\"/></Relationships>"
        parts["xl/workbook.xml"] = head + "<workbook xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\" xmlns:r=\"\(relationships)\">"
            + "<sheets>" + each { "<sheet name=\"\(escaped($0.name))\" sheetId=\"\($1)\" r:id=\"rId\($1)\"/>" } + "</sheets></workbook>"
        parts["xl/_rels/workbook.xml.rels"] = head + "<Relationships xmlns=\"\(package)/relationships\">"
            + each { "<Relationship Id=\"rId\($1)\" Type=\"\(relationships)/worksheet\" Target=\"worksheets/sheet\($1).xml\"/>" }
            + "<Relationship Id=\"rId\(stylesId)\" Type=\"\(relationships)/styles\" Target=\"styles.xml\"/></Relationships>"
        parts["xl/styles.xml"] = head + styles.xml
        return parts.mapValues { Data($0.utf8) }
    }

    // MARK: - Rows

    /// Rows whose text runs over the cells beside it, never cut or wrapped.
    private static let runsOn: Set<String> = ["brand", "title", "meta", "heading", "check", "empty", "note"]
    private static let heights: [String: Int] = [
        "brand": 24, "title": 20, "heading": 22, "columns": 20, "total": 20, "check": 18, "grandTotal": 24,
    ]

    private static func worksheet(_ sheet: Sheet, styles: inout Styles, isFirst: Bool) -> String {
        /// Numbers stand on the right, and so do the names of their columns.
        func isNumber(under row: Int, column: Int) -> Bool {
            for below in sheet.rows.dropFirst(row + 1) {
                if below.style == "blank" { return false }
                guard below.cells.indices.contains(column) else { continue }
                switch below.cells[column] {
                case .number: return true
                case .text(_, "right"?, _): return true
                default: continue
                }
            }
            return false
        }
        var numeric: [Bool] = []
        var body = ""
        for (index, row) in sheet.rows.enumerated() {
            if row.style == "columns" { numeric = row.cells.indices.map { isNumber(under: index, column: $0) } }
            // A row with no text is left out (Excel shows it as empty); some readers misplace rows after an empty <row/>.
            if row.cells.isEmpty { continue }
            let inTable = !runsOn.contains(row.style)
            var tone: String?
            if case .text(_, let lead, _)? = row.cells.first, lead != "right" { tone = lead }
            let height = heights[row.style].map { " ht=\"\($0)\" customHeight=\"1\"" } ?? ""
            body += "<row r=\"\(index + 1)\"\(height)>"
            for (column, cell) in row.cells.enumerated() {
                let ref = columnName(column) + "\(index + 1)"
                switch cell {
                case .number(let value, let format):
                    body += "<c r=\"\(ref)\" s=\"\(styles.id(row.style, format: format, right: true))\"><v>\(value)</v></c>"
                case .text(let text, _, let long):
                    // Text runs on over the empty cells beside it, else (or when it is too long for them) it wraps in its own.
                    let wraps = inTable && (long || (row.cells.indices.contains(column + 1) && !row.cells[column + 1].isBlank))
                    let right = inTable && numeric.indices.contains(column) && numeric[column]
                    let style = styles.id(row.style, right: right, wrap: wraps, tone: tone)
                    // A blank cell is still written, so a total row is coloured from side to side.
                    body += text.isEmpty
                        ? "<c r=\"\(ref)\" s=\"\(style)\"/>"
                        : "<c r=\"\(ref)\" s=\"\(style)\" t=\"inlineStr\"><is><t xml:space=\"preserve\">\(escaped(ExportTextEscaping.spreadsheetFormulaPrefix(text)))</t></is></c>"
                }
            }
            body += "</row>"
        }
        let widths = sheet.widths.enumerated()
            .map { "<col min=\"\($0.offset + 1)\" max=\"\($0.offset + 1)\" width=\"\($0.element)\" customWidth=\"1\"/>" }
            .joined()
        return "<worksheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\">"
            + "<sheetPr><pageSetUpPr fitToPage=\"1\"/></sheetPr>"
            + "<sheetViews><sheetView showGridLines=\"0\"\(isFirst ? " tabSelected=\"1\"" : "") workbookViewId=\"0\"/></sheetViews>"
            + "<sheetFormatPr defaultRowHeight=\"15\"/><cols>\(widths)</cols><sheetData>\(body)</sheetData>"
            + "<pageMargins left=\"0.4\" right=\"0.4\" top=\"0.5\" bottom=\"0.5\" header=\"0.3\" footer=\"0.3\"/>"
            + "<pageSetup paperSize=\"9\" orientation=\"landscape\" fitToWidth=\"1\" fitToHeight=\"0\"/></worksheet>"
    }

    /// Characters XML 1.0 cannot hold are dropped.
    private static func escaped(_ text: String) -> String {
        let kept = text.unicodeScalars.filter { ($0.value >= 0x20 || [0x09, 0x0A, 0x0D].contains($0.value)) && $0.value != 0xFFFE && $0.value != 0xFFFF }
        return ExportTextEscaping.escapeHTML(String(String.UnicodeScalarView(kept)))
    }

    private static func columnName(_ index: Int) -> String {
        var rest = index + 1
        var name = ""
        while rest > 0 {
            let remainder = (rest - 1) % 26
            name = String(UnicodeScalar(UInt8(65 + remainder))) + name
            rest = (rest - 1) / 26
        }
        return name
    }

    // MARK: - Styles

    private struct Look {
        var bold = false
        var italic = false
        var size = 11
        var color = "FF0F172A"
        var fill: String?
        var topLine = false
        var bottomLine = false
    }

    private static let navy = "FF0F2744"

    private static func look(_ style: String, tone: String?) -> Look {
        var look: Look
        switch style {
        case "brand": look = Look(bold: true, size: 16, color: navy)
        case "title": look = Look(bold: true, size: 13, color: "FF1D4ED8")
        case "meta", "check": look = Look(color: "FF475569")
        case "heading": look = Look(bold: true, size: 13, color: navy)
        case "columns": look = Look(bold: true, color: "FFFFFFFF", fill: navy)
        case "row": look = Look(bottomLine: true)
        case "total": look = Look(bold: true, fill: "FFE8EFF9", topLine: true)
        case "grandTotal": look = Look(bold: true, size: 13, color: "FFFFFFFF", fill: "FF1D4ED8")
        case "empty", "note": look = Look(italic: true, color: "FF64748B")
        default: look = Look()
        }
        switch tone {
        case "good": (look.fill, look.color) = ("FFE3F6EA", "FF166534")
        case "warn": (look.fill, look.color) = ("FFFEF3C7", "FF92400E")
        default: break
        }
        return look
    }

    /// The cell styles used, each once, in the order they are asked for.
    private struct Styles {
        let moneyFormat: String
        private var fonts = ["<font><sz val=\"11\"/><color rgb=\"FF0F172A\"/><name val=\"Calibri\"/></font>"]
        private var fills = ["<fill><patternFill patternType=\"none\"/></fill>", "<fill><patternFill patternType=\"gray125\"/></fill>"]
        private var borders = ["<border><left/><right/><top/><bottom/><diagonal/></border>"]
        private var cells = ["<xf numFmtId=\"0\" fontId=\"0\" fillId=\"0\" borderId=\"0\" xfId=\"0\"/>"]

        init(moneyFormat: String) {
            self.moneyFormat = moneyFormat
        }

        private static func position(of entry: String, in list: inout [String]) -> Int {
            if let found = list.firstIndex(of: entry) { return found }
            list.append(entry)
            return list.count - 1
        }

        mutating func id(_ style: String, format: String? = nil, right: Bool = false, wrap: Bool = false, tone: String? = nil) -> Int {
            let look = WeeklyReportWorkbookXML.look(style, tone: tone)
            let font = Self.position(
                of: "<font>\(look.bold ? "<b/>" : "")\(look.italic ? "<i/>" : "")<sz val=\"\(look.size)\"/><color rgb=\"\(look.color)\"/><name val=\"Calibri\"/></font>",
                in: &fonts
            )
            let fill = look.fill.map {
                Self.position(of: "<fill><patternFill patternType=\"solid\"><fgColor rgb=\"\($0)\"/><bgColor indexed=\"64\"/></patternFill></fill>", in: &fills)
            } ?? 0
            let top = look.topLine ? "<top style=\"medium\"><color rgb=\"\(WeeklyReportWorkbookXML.navy)\"/></top>" : "<top/>"
            let bottom = look.bottomLine ? "<bottom style=\"thin\"><color rgb=\"FFDBE3ED\"/></bottom>" : "<bottom/>"
            let border = Self.position(of: "<border><left/><right/>\(top)\(bottom)<diagonal/></border>", in: &borders)
            // 164: the company's money format. 4: Excel's own #,##0.00, for hours and days.
            let number = format == "money" ? 164 : format == nil ? 0 : 4
            let align = "<alignment\(right ? " horizontal=\"right\"" : "") vertical=\"\(style == "row" ? "top" : "center")\"\(wrap ? " wrapText=\"1\"" : "")/>"
            return Self.position(
                of: "<xf numFmtId=\"\(number)\" fontId=\"\(font)\" fillId=\"\(fill)\" borderId=\"\(border)\" xfId=\"0\" applyNumberFormat=\"1\" applyFont=\"1\" applyFill=\"1\" applyBorder=\"1\" applyAlignment=\"1\">\(align)</xf>",
                in: &cells
            )
        }

        var xml: String {
            "<styleSheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\">"
                + "<numFmts count=\"1\"><numFmt numFmtId=\"164\" formatCode=\"\(WeeklyReportWorkbookXML.escaped(moneyFormat))\"/></numFmts>"
                + "<fonts count=\"\(fonts.count)\">\(fonts.joined())</fonts><fills count=\"\(fills.count)\">\(fills.joined())</fills><borders count=\"\(borders.count)\">\(borders.joined())</borders>"
                + "<cellStyleXfs count=\"1\"><xf numFmtId=\"0\" fontId=\"0\" fillId=\"0\" borderId=\"0\"/></cellStyleXfs>"
                + "<cellXfs count=\"\(cells.count)\">\(cells.joined())</cellXfs>"
                + "<cellStyles count=\"1\"><cellStyle name=\"Normal\" xfId=\"0\" builtinId=\"0\"/></cellStyles></styleSheet>"
        }
    }
}
