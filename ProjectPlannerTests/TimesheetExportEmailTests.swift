import XCTest
@testable import Project_Planner

/// RULEBOOK 1.142.0 §8: what each pay run's export email carries (`timesheetExportEmailData`) and the message after an
/// export (`timesheetExportSummaryMessage`).
@MainActor
final class TimesheetExportEmailTests: XCTestCase {
    private func email(_ files: [(fileName: String, downloadUrl: String?, byteLength: Int)]) -> TimesheetExportEmailContent? {
        CanonicalBusinessEngine.timesheetExportEmailData(
            periodText: "1 – 15 December 2026", paymentRunStamp: "01.12.26 15.12.26", files: files
        )
    }

    func testTheEmailCarriesTheRunsPDFsAndLinks() throws {
        let both = try XCTUnwrap(email([
            (fileName: "Sam.pdf", downloadUrl: "https://storage.googleapis.com/sam", byteLength: 1000),
            (fileName: "Ann.pdf", downloadUrl: nil, byteLength: 1000),
        ]))
        XCTAssertEqual(both.weekTitle, "1 – 15 December 2026")
        XCTAssertEqual(both.paymentRunStamp, "01.12.26 15.12.26")
        XCTAssertEqual(both.timesheetCount, 2)
        XCTAssertEqual(both.downloadLinks.map { $0.fileName }, ["Sam.pdf"])
        XCTAssertEqual(both.delivery, .attach)
        XCTAssertNil(email([]), "no PDF was built: no email")
    }

    /// The same limits as before (`AppEmailPayload.attachmentsFit`): 80 files and 10 MB in all.
    func testOverTheLimitTheEmailCarriesLinksOrIsNotSent() {
        let big = AppEmailPayload.maxAttachmentBytes + 1
        XCTAssertEqual(email([(fileName: "a.pdf", downloadUrl: "https://storage.googleapis.com/a", byteLength: big)])?.delivery, .linksOnly)
        XCTAssertEqual(email([(fileName: "a.pdf", downloadUrl: nil, byteLength: big)])?.delivery, .tooLarge)
        XCTAssertEqual(email([(fileName: "a.pdf", downloadUrl: nil, byteLength: big - 1)])?.delivery, .attach)
    }

    private func message(_ runs: [TimesheetExportEmailRun]) -> String {
        TimesheetExportMessages.summaryMessage(
            stamped: ["Sam", "Ann", "Joe"], notSent: [], emailProblem: nil, recipientEmail: "boss@x.test", sentCount: 3,
            backupSkipped: [], skipped: [], stampError: nil, emailRuns: runs
        )
    }

    /// Owner 21 Dec, "keep all 7", choice 5: the failed run is named and the runs that were sent are listed.
    func testAFailedRunIsNamedAndTheSentRunsAreListed() {
        XCTAssertEqual(
            message([
                TimesheetExportEmailRun(run: "16 – 30 November 2026", sent: true, count: 2),
                TimesheetExportEmailRun(run: "1 – 15 December 2026", sent: false, count: 1, reason: "email delivery failed"),
            ]),
            "3 exported. Sent: 2 emailed to boss@x.test for filing (16 – 30 November 2026). Couldn't send: the email for 1 – 15 December 2026 (email delivery failed). Open Exported to download any timesheet again."
        )
    }

    func testTheMessageIsUnchangedWhenEveryEmailWentOrThereWasOnlyOne() {
        XCTAssertEqual(
            message([
                TimesheetExportEmailRun(run: "16 – 30 November 2026", sent: true, count: 2),
                TimesheetExportEmailRun(run: "1 – 15 December 2026", sent: true, count: 1),
            ]),
            "3 exported. Sent: 3 emailed to boss@x.test for filing."
        )
        XCTAssertEqual(
            message([TimesheetExportEmailRun(run: "1 – 15 December 2026", sent: false, count: 3, reason: "email delivery failed")]),
            "3 exported. Couldn't send: the email (email delivery failed). Open Exported to download any timesheet again."
        )
    }
}
