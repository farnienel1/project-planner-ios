//
//  Rulebook+TimesheetTexts.swift
//  Project Planner
//
//  Words and one display choice the timesheet and claims screens used to keep a copy of. The same words and figures as
//  before: each is the rulebook's own (1.139.0, 1.150.0, 1.154.0).
//

import Foundation

extension CanonicalBusinessEngine {
    /// RULEBOOK 1.139.0 §13 `timesheetSubmittedNotice`: the title and message a reviewer gets when a person signs. The
    /// row's id stays `TimesheetSignatureNotices.pendingNoticeId` (the same key). Nil when the script did not answer.
    nonisolated static func timesheetSubmittedNoticeText(
        subject: [String: Any],
        recipientId: String,
        periodStartDayKey: String
    ) -> (title: String, message: String)? {
        let input: [String: Any] = [
            "subject": subject,
            "recipientId": recipientId,
            "periodStartDayKey": periodStartDayKey,
        ]
        return noticeText(callJSON("timesheetSubmittedNotice", arguments: [input]))
    }

    /// RULEBOOK 1.139.0 §25 `bookingHoursChangedNotice`: the title and message when someone changes, or removes, the
    /// hours of their own booking. Nil when the script did not answer.
    nonisolated static func bookingHoursChangedNoticeText(
        owner: [String: Any],
        bookingId: String,
        dayKey: String,
        jobNumber: String,
        removed: Bool
    ) -> (title: String, message: String)? {
        let booking: [String: Any] = ["id": bookingId, "dayKey": dayKey, "jobNumber": jobNumber]
        let input: [String: Any] = ["owner": owner, "booking": booking, "removed": removed]
        return noticeText(callJSON("bookingHoursChangedNotice", arguments: [input]))
    }

    nonisolated private static func noticeText(_ json: Any?) -> (title: String, message: String)? {
        guard let row = json as? [String: Any],
              let title = row["title"] as? String,
              let message = row["message"] as? String else { return nil }
        return (title: title, message: message)
    }

    /// RULEBOOK 1.150.0 §8 `timesheetLineAmountShown`: the amount a line shows, and the old amount struck through beside
    /// it (`was`) when the line manager's decision changed it. The line's own amount alone when the script did not answer.
    nonisolated static func timesheetLineAmountShown(
        amount: Double,
        paidAmount: Double,
        decision: String,
        decisionsApply: Bool
    ) -> (amount: Double, was: Double?) {
        let input: [String: Any] = [
            "amount": amount,
            "paidAmount": paidAmount,
            "decision": decision,
            "decisionsApply": decisionsApply,
        ]
        guard let row = callJSON("timesheetLineAmountShown", arguments: [input]) as? [String: Any],
              let shown = (row["amount"] as? NSNumber)?.doubleValue else { return (amount: amount, was: nil) }
        return (amount: shown, was: (row["was"] as? NSNumber)?.doubleValue)
    }

    /// RULEBOOK 1.154.0 §26 `claimEvidenceHeadingText({ kind })`: "Evidence (at least one)" for an expense, "Evidence
    /// (optional)" for price work.
    nonisolated static func claimEvidenceHeadingText(isExpense: Bool) -> String {
        let input: [String: Any] = ["kind": isExpense ? "expense" : "priceWork"]
        return callJSON("claimEvidenceHeadingText", arguments: [input]) as? String ?? claimEvidenceHeading
    }

    /// RULEBOOK 1.154.0 §26 `payeClaimReportNotice` as a phone says it (`delivery: "shared"`).
    nonisolated static func payeClaimReportNotice(pdfMade: Bool, notDrawn: Int) -> String {
        let input: [String: Any] = ["pdfMade": pdfMade, "notDrawn": notDrawn, "delivery": "shared"]
        return callJSON("payeClaimReportNotice", arguments: [input]) as? String ?? payeClaimReportPDFFailedMessage
    }

    /// RULEBOOK 1.154.0 §26 `payeClaimEvidencePagesText(pages)`: the line on an evidence page before a PDF's own pages.
    nonisolated static func payeClaimEvidencePagesText(_ pages: Int) -> String {
        callJSON("payeClaimEvidencePagesText", arguments: [pages]) as? String ?? ""
    }
}

/// One inbox row of `timesheetSignedNotices` or `timesheetDeclinedEntryNotices`.
nonisolated struct RulebookTimesheetSignedNotice: Equatable, Sendable {
    var id: String
    var type: String
    var title: String
    var message: String
    var userId: String
    /// Whose timesheet it is, and its pay run: a tap opens that sheet.
    var deepLinkUserId: String?
    var deepLinkWeekStart: Date?
}

extension CanonicalBusinessEngine {
    /// RULEBOOK 1.181.0 §13 (P671) `timesheetSignedNotices(input)` (`TimesheetSignatureNotices.signedNotices`), in order.
    /// Empty when the script did not answer.
    nonisolated static func timesheetSignedNotices(_ input: [String: Any]) -> [RulebookTimesheetSignedNotice] {
        timesheetNoticeRows("timesheetSignedNotices", input)
    }

    /// RULEBOOK 1.190.0 §13 `timesheetDeclinedEntryNotices(input)` (`TimesheetSignatureNotices.declinedEntryNotices`). Empty
    /// when there is nobody to tell, or the script did not answer.
    nonisolated static func timesheetDeclinedEntryNotices(_ input: [String: Any]) -> [RulebookTimesheetSignedNotice] {
        timesheetNoticeRows("timesheetDeclinedEntryNotices", input)
    }

    nonisolated private static func timesheetNoticeRows(_ function: String, _ input: [String: Any]) -> [RulebookTimesheetSignedNotice] {
        let rows = callJSON(function, arguments: [input]) as? [[String: Any]] ?? []
        return rows.compactMap { row in
            guard let id = row["id"] as? String, let type = row["type"] as? String, let userId = row["userId"] as? String else { return nil }
            return RulebookTimesheetSignedNotice(
                id: id,
                type: type,
                title: row["title"] as? String ?? "",
                message: row["message"] as? String ?? "",
                userId: userId,
                deepLinkUserId: row["deepLinkUserId"] as? String,
                deepLinkWeekStart: (row["deepLinkWeekStartMs"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
            )
        }
    }
}

extension AppUser {
    /// `NoticePerson`: the person as the notice rules name them. `RulebookPeople.person` carries no name.
    var noticePerson: [String: Any] {
        ["id": id, "firstName": firstName, "surname": surname, "email": email]
    }
}
