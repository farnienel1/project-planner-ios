import XCTest
@testable import Project_Planner

/// A manager with Operatives whose own company is another one than the open one: Edit profile is the name this company uses
/// and the qualifications, which is all the security rules take from them (`operativesManagerWritesAccepted`,
/// `memberNameWriterManagesOperative`). Everybody else notices nothing. TEST data.
@MainActor
final class VisitingOperativesManagerTests: XCTestCase {
    private func person(
        _ id: String, role: UserRole, _ permissions: UserPermissions, home: String?, superAdmin: Bool = false
    ) -> AppUser {
        var user = AppUser(id: id, email: "\(id)@example.test", organizationId: "TEST-B", role: role, permissions: permissions)
        user.storedOrganizationId = home
        user.isSuperAdmin = superAdmin
        return user
    }

    /// As in a company the signed-in person visits: the profile names the open company, the account another one.
    private var manager: AppUser {
        person("TEST-manager", role: .manager, UserPermissions(manager: true, operatives: true), home: "TEST-B")
    }

    private func operative(home: String?) -> AppUser {
        person("TEST-operative", role: .operative, UserPermissions(operativeMode: true), home: home)
    }

    private func edits(_ target: AppUser, _ viewer: AppUser, own: String?) -> Bool {
        UserStore.canEditNameAndQualifications(target, viewer: viewer, ownCompany: own, openCompany: "TEST-B")
    }

    func testTheRuleReadsTheAccountsOwnCompany() {
        func visits(_ user: AppUser, _ own: String?) -> Bool {
            UserStore.visitsAsOperativesManager(user, ownCompany: own, openCompany: "TEST-B")
        }
        XCTAssertTrue(visits(manager, "TEST-A"))
        XCTAssertFalse(visits(manager, "TEST-B"), "in their own company")
        XCTAssertFalse(visits(manager, "test-b"), "the same company in small letters")
        XCTAssertFalse(visits(manager, nil), "not known yet: as before")
        XCTAssertFalse(visits(manager, ""))
        XCTAssertFalse(visits(person("TEST-plain", role: .manager, UserPermissions(manager: true), home: "TEST-B"), "TEST-A"), "no Operatives")
        XCTAssertFalse(visits(person("TEST-admin", role: .admin, UserPermissions(adminAccess: true, manager: true, operatives: true), home: "TEST-B"), "TEST-A"))
        XCTAssertFalse(visits(operative(home: "TEST-B"), "TEST-A"))
    }

    func testAnyOperativeOfTheOpenCompany() {
        XCTAssertTrue(edits(operative(home: "TEST-B"), manager, own: "TEST-A"))
        XCTAssertTrue(edits(operative(home: "TEST-C"), manager, own: "TEST-A"), "somebody of another company")
        XCTAssertTrue(edits(operative(home: "TEST-A"), manager, own: "TEST-A"), "somebody of the manager's own company")
        XCTAssertTrue(edits(operative(home: nil), manager, own: "TEST-A"))
        XCTAssertFalse(edits(operative(home: "TEST-B"), manager, own: "TEST-B"), "the whole page in their own company")
    }

    func testNobodyButAnOperative() {
        let managerHere = person("TEST-other", role: .manager, UserPermissions(manager: true), home: "TEST-B")
        XCTAssertFalse(edits(managerHere, manager, own: "TEST-A"))
        XCTAssertFalse(edits(manager, manager, own: "TEST-A"), "their own profile")
        let split = person("TEST-split", role: .operative, UserPermissions(manager: true, operativeMode: true), home: "TEST-B")
        XCTAssertFalse(edits(split, manager, own: "TEST-A"), "a manager flag left on an account of this company")
        let owner = person("TEST-owner", role: .admin, UserPermissions(adminAccess: true), home: "TEST-B", superAdmin: true)
        XCTAssertFalse(edits(owner, manager, own: "TEST-A"))
    }

    /// No company is open in a test, so nothing is known of another one: every gate answers as before.
    func testAManagerInTheirOwnCompanyKeepsEveryDoor() {
        let store = UserStore()
        store.currentUser = manager
        XCTAssertFalse(store.isVisitingOperativesManager)
        XCTAssertTrue(store.canAddOperatives())
        XCTAssertTrue(store.actorManagesOperativesOnly)
        XCTAssertTrue(store.canChangePay(of: operative(home: "TEST-B")))
        XCTAssertTrue(store.canEditTargetUserPermissions(operative(home: "TEST-B")))
        XCTAssertTrue(store.canOpenEditProfile(operative(home: "TEST-B")))
        XCTAssertTrue(HomeQuickActionRegistry.isEligible(id: HomeQuickActionID.staffAddUser.rawValue, userStore: store))
    }

    /// The doors the rules refuse ask the same question, and the reduced page writes the name on its own (source text: a
    /// company cannot be opened in a test).
    func testTheRefusedDoorsAskTheSameQuestion() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        func source(_ path: String) throws -> String {
            try String(contentsOf: root.appendingPathComponent("Project Planner/\(path)"), encoding: .utf8)
        }
        let operatives = try source("Views/OperativesView.swift")
        XCTAssertTrue(operatives.contains("if userStore.canAddOperatives() {"))
        let swipe = try XCTUnwrap(AddUserSavedDataGuardTests.declaration(startingAt: "if !userStore.isVisitingOperativesManager {", in: operatives))
        XCTAssertTrue(swipe.contains("operatives.delete\""), "Delete took the bookings away before the server refused it")
        XCTAssertTrue(try source("Views/HomeQuickActionRegistry.swift").contains("staffAddUser.rawValue || !userStore.isVisitingOperativesManager"))
        XCTAssertTrue(try source("Core/UserStore+PeopleAccess.swift").contains("&& !visitsAsOperativesManager(me)"))
        let store = try source("Core/UserStore.swift")
        XCTAssertTrue(store.contains("writer.permissions.operatives && !visitsAsOperativesManager(writer)"))
        XCTAssertTrue(store.contains("if hasAdminAccess() { return true }\n        if isActingManagerOperativeManagementOnly() {\n            if isVisitingOperativesManager { return false }"), "after the admins")
        let start = try XCTUnwrap(store.range(of: "func saveNameHere("))
        let save = store[start.upperBound...].prefix(1900)
        XCTAssertTrue(save.contains("previous: previous, homeOrganizationId: nil"), "never the account's name")
        XCTAssertTrue(save.contains("commitNameEntry(plan)"))
        for refused in ["patchUserIdentity", "saveUser(", "updateOperative", "userEmails"] {
            XCTAssertFalse(save.contains(refused), refused)
        }
        let page = try source("Views/ManageUsersView.swift")
        XCTAssertTrue(page.contains("if editsNameAndQualificationsOnly { return saveNameHere() }"))
        XCTAssertTrue(page.contains("return editsNameAndQualificationsOnly ? nil : displayedUser.detailsHereError"), "no message about details it does not show")
        XCTAssertTrue(page.contains("canOpenEditProfile(displayedUser, opened: user) && !editsNameAndQualificationsOnly"))
    }
}
