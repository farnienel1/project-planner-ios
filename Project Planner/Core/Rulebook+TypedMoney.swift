//
//  Rulebook+TypedMoney.swift
//  Project Planner
//
//  RULEBOOK 1.181.0 §4.2 (P778, P497; web `lib/canonical/typedMoney.ts`): money as a person types it. Every pay rate and
//  every amount typed in a form is read by `typedMoney`; Swift only passes the text on and shows the answer.
//

import Foundation
import UIKit

/// What a money field passes on (`moneyFieldValue`): the stored amount while the field still shows it, else what was typed.
nonisolated enum RulebookMoneyValue: Equatable, Sendable {
    case typed(String)
    case stored(Double)

    /// The value as the script reads it: a text is read by `typedMoney`, a number as it is.
    var json: Any {
        switch self {
        case .typed(let text): return text
        case .stored(let amount): return amount
        }
    }
}

/// `typedMoney(typed)`: the amount (nil for an empty field), or the sentence to show when the text cannot be read.
nonisolated struct RulebookTypedMoney: Equatable, Sendable {
    let amount: Double?
    let error: String?
}

extension CanonicalBusinessEngine {
    /// `TYPED_MONEY_UNCLEAR_MESSAGE`.
    nonisolated static var typedMoneyUnclearMessage: String {
        constant("TYPED_MONEY_UNCLEAR_MESSAGE", as: String.self) ?? "Type the amount like 1250, 1,250 or 1,250.50."
    }

    /// `timesheetReviewAmountTyped(typed)` (RULEBOOK 1.190.0 §8): what the line manager typed in the ⚙ box. `error` is
    /// what to show, with nothing saved; an empty box has one too. The older reading when the script did not answer.
    nonisolated static func timesheetReviewAmountTyped(_ typed: String) -> RulebookTypedMoney {
        guard let answer = callJSON("timesheetReviewAmountTyped", arguments: [typed]) as? [String: Any] else { return typedMoney(typed) }
        return RulebookTypedMoney(amount: (answer["amount"] as? NSNumber)?.doubleValue, error: answer["error"] as? String)
    }

    /// `moneyFieldValue(typed, stored)`: `stored` is the amount the field was opened with (nil on a new form).
    nonisolated static func moneyFieldValue(_ typed: String, stored: Double?) -> RulebookMoneyValue {
        guard let stored, stored.isFinite else { return .typed(typed) }
        let answer = callJSON("moneyFieldValue", arguments: [typed, stored])
        return answer is NSNumber ? .stored(stored) : .typed(typed)
    }

    /// `typedMoney(moneyFieldValue(typed, stored))`: a money field read for a check or a save.
    nonisolated static func typedMoney(_ typed: String, stored: Double? = nil) -> RulebookTypedMoney {
        typedMoney(moneyFieldValue(typed, stored: stored))
    }

    /// `typedMoney(value)`. When the script did not answer, plain digits with a point are read as before and anything else
    /// (a comma above all) is refused: never a wrong amount.
    nonisolated static func typedMoney(_ value: RulebookMoneyValue) -> RulebookTypedMoney {
        if let answer = callJSON("typedMoney", arguments: [value.json]) as? [String: Any] {
            return RulebookTypedMoney(amount: (answer["amount"] as? NSNumber)?.doubleValue, error: answer["error"] as? String)
        }
        switch value {
        case .stored(let amount):
            return RulebookTypedMoney(amount: amount, error: nil)
        case .typed(let typed):
            let text = typed.replacingOccurrences(of: OrgMoney.symbol(), with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { return RulebookTypedMoney(amount: nil, error: nil) }
            guard text.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ".") }), let amount = Double(text) else {
                return RulebookTypedMoney(amount: nil, error: typedMoneyUnclearMessage)
            }
            return RulebookTypedMoney(amount: amount, error: nil)
        }
    }

    /// The text a money field opens with: `usual`, the form's own text ("200.00"), when it is exactly the stored amount,
    /// else the stored amount in full ("18.375"), as `moneyFieldValue` compares it. So nothing is rounded by opening a form.
    nonisolated static func moneyFieldText(_ stored: Double, usual: String) -> String {
        guard stored.isFinite, typedMoney(.typed(usual)).amount != stored else { return usual }
        let text = "\(stored)"
        // "1e-05": written out, as the rule's own text of a number is.
        if text.contains("e") { return Decimal(string: text).map { "\($0)" } ?? text }
        return text.hasSuffix(".0") ? String(text.dropLast(2)) : text
    }
}

// MARK: - The keyboard of a money field

extension UIKeyboardType {
    /// Point 28 (26 Dec): the number pad, or the full keyboard on a phone whose region writes "18,50": its number pad has a
    /// comma and no full stop, and `typedMoney` reads pence after a full stop only.
    static var money: UIKeyboardType { forMoney(decimalSeparator: Locale.autoupdatingCurrent.decimalSeparator) }

    static func forMoney(decimalSeparator: String?) -> UIKeyboardType {
        (decimalSeparator ?? ".") == "." ? .decimalPad : .numbersAndPunctuation
    }
}
