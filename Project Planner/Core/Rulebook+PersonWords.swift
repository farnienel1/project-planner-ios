//
//  Rulebook+PersonWords.swift
//  Project Planner
//
//  The words beside a person that both apps show the same way: the trade on Annual leave → Team (RULEBOOK 1.144.0 §9
//  `annualLeaveTeamPersonRow`) and the level labels on Book labour (`personRoleChips`); and the filter of Operatives
//  (RULEBOOK 1.188.0 `peopleFilter`, `PEOPLE_FILTER_SHEETS`) and when Daily Overview may name who is unbooked
//  (`dailyOverviewMayPublish`). Called through `CanonicalBusinessEngine`; nothing is decided here.
//

import Foundation

nonisolated private enum PersonWordsMemo {
    static let trades = RulebookAnswerMemo<String, String>(limit: 512)
    static let chips = RulebookAnswerMemo<String, [String]>(limit: 512)
}

extension CanonicalBusinessEngine {
    /// `annualLeaveTeamPersonRow({ user, operative }).tradeLabel`: the trade of the Operatives row, else "Management" for
    /// a person with the manager switch, else the account's own trade, "General" only with none. Nil when the script did
    /// not answer.
    nonisolated static func annualLeaveTeamTrade(
        manager: Bool,
        userTrade: (preset: String?, custom: String?),
        operativeTrade: (preset: String?, custom: String?)?
    ) -> String? {
        func fields(_ trade: (preset: String?, custom: String?)) -> [String: Any] {
            ["tradeTypePreset": trade.preset ?? "", "tradeTypeCustom": trade.custom ?? ""]
        }
        var user = fields(userTrade)
        user["permissions"] = ["manager": manager]
        var input: [String: Any] = ["user": user]
        if let operativeTrade { input["operative"] = fields(operativeTrade) }
        guard let key = rulebookMemoKey(input) else { return nil }
        return PersonWordsMemo.trades.value(for: key) {
            (callJSON("annualLeaveTeamPersonRow", arguments: [input]) as? [String: Any])?["tradeLabel"] as? String
        }
    }

    /// `personRoleChips(user)`: "Operative" alone for an operative, also when the manager switch is still stored;
    /// otherwise "Manager" and / or "Admin"; "User" for neither. Nil when the script did not answer.
    nonisolated static func personRoleChips(_ subject: [String: Any]) -> [String]? {
        guard let key = rulebookMemoKey(subject) else { return nil }
        return PersonWordsMemo.chips.value(for: key) {
            callJSON("personRoleChips", arguments: [subject]) as? [String]
        }
    }

    /// `dailyOverviewMayPublish` (Android P817 b): whether Daily Overview may name and count who is unbooked — not while
    /// either booking list is still loading and still empty. Nil when the script did not answer.
    nonisolated static func dailyOverviewMayPublish(
        bookingsLoading: Bool,
        bookingCount: Int,
        managerLoading: Bool,
        managerBookingCount: Int
    ) -> Bool? {
        callJSON("dailyOverviewMayPublish", arguments: [[
            "bookingsLoading": bookingsLoading,
            "bookingCount": bookingCount,
            "managerLoading": managerLoading,
            "managerBookingCount": managerBookingCount,
        ] as [String: Any]]) as? Bool
    }

    /// `peopleFilter({ people, field: 'dayRate', text })` for one person: the day rate, or the hourly rate without one, is
    /// exactly the amount typed ("150" is 150.00, never 1,500; "22.5" is 22.50). Nil when the script did not answer.
    nonisolated static func rateIsExactly(dayRate: Double?, hourlyRate: Double?, typed: String) -> Bool? {
        let person: [String: Any] = [
            "dayRate": dayRate.map { $0 as Any } ?? NSNull(),
            "hourlyRate": hourlyRate.map { $0 as Any } ?? NSNull(),
        ]
        let input: [String: Any] = ["people": [person], "field": "dayRate", "text": typed]
        guard JSONSerialization.isValidJSONObject(input),
              let kept = callJSON("peopleFilter", arguments: [input]) as? [Any] else { return nil }
        return !kept.isEmpty
    }

    /// The names of `PEOPLE_FILTER_SHEETS.operatives.pendingFields` ("First Name", "Surname", "Email"). Empty when the
    /// script did not answer.
    nonisolated static var operativesPendingFilterLabels: [String] {
        constant("PEOPLE_FILTER_SHEETS", as: PeopleFilterSheets.self)?.operatives.pendingFields.map(\.label) ?? []
    }
}

nonisolated private struct PeopleFilterSheets: Decodable {
    nonisolated struct Field: Decodable { let label: String }
    nonisolated struct Sheet: Decodable { let pendingFields: [Field] }
    let operatives: Sheet
}
