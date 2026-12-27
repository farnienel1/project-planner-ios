import XCTest
@testable import Project_Planner

/// RULEBOOK 1.152.0 §39 `toolboxTalksToSign`, 1.157.0 `toolboxRowsStillToSign`: a person with two records is one person.
/// Before, a talk Ann signed under her old invite id still showed as one to sign and one awaited. Expected values checked
/// in node against the packed script.
final class ToolboxTalksToSignTests: XCTestCase {
    private typealias Row = (id: String, issueId: String, userId: String, status: String)
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let rows: [Row] = [
        (id: "A1", issueId: "I1", userId: "ANN", status: "pending"),
        (id: "A2", issueId: "I1", userId: "ANN-OLD", status: "signed"),
        (id: "B1", issueId: "I2", userId: "ANN", status: "pending"),
        (id: "B2", issueId: "I2", userId: "ANN-OLD", status: "pending"),
        (id: "C1", issueId: "I2", userId: "BO", status: "pending"),
        (id: "D1", issueId: "I3", userId: "ANN", status: "pending"),
    ]

    func testOnePersonUnderTwoIds() throws {
        let answer = try XCTUnwrap(CanonicalBusinessEngine.toolboxTalksToSign(
            issues: [
                (id: "I1", publishAt: nil, issuedAt: now),
                (id: "I2", publishAt: nil, issuedAt: now),
                (id: "I3", publishAt: now.addingTimeInterval(3600), issuedAt: now),
            ],
            signatures: rows,
            personIds: ["ann", "ann-old"],
            now: now,
            timeZone: "Europe/London"
        ))
        XCTAssertEqual(answer.count, 1, "I2 once; I3 is not published yet (RULEBOOK 1.188.0)")
        XCTAssertEqual(answer.signatureIds, ["I1": "A2", "I2": "B1"])
    }

    /// A signed RAMS document says the day it was sent, on the company's calendar, as its card and the website do. It said
    /// "W/C", the week of a toolbox talk.
    @MainActor
    func testSignedRamsSaysWhenItWasSent() throws {
        let sent = try XCTUnwrap(CanonicalBusinessEngine.date(fromIso: "2026-12-15T02:00:00Z"))
        func words(_ timeZone: String) -> String? {
            CanonicalBusinessEngine.ramsSentText(issueId: "I1", ramsDocumentId: "R1", issuedAt: sent, timeZone: timeZone)
        }
        XCTAssertEqual(words("Europe/London"), "Sent 15 Dec 2026")
        XCTAssertEqual(words("America/New_York"), "Sent 14 Dec 2026")
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Project Planner/Views/ProjectHealthSafetyView.swift")
        let view = try XCTUnwrap(String(contentsOf: file, encoding: .utf8).components(separatedBy: "private struct HSSignedTalkView: View {").last)
        XCTAssertTrue(view.contains("Text(whenText)"))
        XCTAssertTrue(view.contains("CanonicalBusinessEngine.ramsSentText("))
    }

    /// Point 94: one signature signs every row of that person still to sign; nobody else's, and never one already signed.
    @MainActor
    func testOneSignatureSignsEveryRowOfThePerson() {
        let stored = rows.map { row in
            HSToolboxSignature(
                id: row.id, issueId: row.issueId, userId: row.userId, status: row.status == "signed" ? .signed : .pending,
                readConfirmed: false, signatureImageBase64: nil, signedAt: nil, reminderSentAt: nil
            )
        }
        func ids(_ issueId: String, _ keys: Set<String>) -> [String] {
            ToolboxTalkSigning.rowsToSign(stored, issueId: issueId, myIdKeys: keys).map { stored[$0].id }
        }
        XCTAssertEqual(ids("I2", ["ann", "ann-old"]), ["B1", "B2"])
        XCTAssertEqual(ids("I1", ["ann", "ann-old"]), ["A1"], "A2 keeps its signature")
        XCTAssertEqual(ids("I1", ["ann-old"]), ["A2"])
        XCTAssertEqual(ids("I2", ["cat"]), [])
    }

    /// Point 150: "Sent." only when somebody was reminded; the sender's own row is nobody to remind.
    @MainActor
    func testTheReminderSaysWhenNobodyWasLeft() {
        func words(_ reminded: Int, _ told: Int, _ saved: Bool) -> String? {
            ToolboxTalkSigning.reminderMessage(reminded: reminded, told: told, saved: saved)
        }
        XCTAssertEqual(words(0, 0, false), "No pending recipients to remind.")
        XCTAssertEqual(words(1, 0, true), "No pending recipients to remind.")
        XCTAssertEqual(words(2, 1, true), "Toolbox Reminder Sent.")
        XCTAssertNil(words(2, 0, false), "not saved: the reason is shown instead")
    }

    func testStillWaitedFor() {
        let roster: [[String: Any]] = [
            ["id": "ANN", "email": "ann@example.com", "formerUserIds": ["ANN-OLD"]],
            ["id": "BO", "email": "bo@example.com"],
        ]
        func waiting(_ roster: [[String: Any]], publishedIn seconds: TimeInterval) -> Int? {
            CanonicalBusinessEngine.toolboxTalkAwaitingCount(
                issues: [
                    (id: "I1", publishAt: nil, issuedAt: now), (id: "I2", publishAt: nil, issuedAt: now),
                    (id: "I3", publishAt: now.addingTimeInterval(seconds), issuedAt: now),
                ],
                signatures: rows, roster: roster, now: now
            )
        }
        XCTAssertEqual(waiting(roster, publishedIn: 3600), 3, "not A1, and not D1: that talk is not published yet (1.188.0)")
        XCTAssertEqual(waiting(roster, publishedIn: -3600), 4)
        XCTAssertEqual(waiting([], publishedIn: -3600), 5)
    }
}
