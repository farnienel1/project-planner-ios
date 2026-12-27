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
    /// The website's PDF font (its two standard fonts), so both apps break a line at the same word.
    static func helvetica(_ size: CGFloat, bold: Bool = false) -> UIFont {
        UIFont(name: bold ? "Helvetica-Bold" : "Helvetica", size: size) ?? .systemFont(ofSize: size, weight: bold ? .bold : .regular)
    }

    /// One line of text whose baseline is `baseline` points from the top of the page, as the website places text.
    static func draw(_ text: String, x: CGFloat, baseline: CGFloat, font: UIFont, color: UIColor) {
        (text as NSString).draw(at: CGPoint(x: x, y: baseline - font.ascender), withAttributes: [.font: font, .foregroundColor: color])
    }

    /// `text` on lines no wider than `width`, broken at spaces; a word longer than a line is split. Never drops a character
    /// (web `wrapPdfText`).
    static func lines(_ text: String, font: UIFont, width: CGFloat) -> [String] {
        func fits(_ line: String) -> Bool { (line as NSString).size(withAttributes: [.font: font]).width <= width }
        var out: [String] = []
        var current = ""
        for word in text.split(whereSeparator: \.isWhitespace).map(String.init) {
            let joined = current.isEmpty ? word : "\(current) \(word)"
            if fits(joined) {
                current = joined
                continue
            }
            if !current.isEmpty { out.append(current) }
            current = word
            while current.count > 1, !fits(current) {
                var cut = current.count - 1
                while cut > 1, !fits(String(current.prefix(cut))) { cut -= 1 }
                out.append(String(current.prefix(cut)))
                current = String(current.dropFirst(cut))
            }
        }
        if !current.isEmpty || out.isEmpty { out.append(current) }
        return out
    }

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
}
