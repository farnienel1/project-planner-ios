import XCTest
@testable import Project_Planner

/// Approvals and dismissals of warnings follow the website and other phones for as long as somebody is signed in: after
/// a sign-out and a sign-in in the same company, and after a refused or failed listener, listening starts again.
@MainActor
final class WarningDecisionsListenAgainTests: XCTestCase {
    /// Kept for the process, as in `WarningsLogicTests`: an attach runs in the next turn.
    private static var retained: [WarningResolutionStore] = []
    private let company = "unit-test-org"

    private func makeStore() -> (store: WarningResolutionStore, defaults: UserDefaults, suite: String) {
        let suite = "ProjectPlannerTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let store = WarningResolutionStore(defaults: defaults)
        Self.retained.append(store)
        store.adoptOrganization(company)
        store.setActor(AppUser(id: "admin-1", email: "admin@example.com", organizationId: company, role: .admin))
        return (store, defaults, suite)
    }

    func testSignOutForgetsAndTheSameCompanyIsAdoptedAnew() {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertTrue(store.dismiss("qual-expired"))
        XCTAssertFalse(store.shouldShowActive("qual-expired"))
        store.clearOnSignOut()
        XCTAssertTrue(store.shouldShowActive("qual-expired"), "nothing of the last person stays in memory")
        XCTAssertFalse(store.canWrite)
        XCTAssertFalse(store.clashApprovalsLoaded)
        // The same company at the next sign-in: this phone's copy first, then the listeners (`loadKeys`).
        store.adoptOrganization(company)
        XCTAssertFalse(store.shouldShowActive("qual-expired"))
    }

    func testAStoppedListenerStartsAgainWhenTheCompanyIsAdoptedAgain() {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertTrue(store.dismiss("qual-expired"))
        store.listenersFailed(generation: UUID(), permissionDenied: false)
        XCTAssertFalse(store.listenersStopped, "a late error of a replaced listener changes nothing")
        store.listenersFailed(generation: store.listenersGeneration, permissionDenied: true)
        XCTAssertTrue(store.listenersStopped)
        XCTAssertFalse(store.shouldShowActive("qual-expired"), "what is held stays")
        store.adoptOrganization(company)
        XCTAssertFalse(store.listenersStopped)
    }

    func testAllWaysInAdoptTheCompany() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        func source(_ path: String) throws -> String {
            try String(contentsOf: root.appendingPathComponent("Project Planner/\(path)"), encoding: .utf8)
        }
        // Before the check that the warnings already belong to this company.
        let service = try source("Core/WarningsService.swift")
        let adopt = try XCTUnwrap(service.range(of: "func adoptOrganization("))
        let body = service[adopt.upperBound...].prefix(700)
        let decisions = try XCTUnwrap(body.range(of: "WarningResolutionStore.shared.adoptOrganization(trimmed)"))
        let check = try XCTUnwrap(body.range(of: "guard cacheOrganizationId != trimmed"))
        XCTAssertLessThan(decisions.lowerBound, check.lowerBound)
        // On launch and on return to the front, and at sign-out.
        let shell = try source("ProjectPlannerRootView.swift")
        let live = try XCTUnwrap(shell.range(of: "static func startOrgLiveListeners("))
        XCTAssertTrue(shell[live.upperBound...].prefix(1600).contains("WarningResolutionStore.shared.adoptOrganization(organizationId)"))
        let signOut = try XCTUnwrap(shell.range(of: "publisher(for: .userDidSignOut)"))
        XCTAssertTrue(shell[signOut.upperBound...].prefix(2400).contains("WarningResolutionStore.shared.clearOnSignOut()"))
        // Both listeners report an error instead of only printing it.
        let store = try source("Core/WarningResolutionStore.swift")
        XCTAssertEqual(store.components(separatedBy: "self?.listenersFailed(generation: generation, permissionDenied: permissionDenied)").count - 1, 2)
    }
}
