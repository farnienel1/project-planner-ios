import XCTest
@testable import Project_Planner

/// RULEBOOK 1.183.0 on iOS (web hand-off notes v1.183.0, points 2 to 9). Expected values were checked in node against the
/// packed `canonical-business.js`; the rules' own samples run in `DailyOverviewDayContractTests`.
@MainActor
final class Rulebook1183Tests: XCTestCase {
    private var savedViewer: JobAccessViewer?
    private var savedPerson: AppUser?

    override func setUp() {
        super.setUp()
        savedViewer = JobAccessContext.readViewer
        savedPerson = SiteAuditVisibility.signedInPerson
    }

    override func tearDown() {
        JobAccessContext.updateOwnAccount(nil)
        JobAccessContext.updateViewer(savedViewer)
        SiteAuditVisibility.signedInPerson = savedPerson
        super.tearDown()
    }

    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    private func viewer(manager: Bool) -> JobAccessViewer {
        JobAccessViewer(
            role: CanonicalBusinessEngine.CanonicalStaffAccountRole(
                isSuperAdmin: false, isAdmin: false, isManager: manager, isOperativeMode: !manager
            ),
            projectsToggle: false, smallWorksToggle: false, uid: "TEST-sam", ids: ["TEST-sam"], email: "sam@test.invalid"
        )
    }

    private func user(manager: Bool = false) -> AppUser {
        AppUser(
            id: "TEST-sam", email: "sam@test.invalid", organizationId: "TEST-A", role: manager ? .manager : .operative,
            permissions: UserPermissions(manager: manager, operativeMode: !manager)
        )
    }

    // MARK: 2. Reading their own days

    private func planned(_ viewer: JobAccessViewer, managerIds: [String]?) throws -> [String] {
        let plan = try XCTUnwrap(CanonicalBusinessEngine.bookingQueryPlan(
            viewer, visibleJobIds: [], ownBookingIds: ["TEST-sam", "TEST-row"], ownManagerBookingIds: managerIds, enforced: true
        ))
        return try XCTUnwrap(plan["queries"] as? [[String: Any]]).map { query in
            let ids = (query["values"] as? [String])?.joined(separator: ",") ?? "all"
            return "\(query["collection"] as? String ?? "")=\(ids)"
        }
    }

    func testAnOperativeAlsoAsksForTheirOwnManagerBookings() throws {
        let labour = "bookings=TEST-sam,TEST-row"
        XCTAssertEqual(try planned(viewer(manager: false), managerIds: nil), [labour])
        XCTAssertEqual(try planned(viewer(manager: false), managerIds: []), [labour, "managerSiteBookings=TEST-sam"])
        XCTAssertEqual(
            try planned(viewer(manager: false), managerIds: ["TEST-sam", "TEST-old"]),
            [labour, "managerSiteBookings=TEST-sam,TEST-old"]
        )
        XCTAssertEqual(
            try planned(viewer(manager: true), managerIds: ["TEST-sam"]),
            ["bookings=all", "managerSiteBookings=all", "subcontractorBookings=all"]
        )
    }

    /// The account and the ids they had before; never an `operatives` row or an id only this phone folded onto them, and in
    /// another company the account alone. One id the security rules refuse refuses the whole query.
    func testTheIdsAskedForAreTheAccountAndTheOnesBefore() {
        JobAccessContext.updateOwnAccount(nil)
        XCTAssertEqual(JobAccessContext.managerBookingReadIds(organizationId: "TEST-A", enforced: true), [])
        var sam = user()
        sam.formerUserIds = ["TEST-old"]
        sam.sameEmailUserIds = ["TEST-twin"]
        JobAccessContext.updateOwnAccount(sam, homeOrganizationId: "TEST-A")
        XCTAssertEqual(JobAccessContext.managerBookingReadIds(organizationId: "TEST-A", enforced: true), ["TEST-old", "TEST-sam"])
        XCTAssertEqual(JobAccessContext.managerBookingReadIds(organizationId: "TEST-B", enforced: true), ["TEST-sam"])
    }

    // MARK: 3. The days on the timesheet they sign

    private func day(_ id: String, of person: String = "TEST-sam") -> ManagerSiteBooking {
        var booking = ManagerSiteBooking(userId: person, date: LogicFixtures.day(2026, 12, 14), timeSlot: .fullDay, locationType: .office)
        booking.documentId = id
        return booking
    }

    private var days: [ManagerSiteBooking] { [day("TEST-D1"), day("TEST-D2"), day("TEST-D3", of: "TEST-old")] }

    private func signed(with ids: [String]) -> TimesheetDraft {
        var draft = TimesheetDraft()
        draft.operativeSignedAt = LogicFixtures.day(2026, 12, 20)
        draft.operativeSignedBookings = ids.map {
            TimesheetSignedBookingRow(
                bookingId: $0, collection: "managerSiteBookings", fingerprint: "TEST", personId: "TEST-sam", place: ""
            )
        }
        return draft
    }

    private func onSheet(_ draft: TimesheetDraft, waitingFor: String? = nil, others: [[String: Any]]?) -> [String]? {
        OwnManagerDays.bookings(
            personId: "TEST-sam", draft: draft, waitingFor: waitingFor, otherSheets: others, keys: [:], from: days
        )?.map(\.documentKey)
    }

    func testASheetStillToBeSignedHoldsTheDaysUnderTheirAccount() {
        XCTAssertEqual(onSheet(TimesheetDraft(), others: []), ["TEST-D1", "TEST-D2"])
        // Their other timesheets are not read yet, or could not be: no day that may already be paid on one of them.
        XCTAssertEqual(onSheet(TimesheetDraft(), others: nil), [])
    }

    /// Signed before the change of role or after it: what stands as signed never moves.
    func testASignedSheetKeepsTheDaysItWasSignedWith() {
        XCTAssertEqual(onSheet(signed(with: []), others: []), [])
        XCTAssertEqual(onSheet(signed(with: ["TEST-D1"]), others: []), ["TEST-D1"])
        XCTAssertEqual(onSheet(signed(with: ["TEST-D1"]), others: nil), ["TEST-D1"])
        XCTAssertEqual(onSheet(signed(with: ["TEST-D3"]), others: []), ["TEST-D3"])
        XCTAssertEqual(onSheet(signed(with: ["TEST-D3"]), waitingFor: "person", others: []), ["TEST-D1", "TEST-D2", "TEST-D3"])
    }

    func testADayOnAnotherSignedSheetIsNeverOnThisOne() throws {
        let other: [String: Any] = [
            "operativeSignedAt": 1_797_000_000_000 as Double,
            "operativeSignedBookings": [["bookingId": "TEST-D1", "collection": "managerSiteBookings", "fingerprint": "TEST"]],
            "notes": "TEST",
        ]
        let sheet = SignedTimesheetChangeInputs.otherStoredSheet(other, keys: [:])
        XCTAssertNil(sheet["notes"])
        XCTAssertEqual(onSheet(TimesheetDraft(), others: [sheet]), ["TEST-D2"])
    }

    /// A signed copy this app made names a booking by its in-app id: spelled as Firestore stores it for the rule.
    func testACopyMadeOnThisPhoneNamesTheStoredBooking() throws {
        let inApp = UUID()
        let copy: [String: Any] = [
            "exportedAt": 1_797_000_000_000 as Double,
            "weeklyReportOverride": ["lines": [["id": "mgr-\(inApp.uuidString)-normal", "bookingId": "mgr-\(inApp.uuidString)"]]],
        ]
        let sheet = SignedTimesheetChangeInputs.otherStoredSheet(copy, keys: [inApp: "TEST-D2"])
        XCTAssertEqual(onSheet(TimesheetDraft(), others: [sheet]), ["TEST-D1"])
    }

    func testTheOpenSheetsOwnVersionsAreNotOtherSheets() throws {
        let base = "timesheet_TEST-sam_2026-12-14"
        let revision = try XCTUnwrap(CanonicalBusinessEngine.timesheetRevisionDocId(baseDocumentId: base, revision: 2))
        let read = OwnStoredTimesheets(key: "TEST", documents: [base, revision, "timesheet_TEST-sam_2026-12-07", "other_TEST"].map {
            StoredReportDocument(id: $0, data: ["exportedAt": 1.0])
        })
        XCTAssertFalse(read.couldNotBeRead)
        XCTAssertEqual(read.others(than: base, keys: [:])?.count, 1)
        XCTAssertEqual(read.others(than: "", keys: [:])?.count, 3)
        let failed = OwnStoredTimesheets(key: "TEST", documents: nil)
        XCTAssertTrue(failed.couldNotBeRead)
        XCTAssertNil(failed.others(than: base, keys: [:]))
    }

    /// A person without such days, everybody who reads every booking, and a person whose profile is not known: the lines
    /// are the ones the page always had.
    func testTheRuleIsAskedOnlyForSomebodyWithSuchDays() {
        func line(_ id: String) -> TimesheetPayrollLineItem {
            TimesheetPayrollLineItem(
                id: id, date: LogicFixtures.day(2026, 12, 14), jobNumber: "", projectName: "", details: "", paidHours: 8,
                payrollBasis: .dayRate, dayRate: 200, hourlyRate: nil, amount: 200, isPayeDay: false, isOvertimeLine: false
            )
        }
        XCTAssertFalse(OwnManagerDays.ruleDecides(lines: [line("op-TEST-normal")]))
        XCTAssertTrue(OwnManagerDays.ruleDecides(lines: [line("op-TEST-normal"), line("mgr-TEST-normal")]))
        JobAccessContext.updateViewer(viewer(manager: false))
        XCTAssertTrue(OwnManagerDays.mayApply(to: days))
        XCTAssertFalse(OwnManagerDays.mayApply(to: []))
        JobAccessContext.updateViewer(viewer(manager: true))
        XCTAssertFalse(OwnManagerDays.mayApply(to: days))
        JobAccessContext.updateViewer(nil)
        XCTAssertFalse(OwnManagerDays.mayApply(to: days))
    }

    func testTheOwnTimesheetPageUsesTheRuleAndTheReviewersPageDoesNot() throws {
        let page = try source("Project Planner/Views/InvoicingView.swift")
        XCTAssertEqual(page.components(separatedBy: "OwnManagerDays.bookings(").count, 2)
        XCTAssertTrue(page.contains("let onSheet = ownSheetManagerBookings(live: live).map { collectedLines(managerBookings: $0) } ?? live"))
        XCTAssertTrue(page.contains("onSheet, draft: draft, waitingFor: changeSinceSigned(live: live)?.waitingFor,"), "the sheet shows those lines")
        // A signed sheet is compared with every booking.
        XCTAssertTrue(page.contains("lines: live ?? livePayrollLines"))
        XCTAssertTrue(page.contains("RulebookRosterSnapshot.hasLoaded && ownSheetsReady"))
    }

    // MARK: 7 to 9. Site audits (P701, P702)

    func testWhoMayHideAnAuditFromOperatives() {
        XCTAssertTrue(CanonicalBusinessEngine.canSetSiteAuditVisibility(user(manager: true).permissionSubject))
        XCTAssertFalse(CanonicalBusinessEngine.canSetSiteAuditVisibility(user().permissionSubject))
        XCTAssertFalse(CanonicalBusinessEngine.canSetSiteAuditVisibility(nil))
    }

    func testWhatASaveWrites() {
        let manager = user(manager: true), operative = user()
        XCTAssertFalse(SiteAuditVisibility.toSave(user: manager, chosen: false, stored: nil))
        XCTAssertFalse(SiteAuditVisibility.toSave(user: manager, chosen: false, stored: true))
        XCTAssertTrue(SiteAuditVisibility.toSave(user: manager, chosen: true, stored: false))
        XCTAssertTrue(SiteAuditVisibility.toSave(user: operative, chosen: false, stored: nil))
        XCTAssertTrue(SiteAuditVisibility.toSave(user: operative, chosen: false, stored: true))
    }

    /// Point 70: an operative changing their own audit that a manager has hidden keeps it hidden.
    func testAnOperativesOwnHiddenAuditStaysHidden() {
        XCTAssertEqual(
            CanonicalBusinessEngine.siteAuditVisibilityToSave(user: user().permissionSubject, chosen: true, stored: false), false
        )
        XCTAssertFalse(SiteAuditVisibility.toSave(user: user(), chosen: false, stored: false))
        XCTAssertFalse(SiteAuditVisibility.toSave(user: user(), chosen: true, stored: false))
    }

    /// Asked again when an audit that waited is sent. What was saved as hidden is never shown by it.
    func testAnAuditThatWaitedIsAskedAgain() {
        XCTAssertFalse(SiteAuditVisibility.whenSent(maker: user(manager: true), chosen: false, stored: nil))
        XCTAssertTrue(SiteAuditVisibility.whenSent(maker: user(), chosen: false, stored: nil))
        XCTAssertFalse(SiteAuditVisibility.whenSent(maker: user(), chosen: false, stored: false))
        XCTAssertFalse(SiteAuditVisibility.whenSent(maker: user(), chosen: true, stored: false))
    }

    private func audit(by userId: String, author: String = "TEST Sam", visible: Bool) -> SiteAudit {
        let at = Date(timeIntervalSince1970: 1)
        return SiteAudit(
            id: UUID(), projectId: UUID(), projectJobNumber: "TEST-1", projectName: "TEST-Site", type: .general, customTitle: "",
            authorName: author, date: at, items: [], createdAt: at, createdByUserId: userId, visibleToOperatives: visible
        )
    }

    /// Point 72: an operative sees the hidden audits they wrote under an older login, and nobody else's.
    func testAnOperativeSeesTheirOwnAuditsUnderEveryLogin() {
        let own = audit(by: "TEST-sam", visible: false), older = audit(by: "TEST-sam-old", visible: false)
        let other = audit(by: "TEST-other", visible: false), shown = audit(by: "TEST-other", visible: true)
        let all = [own, other, older, shown]
        XCTAssertEqual(
            SiteAudit.visibleToViewer(all, operativeMode: true, viewerIds: ["TEST-sam", "TEST-sam-old"]).map(\.id),
            [own.id, older.id, shown.id]
        )
        XCTAssertEqual(SiteAudit.visibleToViewer(all, operativeMode: true, viewerIds: []).map(\.id), [shown.id])
        XCTAssertEqual(SiteAudit.visibleToViewer(all, operativeMode: false, viewerIds: []).map(\.id), all.map(\.id))
    }

    /// Point 71: changing a saved audit never changes who made it.
    func testTheAuthorOfASavedAuditNeverChanges() {
        XCTAssertEqual(SiteAudit.authorNameToSave(typed: "TEST Other", stored: audit(by: "TEST-sam", visible: true)), "TEST Sam")
        XCTAssertEqual(SiteAudit.authorNameToSave(typed: "TEST Other", stored: audit(by: "TEST-sam", author: "", visible: true)), "")
        XCTAssertEqual(SiteAudit.authorNameToSave(typed: "TEST Other", stored: nil), "TEST Other")
    }

    func testItIsAskedOnlyOfItsMakerWithItsOwnCompanyOpen() {
        SiteAuditVisibility.signedInPerson = user()
        func asked(by maker: String = "TEST-sam", signedIn: String? = "TEST-sam", open: String? = "test-a") -> String? {
            SiteAuditVisibility.makerToAskAgain(
                createdByUserId: maker, organizationId: "TEST-A", signedInUserId: signedIn, openOrganizationId: open
            )?.id
        }
        XCTAssertEqual(asked(), "TEST-sam")
        XCTAssertNil(asked(by: "TEST-other"))
        XCTAssertNil(asked(signedIn: nil))
        XCTAssertNil(asked(open: "TEST-B"))
        XCTAssertNil(asked(open: nil))
        SiteAuditVisibility.signedInPerson = nil
        XCTAssertNil(asked())
    }

    func testWhoMayChangeASavedAudit() {
        func may(_ author: String?, manager: Bool = false, open: String = "TEST-A") -> Bool {
            CanonicalBusinessEngine.canEditSiteAudit(
                createdByUserId: author, user: user(manager: manager).permissionSubject, userId: "TEST-sam",
                earlierIds: ["TEST-old"], organizationId: open, homeOrganizationId: "TEST-A"
            )
        }
        XCTAssertTrue(may("TEST-other", manager: true))
        XCTAssertFalse(may("TEST-other"))
        XCTAssertTrue(may("TEST-sam"))
        XCTAssertTrue(may("TEST-old"))
        XCTAssertFalse(may("TEST-old", open: "TEST-B"))
        XCTAssertFalse(may(nil))
    }

    func testTheAuditScreensCallTheRules() throws {
        let audits = try source("Project Planner/Views/SiteAuditView.swift")
        XCTAssertTrue(audits.contains("SiteAuditVisibility.toSave("))
        XCTAssertTrue(audits.contains("CanonicalBusinessEngine.canEditSiteAudit("))
        XCTAssertTrue(try source("Project Planner/FirebaseBackend.swift").contains("SiteAuditVisibility.whenSent("))
    }
}
