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

    /// A job's audits by the audit date, on the same day the one made last first (`siteAuditListOrder`, needs rulebook
    /// 1.198.0). "Last submitted" does not follow the list: it is the audit made last.
    func testAJobsAuditsStandByTheAuditDate() throws {
        func at(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }
        func dated(_ title: String, _ date: String, made: String) -> SiteAudit {
            SiteAudit(
                id: UUID(), projectId: UUID(), projectJobNumber: "J1", projectName: "Site", type: .general, customTitle: title,
                authorName: "Author", date: at(date), items: [], createdAt: at(made), createdByUserId: "u1", visibleToOperatives: true
            )
        }
        let audits = [
            dated("made last, for an old day", "2026-12-01T00:00:00Z", made: "2026-12-20T09:00:00Z"),
            dated("midday", "2026-12-10T12:00:00Z", made: "2026-12-10T12:00:00Z"),
            dated("midnight, made later", "2026-12-10T00:00:00Z", made: "2026-12-11T08:00:00Z"),
            dated("late in the evening", "2026-12-09T23:30:00Z", made: "2026-12-12T08:00:00Z"),
        ]
        XCTAssertEqual(
            SiteAudit.inListOrder(audits, timeZone: "Europe/London").map(\.customTitle),
            ["midnight, made later", "midday", "late in the evening", "made last, for an old day"]
        )
        XCTAssertEqual(SiteAudit.inListOrder(audits, timeZone: "Europe/Paris").first?.customTitle, "late in the evening")
        XCTAssertEqual(SiteAudit.inListOrder([]), [])

        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Project Planner")
        let backend = try String(contentsOf: app.appendingPathComponent("FirebaseBackend.swift"), encoding: .utf8)
        XCTAssertTrue(backend.contains("return SiteAudit.inListOrder(audits)"))
        let list = try String(contentsOf: app.appendingPathComponent("Views/SiteAudit/SiteAuditRevampViews.swift"), encoding: .utf8)
        XCTAssertTrue(list.contains("audits.max(by: { $0.createdAt < $1.createdAt })"))
    }
}
