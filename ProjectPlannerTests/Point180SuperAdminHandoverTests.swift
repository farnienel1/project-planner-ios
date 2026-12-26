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
        let members = SuperAdminHandover.members(roster, admins: admins, ownIds: [me.id], organizationId: open)
        XCTAssertEqual(members.map(\.id), ["U-MAN", "U-OP"], "active people of this company, by name")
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
