import XCTest
@testable import Project_Planner

/// One job's Site audits page while audits are read, changed by others or not readable.
@MainActor
final class SiteAuditListLoadTests: XCTestCase {
    private func audit(title: String = "Plant room") -> SiteAudit {
        let made = Date(timeIntervalSince1970: 1_767_312_000)
        return SiteAudit(
            id: UUID(uuidString: "11111111-1111-4111-8111-111111111111")!,
            projectId: UUID(uuidString: "22222222-2222-4222-8222-222222222222")!,
            projectJobNumber: "J1",
            projectName: "Site",
            type: .general,
            customTitle: title,
            authorName: "Author",
            date: made,
            items: [],
            createdAt: made,
            createdByUserId: "u1",
            visibleToOperatives: true
        )
    }

    /// The loading page is for the first read only; a later read keeps the rows on screen until the new ones are in.
    func testALaterReadKeepsTheListOnScreen() {
        var list = SiteAuditListLoad()
        list.begin(organizationId: "org1")
        XCTAssertFalse(list.isLoaded)
        list.loaded([audit()], organizationId: "org1")
        XCTAssertTrue(list.isLoaded)
        list.begin(organizationId: "org1")
        XCTAssertTrue(list.isLoaded)
        XCTAssertEqual(list.audits.count, 1)
    }

    func testAnotherCompanysAuditsDoNotStay() {
        var list = SiteAuditListLoad()
        list.loaded([audit()], organizationId: "org1")
        list.begin(organizationId: "org2")
        XCTAssertFalse(list.isLoaded)
        XCTAssertTrue(list.audits.isEmpty)
    }
}
