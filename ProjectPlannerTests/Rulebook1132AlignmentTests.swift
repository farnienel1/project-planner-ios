import XCTest
@testable import Project_Planner

/// RULEBOOK 1.132.0 (web / iPhone alignment, group 1, owner decisions 20 Dec) through `CanonicalBusinessEngine`.
/// Expected values are the packed script's answers (cross-platform contract `ruleCalls`, 1.132.0).
@MainActor
final class Rulebook1132AlignmentTests: XCTestCase {
    private func adminSubject(sameEmail: [String] = []) -> [String: Any] {
        ["id": "U", "organizationId": "org1", "role": "admin", "adminAccess": true, "sameEmailUserIds": sameEmail]
    }

    // Row 5: no members map flags nobody; a stored empty map flags no admin (1.200.0); a same-email account's entry counts.
    func testAccountTypeSyncStateMembersMapAndSameEmail() throws {
        let noMap = try XCTUnwrap(CanonicalBusinessEngine.accountTypeSyncState(person: adminSubject(), organizationId: "org1", members: nil))
        XCTAssertTrue(noMap.inSync)
        let emptyMap = try XCTUnwrap(CanonicalBusinessEngine.accountTypeSyncState(person: adminSubject(), organizationId: "org1", members: [:]))
        XCTAssertTrue(emptyMap.inSync, "1.200.0: without an entry the account's own rights count, so nothing is missing")
        XCTAssertNil(emptyMap.repair)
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

    // Rulebook 1.155.0 `trialAccessBlocked` / `trialLoginBlockMessage`: the same answers as before.
    @MainActor
    func testTrialRefusalUsesTheRulebook() {
        func company(_ id: String, trial: Bool, created: TimeInterval?) -> OrgMembershipSummary {
            OrgMembershipSummary(
                id: id, name: id, roleInOrg: "admin", isTrial: trial, trialAccessBlocked: false,
                subscriptionHasAccess: true, createdAt: created.map { Date(timeIntervalSince1970: $0) }
            )
        }
        let standard = OrganizationTrialPolicy.blockedLoginMessage
        let trial: [String: Any] = ["subscriptionStatus": "trial", "createdAt": Date()]
        let both = [company("LATER", trial: true, created: 200), company("FIRST", trial: true, created: 100)]
        func refusal(_ id: String, _ data: [String: Any], _ rows: [OrgMembershipSummary]) -> String? {
            OrganizationTrialPolicy.loginBlockMessage(organizationId: id, orgData: data, memberships: rows)
        }
        XCTAssertEqual(refusal("LATER", trial, both), standard, "the second trial does not open")
        XCTAssertNil(refusal("FIRST", trial, both))
        XCTAssertNil(refusal("LATER", ["subscriptionStatus": "active"], both), "a paying company opens")
        XCTAssertNil(refusal("LATER", trial, [both[0], company("PAID", trial: false, created: 50)]))
        XCTAssertEqual(refusal("X", ["accessBlocked": true, "accessBlockedMessage": " Call us "], []), "Call us")
        XCTAssertEqual(OrganizationTrialPolicy.blockedMessage(from: ["trialAccessBlocked": true]), standard)
    }
}
