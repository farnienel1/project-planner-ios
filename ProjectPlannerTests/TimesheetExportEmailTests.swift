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

    // MARK: Point 13 (26 Dec): an email that was not sent is asked for once more

    /// Answers with `replies` one after another and counts the sends.
    private final class Replies: MaterialRequestEmailTransport {
        struct Reply {
            var status: Int
            var retryAfter: String?
            var body = "{\"error\":\"TEST-refused\"}"
        }
        private var replies: [Reply]
        private(set) var sends = 0

        init(_ replies: [Reply]) { self.replies = replies }

        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            sends += 1
            let reply = replies.count > 1 ? replies.removeFirst() : replies[0]
            let response = HTTPURLResponse(
                url: request.url!, statusCode: reply.status, httpVersion: nil,
                headerFields: reply.retryAfter.map { ["Retry-After": $0] } ?? [:]
            )!
            return (Data(reply.body.utf8), response)
        }
    }

    private func export(_ replies: Replies) async throws -> (error: Error?, waits: [Int]) {
        let request = URLRequest(url: try XCTUnwrap(URL(string: "https://example.test/sendEmail")))
        let transport = TimesheetExportEmailTransport(base: replies)
        var waits: [Int] = []
        let error = await TimesheetExportEmailSend.run(
            transport: transport,
            wait: { ms in waits.append(ms) },
            send: { _ = try await MaterialRequestEmailClient.perform(request, transport: transport) }
        )
        return (error, waits)
    }

    private let sent = Replies.Reply(status: 200, retryAfter: nil, body: "{\"sentCount\":1,\"results\":[{\"id\":\"TEST-1\"}]}")

    func testABusyEmailServiceIsAskedOnceMoreAfterItsWait() async throws {
        let busyThenSent = Replies([Replies.Reply(status: 429, retryAfter: "3"), sent])
        let first = try await export(busyThenSent)
        XCTAssertNil(first.error)
        XCTAssertEqual(first.waits, [3000])
        XCTAssertEqual(busyThenSent.sends, 2)

        let busy = Replies([Replies.Reply(status: 429, retryAfter: "3")])
        let second = try await export(busy)
        XCTAssertEqual(TimesheetExportEmailSend.status(of: try XCTUnwrap(second.error)), 429)
        XCTAssertEqual(busy.sends, 2, "never a third time")

        // Longer than a person would wait: they are told now.
        let long = Replies([Replies.Reply(status: 429, retryAfter: "600")])
        let third = try await export(long)
        XCTAssertNotNil(third.error)
        XCTAssertEqual(long.sends, 1)
    }

    func testAFaultIsAskedAgainAtOnceAndARefusalIsNot() async throws {
        let fault = Replies([Replies.Reply(status: 502, retryAfter: nil), sent])
        let first = try await export(fault)
        XCTAssertNil(first.error)
        XCTAssertEqual(first.waits, [])
        XCTAssertEqual(fault.sends, 2)

        let refused = Replies([Replies.Reply(status: 403, retryAfter: nil)])
        let second = try await export(refused)
        XCTAssertEqual(TimesheetExportEmailSend.status(of: try XCTUnwrap(second.error)), 403)
        XCTAssertEqual(refused.sends, 1)
    }

    /// The rates were read once, when the list opened: a rate changed since then was not in a sheet priced at the export.
    func testTheRatesAreReadAgainWhenExportIsPressed() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let view = try String(contentsOf: root.appendingPathComponent("Project Planner/Views/InvoicingView.swift"), encoding: .utf8)
        func body(_ start: String) throws -> Substring {
            let from = try XCTUnwrap(view.range(of: start), start)
            let to = try XCTUnwrap(view.range(of: "\n    }\n", range: from.upperBound..<view.endIndex), start)
            return view[from.lowerBound..<to.lowerBound]
        }
        let export = try body("private func exportSignedTimesheets() async {")
        let held = try XCTUnwrap(export.range(of: "isExporting = true"))
        let read = try XCTUnwrap(export.range(of: "\n        await loadDayRateHistory()\n"), "whatever was read before")
        let asked = try XCTUnwrap(export.range(of: "if let blocked = payInputsBlockMessage {"))
        XCTAssertLessThan(held.lowerBound, read.lowerBound, "a second press meanwhile does nothing")
        XCTAssertLessThan(read.lowerBound, asked.lowerBound, "a failed read stops the export and says so")
        XCTAssertTrue(try body("private func payInputsBlockForExportedPDF(").contains("|| row.draft.weeklyReportOverride == nil { await loadDayRateHistory() }"))
    }
}
