import UIKit
import XCTest
@testable import Project_Planner

/// RULEBOOK 1.185.0 and 1.187.0 on iOS (web hand-off notes v1.185.0 and v1.187.0). Expected values were checked in node
/// against the packed `canonical-business.js`.
@MainActor
final class Rulebook1187Tests: XCTestCase {
    private let open = "TEST-open"

    private func user(_ id: String, _ firstName: String, role: UserRole, permissions: UserPermissions, home: String? = nil) -> AppUser {
        var user = AppUser(
            id: id, email: "\(id.lowercased())@site.example", organizationId: open, role: role, firstName: firstName,
            surname: "Lee", passwordSet: true, permissions: permissions
        )
        user.storedOrganizationId = home ?? open
        return user
    }

    // MARK: 1.185.0

    func testTheWordsOfTheUpdateScreenAndTheMap() {
        XCTAssertEqual(CanonicalBusinessEngine.appUpdateRequiredTitle, "Update required")
        XCTAssertEqual(
            CanonicalBusinessEngine.appUpdateRequiredMessage,
            "This version of Project Planner is no longer supported. Update the app to keep using it."
        )
        XCTAssertEqual(CanonicalBusinessEngine.companyMapDefaultText("GB"), "Map default: London, UK")
        XCTAssertEqual(CanonicalBusinessEngine.companyMapDefaultText("IE"), "Map default: Dublin, Ireland")
        XCTAssertEqual(MaterialRequestEmailPayload.appCheckHeader, "X-Firebase-AppCheck")
    }

    private final class RecordingTransport: AccountDeletionTransport {
        var requests: [URLRequest] = []
        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            requests.append(request)
            throw URLError(.notConnectedToInternet)
        }
    }

    /// The account delete sends the App Check token as the emails do; without one the request goes as before.
    func testTheAccountDeleteSendsTheAppCheckToken() async throws {
        func header(_ token: String?) async throws -> String? {
            let transport = RecordingTransport()
            _ = await AccountDeletionClient.perform(
                email: "planner@example.com", confirmation: "DELETE", password: "secret",
                baseURL: URL(string: "https://site.example"),
                idToken: { "token" }, appCheckToken: { token }, transport: transport, userId: "user-1",
                clearRememberedOrganization: {}, clearPersistence: { _ in }, signOut: {}
            )
            let request = try XCTUnwrap(transport.requests.first)
            return request.value(forHTTPHeaderField: CanonicalBusinessEngine.appCheckHeader)
        }
        let sent = try await header("check")
        let none = try await header(nil)
        XCTAssertEqual(sent, "check")
        XCTAssertNil(none)
    }

    // MARK: Super Admin, VAT and UTR

    func testWhoMayBecomeSuperAdmin() {
        let admin = UserPermissions(adminAccess: true)
        let roster = [
            user("U-ANN", "Ann", role: .admin, permissions: admin),
            user("U-BOB", "Bob", role: .admin, permissions: admin),
            user("U-DAN", "Dan", role: .admin, permissions: admin, home: "TEST-other"),
            user("U-CAT", "Cat", role: .operative, permissions: UserPermissions(operativeMode: true)),
        ]
        let offered = CanonicalBusinessEngine.superAdminSuccessors(roster, currentUserId: "U-ANN", organizationId: open)
        XCTAssertEqual(offered.map(\.id), ["U-BOB"], "never somebody of another company")
        XCTAssertEqual(
            CanonicalBusinessEngine.superAdminChangeMessage(roster[1]),
            "Bob Lee will become the Super Admin. You will stay an administrator. Other permission toggles stay as they are."
        )
        XCTAssertEqual(CanonicalBusinessEngine.superAdminChangedText(roster[1]), "Ownership transferred. Bob Lee is now Super Admin.")
    }

    // MARK: Words

    func testTheWordsNowInTheRulebook() {
        XCTAssertEqual(CanonicalBusinessEngine.orgComplianceShareLinksHeading(2), "Active share links · 2")
        let twin = CanonicalBusinessEngine.variationLabourTwinWarning(trade: "Electrician", hoursEach: 8)
        XCTAssertEqual(
            twin.bold + twin.rest,
            "Electrician is already on this variation at 8 hrs each. Merge them into one line, or add a second line if this was a separate visit."
        )
        func allowed(_ uploader: String, uploading: Bool = false) -> Bool {
            CanonicalBusinessEngine.evidenceReportAllowed(viewerUserId: "a", uploadedByUserId: uploader, uploading: uploading)
        }
        XCTAssertTrue(allowed("b"))
        XCTAssertFalse(allowed("a"), "one's own upload")
        XCTAssertFalse(allowed("b", uploading: true))
        XCTAssertEqual(BookingReplaceMessages.serverFailure(code: 7), BookingReplaceMessages.refused)
        XCTAssertEqual(BookingReplaceMessages.serverFailure(code: 5), BookingReplaceMessages.alreadyGone)
        XCTAssertEqual(BookingReplaceMessages.serverFailure(code: nil), BookingReplaceMessages.notConfirmed)
    }

    // MARK: Photos

    func testPhotoSizes() {
        XCTAssertEqual(SiteAuditMediaProcessor.stored, RulebookPhotoSpec(maxLongEdge: 1280, quality: 0.72))
        XCTAssertEqual(SiteAuditMediaProcessor.inPDF, RulebookPhotoSpec(maxLongEdge: 1280, quality: 0.85))
        XCTAssertEqual(CanonicalBusinessEngine.profilePhotoMaxLongEdge, 512)
    }

    /// A task's proof photo keeps its size and its stamp is drawn on it.
    func testAProofPhotoIsStamped() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let photo = UIGraphicsImageRenderer(size: CGSize(width: 800, height: 600), format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 800, height: 600))
        }
        let stamped = StorageUploadPolicy.stampedProofPhoto(photo, takenAt: Date(timeIntervalSince1970: 1_798_383_900))
        XCTAssertEqual(stamped.size.width * stamped.scale, 800)
        XCTAssertEqual(stamped.size.height * stamped.scale, 600)
        XCTAssertNotEqual(stamped.pngData(), photo.pngData())
    }

    // MARK: Lists

    func testAWholesalerIsFoundByAContactsPhone() {
        let leeds = Wholesaler(
            name: "Bolt Ltd", address: "1 Road, Leeds, LS1 1AA",
            contacts: [WholesalerContact(name: "Pat", email: "pat@site.example", phone: "07700 900123")]
        )
        let other = Wholesaler(name: "arc Ltd", trade: "Electrical")
        func found(_ query: String) -> [String] { Wholesaler.shown([leeds, other], query: query).map(\.name) }
        XCTAssertEqual(found(""), ["arc Ltd", "Bolt Ltd"])
        XCTAssertEqual(found("900123"), ["Bolt Ltd"])
        XCTAssertEqual(found("leeds"), ["Bolt Ltd"])
        XCTAssertEqual(found("ELECTRICAL"), ["arc Ltd"])
    }

    func testSubContractorPositionsAndTrades() {
        XCTAssertEqual(
            SubcontractorContactPosition.allCases.map(\.rawValue),
            CanonicalBusinessEngine.constant("SUBCONTRACTOR_CONTACT_POSITIONS", as: [String].self)
        )
        XCTAssertEqual(CanonicalBusinessEngine.subcontractorTrades(["Roofer", "Electrician", "", "Roofer"]), ["Electrician", "Roofer"])
    }

    // MARK: Deadlines

    /// Owner, 26 Dec: one line in the history on every app.
    func testReopenWritesOneLine() throws {
        var item = DLDeadline(title: "First fix", status: .complete, progress: 1)
        item.history = [
            DLChange(at: Date(), author: "Ann Lee", kind: .completed(on: Date())),
            DLChange(at: Date(), author: "Ann Lee", kind: .progress(to: 50)),
        ]
        let store = DLStore(items: [item])
        XCTAssertTrue(store.reopen(item, author: "Bob Lee"))
        let reopened = try XCTUnwrap(store.items.first)
        XCTAssertEqual(reopened.history.count, 3)
        XCTAssertEqual(reopened.history.first?.kind, .note("Reopened at 50%"))
        XCTAssertEqual(reopened.status, .inProgress)
        XCTAssertEqual(reopened.progress, 0.5)
        XCTAssertNil(reopened.completedAt)
    }

    func testTheTradesOfTheDeadlineForm() {
        let usual = CanonicalBusinessEngine.deadlineFormTrades(nil)
        XCTAssertEqual(usual.first, "General")
        XCTAssertTrue(usual.contains("Electrician"))
        XCTAssertEqual(CanonicalBusinessEngine.deadlineFormTrades("Site gang"), ["Site gang"] + usual, "its own trade stays")
        XCTAssertEqual(CanonicalBusinessEngine.deadlineFormTrades("Electrician"), usual)
    }

    func testTheChosenTradeReadsAsListed() {
        let store = DLStore(items: [DLDeadline(title: "First fix", trade: "Electrician")])
        store.tradeFilter = "electrician"
        XCTAssertEqual(store.shownTradeFilter, "Electrician")
        store.tradeFilter = "All trades"
        XCTAssertEqual(store.shownTradeFilter, "All trades")
    }

    // MARK: Materials

    func testDraftReadyToSendGoesToTheNearestDayWithADraft() throws {
        let send = try XCTUnwrap(CanonicalBusinessEngine.materialDraftSend(
            lines: [
                (id: "A", dayKey: "2026-12-20", status: "draft"), (id: "B", dayKey: "2026-12-27", status: "draft"),
                (id: "C", dayKey: "2026-12-26", status: "ordered"),
            ],
            selectedDayKey: "2026-12-26"
        ))
        XCTAssertEqual(send.dayKey, "2026-12-27")
        XCTAssertEqual(send.lineIds, ["B"])
    }

    // MARK: Tasks

    /// Somebody none of the lists knows, or a job that is gone, is dropped; the rest stays.
    func testAFilterThatCanNoLongerMatchGoes() {
        var filters = TaskFilterSet()
        filters.projectId = UUID().uuidString
        filters.creatorKey = "gone"
        filters.assigneeKey = "k"
        filters.priority = "high"
        let next = TaskViewingRulebook.pruned(filters, tasks: [], jobs: [], personKeys: ["u-ann": "k"], users: [])
        XCTAssertEqual(next.projectId, "")
        XCTAssertEqual(next.creatorKey, "")
        XCTAssertEqual(next.assigneeKey, "k")
        XCTAssertEqual(next.priority, "high")
    }
}
