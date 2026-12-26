import XCTest
@testable import Project_Planner

/// "Change user type" of somebody whose own company is another one: the sheet starts from the switches of their membership
/// of the open company and only the level and the switches it shows are written there. Never one of their own company.
@MainActor
final class ChangeUserTypeHereTests: XCTestCase {
    private let open = "TEST-OPEN"

    /// Every switch is on in their own company; `held` is what their membership of the open company holds.
    private func visitor() -> [String: Any] {
        var row = FirebaseBackend.parseAppUserDocument(userId: "U-1", data: [
            "email": "a@site.example", "role": "admin", "organizationId": "TEST-OTHER", "adminAccess": true, "manager": true,
            "operatives": true, "projects": true, "smallWorks": true, "weeklyReports": true, "subContractors": true,
            "qualifications": true, "annualLeaveSelfBook": true, "timesheetSelfSign": true,
        ]).accountTypeSubject
        row["role"] = "operative"
        row["isSuperAdmin"] = false
        return row
    }

    private func written(_ kind: RulebookPermissionLevel, held: [String: Bool]?, sheet: [String: Bool]?) throws -> [String: Bool] {
        let person = held.map { OrgMembershipSwitches.subject(visitor(), holding: $0) } ?? visitor()
        let change = CanonicalBusinessEngine.accountTypeChangeWrites(
            person: person, kind: kind, organizationId: open, roster: [], permissions: sheet,
            members: ["U-1": "operative"], creatorUserId: "U-OWNER"
        )
        guard case .ok(_, _, let planned, _) = try XCTUnwrap(change) else {
            XCTFail("the plan was refused")
            return [:]
        }
        let writes = held == nil ? planned : OrgMembershipSwitches.writingOnly(shown: sheet, planned)
        XCTAssertEqual(writes.count, planned.count)
        for write in writes {
            if case .membership(let path, let role, let permissions) = write {
                XCTAssertEqual(path, "users/U-1/orgMemberships/\(open)")
                XCTAssertEqual(role, kind.rawValue)
                return permissions
            }
        }
        return [:]
    }

    func testNoSwitchOfTheOtherCompanyIsWritten() throws {
        XCTAssertEqual(try written(.manager, held: nil, sheet: nil)["timesheetSelfSign"], true, "what their account alone gave")
        let sheet = ["operatives": false, "projects": true, "smallWorks": false]
        XCTAssertEqual(try written(.manager, held: ["operativeMode": true, "materials": true], sheet: sheet), [
            "adminAccess": false, "manager": true, "operativeMode": false, "operatives": false, "projects": true, "smallWorks": false,
        ])
        XCTAssertEqual(try written(.admin, held: [:], sheet: ["annualLeaveSelfBook": false]), [
            "adminAccess": true, "manager": true, "operativeMode": false, "annualLeaveSelfBook": false,
        ])
        XCTAssertEqual(try written(.operative, held: ["manager": true], sheet: nil), [
            "adminAccess": false, "manager": false, "operativeMode": true,
        ])
    }

    /// What the sheet opens on.
    func testTheSheetOpensOnTheSwitchesOfThisCompany() throws {
        let held = ["operativeMode": true, "projects": true, "weeklyReports": false]
        let kept = try XCTUnwrap(CanonicalBusinessEngine.accountTypePermissions(
            kind: .manager, previous: OrgMembershipSwitches.subject(["role": "operative", "isSuperAdmin": false], holding: held)
        ))
        XCTAssertEqual(kept["projects"], true)
        for key in ["operatives", "smallWorks", "weeklyReports", "subContractors", "annualLeaveSelfBook", "timesheetSelfSign"] {
            XCTAssertEqual(kept[key], false, key)
        }
    }

    /// The save and the sheet read the membership from the server and stop when they cannot.
    func testNothingIsSavedOverAMembershipThatWasNotRead() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let store = try String(contentsOf: root.appendingPathComponent("Project Planner/Core/UserStore.swift"), encoding: .utf8)
        let change = try XCTUnwrap(AddUserSavedDataGuardTests.declaration(startingAt: "    func changeAccountType(", in: store))
        let read = try XCTUnwrap(change.range(of: "guard let held = await firebaseBackend.membershipSwitchesNow("))
        let commit = try XCTUnwrap(change.range(of: "commitAccountTypeChangeWrites("))
        XCTAssertLessThan(read.lowerBound, commit.lowerBound)
        XCTAssertTrue(change[read.upperBound...].prefix(250).contains("errorMessage = CanonicalBusinessEngine.companyDetailsUnreadMessage"))
        let view = try String(contentsOf: root.appendingPathComponent("Project Planner/Views/ManageUsersView.swift"), encoding: .utf8)
        let apply = try XCTUnwrap(AddUserSavedDataGuardTests.declaration(startingAt: "    private func applyChangeUserType()", in: view))
        XCTAssertTrue(apply.contains("if userTypeSwitchesUnread {"))
        XCTAssertEqual(
            CanonicalBusinessEngine.companyDetailsUnreadMessage,
            "This company's details could not be read, so nothing was changed. Try again."
        )
    }
}
