import XCTest
@testable import Project_Planner

/// RULEBOOK 1.141.0: four small rules the app answered itself now come from the script, with the same answers.
@MainActor
final class Rulebook1410SmallRulesTests: XCTestCase {
    private func user(_ id: String, role: UserRole = .manager, permissions: UserPermissions = UserPermissions(), alsoKnownAs: [String] = []) -> AppUser {
        AppUser(
            id: id, email: "\(id)@test.example", organizationId: "TEST-ORG", role: role,
            permissions: permissions, sameEmailUserIds: alsoKnownAs
        )
    }

    func testTheTeamCountLeavesOutTheCreatorUnderAnyId() {
        let roster = [user("TEST-NEW", alsoKnownAs: ["TEST-OLD"]), user("TEST-PAT"), user("TEST-BO")]
        XCTAssertEqual(CanonicalBusinessEngine.onboardingTeamCount(roster, creatorUserId: "test-old"), 2)
        XCTAssertEqual(CanonicalBusinessEngine.onboardingTeamCount(roster, creatorUserId: nil), 3)
        XCTAssertEqual(CanonicalBusinessEngine.onboardingTeamCount([], creatorUserId: "TEST-OLD"), 0)
    }

    func testWhoOpensClientsAndJobTypes() {
        var operativePermissions = UserPermissions()
        operativePermissions.operativeMode = true
        let operative = user("TEST-OP", role: .operative, permissions: operativePermissions).permissionSubject
        let manager = user("TEST-MAN").permissionSubject
        let admin = user("TEST-ADMIN", role: .admin).permissionSubject
        XCTAssertEqual([operative, manager, admin].map { CanonicalBusinessEngine.canOpenClients($0) }, [false, true, true])
        XCTAssertEqual([operative, manager, admin].map { CanonicalBusinessEngine.canOpenJobTypes($0) }, [false, false, true])
        XCTAssertEqual(CanonicalBusinessEngine.canOpenClients(nil), true)
        XCTAssertEqual(CanonicalBusinessEngine.canOpenJobTypes(nil), false)
    }

    func testTheSavedHomeLayoutKeepsItsKey() {
        XCTAssertEqual(LocalLayoutPreferences.quickActionOrderKey(userId: "TEST-UID"), "homeQuickActionOrder.TEST-UID")
        XCTAssertEqual(CanonicalBusinessEngine.homeQuickActionHintStorageKey("TEST-UID"), "homeQuickActionCustomizeHint.TEST-UID")
    }

    func testTheLogoPath() throws {
        XCTAssertEqual(
            try FirebaseBackend.companyLogoPath(organizationId: "TEST-ORG", uid: "TEST-UID", objectName: "TEST-UID_5.png", nowMs: 5),
            "organizations/TEST-ORG/branding/company_logo/TEST-UID_5.png"
        )
        XCTAssertThrowsError(try FirebaseBackend.companyLogoPath(organizationId: "", uid: "TEST-UID", objectName: "a.png", nowMs: 5))
    }
}
