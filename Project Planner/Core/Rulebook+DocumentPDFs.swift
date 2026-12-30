//
//  Rulebook+DocumentPDFs.swift
//  Project Planner
//
//  Owner list of 26 Dec, point 149: the timesheet PDF and the Weekly report PDF are laid out as on the website. Typed
//  wrappers for web `lib/canonical/timesheetDocument.ts` and `weeklyReportSections.ts`: which blocks a page has, in which
//  order and with which words. Words and order only; every amount, hour and total is the one the caller gives.
//

import Foundation

/// RULEBOOK 1.142.0 §8 `timesheetDocument`: everything the timesheet PDF prints, in order.
nonisolated struct TimesheetDocument: Equatable {
    nonisolated struct Meta: Equatable {
        let label: String
        let value: String
    }

    nonisolated struct Row: Equatable {
        let date: String
        let jobNumber: String
        let name: String
        let details: String
        let amountText: String
    }

    let title: String
    let brand: String
    /// The rows of two under the title, left and right; nil leaves that side empty.
    let metaRows: [[Meta?]]
    let columns: [String]
    let rows: [Row]
    /// Shown in place of the rows when there are none.
    let emptyMessage: String
    let totalLabel: String
    let totalText: String
    let notesTitle: String
    let notes: [String]
}

extension TimesheetDocument {
    nonisolated init?(json: Any?) {
        guard let raw = json as? [String: Any],
              let metaRows = raw["metaRows"] as? [[Any]],
              let columns = raw["columns"] as? [String], columns.count == 3,
              let rows = raw["rows"] as? [[String: Any]],
              let totalText = raw["totalText"] as? String else { return nil }
        func text(_ row: [String: Any], _ key: String) -> String { row[key] as? String ?? "" }
        self.init(
            title: text(raw, "title"),
            brand: text(raw, "brand"),
            metaRows: metaRows.map { pair in
                pair.map { side in (side as? [String: Any]).map { Meta(label: text($0, "label"), value: text($0, "value")) } }
            },
            columns: columns,
            rows: rows.map {
                Row(date: text($0, "date"), jobNumber: text($0, "jobNumber"), name: text($0, "name"), details: text($0, "details"), amountText: text($0, "amountText"))
            },
            emptyMessage: text(raw, "emptyMessage"),
            totalLabel: text(raw, "totalLabel"),
            totalText: totalText,
            notesTitle: text(raw, "notesTitle"),
            notes: raw["notes"] as? [String] ?? []
        )
    }

    /// The document with its period in the caller's words, under `label`.
    nonisolated func withPeriod(_ text: String, label: String) -> TimesheetDocument {
        TimesheetDocument(
            title: title, brand: brand,
            metaRows: metaRows.map { pair in pair.map { $0?.label == label ? Meta(label: label, value: text) : $0 } },
            columns: columns, rows: rows, emptyMessage: emptyMessage, totalLabel: totalLabel, totalText: totalText,
            notesTitle: notesTitle, notes: notes
        )
    }
}

extension CanonicalBusinessEngine {
    /// `timesheetDocument(input)`. Nil when the script did not answer.
    nonisolated static func timesheetDocument(_ input: [String: Any]) -> TimesheetDocument? {
        TimesheetDocument(json: callJSON("timesheetDocument", arguments: [input]))
    }

    /// RULEBOOK 1.142.0 §8 `timesheetDocumentLines(input)`: the website's words of each row ("07:30–16:00 · 1.00 day ×
    /// £225.00/day = £225.00"), by the row's id, with the amount they are for. Labour rows only. Empty when the script did not answer.
    nonisolated static func timesheetLabourWords(_ input: [String: Any]) -> [String: (details: String, amount: Double)] {
        let rows = callJSON("timesheetDocumentLines", arguments: [input]) as? [[String: Any]] ?? []
        var out: [String: (details: String, amount: Double)] = [:]
        for row in rows where row["kind"] as? String == "labour" {
            guard let id = row["entryId"] as? String, let details = row["details"] as? String, !details.isEmpty,
                  let amount = (row["amount"] as? NSNumber)?.doubleValue else { continue }
            out[id.lowercased()] = (details, amount)
        }
        return out
    }

    /// A timesheet row's day, "Wed 16 Sept", in the company's time zone.
    nonisolated static func timesheetDocumentDayText(_ date: Date) -> String? {
        callJSON("englishDayKeyText", arguments: [OrganizationRulebookContext.dayKey(date), "shortWeekdayDayShortMonth"]) as? String
    }

    /// RULEBOOK 1.142.0 §8 `timesheetSignatureNotes`: "Operative signed by Ada Booked on 1 Oct 2026, 10:00." in the company's time zone.
    nonisolated static func timesheetSignatureNotes(
        operative: (name: String?, at: Date?), manager: (name: String?, at: Date?)
    ) -> [String]? {
        func ms(_ date: Date?) -> Any { RulebookJSON.orNull(date.map { ($0.timeIntervalSince1970 * 1000).rounded() }) }
        let sheet: [String: Any] = [
            "operativeSignedByName": RulebookJSON.orNull(operative.name), "operativeSignedAt": ms(operative.at),
            "managerSignedByName": RulebookJSON.orNull(manager.name), "managerSignedAt": ms(manager.at),
        ]
        return callJSON("timesheetSignatureNotes", arguments: [sheet, OrganizationRulebookContext.timeZoneIdentifier]) as? [String]
    }

    /// RULEBOOK 1.142.0 §8 `timesheetRateChangeNotes`: "Rate updated to £250.00/day from Tue 22 Sept.", "Rate cleared from Thu 1 Oct."
    nonisolated static func timesheetRateChangeNotes(_ input: [String: Any]) -> [String]? {
        callJSON("timesheetRateChangeNotes", arguments: [input]) as? [String]
    }

    /// RULEBOOK 1.143.0 §7 `weeklyReportGeneratedLabel`: "16 Nov 2026 at 09:05" in the company's time zone.
    nonisolated static func weeklyReportGeneratedLabel(_ date: Date) -> String? {
        let input: [String: Any] = [
            "atMs": (date.timeIntervalSince1970 * 1000).rounded(), "timeZone": OrganizationRulebookContext.timeZoneIdentifier,
        ]
        return callJSON("weeklyReportGeneratedLabel", arguments: [input]) as? String
    }

    /// RULEBOOK 1.143.0 §7 `weeklyReportSections(figures)`: the report's sections in the website's order and words. Nil when the script did not answer.
    nonisolated static func weeklyReportSections(_ figures: [String: Any]) -> [[String: Any]]? {
        callJSON("weeklyReportSections", arguments: [figures]) as? [[String: Any]]
    }

    /// RULEBOOK 1.205.0 §7 `weeklyReportWorkbookSheets`: every sheet, row and cell of the report's Excel file. Nil when the
    /// script did not answer.
    nonisolated static func weeklyReportWorkbookSheets(figures: [String: Any], periodText: String, generatedText: String) -> [[String: Any]]? {
        callJSON("weeklyReportWorkbookSheets", arguments: [
            ["figures": figures, "periodText": periodText, "generatedText": generatedText] as [String: Any],
        ]) as? [[String: Any]]
    }

    /// RULEBOOK 1.205.0 §7 `weeklyReportWorkbookMoneyFormat`: Excel's number format of money in the company's currency.
    nonisolated static func weeklyReportWorkbookMoneyFormat(_ currencyCode: String) -> String? {
        callJSON("weeklyReportWorkbookMoneyFormat", arguments: [currencyCode]) as? String
    }
}

extension TimesheetPayrollLineItem {
    /// This line as `timesheetDocumentLines` words it (`TimesheetDocumentPayrollLine`): the totals' figures plus its day, job,
    /// rate and the paid day it was priced on.
    var rulebookDocumentJSON: [String: Any] {
        var row = rulebookTotalsJSON
        row["dateMs"] = (date.timeIntervalSince1970 * 1000).rounded()
        row["jobNumber"] = jobNumber
        row["projectName"] = projectName
        row["details"] = details
        row["payrollBasis"] = payrollBasis == .hourly ? "hourly" : "dayRate"
        row["dayRate"] = dayRate
        row["hourlyRate"] = RulebookJSON.orNull(hourlyRate)
        row["hasRate"] = dayRate > 0 || (hourlyRate ?? 0) > 0
        if let standardDayHours { row["standardDayHours"] = standardDayHours }
        if let otBaseDayRate { row["otBaseRate"] = otBaseDayRate }
        if let bookingStartTime { row["bookingStartTime"] = bookingStartTime }
        if let bookingEndTime { row["bookingEndTime"] = bookingEndTime }
        // As the website: the clock hours at the multiplier and the break only when a break came off them.
        row["otClockHours"] = nil
        if isOvertimeLine, let part = CanonicalBusinessEngine.parseMultipliedHoursText(details), part.breakHours > 0 {
            row["otClockHours"] = part.clockHours
            row["otBreakHours"] = part.breakHours
        }
        return row
    }
}
