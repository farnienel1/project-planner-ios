import XCTest
@testable import Project_Planner

/// Owner list point 75: every admin edits the company's qualification list, also with the Qualifications switch off; a
/// manager only with it on (RULEBOOK 1.156.0 §38 `canManageOrganisationQualifications`). Checked in node against the
/// packed script.
@MainActor
final class Point75QualificationListTests: XCTestCase {
    private func manages(_ role: UserRole, _ permissions: UserPermissions, operativeMode: Bool = false) -> Bool {
        let user = AppUser(
            id: "U-ANN", email: "ann@site.example", organizationId: "TEST-open", role: role, passwordSet: true, permissions: permissions
        )
        return QualificationsAccessPolicy.canManageOrganisationCatalogue(
            user: user, isOperativeMode: operativeMode, hasAdminAccess: role == .admin
        )
    }

    func testWhoEditsTheCompanyList() {
        XCTAssertTrue(manages(.admin, UserPermissions(adminAccess: true, qualifications: false)), "an admin with the switch off")
        XCTAssertTrue(manages(.admin, UserPermissions(adminAccess: true, qualifications: true)))
        XCTAssertFalse(manages(.manager, UserPermissions(manager: true, qualifications: false)))
        XCTAssertTrue(manages(.manager, UserPermissions(manager: true, qualifications: true)))
        XCTAssertFalse(manages(.operative, UserPermissions(qualifications: true, operativeMode: true)))
        XCTAssertFalse(manages(.admin, UserPermissions(adminAccess: true), operativeMode: true), "while looking as an operative")
    }
}
