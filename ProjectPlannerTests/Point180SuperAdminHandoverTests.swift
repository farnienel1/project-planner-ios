import XCTest
@testable import Project_Planner

/// Owner list point 180: a Super Admin who deletes their own account chooses the next one there, as on the website.
/// Expected values were checked in node against the packed script.
@MainActor
final class Point180SuperAdminHandoverTests: XCTestCase {
    private let open = "TEST-open"

    private func person(
        _ id: String, _ surname: String, level: UserRole, home: String? = nil, passwordSet: Bool = true, isActive: Bool = true
    ) -> AppUser {
        var permissions = UserPermissions()
        permissions.adminAccess = level == .admin
        permissions.manager = level == .manager
        permissions.operativeMode = level == .operative
        var user = AppUser(
            id: id, email: "\(id.lowercased())@site.example", organizationId: open, role: level, firstName: "TEST",
            surname: surname, passwordSet: passwordSet, permissions: permissions
        )
        user.isActive = isActive
        user.storedOrganizationId = home ?? open
        return user
    }

    func testTheTwoLists() {
        let me = person("U-ME", "Me", level: .admin)
        let admin = person("U-ADMIN", "Admin", level: .admin)
        let roster = [
            me, admin,
            person("U-OP", "Zed", level: .operative),
            person("U-MAN", "abel", level: .manager),
            person("U-INVITED", "Invited", level: .manager, passwordSet: false),
            person("U-OFF", "Off", level: .manager, isActive: false),
            person("U-VISITOR", "Visitor", level: .manager, home: "TEST-other"),
        ]
        let admins = CanonicalBusinessEngine.superAdminSuccessors(roster, currentUserId: me.id, organizationId: open)
        XCTAssertEqual(admins.map(\.id), ["U-ADMIN"])
        let members = CanonicalBusinessEngine.superAdminPromotable(roster, currentUserId: me.id, organizationId: open)
        XCTAssertEqual(members.map(\.id), ["U-MAN", "U-OP"], "active people of this company, by name")
    }

    /// RULEBOOK 1.196.0 §11: nobody can sign in as a ghost, so one is in neither list, whatever its flags say.
    func testNeverAGhost() {
        var ghostAdmin = person("U-GHOST-A", "Ghost", level: .admin)
        ghostAdmin.isGhost = true
        var ghost = person("U-GHOST-M", "Ghost", level: .operative)
        ghost.isGhost = true
        let roster = [person("U-ME", "Me", level: .admin), ghostAdmin, ghost]
        XCTAssertEqual(CanonicalBusinessEngine.superAdminSuccessors(roster, currentUserId: "U-ME", organizationId: open), [])
        XCTAssertEqual(CanonicalBusinessEngine.superAdminPromotable(roster, currentUserId: "U-ME", organizationId: open), [])
        let me = person("U-ME", "Me", level: .admin)
        XCTAssertNil(CanonicalBusinessEngine.superAdminTransferWrites(
            organizationId: open, fromUserId: me.id, toUserId: ghostAdmin.id, previousCreatorUserId: me.id,
            roster: SuperAdminHandover.transferRoster([me, ghostAdmin], me: me, ownCompany: open)
        ))
    }

    /// Every account is given, not one for each email: of two on one email the first of this company decides, the listed one
    /// (RULEBOOK 1.197.0), and one whose account names no company is passed over. The signed-in person's own second one never.
    func testTwoAccountsOnOneEmail() {
        func offered(_ rule: SuperAdminHandover.Rule, listed: [AppUser], all: [AppUser]) -> [String] {
            SuperAdminHandover.offered(
                rule, accounts: SuperAdminHandover.accounts(listed: listed, all: all), me: listed[0], organizationId: open
            ).map(\.id)
        }
        let successors: SuperAdminHandover.Rule = {
            CanonicalBusinessEngine.superAdminSuccessors($0, currentUserId: $1, organizationId: $2)
        }
        let promotable: SuperAdminHandover.Rule = {
            CanonicalBusinessEngine.superAdminPromotable($0, currentUserId: $1, organizationId: $2)
        }
        let me = person("U-ME", "Me", level: .admin)
        var mySecond = person("U-ME-2", "Me", level: .admin)
        mySecond.email = me.email
        var pending = person("U-BOB-OLD", "Bob", level: .admin, passwordSet: false)
        let bob = person("U-BOB", "Bob", level: .admin)
        pending.email = bob.email

        XCTAssertEqual(
            offered(successors, listed: [me, pending], all: [mySecond, bob, pending, me]), [], "an older copy is not offered in its place"
        )
        XCTAssertEqual(offered(promotable, listed: [me, pending], all: [mySecond, bob, pending, me]), [])
        pending.passwordSet = true
        XCTAssertEqual(offered(successors, listed: [me, pending], all: [mySecond, bob, pending, me]), ["U-BOB-OLD"], "the listed one")
        pending.storedOrganizationId = nil
        pending.accountNamesNoCompany = true
        XCTAssertEqual(offered(successors, listed: [me, pending], all: [mySecond, bob, pending, me]), ["U-BOB"])
    }

    /// RULEBOOK 1.197.0 (Android P950): the security rules let no admin write an account that names no company, so its person is
    /// in neither list and the change is refused; a second account of that kind is left alone, by the user type before it too.
    func testNobodyWhoseAccountNamesNoCompany() throws {
        func namingNone(_ id: String, _ level: UserRole) -> AppUser {
            var user = person(id, id, level: level)
            user.storedOrganizationId = nil
            user.accountNamesNoCompany = true
            return user
        }
        let me = person("U-ME", "Me", level: .admin)
        let admin = namingNone("U-NONE", .admin)
        let roster = [me, admin, namingNone("U-NONE-M", .manager)]
        XCTAssertEqual(CanonicalBusinessEngine.superAdminSuccessors(roster, currentUserId: me.id, organizationId: open), [])
        XCTAssertEqual(CanonicalBusinessEngine.superAdminPromotable(roster, currentUserId: me.id, organizationId: open), [])
        XCTAssertNil(CanonicalBusinessEngine.superAdminTransferWrites(
            organizationId: open, fromUserId: me.id, toUserId: admin.id, previousCreatorUserId: me.id,
            roster: SuperAdminHandover.transferRoster(roster, me: me, ownCompany: open)
        ))

        let bob = person("U-BOB", "Bob", level: .admin)
        var second = namingNone("U-BOB-2", .admin)
        second.email = bob.email
        let change = CanonicalBusinessEngine.accountTypeChangeWrites(
            person: ["id": bob.id, "email": bob.email, "organizationId": open], kind: .manager, organizationId: open,
            roster: [bob, second].map { UserStore.accountTypeRosterRow($0) }, permissions: nil
        )
        guard case .ok(_, _, let writes, _) = try XCTUnwrap(change) else { return XCTFail("refused") }
        let profiles = writes.compactMap { write -> String? in
            if case .userProfile(let path, _) = write { return path }
            return nil
        }
        XCTAssertEqual(profiles, ["users/U-BOB"])
    }

    /// RULEBOOK 1.191.0 §11: the account of somebody of another company is left alone, the signed-in person's too when the
    /// company's list does not hold them; only their membership here changes.
    func testTheAccountOfAnotherCompanyIsLeftAlone() throws {
        let next = person("U-NEXT", "Next", level: .admin)
        // Signed in here as the company's creator: the profile is this company's membership.
        let me = person("U-ME", "Me", level: .admin)
        func paths(_ accounts: [AppUser], ownCompany: String?) throws -> [String] {
            try XCTUnwrap(CanonicalBusinessEngine.superAdminTransferWrites(
                organizationId: open, fromUserId: me.id, toUserId: next.id, previousCreatorUserId: me.id,
                roster: SuperAdminHandover.transferRoster(accounts, me: me, ownCompany: ownCompany)
            )).map(\.path)
        }
        let elsewhere = try paths([next], ownCompany: "TEST-other")
        XCTAssertFalse(elsewhere.contains("users/U-ME"))
        XCTAssertTrue(elsewhere.contains("users/U-ME/orgMemberships/\(open)"))
        XCTAssertTrue(elsewhere.contains("users/U-NEXT"))
        let visitor = try paths([next, person("U-ME", "Me", level: .admin, home: "TEST-other")], ownCompany: nil)
        XCTAssertFalse(visitor.contains("users/U-ME"), "listed, with the company the account names")
        let here = try paths([next, me], ownCompany: open)
        XCTAssertTrue(here.contains("users/U-ME"), "their own company, as before")
    }

    /// 1.197.0: a row says that the account names no company only when it was read and names none.
    func testAnAccountThatNamesNoCompany() throws {
        func read(_ data: [String: Any]) -> AppUser {
            FirebaseBackend.parseAppUserDocument(userId: "U-1", data: data, annualLeaveDefaults: nil)
        }
        for stored in [["email": "a@site.example"], ["email": "a@site.example", "organizationId": " "]] {
            var user = read(stored)
            user.organizationId = open // as the people list fills it in
            XCTAssertEqual(CanonicalBusinessEngine.superAdminCompany(user)["accountNamesNoCompany"] as? Bool, true)
            let kept = try JSONDecoder().decode(AppUser.self, from: JSONEncoder().encode(user))
            XCTAssertNil(CanonicalBusinessEngine.superAdminCompany(kept)["accountNamesNoCompany"], "a copy kept on this phone")
        }
        let named = CanonicalBusinessEngine.superAdminCompany(read(["email": "a@site.example", "organizationId": "TEST-other"]))
        XCTAssertNil(named["accountNamesNoCompany"])
        XCTAssertEqual(named["homeOrganizationId"] as? String, "TEST-other")
        XCTAssertNil(CanonicalBusinessEngine.superAdminCompany(person("U-2", "Two", level: .admin))["accountNamesNoCompany"])
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Project Planner/Core/FirebaseBackend+OrganizationMembership.swift")
        XCTAssertTrue(
            try String(contentsOf: file, encoding: .utf8).contains("profile.accountNamesNoCompany = false"),
            "a profile made from the membership does not know"
        )
    }

    func testTheQuestionSaysWhatWillHappen() {
        let member = person("U-MAN", "Abel", level: .manager)
        XCTAssertEqual(
            SuperAdminHandover.question(SuperAdminHandoverPick(person: member, makeAdmin: true)),
            "TEST Abel will become an administrator and the Super Admin. You will stay an administrator."
        )
        XCTAssertEqual(
            SuperAdminHandover.question(SuperAdminHandoverPick(person: member, makeAdmin: false)),
            CanonicalBusinessEngine.superAdminChangeMessage(member)
        )
    }

    /// The website's order: a member becomes an administrator first, then Super Admin is passed on; a refusal stops there.
    func testTheOrderOfTheChanges() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Project Planner/Views/DeleteMyAccountView.swift")
        let source = try String(contentsOf: file, encoding: .utf8)
        let promote = try XCTUnwrap(source.range(of: "await userStore.changeAccountType("))
        let passOn = try XCTUnwrap(source.range(of: "await userStore.transferSuperAdmin(to: pick.person.id)"))
        XCTAssertLessThan(promote.lowerBound, passOn.lowerBound)
        XCTAssertTrue(source[promote.upperBound..<passOn.lowerBound].contains("if failure == nil {"))
        XCTAssertTrue(source.contains(".onlineOnly(isOnline: !userStore.isOffline)"))
    }
}
