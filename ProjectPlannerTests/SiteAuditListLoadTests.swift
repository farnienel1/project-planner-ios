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

    /// "No site audits" is said only when the audits were read; without a signal a page not read yet says so.
    func testAPageThatWasNotReadDoesNotSayThereAreNone() {
        var list = SiteAuditListLoad()
        XCTAssertEqual(list.page(isLoading: true), .loading)
        XCTAssertEqual(list.page(isLoading: false), .notLoaded)
        list.loaded([], organizationId: "org1")
        XCTAssertEqual(list.page(isLoading: false), .loaded)
        XCTAssertEqual(list.page(isLoading: true), .loaded)
    }

    /// Losing the signal keeps what was read: a page asks to load again with the same company and nothing goes.
    func testLosingTheSignalKeepsTheAudits() {
        var list = SiteAuditListLoad()
        list.loaded([audit()], organizationId: "org1")
        list.begin(organizationId: "org1")
        XCTAssertEqual(list.page(isLoading: false), .loaded)
        XCTAssertEqual(list.audits.count, 1)
    }

    /// An open audit follows a colleague's change, but not while it is edited (the save compares with the copy the
    /// editor opened) or its PDF is being shared.
    func testAnOpenAuditFollowsAColleaguesChange() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Project Planner/Views/SiteAuditView.swift")
        let source = try String(contentsOf: file, encoding: .utf8)
        guard let start = source.range(of: "struct SiteAuditDetailView: View {") else { return XCTFail("SiteAuditDetailView not found") }
        let detail = String(source[start.lowerBound...])
        XCTAssertTrue(detail.contains(".listensWhileOpen(\"siteAudits\", key: \"siteAudits.openAudit\""))
        XCTAssertTrue(detail.contains("showingEdit || showShare || isPreparingSharePDF || pdfPhotosNotice != nil"))
        XCTAssertTrue(detail.contains("guard fresh != displayAudit else { return }"))
        XCTAssertEqual(audit(), audit())
        XCTAssertNotEqual(audit(), audit(title: "Roof"))
    }
}
