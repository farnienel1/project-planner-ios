//
//  Rulebook+WarningDismiss.swift
//  Project Planner
//
//  Rulebook 1.149.0 §5 (docs/RULEBOOK.md; web `lib/canonical/warningCards.ts`): what a dismissed warning is called.
//    - `warningDismissRequest(input)` — the keys a Dismiss covers and the words of the question and the notice.
//    - `warningRemovedNotice({ actorName, request })` — the admins' "Warning dismissed" row.
//    - `qualificationDismissWriteFields(input)` — the `dismissedWarnings` document of an expired qualification.
//  Swift passes the card's own fields and shows or saves the answer; nothing is worded here.
//

import Foundation

/// The admins' "Warning dismissed" row, as `warningRemovedNotice` returned it.
nonisolated struct WarningRemovedNoticeText: Equatable, Sendable {
    var title: String
    var message: String
    /// The card's first warning key (§13 `warning_removed`).
    var relatedId: String?
    /// Nil only when the dismissal had no key: the row then needs an id of its own.
    var dedupeKey: String?
}

extension CanonicalBusinessEngine {
    /// `warningDismissRequest(input)`: `{ kind, label, keys, title, detail }`. Nil when the script did not answer.
    nonisolated static func warningDismissRequest(_ input: [String: Any]) -> [String: Any]? {
        callJSON("warningDismissRequest", arguments: [input]) as? [String: Any]
    }

    /// `warningRemovedNotice({ actorName, request })`. Nil when the script did not answer (nothing is sent then).
    nonisolated static func warningRemovedNotice(actorName: String, request: [String: Any]) -> WarningRemovedNoticeText? {
        let input: [String: Any] = ["actorName": actorName, "request": request]
        guard let row = callJSON("warningRemovedNotice", arguments: [input]) as? [String: Any],
              let title = row["title"] as? String, !title.isEmpty,
              let message = row["message"] as? String, !message.isEmpty else { return nil }
        return WarningRemovedNoticeText(
            title: title,
            message: message,
            relatedId: row["relatedId"] as? String,
            dedupeKey: row["dedupeKey"] as? String
        )
    }

    /// `qualificationDismissWriteFields(input)`: the `dismissedWarnings` document id and its fields. Nil when the
    /// warning cannot be dismissed or the script did not answer.
    nonisolated static func qualificationDismissWriteFields(
        operativeId: String,
        qualificationId: String,
        expiryDayKey: String,
        dismissedByUserId: String
    ) -> (documentId: String, fields: [String: Any])? {
        let input: [String: Any] = [
            "operativeId": operativeId,
            "qualificationId": qualificationId,
            "expiryDayKey": expiryDayKey,
            "dismissedByUserId": dismissedByUserId,
            "platform": "ios",
        ]
        guard let row = callJSON("qualificationDismissWriteFields", arguments: [input]) as? [String: Any],
              let documentId = row["documentId"] as? String, !documentId.isEmpty,
              let fields = row["set"] as? [String: Any] else { return nil }
        return (documentId: documentId, fields: fields)
    }
}

extension Warning {
    /// `warningDismissRequest` for this card. `unbookedRows`: the day's rows a grouped unbooked card clears, so every
    /// row's key is named; without them the card's own people are used. Nil for an expired qualification (its Dismiss
    /// asks nothing and tells nobody).
    nonisolated func dismissRequest(unbookedRows: [Warning] = []) -> [String: Any]? {
        dismissInput(unbookedRows: unbookedRows).flatMap { CanonicalBusinessEngine.warningDismissRequest($0) }
    }

    nonisolated private func dismissInput(unbookedRows: [Warning]) -> [String: Any]? {
        let dayKey = (occurrenceDate ?? clashDate).map { OrganizationRulebookContext.dayKey($0) } ?? ""
        switch type {
        case .operativeBookingClash:
            guard let clash = operativeClash else { return nil }
            return [
                "kind": "operativeClash",
                "resolutionKey": resolutionKey,
                "pairs": clash.approvalPairs.map { ["bookingAId": $0.bookingAId, "bookingBId": $0.bookingBId] },
                "personName": clash.operativeName,
                "dayKey": dayKey,
                "entries": clash.allEntries.map(Self.clashCardEntry),
            ]
        case .managerLocationClash:
            guard let clash = managerClash else { return nil }
            return [
                "kind": "managerClash",
                "personLevel": clash.resolvedPersonKind.rawValue,
                "resolutionKey": resolutionKey,
                "personName": clash.personName,
                "dayKey": dayKey,
                "entries": clash.allEntries.map(Self.clashCardEntry),
            ]
        case .unbookedLabour:
            let rows = unbookedRows.isEmpty ? [self] : unbookedRows
            var people: [[String: Any]] = []
            for row in rows {
                for line in row.unbookedLabour?.names ?? [] {
                    people.append(["id": row.resolutionKey, "operativeName": Self.unbookedName(line)])
                }
            }
            return ["kind": "unbooked", "dayKey": dayKey, "people": people]
        case .annualLeave:
            guard let leave = annualLeave else { return nil }
            return [
                "kind": "leave",
                "row": [
                    "id": resolutionKey,
                    "title": title,
                    "personName": leave.personName,
                    "dayKey": leave.dayKey ?? dayKey,
                    "message": message,
                    "missing": leave.missingRanges.compactMap(Self.clockRange),
                    "missingHours": leave.missingHours,
                ] as [String: Any],
            ]
        case .materialsCutoff:
            guard let order = materialsCutoff else { return nil }
            return [
                "kind": "materials",
                "row": [
                    "id": resolutionKey,
                    "title": title,
                    "projectLabel": "\(order.jobNumber) · \(order.siteName)",
                    "message": message,
                ],
            ]
        case .operativeNotVerified:
            return ["kind": "unverified", "row": ["id": resolutionKey, "message": message]]
        case .qualificationExpiry:
            return nil
        }
    }

    /// One booking of a clash as the rulebook's `ClashCardEntry`.
    nonisolated private static func clashCardEntry(_ entry: ClashTimelineEntry) -> [String: Any] {
        var row: [String: Any] = [
            "bookingId": entry.bookingId.uuidString,
            "locationLabel": entry.locationLabel,
            "timeLabel": entry.timeLabel,
            "startMinutes": entry.startMinutes,
            "endMinutes": entry.endMinutes,
            "hoursLabel": entry.hoursLabel,
            "isSmallWorks": entry.isSmallWorks,
        ]
        if let id = entry.managerBookingId { row["managerBookingId"] = id.uuidString }
        if let jobNumber = entry.jobNumber { row["jobNumber"] = jobNumber }
        if let siteName = entry.siteName { row["siteName"] = siteName }
        return row
    }

    /// The name in an unbooked card's line, "Ann Able (missing 8h)".
    nonisolated private static func unbookedName(_ line: String) -> String {
        guard let range = line.range(of: " (missing ") else { return line }
        return String(line[..<range.lowerBound])
    }

    /// "07:30–11:30" (`missingRanges`, written by the scan) back to its two clock minutes.
    nonisolated private static func clockRange(_ text: String) -> [String: Any]? {
        let ends: [Int] = text.components(separatedBy: "–").compactMap { clock in
            let parts = clock.split(separator: ":").compactMap { Int($0) }
            return parts.count == 2 ? parts[0] * 60 + parts[1] : nil
        }
        guard ends.count == 2 else { return nil }
        return ["start": ends[0], "end": ends[1]]
    }
}
