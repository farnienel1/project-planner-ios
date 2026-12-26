import XCTest
@testable import Project_Planner

/// Owner report 26 Nov: site audit PDFs on web had every photo blank. A photo the PDF cannot draw keeps its grey box,
/// but the share button must say so (never silent); the words match web's `siteAuditPdfPhotosNotice`.
final class SiteAuditPhotoLoadTests: XCTestCase {
    func testNoNoticeWhenEveryPhotoIsDrawn() {
        XCTAssertNil(SiteAuditPDFBuilder.photosNotDrawnNotice(photos: 3, notDrawn: 0))
        XCTAssertNil(SiteAuditPDFBuilder.photosNotDrawnNotice(photos: 0, notDrawn: 0))
    }

    func testNoticeNamesHowManyPhotosAreMissing() {
        let all = SiteAuditPDFBuilder.photosNotDrawnNotice(photos: 6, notDrawn: 6) ?? ""
        XCTAssertTrue(all.contains("all 6 photos could not be loaded and are shown as grey boxes"), all)
        let one = SiteAuditPDFBuilder.photosNotDrawnNotice(photos: 3, notDrawn: 1) ?? ""
        XCTAssertTrue(one.contains("1 of 3 photos could not be loaded and is shown as a grey box"), one)
        let single = SiteAuditPDFBuilder.photosNotDrawnNotice(photos: 1, notDrawn: 1) ?? ""
        XCTAssertTrue(single.contains("the photo could not be loaded and is shown as a grey box"), single)
    }

    func testANonHttpsPhotoAddressIsNotLoaded() async {
        let gs = await SiteAuditPDFBuilder.loadStoredPhoto(urlString: "gs://bucket/organizations/o1/a.jpg")
        XCTAssertNil(gs.image)
        let none = await SiteAuditPDFBuilder.loadStoredPhoto(urlString: nil)
        XCTAssertNil(none.image)
    }

    /// Point 164: a photo that is gone for good is not blamed on the connection.
    func testAPhotoThatIsGoneIsNotBlamedOnTheConnection() {
        for status in [400, 404, 410, 413] {
            XCTAssertTrue(SiteAuditPDFBuilder.StoredPhoto.notLoaded(status: status).neverLoads, "\(status)")
        }
        XCTAssertTrue(SiteAuditPDFBuilder.StoredPhoto.notLoaded(status: 200, drawable: false).neverLoads)
        for status in [401, 403, 408, 500, 503] {
            XCTAssertFalse(SiteAuditPDFBuilder.StoredPhoto.notLoaded(status: status).neverLoads, "\(status)")
        }
        XCTAssertFalse(SiteAuditPDFBuilder.StoredPhoto.notLoaded(status: nil).neverLoads)

        let gone = SiteAuditPDFBuilder.photosNotDrawnNotice(photos: 3, notDrawn: 2, neverLoad: 2) ?? ""
        XCTAssertTrue(gone.contains("2 of 3 photos could not be read (the file is missing"), gone)
        XCTAssertFalse(gone.contains("connection"), gone)
        // One of them can still load: the person is asked to try again, as before.
        let mixed = SiteAuditPDFBuilder.photosNotDrawnNotice(photos: 3, notDrawn: 2, neverLoad: 1) ?? ""
        XCTAssertTrue(mixed.contains("Check the connection and try again."), mixed)
    }
}
