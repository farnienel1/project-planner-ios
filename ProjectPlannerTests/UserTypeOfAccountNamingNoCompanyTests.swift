import XCTest
@testable import Project_Planner

/// RULEBOOK 1.191.0 §11 (point 97): the user type of somebody whose account names no company is changed on this company's
/// list and their membership here, never on the account, which the server refuses.
@MainActor
final class UserTypeOfAccountNamingNoCompanyTests: XCTestCase {
    private let open = "TEST-org"

    private func read(_ data: [String: Any]) -> AppUser {
        var user = FirebaseBackend.parseAppUserDocument(userId: "U-1", data: data, annualLeaveDefaults: nil)
        if user.accountNamesNoCompany { user.organizationId = open } // as the people list fills it in
        return user
    }

    private func paths(_ user: AppUser, creator: String = "U-OWNER") throws -> [String] {
        var row = user.accountTypeSubject
        row["email"] = user.email
        let change = CanonicalBusinessEngine.accountTypeChangeWrites(
            person: row, kind: .operative, organizationId: open, roster: [], permissions: nil,
            members: ["U-1": "manager"], creatorUserId: creator
        )
        guard case .ok(_, _, let writes, _) = try XCTUnwrap(change) else { return [] }
        return writes.map { write in
            switch write {
            case .userProfile(let path, _), .organizationMember(let path, _), .membership(let path, _, _): return path
            }
        }
    }

    func testTheAccountIsLeftAlone() throws {
        let none = read(["email": "a@site.example", "role": "manager", "manager": true])
        XCTAssertEqual(none.accountOrganizationId, "")
        XCTAssertEqual(try paths(none), ["organizations/\(open)", "users/U-1/orgMemberships/\(open)"])
        XCTAssertEqual(try paths(none, creator: "U-1"), [], "who made the company stays an administrator")
        let own = read(["email": "a@site.example", "role": "manager", "manager": true, "organizationId": open])
        XCTAssertTrue(try paths(own).contains("users/U-1"), "their own company, as before")
        let other = read(["email": "a@site.example", "role": "manager", "manager": true, "organizationId": "TEST-other"])
        XCTAssertFalse(try paths(other).contains("users/U-1"))
    }

    /// Never "partly saved" because the account says something else than the list: the list is the level here.
    func testNothingToRepair() {
        let none = read(["email": "a@site.example", "role": "manager", "manager": true])
        let state = CanonicalBusinessEngine.accountTypeSyncState(person: none.accountTypeSubject, organizationId: open, members: ["U-1": "operative"])
        XCTAssertEqual(state?.inSync, true)
        XCTAssertEqual(
            CanonicalBusinessEngine.organizationLevelFor(
                organizationId: open, userId: "U-1", user: ["organizationId": ""], membership: nil,
                membersRole: "operative", creatorUserId: "U-OWNER"
            )?.level, .operative
        )
    }

    func testTheSaveGivesTheAccountAsStored() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let store = try String(contentsOf: root.appendingPathComponent("Project Planner/Core/UserStore.swift"), encoding: .utf8)
        let change = try XCTUnwrap(AddUserSavedDataGuardTests.declaration(startingAt: "    func changeAccountType(", in: store))
        XCTAssertTrue(change.contains("personRow[\"organizationId\"] = account.accountOrganizationId"))
        XCTAssertFalse(change.contains("= person.organizationId"))
        XCTAssertTrue(change.contains("creatorUserId: creatorUserId"))
        let backend = try String(contentsOf: root.appendingPathComponent("Project Planner/FirebaseBackend.swift"), encoding: .utf8)
        XCTAssertTrue(backend.contains("if fieldMissing,\n               memberIndex.memberRoles[userId] != nil || memberIndex.creatorUserId == userId,"), "the list shows the level it was changed to")
    }
}
