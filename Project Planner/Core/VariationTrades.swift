//
//  VariationTrades.swift
//  Project Planner
//
//  Shared trade list for variations. Custom trades live on
//  organizations/{orgId}/settings/variationTrades.
//

import Foundation

enum VariationTrades {
    static let standard: [String] = [
        "Electrician",
        "Approved electrician",
        "Electrician's mate",
        "Plumber",
        "Pipefitter",
        "Ductwork fitter",
        "Ventilation fitter",
        "Sheet metal worker",
        "Gas engineer",
        "Refrigeration engineer",
        "Welder",
        "Insulation engineer",
        "BMS engineer",
        "Fire alarm engineer",
        "Sprinkler fitter",
        "Drainage operative",
        "Commissioning engineer",
        "Testing and inspection",
        "Supervisor",
        "Labourer"
    ]

    static let customPickerTitle = "Custom trade…"

    static func mergedPickerOptions(custom: [String]) -> [String] {
        var seen = Set(standard.map { $0.lowercased() })
        var extras: [String] = []
        for trade in custom {
            let trimmed = trade.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            guard seen.insert(key).inserted else { continue }
            extras.append(trimmed)
        }
        extras.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        return standard + extras
    }

    /// The website's words when the variation is saved and a new trade is not.
    static let notAddedMessage = "Variation saved. The new trade was not added to the company list."

    /// Point 58: the trades typed on a variation (`typed`) that go onto the company's list when it is saved: those on one of
    /// its saved labour lines and not offered already.
    static func toSave(typed: [String], lineTrades: [String], custom: [String]) -> [String] {
        func has(_ list: [String], _ trade: String) -> Bool {
            list.contains { $0.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(trade) == .orderedSame }
        }
        let offered = mergedPickerOptions(custom: custom)
        return typed.filter { has(lineTrades, $0) && !has(offered, $0) }
    }
}
