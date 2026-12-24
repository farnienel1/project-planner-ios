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
        XCTAssertEqual(answer.count, 2, "I2 once, and I3, which is scheduled, as before")
        XCTAssertEqual(answer.signatureIds, ["I1": "A2", "I2": "B1"])
    }

    func testStillWaitedFor() {
        let roster: [[String: Any]] = [
            ["id": "ANN", "email": "ann@example.com", "formerUserIds": ["ANN-OLD"]],
            ["id": "BO", "email": "bo@example.com"],
        ]
        XCTAssertEqual(CanonicalBusinessEngine.toolboxStillToSignCount(signatures: rows, roster: roster), 4, "not A1")
        XCTAssertEqual(CanonicalBusinessEngine.toolboxStillToSignCount(signatures: rows, roster: []), 5)
    }
}
