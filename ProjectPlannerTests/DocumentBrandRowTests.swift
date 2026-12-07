import XCTest
import UIKit
@testable import Project_Planner

/// RULEBOOK 1.112.0 §29.1 (owner report 7 Dec: "logo and company name don't align well on site audits. check all
/// other docs"): the iPhone reads the rulebook's brand row (`documentBrandRow`) and never places a logo or company
/// name itself. The logo is fitted within 150 × 44, the name beside it, both centred on one line, the row on the
/// right margin.
@MainActor
final class DocumentBrandRowTests: XCTestCase {
    private func image(_ width: CGFloat, _ height: CGFloat) -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: width, height: height)).image { context in
            UIColor.blue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
    }

    func testWideTallAndNoLogoSitOnOneCentredRowAtTheRightMargin() throws {
        let right: CGFloat = 567
        for (label, logo) in [("wide", image(800, 160)), ("tall", image(240, 420)), ("none", nil)] as [(String, UIImage?)] {
            let row = try XCTUnwrap(DocumentBrandRow.layout(y: 28, right: right, maxWidth: 270, name: "Raccord MEP", logo: logo), label)
            XCTAssertEqual(row.x + row.width, right, accuracy: 0.05, "\(label): the row ends on the right margin")
            XCTAssertEqual(row.lines.map(\.text), ["Raccord MEP"], label)
            let middle = 28 + row.height / 2
            let capMiddle = row.lines[0].baseline - row.nameSize * 0.718 / 2
            XCTAssertEqual(capMiddle, middle, accuracy: 0.05, "\(label): the name is centred on the row")
            if let logo, let box = row.logo {
                XCTAssertLessThanOrEqual(box.width, 150.01, label)
                XCTAssertLessThanOrEqual(box.height, 44.01, label)
                XCTAssertEqual(box.width / box.height, logo.size.width / logo.size.height, accuracy: 0.02, "\(label): aspect kept")
                XCTAssertEqual(box.midY, middle, accuracy: 0.05, "\(label): the logo is centred on the row")
                XCTAssertGreaterThan(row.nameX, box.maxX, "\(label): the name is beside the logo, never under it")
            } else {
                XCTAssertNil(row.logo)
                XCTAssertEqual(row.nameX, row.x, accuracy: 0.05)
            }
        }
    }

    func testOvertimeReportStillMakesAPDFWithTheBrandRow() throws {
        let data = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 595, height: 842)).pdfData { context in
            context.beginPage()
            let row = DocumentBrandRow.layout(y: 28, right: 567, maxWidth: 270, name: "Raccord MEP", logo: image(800, 160))
            XCTAssertNotNil(row)
            row?.draw(logo: image(800, 160), nameColor: .black)
        }
        XCTAssertGreaterThan(data.count, 500)
    }
}
