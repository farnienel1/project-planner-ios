//
//  Rulebook+OwnLeave.swift
//  Project Planner
//
//  RULEBOOK 1.133.0 (web / iPhone alignment, group 2, owner decisions 20 Dec; web `lib/canonical/leaveDecisions.ts`,
//  `leaveReport.ts`): removing your own leave (P300), the decision note's words (P159) and the Annual leave report's
//  earliest day (P29 pt 3). Swift maps the records onto plain strings and shows the answer; no rule is decided here.
//

import Foundation

/// `ownLeaveRowAction`: what a person's own leave row offers.
nonisolated enum RulebookOwnLeaveRowAction: String, Sendable {
    case remove, requestCancellation, none
}

/// `ownLeaveRemoveOutcomeText` outcomes.
nonisolated enum RulebookOwnLeaveRemoveOutcome: String, Sendable {
    case removed, pendingSync, failed
}

/// `OWN_LEAVE_REMOVE_COPY`: the words of removing your own leave (web's words).
nonisolated struct RulebookOwnLeaveRemoveCopy: Decodable, Equatable, Sendable {
    var confirmTitle: String
    var confirmLabel: String
    var keepLabel: String
    var removed: String

    static let fallback = RulebookOwnLeaveRemoveCopy(
        confirmTitle: "Remove this booking?",
        confirmLabel: "Remove",
        keepLabel: "Keep it",
        removed: "Annual leave removed."
    )
}

/// `OTHER_LEAVE_REMOVE_COPY` (RULEBOOK 1.137.0 §9, P411): the words of removing someone else's approved leave.
nonisolated struct RulebookOtherLeaveRemoveCopy: Decodable, Equatable, Sendable {
    var buttonLabel: String
    var confirmTitle: String
    var confirmMessage: String
    var confirmLabel: String
    var keepLabel: String
    var removed: String
    var successTitle: String

    static let fallback = RulebookOtherLeaveRemoveCopy(
        buttonLabel: "Remove this annual leave day",
        confirmTitle: "Remove annual leave?",
        confirmMessage: "Are you sure you want to remove this user's annual leave booking? It has already been approved and booked in.",
        confirmLabel: "Remove",
        keepLabel: "Keep it",
        removed: "Annual leave deleted.",
        successTitle: "Success"
    )
}

extension CanonicalBusinessEngine {
    /// `OTHER_LEAVE_REMOVE_COPY`. Read once.
    nonisolated static let otherLeaveRemoveCopy: RulebookOtherLeaveRemoveCopy =
        constant("OTHER_LEAVE_REMOVE_COPY", as: RulebookOtherLeaveRemoveCopy.self) ?? .fallback

    /// Point 143 (26 Dec) `leaveRowStatus(record).text`: "Awaiting approval", "Approved", "Declined" or, first, "Cancellation
    /// pending", the website's words. The same words here when the script did not answer.
    nonisolated static func leaveRowStatusText(status: HolidayStatus, cancellationRequested: Bool) -> String {
        let record: [String: Any] = ["status": status.rawValue, "cancellationRequested": cancellationRequested]
        if let answer = callJSON("leaveRowStatus", arguments: [record]) as? [String: Any], let text = answer["text"] as? String {
            return text
        }
        if cancellationRequested { return "Cancellation pending" }
        switch status {
        case .pending: return "Awaiting approval"
        case .approved: return "Approved"
        case .rejected: return "Declined"
        }
    }

    /// RULEBOOK 1.133.0 §9 (P300) `ownLeaveRowAction(record, { selfBooks, todayDayKey })`: a self-booker gets Remove
    /// on any record that is not rejected and has not ended before today (organisation day); anyone else
    /// "Request cancellation" on approved leave with no request yet. `none` when the script did not answer, so a
    /// failure never offers a removal.
    nonisolated static func ownLeaveRowAction(
        status: String,
        endDayKey: String,
        cancellationRequested: Bool,
        selfBooks: Bool,
        todayDayKey: String
    ) -> RulebookOwnLeaveRowAction {
        let record: [String: Any] = [
            "status": status,
            "endDayKey": endDayKey,
            "cancellationRequested": cancellationRequested,
        ]
        let options: [String: Any] = ["selfBooks": selfBooks, "todayDayKey": todayDayKey]
        guard let raw = callJSON("ownLeaveRowAction", arguments: [record, options]) as? String else { return .none }
        return RulebookOwnLeaveRowAction(rawValue: raw) ?? .none
    }

    /// RULEBOOK 1.198.0 §9 (owner 26 Dec) `ownLeaveSlotChangeAllowed(record, { selfBooks, viewer })`: whether a person may
    /// change the day part of their own leave. A request that still waits, always; approved leave only for somebody who may
    /// book their own in the open company; approved leave stored under an older id of theirs only for an admin here. Nil
    /// when the packed script does not have the rule yet.
    nonisolated static func ownLeaveSlotChangeAllowed(
        status: String,
        userId: String?,
        operativeId: String?,
        selfBooks: Bool,
        viewer: [String: Any]
    ) -> Bool? {
        var record: [String: Any] = ["status": status]
        if let userId { record["userId"] = userId }
        if let operativeId { record["operativeId"] = operativeId }
        return callJSON("ownLeaveSlotChangeAllowed", arguments: [record, ["selfBooks": selfBooks, "viewer": viewer]]) as? Bool
    }

    /// RULEBOOK 1.160.0 §9 (owner 23 Dec) `leavePhoneLists`: the person's own records in "Upcoming leave" (earliest first)
    /// and "Your requests" (newest first), one row per record, never joined because their days run on. Nil when the
    /// script did not answer.
    nonisolated static func leavePhoneLists(
        _ records: [HolidayBooking],
        selfBooks: Bool,
        todayDayKey: String
    ) -> (upcoming: [HolidayBooking], requests: [HolidayBooking])? {
        let rows: [[String: Any]] = records.enumerated().map { index, record in
            let requested = record.cancellationRequestedAt != nil
                || !(record.cancellationRequestedByUserId ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            return [
                "id": String(index),
                "startDayKey": record.startDayKey,
                "endDayKey": record.endDayKey,
                "startMs": record.startDate.timeIntervalSince1970 * 1000,
                "timeSlot": record.timeSlot.rawValue,
                "status": record.status.rawValue,
                "cancellationRequested": requested,
            ]
        }
        let input: [String: Any] = [
            "records": rows,
            "todayDayKey": todayDayKey,
            "timeZone": OrganizationRulebookContext.timeZoneIdentifier,
            "nonWorkingDayKeys": OrganizationBankHolidays.dayKeys,
            "selfBooks": selfBooks,
        ]
        guard let answer = callJSON("leavePhoneLists", arguments: [input]) as? [String: Any] else { return nil }
        func list(_ key: String) -> [HolidayBooking] {
            let shown = (answer[key] as? [String: Any])?["rows"] as? [[String: Any]] ?? []
            return shown.compactMap { row in
                guard let index = (row["id"] as? String).flatMap({ Int($0) }), records.indices.contains(index) else { return nil }
                return records[index]
            }
        }
        return (list("upcoming"), list("requests"))
    }

    /// `OWN_LEAVE_REMOVE_COPY`. Read once.
    nonisolated static let ownLeaveRemoveCopy: RulebookOwnLeaveRemoveCopy =
        constant("OWN_LEAVE_REMOVE_COPY", as: RulebookOwnLeaveRemoveCopy.self) ?? .fallback

    /// `ownLeaveRemoveOutcomeText(outcome)`: "Annual leave removed." only once the server confirmed it; the pending
    /// sentence while queued; the failed sentence on a refusal.
    nonisolated static func ownLeaveRemoveOutcomeText(_ outcome: RulebookOwnLeaveRemoveOutcome) -> String {
        if let text = callJSON("ownLeaveRemoveOutcomeText", arguments: [outcome.rawValue]) as? String, !text.isEmpty {
            return text
        }
        switch outcome {
        case .removed: return ownLeaveRemoveCopy.removed
        case .pendingSync: return "Saved on this phone. Pending sync — the server has not confirmed it yet."
        case .failed: return "That annual leave could not be removed. Check the connection and try again."
        }
    }

    /// RULEBOOK 1.133.0 §9 (P159) `leaveDecisionNoteText(note)`: "Manager note: Crew covered" for any status; '' when
    /// the note is blank.
    nonisolated static func leaveDecisionNoteText(_ note: String?) -> String {
        let trimmed = (note ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if let text = callJSON("leaveDecisionNoteText", arguments: [trimmed]) as? String { return text }
        let label = constant("LEAVE_DECISION_NOTE_LABEL", as: String.self) ?? "Manager note"
        return "\(label): \(trimmed)"
    }

    /// RULEBOOK 1.133.0 §9 (P29 pt 3) `leaveReportFirstDayKey({ employmentStartDayKey, records, todayDayKey })`: the
    /// earlier of the person's start date and their oldest leave record, else today. Nil when the script did not
    /// answer.
    nonisolated static func leaveReportFirstDayKey(
        employmentStartDayKey: String?,
        recordStartDayKeys: [String],
        todayDayKey: String
    ) -> String? {
        let input: [String: Any] = [
            "employmentStartDayKey": employmentStartDayKey.map { $0 as Any } ?? NSNull(),
            "records": recordStartDayKeys.map { ["startDayKey": $0] },
            "todayDayKey": todayDayKey,
        ]
        return callJSON("leaveReportFirstDayKey", arguments: [input]) as? String
    }
}
