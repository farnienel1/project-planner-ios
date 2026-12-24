import PDFKit
import XCTest
@testable import Project_Planner

/// RULEBOOK 1.159.0 (P597): the timesheet PDF and the claims report print every amount whole and every note in full, inside
/// the page. Read from the finished PDF.
@MainActor
final class TimesheetPDFLayoutTests: XCTestCase {
    private let longJob = "JOB-2026-ABCDEFGHIJKLMNOPQRSTUVWXYZ-0001"

    override func tearDown() {
        OrganizationRulebookContext.update(from: nil)
        super.tearDown()
    }

    private func makeDocument(currency: String, notes: [String] = [], lines: Int = 1) throws -> PDFDocument {
        var organization = Organization(firestoreDocumentId: "TEST-ORG-PDF", name: "TEST-Company")
        organization.settings.currencyCode = currency
        OrganizationRulebookContext.update(from: organization)
        let items = (0..<lines).map { index in
            InvoiceLineItem(
                lineId: "L\(index)", date: Date(timeIntervalSince1970: 1_793_620_800), jobNumber: longJob,
                projectName: "TEST-Riverside", details: "07:30–16:00", paidHours: 8, payrollBasis: .dayRate,
                // Not the amount: the details print the rate, and the search below must find the line's own amount.
                dayRate: 240, hourlyRate: nil, amount: 12_345.67
            )
        }
        let url = try XCTUnwrap(InvoicePDFBuilder.makePDF(context: InvoicePDFBuilder.Context(
            organizationName: "TEST-Company", userName: "Kit Test", vatNumber: nil, utrNumber: nil,
            generatedAt: Date(timeIntervalSince1970: 1_793_620_800), periodTitle: "Week", periodDateRange: "2 Nov – 8 Nov 2026",
            lineItems: items, totalAmount: 1_234_567.89, rateChangeNotes: notes
        )))
        return try XCTUnwrap(PDFDocument(data: Data(contentsOf: url)))
    }

    func testAnAmountIsNeverCutOrSplitAndTheTotalStaysInItsBox() throws {
        for (currency, amount, total) in [("NOK", "12,345.67", "1,234,567.89"), ("CAD", "CA$12,345.67", "CA$1,234,567.89"), ("GBP", "£12,345.67", "£1,234,567.89")] {
            let document = try makeDocument(currency: currency)
            let page = try XCTUnwrap(document.page(at: 0))
            for (text, right) in [(amount, 595 - 28 - 8), (total, 595 - 28 - 14)] {
                let found = document.findString(text, withOptions: []).first
                let bounds = try XCTUnwrap(found, "\(text) is printed whole").bounds(for: page)
                XCTAssertLessThanOrEqual(bounds.maxX, CGFloat(right) + 1.5, "\(text) ends inside the page")
            }
        }
    }

    func testAnAmountThatFitsKeepsItsPlace() {
        let font = UIFont.systemFont(ofSize: 11.5, weight: .bold)
        let short = PDFFittedText.amount("£240.00", x: 503, width: 56, leftLimit: 312, font: font)
        XCTAssertEqual(short.x, 503)
        XCTAssertEqual(short.font.pointSize, 11.5)
        let long = PDFFittedText.amount("CA$12,345.67", x: 503, width: 56, leftLimit: 312, font: font)
        XCTAssertLessThan(long.x, 503)
        XCTAssertEqual(long.x + PDFFittedText.width("CA$12,345.67", font: long.font), 559, accuracy: 0.01)
        XCTAssertEqual(long.font.pointSize, 11.5, "there is room to the left, so it is not smaller")
        XCTAssertLessThan(PDFFittedText.font("CA$12,345.67", startingAt: font, width: 40).pointSize, 11.5)
    }

    /// Each long note prints whole, and nothing is lost at the foot of a page.
    func testLongRateNotesPrintInFull() throws {
        let long = String(repeating: "The day rate changed part way through this pay run. ", count: 6) + "End"
        for lines in [1, 13] {
            let document = try makeDocument(currency: "GBP", notes: (1...4).map { "Note \($0): \(long)\($0)." }, lines: lines)
            let text = document.string ?? ""
            XCTAssertTrue(text.contains("Rate change notes"))
            for index in 1...4 { XCTAssertTrue(text.contains("End\(index)."), "note \(index) is whole with \(lines) lines") }
        }
    }
}
