//
//  Rulebook+TimesheetAdjustments.swift
//  Project Planner
//
//  RULEBOOK 1.190.0 §8: the rows of the "Line manager adjustments" card, the same on every platform.
//

import Foundation

/// One row of the card: "Expense: Parking", or "Day adjusted · Mon 23 Nov · J-1042 · Station Road" with "£255.00 → £200.00".
nonisolated struct TimesheetAdjustmentRow: Equatable, Sendable {
    var title: String
    /// `declined` or `edited`.
    var decision: String
    /// What it was and what it pays now; nil for a declined one.
    var detail: String?
}

extension CanonicalBusinessEngine {
    /// `timesheetEntryAdjustmentRows`: expenses, then price work. Only the declined and the edited ones.
    nonisolated static func timesheetEntryAdjustmentRows(_ input: [String: Any]) -> [TimesheetAdjustmentRow] {
        adjustmentRows("timesheetEntryAdjustmentRows", input)
    }

    /// `timesheetDayAdjustmentRows`: only a day still on the timesheet whose decision still counts (`payrollLineReview`).
    nonisolated static func timesheetDayAdjustmentRows(_ input: [String: Any]) -> [TimesheetAdjustmentRow] {
        adjustmentRows("timesheetDayAdjustmentRows", input)
    }

    nonisolated private static func adjustmentRows(_ function: String, _ input: [String: Any]) -> [TimesheetAdjustmentRow] {
        let rows = callJSON(function, arguments: [input]) as? [[String: Any]] ?? []
        return rows.compactMap { row in
            guard let title = row["title"] as? String, let decision = row["decision"] as? String else { return nil }
            return TimesheetAdjustmentRow(title: title, decision: decision, detail: row["detail"] as? String)
        }
    }
}

extension TimesheetDraftAdjustments {
    /// The card's rows, the entries first and then the days, in the lines' order.
    static func adjustmentRows(draft: TimesheetDraft, lines: [TimesheetPayrollLineItem]) -> [TimesheetAdjustmentRow] {
        func entry(_ title: String, _ amount: Double, _ decision: TimesheetManagerDecision, _ revised: Double?) -> [String: Any] {
            ["title": title, "amount": amount, "managerDecision": decision.rawValue, "managerRevisedAmount": RulebookJSON.orNull(revised)]
        }
        let entries = CanonicalBusinessEngine.timesheetEntryAdjustmentRows([
            "expenseEntries": draft.expenseEntries.map { entry($0.title, $0.amount, $0.managerDecision, $0.managerRevisedAmount) },
            "priceWorkEntries": draft.priceWorkEntries.map { entry($0.title, $0.amount, $0.managerDecision, $0.managerRevisedAmount) },
            "currency": OrganizationRulebookContext.currencyCode,
        ])
        guard !draft.payrollLineReviews.isEmpty else { return entries }
        return entries + CanonicalBusinessEngine.timesheetDayAdjustmentRows([
            "sheet": ["payrollLineReviews": draft.payrollLineReviews.mapValues { $0.storedFields }],
            "lines": lines.map { line in
                line.rulebookLiveBookingJSON.merging([
                    "id": line.id,
                    "date": line.date.timeIntervalSince1970 * 1000,
                    "amount": line.amount,
                    "jobNumber": line.jobNumber,
                    "projectName": line.projectName,
                ]) { _, own in own }
            },
            "timeZone": OrganizationRulebookContext.timeZoneIdentifier,
            "currency": OrganizationRulebookContext.currencyCode,
        ])
    }
}
