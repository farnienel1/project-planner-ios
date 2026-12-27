import XCTest
@testable import Project_Planner

/// RULEBOOK 1.130.0 §14 `organizationOpenDecision`: a company that is not the person's own opens with what it says they are
/// there, never with the rights of their own company, and follows a change made there by itself.
@MainActor
final class VisitedCompanyTests: XCTestCase {
    private let home = "TEST-A"
    private let open = "TEST-B"
    private let refused = "Couldn't load your account in this company. Check the connection and try again."
    private let notMember = "You're not a member of this company."

    private func opening(
        _ membership: VisitAnswer.Read, _ organization: VisitAnswer.Read, home: String? = "TEST-A", organizationId: String = "TEST-B"
    ) -> CompanyOpening {
        VisitAnswer(membershipRead: membership, organizationRead: organization)
            .opening(userId: "U1", organizationId: organizationId, homeOrganizationId: home)
    }

    private func company(listed role: String? = nil, creator: String = "U9") -> [String: Any] {
        ["name": "TEST-B", "creatorUserId": creator, "members": role.map { ["U1": $0] } ?? [String: String]()]
    }

    func testNothingReadIsRefusedWithTheOwnersSentence() {
        XCTAssertEqual(opening(.nothing, .nothing), .refuse(refused))
        XCTAssertEqual(opening(.nothing, .server(company())), .refuse(refused), "their membership was not read")
        XCTAssertEqual(opening(.server(nil), .nothing), .refuse(refused), "the company's list was not read")
    }

    func testAMembershipOrTheListOpensItAlsoFromThisPhone() {
        let membership: [String: Any] = ["role": "operative", "accountActive": true]
        XCTAssertEqual(opening(.server(membership), .nothing), .open)
        XCTAssertEqual(opening(.phone(membership), .nothing), .open, "without a signal it opens as always")
        XCTAssertEqual(opening(.nothing, .server(company(listed: "operative"))), .open)
        XCTAssertEqual(opening(.nothing, .phone(company(listed: "admin"))), .open)
        XCTAssertEqual(opening(.server(nil), .server(company(creator: "U1"))), .open)
        XCTAssertEqual(opening(.phone(membership), .refused(phone: nil)), .open)
    }

    func testSomebodyWhoIsNotAMemberIsToldSo() {
        XCTAssertEqual(opening(.server(nil), .server(company())), .refuse(notMember))
        XCTAssertEqual(opening(.server(["role": "admin", "status": "pending"]), .server(company())), .refuse(notMember))
        // Taken out: the company does not let them read it, and this phone's copy still lists them.
        XCTAssertEqual(opening(.server(nil), .refused(phone: company(listed: "admin"))), .refuse(notMember))
        // Not asked with a valid sign-in yet: this phone's copy still opens it.
        XCTAssertEqual(opening(.refused(phone: nil), .refused(phone: company(listed: "admin"))), .open)
    }

    func testTheirOwnCompanyIsNeverAsked() {
        XCTAssertEqual(opening(.nothing, .nothing, home: home, organizationId: home), .open)
        XCTAssertEqual(opening(.nothing, .nothing, home: home, organizationId: "test-a"), .open)
    }

    /// Super Admin at home, operative at home, and switched off at home: nobody has a right before this company has answered.
    func testBeforeTheAnswerNobodyHasTheRightsOfTheirOwnCompany() {
        let everything = UserPermissions(
            adminAccess: true, manager: true, operatives: true, qualifications: true, materials: true, projects: true,
            smallWorks: true, annualLeaveSelfBook: true, timesheetSelfSign: true, weeklyReports: true, subContractors: true
        )
        for (role, permissions, active) in [
            (UserRole.admin, everything, true),
            (UserRole.operative, UserPermissions(operativeMode: true), true),
            (UserRole.admin, everything, false),
        ] {
            var user = AppUser(
                id: "U1", email: "test@example.com", organizationId: home, role: role, firstName: "Test", surname: "Person",
                passwordSet: true, permissions: permissions
            )
            user.isSuperAdmin = role == .admin
            user.isActive = active
            let shown = user.notOpened(organizationId: open)
            XCTAssertEqual(shown.organizationId, open)
            XCTAssertEqual(shown.permissions, UserPermissions(dailyOverview: false, siteAudit: false, wholesalersOrderHistory: false))
            XCTAssertFalse(shown.isSuperAdmin)
            XCTAssertTrue(shown.isActive, "switched off in their own company says nothing here")
            XCTAssertTrue(shown.isProvisional, "nothing is worked out from it")
            XCTAssertEqual(shown.firstName, "Test")
        }
    }

    func testOnlyAChangeOfTheMembershipIsNews() {
        let operative: [String: Any] = ["role": "operative", "permissions": ["projects": false]]
        var memo = OwnMembershipMemo(known: .server(operative))
        XCTAssertFalse(memo.isNews(operative, fromCache: true))
        XCTAssertFalse(memo.isNews(operative, fromCache: false))
        XCTAssertTrue(memo.isNews(["role": "operative", "permissions": ["projects": true]], fromCache: false), "a toggle")
        XCTAssertTrue(memo.isNews(["role": "operative", "accountActive": false], fromCache: false), "switched off")
        XCTAssertFalse(memo.isNews(nil, fromCache: true), "no copy on this phone is no answer")
        XCTAssertTrue(memo.isNews(nil, fromCache: false), "taken out")
        XCTAssertFalse(memo.isNews(nil, fromCache: false))

        // The company could not be opened: whatever is heard first asks it again.
        for known in [nil, VisitAnswer.Read.nothing] {
            var waiting = OwnMembershipMemo(known: known)
            XCTAssertFalse(waiting.isNews(nil, fromCache: true))
            XCTAssertTrue(waiting.isNews(operative, fromCache: false))
        }
    }

    /// The first drawing, the live copy and the shell all go through the same decision.
    func testTheAppNeverDrawsTheAccountItselfInAnotherCompany() throws {
        let store = try source("Core/UserStore.swift")
        XCTAssertTrue(store.contains("let first = await firebaseBackend.profileToDrawFirst(loaded)"))
        XCTAssertFalse(store.contains("loaded: loaded,\n"), "the account as read is never drawn")
        let shell = try source("ProjectPlannerRootView.swift")
        let gate = try XCTUnwrap(shell.range(of: "CompanyOpeningView(opening: firebaseBackend.companyOpening)"))
        XCTAssertLessThan(gate.upperBound, try XCTUnwrap(shell.range(of: "PolicyAcceptanceView(draft: legalAcceptanceDraft)")).lowerBound)
        let backend = try source("FirebaseBackend.swift")
        XCTAssertEqual(backend.components(separatedBy: "endVisit()").count - 1, 2, "every sign-out ends it")
    }

    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("Project Planner").appendingPathComponent(path), encoding: .utf8)
    }
}
