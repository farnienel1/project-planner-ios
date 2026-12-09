import XCTest
@testable import Project_Planner

/// P17 (owner decisions 8 Dec 2026 Q1–Q6, done 9 Dec): which main pages a person gets — the tab bar, the main menu,
/// the Home tiles and the page guards — is RULEBOOK 1.119.0 §35 `navigationPages`, asked through
/// `CanonicalBusinessEngine.navigationPages` and `UserStore.canOpenPage`. Checked against the `navigationPages`
/// fixtures in `CrossPlatformContract.json`, mirrored from web.
@MainActor
final class NavigationPagesRulebookTests: XCTestCase {
    /// Other tests leave a viewer on shared static state; these read only the person under test.
    nonisolated override func setUp() {
        super.setUp()
        JobAccessContext.updateViewer(nil)
    }

    nonisolated override func tearDown() {
        JobAccessContext.updateViewer(nil)
        super.tearDown()
    }

    private func cases() throws -> [[String: Any]] {
        let bundle = Bundle(for: NavigationPagesRulebookTests.self)
        let url = bundle.url(forResource: "CrossPlatformContract", withExtension: "json")
            ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("CrossPlatformContract.json")
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let cases = try XCTUnwrap(root["navigationPages"] as? [[String: Any]])
        XCTAssertFalse(cases.isEmpty)
        return cases
    }

    private func loading(_ c: [String: Any]) -> Bool {
        ((c["options"] as? [String: Any])?["profileLoading"] as? Bool) ?? false
    }

    func testPageKeysMatchTheRulebookOrder() {
        let keys = CanonicalBusinessEngine.constant("NAVIGATION_PAGE_KEYS", as: [String].self)
        XCTAssertEqual(keys, RulebookNavigationPage.allCases.map(\.rawValue))
    }

    /// Every fixture's stored document through the wrapper: the owner-approved pages, in order.
    func testWrapperGivesTheFixturePages() throws {
        for c in try cases() {
            let name = c["name"] as? String ?? "?"
            let expected = try XCTUnwrap(c["expected"] as? [String], name)
            let pages = CanonicalBusinessEngine.navigationPages(c["user"] as? [String: Any], profileLoading: loading(c))
            XCTAssertEqual(pages.map(\.rawValue), expected, name)
        }
    }

    /// The app path: the stored document read by `parseAppUserDocument`, signed in on a `UserStore`, and every page
    /// helper the tab bar, main menu and Home tiles call. The organisation creator fixture is left out: on the iPhone
    /// `organizationSuperAdmin` comes from the open organisation (`OrganizationSuperAdminCache`), not the document.
    func testUserStorePageHelpersGiveTheFixturePages() throws {
        for c in try cases() where !loading(c) {
            let name = c["name"] as? String ?? "?"
            guard let doc = c["user"] as? [String: Any], doc["organizationSuperAdmin"] == nil else { continue }
            let expected = Set(try XCTUnwrap(c["expected"] as? [String], name))
            let store = UserStore()
            store.currentUser = FirebaseBackend.parseAppUserDocument(userId: "P17-\(name)", data: doc, annualLeaveDefaults: nil)
            var shown: Set<String> = ["home", "settings"]
            if store.canViewProjects() { shown.formUnion(["projects", "smallWorks"]) }
            if store.canViewOperatives() { shown.insert("operatives") }
            if store.isAnnualLeaveFeatureEnabled() { shown.insert("annualLeave") }
            if store.canViewManagers() { shown.insert("managers") }
            if store.canAccessWholesalers() { shown.insert("wholesalers") }
            if store.canManageSubcontractors() { shown.insert("subContractors") }
            if store.canViewHelp() { shown.insert("help") }
            XCTAssertEqual(shown, expected, name)
            XCTAssertEqual(Set(store.navigationPages().map(\.rawValue)), expected, name)
        }
    }

    /// Owner Q4: a manager with Sub Contractors on and Wholesalers off gets Sub Contractors (it was nested under
    /// Wholesalers on the iPhone before P17).
    func testSubContractorsDoesNotNeedWholesalers() {
        let store = UserStore()
        store.currentUser = AppUser(
            id: "p17-manager",
            email: "manager@example.com",
            organizationId: "org",
            role: .manager,
            isActive: true,
            passwordSet: true,
            permissions: UserPermissions(manager: true, operatives: true, subContractors: true, wholesalersOrderHistory: false)
        )
        XCTAssertFalse(store.canAccessWholesalers())
        XCTAssertTrue(store.canManageSubcontractors())
        XCTAssertTrue(HomeQuickActionRegistry.isEligible(id: HomeQuickActionID.staffSubcontractors.rawValue, userStore: store))
    }

    /// Role preview: each preset gets the pages web's menu gives the same person.
    func testRolePreviewPresetsGetTheirPages() {
        let store = UserStore()
        store.currentUser = AppUser(
            id: "p17-preview",
            email: "preview@example.com",
            organizationId: "org",
            role: .admin,
            isActive: true,
            passwordSet: true,
            permissions: UserPermissions(adminAccess: true)
        )
        let all = RulebookNavigationPage.allCases
        let expected: [RoleTestingPreset: [RulebookNavigationPage]] = [
            .superAdmin: all,
            .admin: all,
            // The preset stores Sub Contractors off and leaves Wholesalers at its default (on).
            .manager: [.home, .projects, .smallWorks, .operatives, .annualLeave, .wholesalers, .settings, .help],
            .operative: [.home, .projects, .smallWorks, .annualLeave, .settings],
        ]
        for preset in RoleTestingPreset.allCases {
            store.roleTestingPreset = preset
            XCTAssertEqual(store.navigationPages(), expected[preset], preset.rawValue)
            XCTAssertEqual(store.canViewHelp(), preset != .operative, preset.rawValue)
        }
        store.roleTestingPreset = nil
    }
}
