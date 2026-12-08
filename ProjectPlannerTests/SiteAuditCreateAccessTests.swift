import XCTest
@testable import Project_Planner

/// Owner decision 23 Nov (as web `siteAuditJobAllowed`): "+ Add" on a job's site audits from the hub browser only on a
/// job the person sees (RULEBOOK §21 `visibleJobs`). A job listed only because they wrote an audit there is browsable,
/// not addable.
final class SiteAuditCreateAccessTests: XCTestCase {
    private let seen = UUID()
    private let authoredOnly = UUID()

    func testAuthoredOnlyJobGetsNoAdd() {
        XCTAssertFalse(SiteAuditCreateAccess.allowsCreate(jobId: authoredOnly, canViewSiteAudit: true, visibleJobIds: [seen]))
    }

    func testVisibleJobGetsAdd() {
        XCTAssertTrue(SiteAuditCreateAccess.allowsCreate(jobId: seen, canViewSiteAudit: true, visibleJobIds: [seen]))
    }

    func testNoSiteAuditPermissionGetsNoAdd() {
        XCTAssertFalse(SiteAuditCreateAccess.allowsCreate(jobId: seen, canViewSiteAudit: false, visibleJobIds: [seen]))
    }
}
