import XCTest
@testable import Project_Planner

/// RULEBOOK 1.111.0 §13 (owner report 7 Dec): people added to an issued toolbox talk ("Send to further operatives",
/// or a scheduled talk's recipients) get one `toolbox_talk_issued` each through `toolboxTalkAddedRecipients`; the
/// first issue (`toolboxTalkRecipients`) and "Remind pending" are unchanged. Expected values checked in node against
/// the packed script (lib/canonical/canonical.test.ts, rulebook 1.111.0).
final class ToolboxTalkAddedRecipientsTests: XCTestCase {
    private let roster: [[String: Any]] = [
        ["id": "MGR", "email": "mgr@example.com", "role": "manager", "isActive": true, "passwordSet": true],
        ["id": "OP1", "email": "op1@example.com", "role": "operative", "isActive": true, "passwordSet": true],
        ["id": "OP2", "email": "op2@example.com", "role": "operative", "isActive": true, "passwordSet": true],
    ]

    func testFirstIssueNotifiesTheChosenPersonOnceAndNeverTheIssuer() {
        XCTAssertEqual(
            CanonicalBusinessEngine.toolboxTalkRecipients(ids: ["MGR", "OP1", "op1"], issuer: ["id": "MGR"], roster: roster),
            ["OP1"]
        )
    }

    func testAddedPeopleAreNotifiedOnceAndExistingRecipientsAreNot() {
        XCTAssertEqual(
            CanonicalBusinessEngine.toolboxTalkAddedRecipients(
                currentIds: ["MGR", "OP1"], addedIds: ["OP2", "op2"], issuer: ["id": "MGR"], roster: roster
            ),
            ["OP2"]
        )
        XCTAssertEqual(
            CanonicalBusinessEngine.toolboxTalkAddedRecipients(
                currentIds: ["MGR", "OP1"], addedIds: ["op1", "MGR"], issuer: ["id": "MGR"], roster: roster
            ),
            []
        )
    }
}
