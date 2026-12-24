import XCTest
@testable import Project_Planner

/// Owner, 24 Dec: a talk cannot be sent to somebody who has not finished signing up; 7 Nov: nor to somebody with no app
/// login (`toolboxTalkRecipientEligible`, RULEBOOK 1.162.0 §39). Everybody else is listed as before.
final class ToolboxTalkRecipientChoiceTests: XCTestCase {
    private func user(
        _ role: UserRole,
        _ permissions: UserPermissions,
        passwordSet: Bool = true,
        isActive: Bool = true,
        ghost: Bool = false
    ) -> AppUser {
        var user = AppUser(
            id: "U-\(role.rawValue)",
            email: ghost ? "" : "person@example.com",
            organizationId: "ORG",
            role: role,
            firstName: "Test",
            surname: "Person",
            isActive: isActive,
            passwordSet: passwordSet,
            permissions: permissions
        )
        user.isGhost = ghost
        return user
    }

    func testWhoIsListed() {
        XCTAssertTrue(ToolboxRecipients.canBeSentATalk(user(.operative, UserPermissions(operativeMode: true))))
        XCTAssertTrue(ToolboxRecipients.canBeSentATalk(user(.manager, UserPermissions(manager: true))))
        XCTAssertTrue(ToolboxRecipients.canBeSentATalk(user(.admin, UserPermissions(adminAccess: true))))
    }

    /// An older account can say only "operative", without the permission: the website lists them, so they stay listed.
    func testAnOperativeWithoutThePermissionIsListed() {
        XCTAssertTrue(ToolboxRecipients.canBeSentATalk(user(.operative, UserPermissions())))
        XCTAssertFalse(ToolboxRecipients.canBeSentATalk(user(.operative, UserPermissions(), passwordSet: false)))
    }

    func testNotSignedUpOrNoLoginIsLeftOut() {
        XCTAssertFalse(ToolboxRecipients.canBeSentATalk(user(.operative, UserPermissions(operativeMode: true), passwordSet: false)))
        XCTAssertFalse(ToolboxRecipients.canBeSentATalk(user(.operative, UserPermissions(operativeMode: true), passwordSet: false, ghost: true)))
        XCTAssertFalse(ToolboxRecipients.canBeSentATalk(user(.operative, UserPermissions(operativeMode: true), isActive: false)))
    }
}
