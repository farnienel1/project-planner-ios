import UIKit

/// RULEBOOK 1.112.0 §29.1 (owner report 7 Dec: "logo and company name don't align well on site audits. check all
/// other docs"): the brand row every document with a company logo draws — the logo fitted within 150 × 44 points
/// (aspect kept) and the company name beside it, vertically centred, hugging the right margin. The rulebook's
/// `documentBrandRow` places it; this file only reads its answer and draws it with UIKit (Helvetica-Bold, as web's
/// pdf-lib), so the overtime, price work / expenses and weekly report PDFs match web's.
extension CanonicalBusinessEngine {
    /// `documentBrandRow({ y, right, maxWidth, name, logo, logoPadding, initialsBadge, nameOverflow })`.
    nonisolated static func documentBrandRow(_ args: [String: Any]) -> [String: Any]? {
        callJSON("documentBrandRow", arguments: [args]) as? [String: Any]
    }
}

/// The rulebook's brand row, ready to draw (top-left origin, points).
struct DocumentBrandRow: Equatable {
    struct Line: Equatable {
        let text: String
        let baseline: CGFloat
    }

    let x: CGFloat
    let width: CGFloat
    let height: CGFloat
    /// The logo picture's box (its aspect ratio) and, with a padding, the tile around it (equal without one).
    let logo: CGRect?
    let tile: CGRect?
    let nameX: CGFloat
    let nameSize: CGFloat
    let lines: [Line]

    /// The row for `name` and `logo` (its size as loaded) with its top at `y`, ending at `right`. Nil when the script
    /// did not answer (the caller then draws no brand row rather than a guessed one).
    /// `logoPadding`: space around the logo on its tile (a document with a dark header draws a white tile, as the site
    /// audit report does).
    nonisolated static func layout(y: CGFloat, right: CGFloat, maxWidth: CGFloat, name: String, logo: UIImage?, logoPadding: CGFloat = 0) -> DocumentBrandRow? {
        var args: [String: Any] = ["y": Double(y), "right": Double(right), "maxWidth": Double(maxWidth), "name": name, "logoPadding": Double(logoPadding)]
        if let logo, logo.size.width > 0, logo.size.height > 0 {
            args["logo"] = ["width": Double(logo.size.width), "height": Double(logo.size.height)]
        }
        guard let row = CanonicalBusinessEngine.documentBrandRow(args) else { return nil }
        return DocumentBrandRow(json: row)
    }

    nonisolated init?(json row: [String: Any]) {
        func number(_ value: Any?) -> CGFloat? { (value as? NSNumber).map { CGFloat(truncating: $0) } }
        func box(_ value: Any?) -> CGRect? {
            guard let b = value as? [String: Any], let x = number(b["x"]), let y = number(b["y"]), let w = number(b["w"]), let h = number(b["h"]) else { return nil }
            return CGRect(x: x, y: y, width: w, height: h)
        }
        guard let x = number(row["x"]), let width = number(row["width"]), let height = number(row["height"]),
              let name = row["name"] as? [String: Any], let nameX = number(name["x"]), let size = number(name["size"]) else { return nil }
        self.x = x
        self.width = width
        self.height = height
        self.logo = box(row["logo"])
        self.tile = box(row["tile"])
        self.nameX = nameX
        self.nameSize = size
        self.lines = ((name["lines"] as? [[String: Any]]) ?? []).compactMap { line in
            guard let text = line["text"] as? String, let baseline = number(line["baseline"]) else { return nil }
            return Line(text: text, baseline: baseline)
        }
    }

    /// Draws the tile (when `tileColor` is given), the logo into its box and each name line on its baseline,
    /// Helvetica-Bold.
    nonisolated func draw(logo image: UIImage?, nameColor: UIColor, tileColor: UIColor? = nil) {
        if let image, let logo {
            if let tileColor, let tile {
                tileColor.setFill()
                UIBezierPath(roundedRect: tile, cornerRadius: 6).fill()
            }
            image.draw(in: logo)
        }
        let font = UIFont(name: "Helvetica-Bold", size: nameSize) ?? .boldSystemFont(ofSize: nameSize)
        for line in lines {
            (line.text as NSString).draw(
                at: CGPoint(x: nameX, y: line.baseline - font.ascender),
                withAttributes: [.font: font, .foregroundColor: nameColor]
            )
        }
    }
}
