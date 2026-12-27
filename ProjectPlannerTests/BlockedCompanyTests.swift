import XCTest
@testable import Project_Planner

/// A company that does not open at sign-in (RULEBOOK §36 `trialLoginBlockMessage`): somebody with another company chooses it
/// on the page; everybody else is signed out, as before.
@MainActor
final class BlockedCompanyTests: XCTestCase {
    private func company(_ id: String, locked: Bool = false) -> OrgMembershipSummary {
        OrgMembershipSummary(
            id: id, name: id, roleInOrg: "member", isTrial: false, trialAccessBlocked: locked, subscriptionHasAccess: true, createdAt: nil
        )
    }

    func testOnlySomebodyWithAnotherCompanyChooses() {
        XCTAssertFalse(OrganizationTrialPolicy.hasAnotherCompany([], than: "TEST-A"))
        XCTAssertFalse(OrganizationTrialPolicy.hasAnotherCompany([company("TEST-A", locked: true)], than: "TEST-A"))
        XCTAssertFalse(OrganizationTrialPolicy.hasAnotherCompany([company("test-a")], than: "TEST-A"), "ids without case")
        XCTAssertFalse(OrganizationTrialPolicy.hasAnotherCompany([company("TEST-A"), company("TEST-B", locked: true)], than: "TEST-A"))
        XCTAssertTrue(OrganizationTrialPolicy.hasAnotherCompany([company("TEST-A", locked: true), company("TEST-B")], than: "TEST-A"))
    }

    func testThePageStandsInFrontOfTheAppAndAlsoAfterANewStart() throws {
        let shell = try source("ProjectPlannerRootView.swift")
        let page = try XCTUnwrap(shell.range(of: "BlockedCompanyView(message: message)"))
        XCTAssertLessThan(page.upperBound, try XCTUnwrap(shell.range(of: "SubscriptionLapsedView()")).lowerBound)
        let backend = try source("FirebaseBackend.swift")
        XCTAssertTrue(backend.contains("if currentOrganization == nil, !organizationIdsMatch(blocked, provisional) {"))
        XCTAssertEqual(backend.components(separatedBy: "blockedCompany = nil").count - 1, 2, "every sign-out ends it")
        // Unlocked meanwhile and chosen again: a company that opens takes the page away.
        let switching = try source("Core/FirebaseBackend+OrganizationMembership.swift")
        XCTAssertTrue(switching.contains("blockedCompany = nil\n        currentOrganization = organization"))
    }

    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("Project Planner").appendingPathComponent(path), encoding: .utf8)
    }
}
