import XCTest
@testable import Project_Planner

/// RULEBOOK 1.132.0 (web / iPhone alignment, group 1, owner decisions 20 Dec) through `CanonicalBusinessEngine`.
/// Expected values are the packed script's answers (cross-platform contract `ruleCalls`, 1.132.0).
@MainActor
final class Rulebook1132AlignmentTests: XCTestCase {
    private func adminSubject(sameEmail: [String] = []) -> [String: Any] {
        ["id": "U", "organizationId": "org1", "role": "admin", "adminAccess": true, "sameEmailUserIds": sameEmail]
    }

    // Row 5: no members map flags nobody; a stored empty map is still judged; a same-email account's entry counts.
    func testAccountTypeSyncStateMembersMapAndSameEmail() throws {
        let noMap = try XCTUnwrap(CanonicalBusinessEngine.accountTypeSyncState(person: adminSubject(), organizationId: "org1", members: nil))
        XCTAssertTrue(noMap.inSync)
        let emptyMap = try XCTUnwrap(CanonicalBusinessEngine.accountTypeSyncState(person: adminSubject(), organizationId: "org1", members: [:]))
        XCTAssertFalse(emptyMap.inSync)
        XCTAssertEqual(emptyMap.repair, .admin)
        let sameEmail = try XCTUnwrap(CanonicalBusinessEngine.accountTypeSyncState(
            person: adminSubject(sameEmail: ["U2"]), organizationId: "org1", members: ["U2": "admin"]
        ))
        XCTAssertTrue(sameEmail.inSync)
        XCTAssertEqual(sameEmail.membersRole, "admin")
    }

    // P31: the hide-list tick and toggle ignore case and the `user:` prefix.
    func testJobHideListReadsIdsWithoutCase() {
        XCTAssertEqual(CanonicalBusinessEngine.jobHiddenFromPerson(["user:OP-1"], personIds: ["op-1"]), true)
        XCTAssertEqual(CanonicalBusinessEngine.hiddenOperativeIdsAfterToggle(["OP-1", "user:op-1", "X"], personIds: ["op-1"], hide: false), ["X"])
        XCTAssertEqual(CanonicalBusinessEngine.hiddenOperativeIdsAfterToggle(["X"], personIds: ["OP-2"], hide: true), ["X", "OP-2"])
    }

    // Row 3: one limit text on both apps.
    func testCatalogueCsvLimitText() {
        XCTAssertEqual(CanonicalBusinessEngine.materialCatalogueCsvLimitText, "max 2 MB · 10,000 items")
    }

    // Switcher trial test: trimmed, without case; Timestamps in the document never stop the rule answering.
    func testTrialPolicyUsesTheRulebook() {
        XCTAssertTrue(OrganizationTrialPolicy.isTrialOrganization(["subscriptionStatus": " Trial ", "createdAt": Date()]))
        XCTAssertFalse(OrganizationTrialPolicy.isTrialOrganization(["subscriptionStatus": "active"]))
        XCTAssertTrue(OrganizationTrialPolicy.isAccessBlocked(["accessBlocked": true]))
    }
}
