//
//  PDFFittedText.swift
//  Project Planner
//
//  RULEBOOK 1.159.0 (P597): on the timesheet PDF and the price work / expenses report money is never cut off or split
//  over two lines, and a long value is drawn smaller rather than lost. The same measures as web
//  `lib/timesheets/invoicePdf.ts` (`moneyText`, `fitPdfLines`). Drawing only: no figure is worked out here.
//

import UIKit

enum PDFFittedText {
    static func width(_ text: String, font: UIFont) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }

    /// Where an amount is drawn: at `x` when it fits `width`; a wider one ends at the same right edge, may start as far
    /// left as `leftLimit`, and is drawn smaller only when that is not enough.
    static func amount(_ text: String, x: CGFloat, width: CGFloat, leftLimit: CGFloat, font: UIFont) -> (x: CGFloat, font: UIFont) {
        guard Self.width(text, font: font) > width else { return (x, font) }
        let right = x + width
        let drawn = Self.font(text, startingAt: font, width: max(width, right - leftLimit))
        return (right - Self.width(text, font: drawn), drawn)
    }

    /// The largest size of `font` (its own at most) at which `text` fits `width` on one line.
    static func font(_ text: String, startingAt font: UIFont, width: CGFloat) -> UIFont {
        var drawn = font
        while Self.width(text, font: drawn) > width, drawn.pointSize > 4 {
            drawn = drawn.withSize(drawn.pointSize - 0.5)
        }
        return drawn
    }

    /// The largest size of `font` (its own at most) at which `text`, wrapped to `width`, is no higher than `height`.
    static func font(_ text: String, startingAt font: UIFont, width: CGFloat, height: CGFloat) -> UIFont {
        var drawn = font
        while Self.height(text, font: drawn, width: width) > height, drawn.pointSize > 4 {
            drawn = drawn.withSize(drawn.pointSize - 0.5)
        }
        return drawn
    }

    static func height(_ text: String, font: UIFont, width: CGFloat) -> CGFloat {
        guard !text.isEmpty else { return 0 }
        return ceil((text as NSString).boundingRect(
            with: CGSize(width: width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font],
            context: nil
        ).height)
    }
}
