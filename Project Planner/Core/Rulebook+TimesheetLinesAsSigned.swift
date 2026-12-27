//
//  Rulebook+TimesheetLinesAsSigned.swift
//  Project Planner
//
//  RULEBOOK 1.189.0 §8 (owner, 26 Dec): a signed timesheet keeps the figures it was signed with. On a person whose own
//  company is another one, a booking no pay change of this company covers (`payNotCompared`) is shown, totalled and signed
//  off at the amount it was signed at. Rules: `CanonicalBusinessEngine.timesheetLinesAsSigned`,
//  `timesheetRateMissingNote`. The lines of everybody else carry no such mark, so nothing is asked and nothing changes.
//

import Foundation

extension CanonicalBusinessEngine {
    /// `timesheetLinesAsSigned({ lines, sheet, change })`: the same lines, in the same order. Nil when the script did not
    /// answer.
    nonisolated static func timesheetLinesAsSigned(
        lines: [[String: Any]],
        sheet: [String: Any],
        waitingFor: String?
    ) -> [[String: Any]]? {
        let change: [String: Any] = ["waitingFor": waitingFor.map { $0 as Any } ?? NSNull()]
        let input: [String: Any] = ["lines": lines, "sheet": sheet, "change": change]
        return callJSON("timesheetLinesAsSigned", arguments: [input]) as? [[String: Any]]
    }

    /// `timesheetRateMissingNote(lines)`: what the person and their line manager read before they sign, or nil.
    nonisolated static func timesheetRateMissingNote(_ lines: [[String: Any]]) -> String? {
        let text = callJSON("timesheetRateMissingNote", arguments: [lines]) as? String
        return text?.isEmpty == false ? text : nil
    }
}

@MainActor
enum TimesheetLinesAsSigned {
    /// "Rate not set for 1 day, so the total does not include it.", or nil. It never blocks the signature.
    static func rateMissingNote(_ lines: [TimesheetPayrollLineItem]) -> String? {
        let missing = lines.filter { $0.rateMissing && !$0.isPayeDay }
        guard !missing.isEmpty else { return nil }
        return CanonicalBusinessEngine.timesheetRateMissingNote(missing.map {
            ["dayKey": OrganizationRulebookContext.dayKey($0.date), "rateMissing": true]
        })
    }

    /// The live lines as the page shows, totals, counter-signs and prints them. `waitingFor` is the answer of the change
    /// that was worked out from the same live lines (`signedTimesheetBookingChanges`), asked only when a line needs it.
    static func lines(
        _ lines: [TimesheetPayrollLineItem],
        draft: TimesheetDraft,
        waitingFor: @autoclosure () -> String?,
        bookings: [Booking],
        managerBookings: [ManagerSiteBooking]
    ) -> [TimesheetPayrollLineItem] {
        guard lines.contains(where: \.payNotCompared), SignedTimesheetChanges.isSigned(draft) || draft.managerSignedAt != nil else { return lines }
        let keys = SignedTimesheetChangeInputs.documentKeys(bookings: bookings, managerBookings: managerBookings)
        guard let answer = CanonicalBusinessEngine.timesheetLinesAsSigned(
            lines: pricedLines(lines, keys: keys), sheet: signedSheet(draft, keys: keys), waitingFor: waitingFor()
        ), answer.count == lines.count else { return lines }
        return zip(lines, answer).map { asAnswered($0, $1) }
    }

    /// `SignedTimesheetChangeInputs.liveLines` with what a line is priced from (`SignedPayLine`).
    static func pricedLines(_ lines: [TimesheetPayrollLineItem], keys: [UUID: String]) -> [[String: Any]] {
        zip(lines, SignedTimesheetChangeInputs.liveLines(lines, keys: keys)).map { line, base in
            var row = base
            row["paidHours"] = line.paidHours
            row["payrollBasis"] = line.payrollBasis == .hourly ? "hourly" : "dayRate"
            row["dayRate"] = line.dayRate
            row["hourlyRate"] = line.hourlyRate ?? NSNull()
            row["standardDayHours"] = line.standardDayHours ?? NSNull()
            row["otMultiplier"] = line.otMultiplier ?? NSNull()
            row["isOvertimeLine"] = line.isOvertimeLine
            return row
        }
    }

    /// `SignedTimesheetChangeInputs.sheet` with the hours and the decision of each line of the signed copy.
    static func signedSheet(_ draft: TimesheetDraft, keys: [UUID: String]) -> [String: Any] {
        var sheet = SignedTimesheetChangeInputs.sheet(draft, keys: keys)
        guard let copy = draft.weeklyReportOverride,
              var stored = sheet["weeklyReportOverride"] as? [String: Any],
              let rows = stored["lines"] as? [[String: Any]], rows.count == copy.lines.count else { return sheet }
        stored["lines"] = zip(rows, copy.lines).map { row, line -> [String: Any] in
            var out = row
            out["paidHours"] = line.paidHours
            out["decision"] = line.decision.rawValue
            return out
        }
        sheet["weeklyReportOverride"] = stored
        return sheet
    }

    /// A line the rule priced again carries `hasRate`; every other one is returned as it was.
    private static func asAnswered(_ line: TimesheetPayrollLineItem, _ row: [String: Any]) -> TimesheetPayrollLineItem {
        guard row["hasRate"] as? Bool == true, let amount = (row["amount"] as? NSNumber)?.doubleValue else { return line }
        var out = line
        out.amount = amount
        out.rateMissing = false
        if line.payrollBasis == .hourly {
            out.hourlyRate = (row["hourlyRate"] as? NSNumber)?.doubleValue ?? line.hourlyRate
        } else {
            out.dayRate = (row["dayRate"] as? NSNumber)?.doubleValue ?? line.dayRate
            out.otBaseDayRate = line.isOvertimeLine ? (row["otBaseRate"] as? NSNumber)?.doubleValue ?? line.otBaseDayRate : line.otBaseDayRate
        }
        return out
    }
}

extension TimesheetPayrollSummary {
    /// The summary with its lines as signed (`TimesheetLinesAsSigned.lines`).
    @MainActor
    func asSigned(
        draft: TimesheetDraft,
        waitingFor: @autoclosure () -> String?,
        bookings: [Booking],
        managerBookings: [ManagerSiteBooking]
    ) -> TimesheetPayrollSummary {
        guard lineItems.contains(where: \.payNotCompared) else { return self }
        var out = self
        out.lineItems = TimesheetLinesAsSigned.lines(
            lineItems, draft: draft, waitingFor: waitingFor(), bookings: bookings, managerBookings: managerBookings
        )
        out.baseAmount = out.lineItems.reduce(0) { $1.isOvertimeLine ? $0 : $0 + $1.amount }
        out.overtimeAmount = out.lineItems.reduce(0) { $1.isOvertimeLine ? $0 + $1.amount : $0 }
        return out
    }
}
