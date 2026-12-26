import XCTest
@testable import Project_Planner

/// Somebody whose own company is another one, on every list of the open company: the level and the switches are the ones
/// of the open company (their membership there, else the standard of their level on its list), never the ones of the
/// company on their account. Everybody else is exactly as their account says. Every answer comes from the packed script.
@MainActor
final class OpenCompanySwitchesTests: XCTestCase {
    private let open = "TEST-OPEN"
    private let other = "TEST-OTHER"

    private func account(_ id: String, organizationId: String?, role: String = "admin", _ switches: [String: Bool]) -> AppUser {
        var data: [String: Any] = [
            "email": "\(id.lowercased())@x.test", "firstName": id, "surname": "Lee", "role": role,
            "isActive": true, "passwordSet": true, "permissions": switches,
        ]
        for (key, value) in switches { data[key] = value }
        if let organizationId { data["organizationId"] = organizationId }
        return FirebaseBackend.parseAppUserDocument(userId: id, data: data)
    }

    private func here(_ user: AppUser, membership: [String: Any]?, listed: String?) -> AppUser {
        user.asOpenCompanyHasThem(
            organizationId: open, homeOrganizationId: user.storedOrganizationId, membership: membership,
            membersRole: listed, creatorUserId: "TEST-FOUNDER"
        )
    }

    private let ownSwitches: [String: Bool] = [
        "adminAccess": true, "timesheetSelfSign": true, "annualLeaveSelfBook": true, "operatives": true, "projects": true,
        "smallWorks": true, "subContractors": true, "weeklyReports": true, "qualifications": true,
    ]

    func testSelfSignOnInTheOtherCompanyNeverSignsOffASheetHere() {
        let visitor = account("TEST-SAM", organizationId: other, ownSwitches)
        XCTAssertTrue(visitor.permissions.timesheetSelfSign, "on in their own company")
        let off = here(visitor, membership: ["role": "admin", "permissions": ["adminAccess": true, "timesheetSelfSign": false]], listed: "admin")
        let unread = here(visitor, membership: nil, listed: "admin")
        let on = here(account("TEST-KIM", organizationId: other, ["adminAccess": true]),
                      membership: ["role": "admin", "permissions": ["adminAccess": true, "timesheetSelfSign": true]], listed: "admin")
        RulebookRosterSnapshot.update([off, on])
        XCTAssertTrue(TimesheetApprovalPolicy.requiresLineManagerCounterSign(for: off))
        XCTAssertFalse(TimesheetApprovalPolicy.requiresLineManagerCounterSign(for: on), "on here only")
        RulebookRosterSnapshot.update([unread])
        XCTAssertTrue(TimesheetApprovalPolicy.requiresLineManagerCounterSign(for: unread), "not known here: off")
        XCTAssertEqual([off, unread, on].map(\.permissionLevel), [.admin, .admin, .admin])
    }

    func testAManagerHereHasTheSwitchesOfThisCompanyOnly() {
        let visitor = account("TEST-SAM", organizationId: other, ownSwitches)
        let manager = here(visitor, membership: ["role": "manager", "permissions": ["manager": true, "projects": true]], listed: "operative")
        XCTAssertEqual(manager.role, .manager, "the membership before the list, as their own session")
        XCTAssertTrue(manager.permissions.manager)
        XCTAssertTrue(manager.permissions.projects)
        XCTAssertFalse(manager.permissions.adminAccess)
        for (name, value) in [("operatives", manager.permissions.operatives), ("smallWorks", manager.permissions.smallWorks),
                              ("subContractors", manager.permissions.subContractors), ("weeklyReports", manager.permissions.weeklyReports),
                              ("qualifications", manager.permissions.qualifications), ("annualLeaveSelfBook", manager.permissions.annualLeaveSelfBook),
                              ("timesheetSelfSign", manager.permissions.timesheetSelfSign)] {
            XCTAssertFalse(value, "\(name) is on in the other company only")
        }
        // Not read (a manager may not read it): the standard of the level on this company's list.
        let standard = here(visitor, membership: nil, listed: "manager").permissions
        XCTAssertEqual(standard.rulebookMap, CanonicalBusinessEngine.effectivePermissions(["role": "manager", "isSuperAdmin": false], level: .manager))
        XCTAssertFalse(standard.operatives)
        let operative = here(visitor, membership: ["role": "operative", "permissions": ["operativeMode": true, "materials": true]], listed: "operative")
        XCTAssertEqual(operative.permissionLevel, .operative)
        XCTAssertTrue(operative.permissions.materials)
        XCTAssertFalse(operative.permissions.operatives)
        XCTAssertFalse(operative.isSuperAdmin)
    }

    func testAMembershipWithoutARoleHasTheLevelOfTheList() {
        let visitor = account("TEST-SAM", organizationId: other, role: "operative", ["operativeMode": true])
        XCTAssertEqual(here(visitor, membership: ["accountActive": true], listed: "admin").permissionLevel, .admin)
        XCTAssertEqual(here(visitor, membership: ["role": "", "permissions": ["manager": true]], listed: "operative").permissionLevel, .manager)
        XCTAssertEqual(OrgMembershipSwitches.held(["projects": true, "permissions": ["projects": false], "role": "manager"]), ["projects": false])
        XCTAssertEqual(OrgMembershipSwitches.held(nil), [:])
    }

    /// The signed-in person's own session there: a membership that names no level takes the one of this company's list.
    func testTheirOwnSessionHasTheLevelOfTheListWhenTheMembershipNamesNone() throws {
        func asRead(_ membership: [String: Any]) throws -> AppUser {
            var user = FirebaseBackend.parseAppUserDocument(userId: "TEST-SAM", data: membership)
            let read = try XCTUnwrap(FirebaseBackend.orgMembership(organizationId: open, data: membership))
            user.permissions = FirebaseBackend.userPermissions(fromMembership: read.permissions, fallback: user.permissions)
            user.isSuperAdmin = read.isSuperAdmin
            return user
        }
        func session(_ membership: [String: Any], listed: String) throws -> AppUser {
            try asRead(membership).atListedLevel(membership: membership, listedRole: listed)
        }
        let levels: [(String, UserRole, RulebookPermissionLevel)] = [
            ("admin", .admin, .admin), ("manager", .manager, .manager), ("operative", .operative, .operative),
        ]
        let nameless: [[String: Any]] = [
            ["accountActive": true], ["role": "member"], ["role": "", "permissions": ["projects": true]], ["isSuperAdmin": true],
        ]
        for membership in nameless {
            for (listed, role, level) in levels {
                let user = try session(membership, listed: listed)
                XCTAssertEqual(user.role, role)
                XCTAssertEqual(user.permissionLevel, level)
                XCTAssertEqual(user.permissions.operativeMode, level == .operative)
                XCTAssertFalse(user.isSuperAdmin)
                XCTAssertEqual(user.permissions.projects, membership["permissions"] != nil, "the switches stay the ones of their membership")
            }
            // Nothing on the list either (the caller then says "member"): no level at all.
            let nothing = try session(membership, listed: "member")
            XCTAssertEqual(nothing.role, .viewer)
            XCTAssertFalse(nothing.permissions.adminAccess || nothing.permissions.manager)
        }
        // A membership that says it itself does not ask the list; an admin on the list is one whatever the switches say.
        for membership: [String: Any] in [["role": "operative"], ["role": "manager"], ["permissions": ["adminAccess": true]]] {
            let read = try asRead(membership)
            XCTAssertEqual(read.atListedLevel(membership: membership, listedRole: "admin"), read)
        }
        let manager: [String: Any] = ["permissions": ["manager": true]]
        let read = try asRead(manager)
        XCTAssertEqual(read.atListedLevel(membership: manager, listedRole: "operative"), read)
        XCTAssertEqual(try session(manager, listed: "admin").permissionLevel, .admin)

        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let file = root.appendingPathComponent("Project Planner/Core/FirebaseBackend+OrganizationMembership.swift")
        let load = try XCTUnwrap(AddUserSavedDataGuardTests.declaration(
            startingAt: "    func loadDeviceSessionProfile(", in: String(contentsOf: file, encoding: .utf8)
        ))
        XCTAssertTrue(load.contains("profile = profile.atListedLevel(membership: data, listedRole: roleInOrg)"))
    }

    func testEverybodyWithOneCompanyIsExactlyAsBefore() {
        for role in ["admin", "manager", "operative"] {
            var switches = ownSwitches
            switches["adminAccess"] = role == "admin"
            switches["manager"] = role == "manager"
            switches["operativeMode"] = role == "operative"
            let user = account("TEST-ANN", organizationId: open, role: role, switches)
            // Even with a membership of their own company, and another role on its list.
            XCTAssertEqual(here(user, membership: ["role": "operative", "permissions": ["operativeMode": true]], listed: "operative"), user)
            XCTAssertEqual(here(user, membership: nil, listed: nil), user)
            // An account that names no company: its level is read from the list elsewhere, its switches are its own.
            let none = account("TEST-NIA", organizationId: nil, role: role, switches)
            XCTAssertEqual(here(none, membership: nil, listed: "manager"), none)
        }
    }

    /// The list of people asks for the membership of everybody whose own company is another one, and somebody read by
    /// themselves on the way is shown the same way.
    func testTheListOfPeopleReadsThemThisWay() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let backend = try String(contentsOf: root.appendingPathComponent("Project Planner/FirebaseBackend.swift"), encoding: .utf8)
        let load = try XCTUnwrap(AddUserSavedDataGuardTests.declaration(startingAt: "    func getOrganizationUsers(organizationId: String", in: backend))
        XCTAssertTrue(load.contains("let memberships = await membershipsHere("))
        XCTAssertTrue(load.contains("user = user.asOpenCompanyHasThem("))
        XCTAssertTrue(load.contains("membership: memberships[userId],"))
        let store = try String(contentsOf: root.appendingPathComponent("Project Planner/Core/UserStore.swift"), encoding: .utf8)
        XCTAssertTrue(store.contains("byId[id] = await firebaseBackend.asOpenCompanyHasThem(user, organizationId: organizationId, staff: staff)"))
    }
}
