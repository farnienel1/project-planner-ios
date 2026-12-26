import XCTest
@testable import Project_Planner

/// RULEBOOK 1.191.0 §11 (points 89 and 90): in a company that is not their own the signed-in person is Super Admin only as
/// its creator. Nothing changes in their own company, nor while it is not known who made the open one.
@MainActor
final class OpenCompanySuperAdminTests: XCTestCase {
    private func admin(marked: Bool, level: UserRole = .admin) -> AppUser {
        var user = LogicFixtures.selfEmployedUser(id: "U1", email: "u1@site.example", dayRate: 100)
        user.role = level
        user.permissions.adminAccess = level == .admin
        user.isSuperAdmin = marked
        return user
    }

    private func isSuperAdmin(_ user: AppUser, home: String?, creator: String?) -> Bool {
        user.withSuperAdminOfOpenCompany(organizationId: "TEST-open", homeOrganizationId: home, creatorUserId: creator).isSuperAdmin
    }

    func testOnlyTheCreatorIsSuperAdminInAnotherCompany() {
        XCTAssertTrue(isSuperAdmin(admin(marked: true), home: "TEST-B", creator: "U1"))
        XCTAssertTrue(isSuperAdmin(admin(marked: false), home: "TEST-B", creator: "U1"))
        XCTAssertFalse(isSuperAdmin(admin(marked: true), home: "TEST-B", creator: "U2"))
        XCTAssertFalse(isSuperAdmin(admin(marked: false, level: .operative), home: "TEST-B", creator: "U1"), "an operative there is no Super Admin")
        let passedOn = admin(marked: true).withSuperAdminOfOpenCompany(organizationId: "TEST-open", homeOrganizationId: "TEST-B", creatorUserId: "U2")
        XCTAssertEqual(passedOn.role, .admin)
        XCTAssertTrue(passedOn.permissions.adminAccess, "still an admin there")
    }

    func testNothingChangesInTheirOwnCompanyOrBeforeTheCreatorIsKnown() {
        for marked in [true, false] {
            for home in ["TEST-open", "", nil] {
                for creator in ["U1", "U2", nil] { XCTAssertEqual(isSuperAdmin(admin(marked: marked), home: home, creator: creator), marked) }
            }
            for creator in ["", nil] { XCTAssertEqual(isSuperAdmin(admin(marked: marked), home: "TEST-B", creator: creator), marked) }
        }
    }
}
