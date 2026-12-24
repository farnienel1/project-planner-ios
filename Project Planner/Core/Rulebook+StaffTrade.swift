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
}
