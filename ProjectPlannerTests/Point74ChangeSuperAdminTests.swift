import XCTest
@testable import Project_Planner

/// Owner list point 74: Change Super Admin is offered to the company's creator with no Super Admin mark stored, as on the
/// website (RULEBOOK §11 `canChangeSuperAdmin`). Expected values were checked in node against the packed script.
@MainActor
final class Point74ChangeSuperAdminTests: XCTestCase {
    private let open = "TEST-open"

    private func admin(_ id: String, isSuperAdmin: Bool = false) -> AppUser {
        var user = AppUser(
            id: id, email: "\(id.lowercased())@site.example", organizationId: open, role: .admin, firstName: "Ann",
            surname: "Lee", passwordSet: true, permissions: UserPermissions(adminAccess: true), isSuperAdmin: isSuperAdmin
        )
        user.storedOrganizationId = open
        return user
    }

    private func offered(_ viewer: AppUser, on target: AppUser, creator: String?) -> Bool {
        CanonicalBusinessEngine.canChangeSuperAdmin(viewer: viewer, target: target, creatorUserId: creator, organizationId: open)
    }

    func testTheCreatorWithNoMarkGetsTheButtonOnTheirOwnProfileOnly() {
        let founder = admin("U-ANN")
        let other = admin("U-BOB")
        XCTAssertTrue(offered(founder, on: founder, creator: "U-ANN"))
        XCTAssertFalse(offered(founder, on: other, creator: "U-ANN"), "never on somebody else's profile")
        XCTAssertFalse(offered(other, on: other, creator: "U-ANN"), "an admin who did not make the company")
        XCTAssertFalse(offered(founder, on: founder, creator: "U-BOB"), "once it was passed on")
    }

    func testTheMarkedSuperAdminKeepsTheButton() {
        let marked = admin("U-ANN", isSuperAdmin: true)
        XCTAssertTrue(offered(marked, on: marked, creator: nil))
    }
}
