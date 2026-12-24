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

    // Rulebook 1.157.0: words and timings the iPhone also typed itself.
    @MainActor
    func testWordsAndTimingsComeFromTheRulebook() throws {
        XCTAssertEqual(MaterialWorkflowStatus.allCases.map(\.displayLabel), ["Draft", "Sent for quote", "Ordered"])
        XCTAssertEqual(CanonicalBusinessEngine.constant("PUSH_TEST_NOTICE_TITLE", as: String.self), "Test notification")
        XCTAssertEqual(
            CanonicalBusinessEngine.constant("PUSH_TEST_NOTICE_MESSAGE", as: String.self),
            "If you can read this on your phone, notifications are working."
        )
        XCTAssertEqual(LastSeenHeartbeat.intervalSeconds, 900)
        XCTAssertEqual(LastSeenHeartbeat.minGapSeconds, 120)
        let instant = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-09-15T13:05:00Z"))
        XCTAssertEqual(VariationWorkbookBuilder.generatedAtText(timeZone: "Europe/London", now: instant), "15 Sept 2026, 14:05")
        XCTAssertEqual(VariationWorkbookBuilder.generatedAtText(timeZone: "America/New_York", now: instant), "15 Sept 2026, 09:05")
    }
}
