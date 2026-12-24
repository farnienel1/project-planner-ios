//
//  Rulebook+StaffTrade.swift
//  Project Planner
//
//  A person's trade on Add user and Edit user (RULEBOOK §11): who needs one, what an invitation saves, and why an edit
//  is refused. Not the ghost form, whose trade is optional (`ghostCreateError`).
//

import Foundation

extension CanonicalBusinessEngine {
    /// RULEBOOK 1.146.0 §11 `editUserTradeError(before, after)`: why Edit user cannot save the trade, or nil. Only a trade
    /// changed on this screen is judged.
    nonisolated static func editUserTradeError(
        before: (preset: String?, custom: String?),
        after: (preset: String, custom: String)
    ) -> String? {
        let stored: [String: Any] = [
            "tradeTypePreset": RulebookJSON.orNull(before.preset),
            "tradeTypeCustom": RulebookJSON.orNull(before.custom),
        ]
        let edited: [String: Any] = ["tradeTypePreset": after.preset, "tradeTypeCustom": after.custom]
        return callJSON("editUserTradeError", arguments: [stored, edited]) as? String
    }

    /// RULEBOOK 1.147.0 §11 `inviteNeedsTrade(level)`: an operative or a manager, never an admin. Not for the ghost form.
    nonisolated static func inviteNeedsTrade(_ level: RulebookPermissionLevel) -> Bool {
        callJSON("inviteNeedsTrade", arguments: [level.rawValue]) as? Bool ?? (level != .admin)
    }

    /// RULEBOOK 1.160.0 §11 (owner 23 Dec: no trade for an admin, on every app) `inviteTradeFields(level, trade)`: the trade
    /// an invitation saves. Both nil for an admin; the typed trade only with "Other".
    nonisolated static func inviteTradeFields(
        _ level: RulebookPermissionLevel,
        preset: String,
        custom: String
    ) -> (preset: String?, custom: String?) {
        let trade: [String: Any] = ["tradeTypePreset": preset, "tradeTypeCustom": custom]
        let fields = callJSON("inviteTradeFields", arguments: [level.rawValue, trade]) as? [String: Any]
        return (fields?["tradeTypePreset"] as? String, fields?["tradeTypeCustom"] as? String)
    }
}
