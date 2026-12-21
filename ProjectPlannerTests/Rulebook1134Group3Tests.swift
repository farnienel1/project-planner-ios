import XCTest
import UIKit
@testable import Project_Planner

/// RULEBOOK 1.134.0 (web / iPhone alignment group 3, rows 10–15) through `CanonicalBusinessEngine`. Every expected value
/// was checked with `npx tsx` against web `lib/canonical/index` (rulebook 1.134.0, packed sha256 c29da4bd…8dcf).
@MainActor
final class Rulebook1134Group3Tests: XCTestCase {
    // MARK: Row 15 — pay-run dates

    func testPaymentRunPeriodText() {
        XCTAssertEqual(CanonicalBusinessEngine.paymentRunPeriodText(startDayKey: "2026-12-01", endDayKey: "2026-12-15"), "1 – 15 December 2026")
        XCTAssertEqual(
            CanonicalBusinessEngine.paymentRunPeriodText(startDayKey: "2026-11-16", endDayKey: "2026-12-15"),
            "16 November – 15 December 2026"
        )
        XCTAssertEqual(
            CanonicalBusinessEngine.paymentRunPeriodText(startDayKey: "2026-12-16", endDayKey: "2027-01-15"),
            "16 December 2026 – 15 January 2027"
        )
        XCTAssertNil(CanonicalBusinessEngine.paymentRunPeriodText(startDayKey: "2026-12-1", endDayKey: "2026-12-15"))
    }

    // MARK: Row 10 — one email per pay run

    func testTimesheetExportEmailBatchesGroupsByRunOldestFirst() throws {
        let batches = try XCTUnwrap(CanonicalBusinessEngine.timesheetExportEmailBatches([
            (startDayKey: "2026-12-16", endDayKey: "2026-12-31"),
            (startDayKey: "2026-12-01", endDayKey: "2026-12-15"),
            (startDayKey: "2026-12-16", endDayKey: "2026-12-31"),
            (startDayKey: "bad", endDayKey: "2026-12-31"),
        ]))
        XCTAssertEqual(batches, [
            TimesheetExportEmailBatch(startDayKey: "2026-12-01", endDayKey: "2026-12-15", periodText: "1 – 15 December 2026", indexes: [1]),
            TimesheetExportEmailBatch(startDayKey: "2026-12-16", endDayKey: "2026-12-31", periodText: "16 – 31 December 2026", indexes: [0, 2]),
        ])
    }

    // MARK: Row 11 — Export waits for pay

    func testTimesheetExportPayWait() throws {
        let loading = try XCTUnwrap(CanonicalBusinessEngine.timesheetExportPayWait(["ready", "loading", "failed"]))
        XCTAssertTrue(loading.wait)
        XCTAssertEqual(loading.message, "Loading pay details…")
        let failedOnly = try XCTUnwrap(CanonicalBusinessEngine.timesheetExportPayWait(["ready", "failed"]))
        XCTAssertFalse(failedOnly.wait, "a person whose pay could not be read does not hold the others")
        XCTAssertNil(failedOnly.message)
        XCTAssertEqual(CanonicalBusinessEngine.timesheetExportPayLoadingMessage, "Loading pay details…")
        XCTAssertEqual(PrivatePayOverlayReadiness.loadingMessage, "Loading pay details…")
    }

    // MARK: Row 12 — claim evidence photos

    func testClaimEvidencePhotoStampTextIsTheOrganisationZone() {
        let winter = Date(timeIntervalSince1970: 1_797_861_900) // 2026-12-21 14:05 UTC
        XCTAssertEqual(CanonicalBusinessEngine.claimEvidencePhotoStampText(at: winter, timeZone: "Europe/London"), "21 Dec 2026, 14:05")
        let summer = Date(timeIntervalSince1970: 1_782_911_100) // 2026-07-01 13:05 UTC = 14:05 BST
        XCTAssertEqual(CanonicalBusinessEngine.claimEvidencePhotoStampText(at: summer, timeZone: "Europe/London"), "1 Jul 2026, 14:05")
    }

    func testClaimEvidencePhotoEncodeAttemptsAndScale() throws {
        let large = try XCTUnwrap(CanonicalBusinessEngine.claimEvidencePhotoEncodeAttempts(width: 4032, height: 3024))
        XCTAssertEqual(large.count, 30)
        XCTAssertEqual(Array(large.prefix(7)), [
            ClaimEvidencePhotoEncodeAttempt(longEdge: 2560, quality: 0.85),
            ClaimEvidencePhotoEncodeAttempt(longEdge: 2560, quality: 0.6),
            ClaimEvidencePhotoEncodeAttempt(longEdge: 2560, quality: 0.45),
            ClaimEvidencePhotoEncodeAttempt(longEdge: 2560, quality: 0.3),
            ClaimEvidencePhotoEncodeAttempt(longEdge: 2560, quality: 0.2),
            ClaimEvidencePhotoEncodeAttempt(longEdge: 2560, quality: 0.12),
            ClaimEvidencePhotoEncodeAttempt(longEdge: 1920, quality: 0.85),
        ])
        let small = try XCTUnwrap(CanonicalBusinessEngine.claimEvidencePhotoEncodeAttempts(width: 800, height: 600))
        XCTAssertEqual(small.map(\.longEdge), Array(repeating: 800, count: 6) + Array(repeating: 600, count: 6))
        XCTAssertEqual(CanonicalBusinessEngine.claimEvidencePhotoStampScale(longEdge: 2560), 2)
        XCTAssertEqual(CanonicalBusinessEngine.claimEvidencePhotoStampScale(longEdge: 640), 1)
        XCTAssertEqual(CanonicalBusinessEngine.claimEvidencePhotoTargetBytes, 2_621_440)
    }

    func testClaimEvidencePhotoJPEGIsAtMost2560AndUnderTarget() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: 3000, height: 2000), format: format).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 3000, height: 2000))
        }
        let data = try StorageUploadPolicy.claimEvidencePhotoJPEG(
            image,
            maxBytes: StorageUploadPolicy.standardMaxBytes,
            at: Date(timeIntervalSince1970: 1_797_861_900),
            encodeFailedMessage: "unreadable",
            oversizedMessage: "too large"
        )
        XCTAssertLessThanOrEqual(data.count, 2_621_440)
        let decoded = try XCTUnwrap(UIImage(data: data))
        XCTAssertEqual(max(decoded.size.width * decoded.scale, decoded.size.height * decoded.scale), 2560, accuracy: 1)
    }

    // MARK: Row 13 — a claim report saved without its PDF

    func testClaimReportPDFFailedMessage() {
        XCTAssertEqual(CanonicalBusinessEngine.payeClaimReportPDFFailedMessage, "The report was saved but the PDF could not be made.")
        XCTAssertEqual(PayeClaimReportPDF.notice(PayeClaimReportPDF.Made(url: nil, notDrawn: 0)), "The report was saved but the PDF could not be made.")
    }

    // MARK: Row 14 — a person's name in a notice

    func testNoticePersonName() {
        XCTAssertEqual(CanonicalBusinessEngine.noticePersonName(firstName: "Jo", surname: "Lee", email: "jo@x.com"), "Jo Lee")
        XCTAssertEqual(CanonicalBusinessEngine.noticePersonName(firstName: "", surname: "", email: "jo@x.com"), "jo@x.com")
        XCTAssertEqual(CanonicalBusinessEngine.noticePersonName(firstName: "", surname: "", email: ""), "Someone")
        XCTAssertEqual(CanonicalBusinessEngine.noticePersonUnknownName, "Someone")
    }
}
