import XCTest
import UIKit
import PDFKit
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

    /// Review of #348: the weekly report's white tile — the rulebook's `tile` is the logo plus its padding.
    func testLogoPaddingGivesATileAroundTheLogo() throws {
        let row = try XCTUnwrap(DocumentBrandRow.layout(y: 14, right: 567, maxWidth: 240, name: "Raccord MEP", logo: image(240, 420), logoPadding: 4))
        let logo = try XCTUnwrap(row.logo), tile = try XCTUnwrap(row.tile)
        XCTAssertEqual(tile.minX, logo.minX - 4, accuracy: 0.05)
        XCTAssertEqual(tile.width, logo.width + 8, accuracy: 0.05)
        XCTAssertEqual(tile.height, logo.height + 8, accuracy: 0.05)
        XCTAssertLessThanOrEqual(row.height, 72, "fits the weekly report's 72-point band")
    }

    /// Row 1.215 (render check 8 Dec): with a wide logo the weekly report's company name is not cut to one word — the
    /// row may use the band to the right of "PROJECT PLANNER / WEEKLY REPORT".
    func testWeeklyReportPrintsAnOrdinaryNameWholeBesideAWideLogo() throws {
        let context = WeeklyReportExportBuilder.Context(
            organizationName: "TEST Raccord MEP Ltd", periodStart: Date(timeIntervalSince1970: 1_762_128_000),
            periodEnd: Date(timeIntervalSince1970: 1_762_646_400), invoicingPeriodLabel: nil, logoImage: image(800, 160),
            sections: [.init(title: "Labour", headers: ["Name"], rows: [["TEST Sam"]], totalRow: nil)], figures: [:]
        )
        let data = try XCTUnwrap(WeeklyReportExportBuilder.makePDF(context: context))
        let text = try XCTUnwrap(PDFDocument(data: data)?.page(at: 0)?.string)
        XCTAssertTrue(text.contains("Ltd"), text)
        XCTAssertFalse(text.contains("…"), text)
    }

    /// Review of #348: only the newest PDF build may write the screen's PDF (a build of the audit before an edit that
    /// finishes late is ignored).
    func testOnlyTheLatestPDFBuildWins() {
        var generations = SiteAuditPDFBuildGeneration()
        let beforeEdit = generations.begin()
        let afterEdit = generations.begin()
        XCTAssertFalse(generations.isLatest(beforeEdit))
        XCTAssertTrue(generations.isLatest(afterEdit))
    }

    /// Review of #348: a kept photo is costed by its decoded size, and sign-out empties the cache.
    func testPhotoCacheCostAndSignOut() {
        let photo = image(1280, 960)
        XCTAssertEqual(SiteAuditPhotoCache.cost(of: photo), Int(1280 * 960 * photo.scale * photo.scale * 4))
        SiteAuditPhotoCache.shared.keep(photo, for: "https://example.test/a.jpg", generation: SiteAuditPhotoCache.shared.generation)
        XCTAssertNotNil(SiteAuditPhotoCache.shared.image(for: "https://example.test/a.jpg"))
        NotificationCenter.default.post(name: .userDidSignOut, object: nil)
        XCTAssertNil(SiteAuditPhotoCache.shared.image(for: "https://example.test/a.jpg"))
    }

    /// Review of #348: a photo whose download started before sign-out or a company switch is not kept when it
    /// arrives afterwards.
    func testPhotoStillDownloadingDuringACompanySwitchIsNotKept() {
        let photo = image(200, 100)
        let key = "https://example.test/in-flight.jpg"
        for name in [Notification.Name.userDidSignOut, .organizationDidLoad, .firebaseAuthUIDChanged] {
            let started = SiteAuditPhotoCache.shared.generation
            NotificationCenter.default.post(name: name, object: nil)
            SiteAuditPhotoCache.shared.keep(photo, for: key, generation: started)
            XCTAssertNil(SiteAuditPhotoCache.shared.image(for: key), "\(name.rawValue)")
        }
        SiteAuditPhotoCache.shared.keep(photo, for: key, generation: SiteAuditPhotoCache.shared.generation)
        XCTAssertNotNil(SiteAuditPhotoCache.shared.image(for: key))
        SiteAuditPhotoCache.shared.removeAll()
    }

    /// Review of #348: each build of the same audit writes its own file (same name for the share sheet), so a late
    /// older build cannot overwrite the newest; a superseded build's folder is deleted, and nothing outside the
    /// builds folder ever is.
    func testEachPDFBuildHasItsOwnFileAndSupersededBuildsAreDeleted() throws {
        let audit = SiteAudit(
            id: UUID(), projectId: UUID(), projectJobNumber: "J100", projectName: "Test site", type: .general,
            customTitle: "Plant room", authorName: "Sam", date: Date(timeIntervalSince1970: 1_765_000_000), items: [],
            createdAt: Date(timeIntervalSince1970: 1_765_000_000), createdByUserId: "sam", visibleToOperatives: true
        )
        func build() throws -> URL {
            try XCTUnwrap(SiteAuditPDFBuilder.makePDF(
                audit: audit, localItems: [], organizationName: "Acme", logoImage: nil, timeZone: "Europe/London"
            ))
        }
        let older = try build()
        let newer = try build()
        XCTAssertNotEqual(older, newer)
        XCTAssertEqual(older.lastPathComponent, newer.lastPathComponent)
        XCTAssertNotEqual(older.deletingLastPathComponent(), newer.deletingLastPathComponent())
        let fm = FileManager.default
        XCTAssertTrue(fm.fileExists(atPath: older.path))
        SiteAuditPDFBuilder.discardBuild(at: older)
        XCTAssertFalse(fm.fileExists(atPath: older.deletingLastPathComponent().path))
        XCTAssertTrue(fm.fileExists(atPath: newer.path))

        let outside = fm.temporaryDirectory.appendingPathComponent("NotABuild-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        let stray = outside.appendingPathComponent("x.pdf")
        try Data("x".utf8).write(to: stray)
        SiteAuditPDFBuilder.discardBuild(at: stray)
        XCTAssertTrue(fm.fileExists(atPath: stray.path))
        try? fm.removeItem(at: outside)
        SiteAuditPDFBuilder.discardBuild(at: newer)
    }
}
