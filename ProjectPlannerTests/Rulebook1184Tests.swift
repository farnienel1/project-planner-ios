import CoreLocation
import FirebaseFirestore
import XCTest
@testable import Project_Planner

/// RULEBOOK 1.184.0 on iOS (web hand-off notes v1.184.0, points 2 to 7). Expected values were checked in node against the
/// packed `canonical-business.js`; the rules' own samples run in `DailyOverviewDayContractTests`. The share link's line is
/// in `OrgComplianceTests`, somebody's own Operatives entry in `OrphanBookingIdTests`, a failed pay read in
/// `Rulebook1181Tests`.
@MainActor
final class Rulebook1184Tests: XCTestCase {
    private let open = "TEST-open"
    private let now = Date(timeIntervalSince1970: 1_798_383_900.123)

    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    private func user(
        _ id: String, _ firstName: String, manager: Bool = false, passwordSet: Bool = true, trade: String? = nil
    ) -> AppUser {
        AppUser(
            id: id, email: "\(id.lowercased())@site.example", organizationId: open, role: manager ? .manager : .operative,
            firstName: firstName, surname: "Lee", passwordSet: passwordSet,
            permissions: UserPermissions(manager: manager, operativeMode: !manager), tradeTypePreset: trade
        )
    }

    // MARK: 3. The company's map centre

    func testTheMapCentreIsWhatTheMapFoundElseTheCapital() throws {
        XCTAssertEqual(
            CanonicalBusinessEngine.companyMapCentreQuery(
                hasOfficeAddress: true, officeAddressLine1: " 1 High Street ", officeAddressLine2: "",
                officeCity: "Leeds", officeCounty: "", officePostcode: "LS1 1AA"
            ),
            "1 High Street, Leeds, LS1 1AA"
        )
        XCTAssertNil(CanonicalBusinessEngine.companyMapCentreQuery(
            hasOfficeAddress: false, officeAddressLine1: "1 High Street", officeAddressLine2: "",
            officeCity: "Leeds", officeCounty: "", officePostcode: "LS1 1AA"
        ))
        func centre(_ geocoded: CLLocationCoordinate2D?, _ country: String) throws -> [Double] {
            let answer = try XCTUnwrap(CanonicalBusinessEngine.companyMapCentre(geocoded: geocoded, countryCode: country))
            return [answer.latitude, answer.longitude]
        }
        XCTAssertEqual(try centre(CLLocationCoordinate2D(latitude: 53.79, longitude: -1.54), "GB"), [53.79, -1.54])
        XCTAssertEqual(try centre(nil, "GB"), [51.5074, -0.1278])
        XCTAssertEqual(try centre(nil, "IE"), [53.3498, -6.2603])
        XCTAssertEqual(try centre(CLLocationCoordinate2D(latitude: 0, longitude: 0), "GB"), [51.5074, -0.1278])
    }

    // MARK: 5. Uploads

    private func rams(id: String = "NEW-1") -> HealthSafetyUpload {
        .rams(
            id: id, title: "ROOF rams", trade: "Roofer", reviewDate: now.addingTimeInterval(86_400), attachedDocTitles: [],
            fileURL: nil, fileName: nil, now: now
        )
    }

    private func write(
        _ upload: HealthSafetyUpload, _ stored: [String: Any]?, olderCopies: [[String: Any]] = []
    ) throws -> HealthSafetyListWrite {
        try XCTUnwrap(CanonicalBusinessEngine.healthSafetyListWrite(.upload(upload), stored: stored, olderCopies: olderCopies))
    }

    /// A second RAMS with the same title is one version up, an older copy of the job's document included. Only the RAMS is
    /// written: no issue and no signatures.
    func testAnUploadedRamsCountsItsVersionAndAsksNobody() throws {
        let stored: [String: Any] = [
            "ramsDocuments": [["id": "R1", "title": "Roof RAMS", "version": 1, "extra": 1] as [String: Any]],
            "issues": [["id": "I1", "ramsDocumentId": "R1"] as [String: Any]],
        ]
        let older: [String: Any] = ["ramsDocuments": [["id": "R0", "title": "roof rams ", "version": 3] as [String: Any]]]
        let result = try write(rams(), stored, olderCopies: [older])
        XCTAssertEqual(Set(result.set.keys), ["ramsDocuments"])
        let rows = try XCTUnwrap(result.set["ramsDocuments"] as? [[String: Any]])
        XCTAssertEqual(rows.map { $0["id"] as? String }, ["NEW-1", "R1"])
        let row = rows[0]
        XCTAssertEqual((row["version"] as? NSNumber)?.intValue, 4)
        XCTAssertEqual(row["status"] as? String, "Active")
        XCTAssertEqual(row["uploadedAt"] as? Timestamp, Timestamp(seconds: 1_798_383_900, nanoseconds: 123_000_000))
        XCTAssertEqual(row["reviewDate"] as? Timestamp, Timestamp(seconds: 1_798_470_300, nanoseconds: 123_000_000))
        XCTAssertNil(row["fileURL"])
        XCTAssertEqual((rows[1]["extra"] as? NSNumber)?.intValue, 1)

        XCTAssertTrue(try write(rams(id: "r1"), stored).isEmpty, "stored already: nothing is written")
    }

    /// The row on screen is read as the stored one is, so the page looks the same after a reload.
    func testAnUploadOnScreenReadsAsItIsStored() throws {
        func shown(_ upload: HealthSafetyUpload) throws -> HSProjectSafetyData {
            let row = try XCTUnwrap(try XCTUnwrap(CanonicalBusinessEngine.healthSafetyUploadRow(upload, stored: [])))
            return try XCTUnwrap(FirebaseBackend.healthSafetyData(
                fromStored: [upload.kind.field: [row]], jobId: "JOB", fallbackProjectId: UUID()
            ))
        }
        let doc = try XCTUnwrap(try shown(rams()).ramsDocuments.first)
        XCTAssertEqual(doc.version, 1)
        XCTAssertEqual(doc.trade, "Roofer")
        XCTAssertEqual(doc.shownStatus.text, "Active")

        let site = try XCTUnwrap(try shown(.otherDocument(
            id: "D1", title: "COSHH", trade: nil, siteWide: true, issuableToClient: true, fileURL: "https://x/d", fileName: "d.pdf", now: now
        )).otherDocuments.first)
        XCTAssertEqual(site.category, "site_wide")
        XCTAssertTrue(site.issuableToClient)
        XCTAssertEqual(site.fileName, "d.pdf")

        let talk = try XCTUnwrap(try shown(.talk(
            id: "TBT-UP-1", title: "Ladders", category: "trade", general: false, trades: ["Electrical"], purpose: "Why",
            keyPoints: [" One ", ""], ownerOrganizationId: open, fileURL: nil, now: now
        )).talks.first)
        XCTAssertEqual(talk.category, .trade, "stored as \"Trade\"")
        XCTAssertEqual(talk.trades, ["Electrical"])
        XCTAssertEqual(talk.keyPoints, ["One"])
        XCTAssertTrue(talk.isCustomUpload)
    }

    /// "live", as this app stored it, and "Active" are one status.
    func testLiveReadsAsActive() throws {
        for status in ["live", "Active"] {
            let shown = try XCTUnwrap(CanonicalBusinessEngine.ramsDocumentStatus(status))
            XCTAssertEqual(shown.text, "Active", status)
            XCTAssertTrue(shown.active, status)
        }
        XCTAssertEqual(CanonicalBusinessEngine.ramsDocumentStatus("draft")?.text, "Draft")
    }

    // MARK: 6. A RAMS to be signed

    /// Only people who can sign are listed: Dee has not finished signing up. Bob is booked under his Operatives entry.
    func testWhoARamsCanBeSentTo() {
        let job = UUID(), row = UUID()
        let users = [
            user("U-ANN", "Ann", manager: true), user("U-BOB", "Bob", trade: "Plumber"), user("U-CAT", "Cat"),
            user("U-DEE", "Dee", passwordSet: false),
        ]
        let booked = ToolboxRecipients.ramsJob(
            id: job,
            bookings: [
                LogicFixtures.booking(on: now, operativeId: row, projectId: job),
                LogicFixtures.booking(on: now, operativeId: row, projectId: UUID()),
            ],
            managerSiteBookings: [
                ManagerSiteBooking(userId: "U-ANN", date: now, timeSlot: .fullDay, locationType: .project, locationId: job),
                ManagerSiteBooking(userId: "U-CAT", date: now, timeSlot: .fullDay, locationType: .project, locationId: UUID()),
            ],
            operatives: [LogicFixtures.operative(id: row, email: "u-bob@site.example")],
            managers: []
        )
        func choices(sent: Set<String> = [], search: String = "", trade: String = "All") -> RulebookRamsRecipients {
            ToolboxRecipients.ramsChoices(users: users, job: booked, alreadySentUserIds: sent, search: search, trade: trade)
        }
        XCTAssertEqual(choices().trades, ["All", "Live", "General", "Plumber"])
        XCTAssertEqual(choices().people.map(\.name), ["Bob Lee", "Ann Lee", "Cat Lee"])
        XCTAssertEqual(choices().people.map(\.trade), ["Plumber", "General", "General"])
        XCTAssertEqual(choices(trade: "Live").people.map(\.userId), ["U-BOB", "U-ANN"])
        XCTAssertEqual(choices(sent: ["u-bob"]).people.map(\.userId), ["U-ANN", "U-CAT"])
        XCTAssertEqual(choices(search: "bob").people.map(\.userId), ["U-BOB"])
    }

    private var storedJob: [String: Any] {
        [
            "ramsDocuments": [["id": "R1", "title": "Roof"], ["id": "R2", "title": "Lift"]],
            "issues": [[
                "id": "I1", "talkId": "", "ramsDocumentId": "R1", "recipientUserIds": ["U-BOB"], "status": "completed",
                "issuedAt": Timestamp(seconds: 1_798_000_000, nanoseconds: 5_000),
            ] as [String: Any]],
            "signatures": [["id": "S1", "issueId": "I1", "userId": "U-BOB", "status": "signed"]],
        ]
    }

    private func send(_ rams: String, to people: [String]) -> RulebookToolboxWrite? {
        let roster = RulebookPeople.roster([user("U-ANN", "Ann", manager: true), user("U-BOB", "Bob")])
        return CanonicalBusinessEngine.toolboxTalkWrite(
            .ramsSignatures(
                issueId: "I9", ramsDocumentId: rams, recipientUserIds: people, sender: roster[0],
                job: RulebookToolboxChange.job(id: "JOB", isSmallWorks: false, siteName: "Station Road", roster: roster), now: now
            ),
            stored: storedJob
        )
    }

    /// The first press makes the request and a later one adds to it. The rulebook names who is told (RULEBOOK 1.188.0,
    /// point 69): everybody asked, except the person who pressed.
    func testSendingForSignatures() throws {
        let first = try XCTUnwrap(send("R2", to: ["U-ANN", "U-BOB"]))
        XCTAssertTrue(first.writes)
        XCTAssertEqual(Set(first.set.keys), ["issues", "signatures"], "the RAMS stays as stored")
        let issues = try XCTUnwrap(first.set["issues"] as? [[String: Any]])
        XCTAssertEqual(issues.map { $0["id"] as? String }, ["I9", "I1"])
        XCTAssertEqual(issues[0]["ramsDocumentId"] as? String, "R2")
        XCTAssertEqual(issues[0]["issuedByUserId"] as? String, "U-ANN")
        XCTAssertEqual(issues[0]["issuedAt"] as? Timestamp, Timestamp(seconds: 1_798_383_900, nanoseconds: 123_000_000))
        XCTAssertEqual(issues[1]["issuedAt"] as? Timestamp, Timestamp(seconds: 1_798_000_000, nanoseconds: 5_000), "exactly as stored")
        XCTAssertEqual((first.set["signatures"] as? [[String: Any]])?.map { $0["status"] as? String }, ["pending", "pending", "signed"])
        XCTAssertEqual(first.notices.map(\.userId), ["U-BOB"])
        XCTAssertEqual(first.notices.first?.title, "RAMS to sign")

        let more = try XCTUnwrap(send("R1", to: ["U-ANN", "U-BOB"]))
        let request = try XCTUnwrap((more.set["issues"] as? [[String: Any]])?.first)
        XCTAssertEqual(request["id"] as? String, "I1", "one request for each RAMS")
        XCTAssertEqual(request["recipientUserIds"] as? [String], ["U-BOB", "U-ANN"])
        XCTAssertEqual(request["status"] as? String, "awaiting")

        XCTAssertEqual(send("R1", to: ["U-BOB"])?.writes, false, "nobody new")
        XCTAssertEqual(send("R7", to: ["U-ANN"])?.refusal, "missingIssue")
    }

    func testTheRequestARamsHasAlready() {
        let issues: [(id: String, ramsDocumentId: String?)] = [(id: "T1", ramsDocumentId: nil), (id: "I1", ramsDocumentId: "R1")]
        XCTAssertEqual(CanonicalBusinessEngine.ramsSignatureRequestId(issues, ramsDocumentId: "r1"), "I1")
        XCTAssertNil(CanonicalBusinessEngine.ramsSignatureRequestId(issues, ramsDocumentId: "R2"))
    }

    /// Owner, 25 Dec: RAMS are sent only when somebody presses "Send for signatures".
    func testAnUploadNeverSends() throws {
        let screen = try source("Project Planner/Views/ProjectHealthSafetyView.swift")
        let start = try XCTUnwrap(screen.range(of: "func addRams("))
        let end = try XCTUnwrap(screen.range(of: "\n    }\n", range: start.upperBound..<screen.endIndex))
        let upload = screen[start.lowerBound..<end.lowerBound]
        for word in ["issueRams", "ramsSignatures", "recipient"] {
            XCTAssertFalse(upload.contains(word), word)
        }
        XCTAssertEqual(screen.components(separatedBy: "vm.issueRams(").count, 2, "only the sheet's button")
    }

    // MARK: 7. A rate at another company

    /// Sam's own company is TEST-B, where he has £250 a day; here he has £180. 1.189.0: his page opened while his pay here
    /// could not be read, so saving his phone number leaves the roster's pay as it was. Once it was read, what was saved
    /// is what the roster holds.
    func testTheRosterKeepsThePayItHad() {
        var account = user("U-SAM", "Sam")
        account.storedOrganizationId = "TEST-B"
        account.dayRate = 250
        let listed = account.payShown(with: ["payBasis": "day", "dayRate": 180], privatePay: false, organizationId: open)
        var opened = account.payShown(with: nil, privatePay: false, organizationId: open)
        opened.otherCompanyPay?.read = .failed
        var saved = opened
        saved.mobileNumber = "07000 000000"

        let kept = UserStore.rosterCopy(saved: saved, opened: opened, listed: listed)
        XCTAssertEqual(kept.dayRate, 180)
        XCTAssertEqual(kept.mobileNumber, "07000 000000")

        opened.otherCompanyPay?.read = .known
        XCTAssertNil(UserStore.rosterCopy(saved: saved, opened: opened, listed: listed).dayRate, "read: he has no rate here")

        var own = user("U-OWN", "Olive")
        own.storedOrganizationId = open
        own.dayRate = 250
        var cleared = own
        cleared.dayRate = nil
        XCTAssertNil(UserStore.rosterCopy(saved: cleared, opened: own, listed: own).dayRate, "somebody of the open company is what was saved")
    }

    /// Manage Users says who has no rate here: a rate at another company is none, unless it can only be changed there.
    func testWhoHasNoRateInThisCompany() {
        var sam = user("U-SAM", "Sam")
        sam.storedOrganizationId = "TEST-B"
        sam.dayRate = 250
        var own = user("U-OWN", "Olive")
        own.storedOrganizationId = open
        func missing(_ privatePay: Bool, _ profiles: [String: [String: Any]] = [:]) -> [String] {
            PayRateRequiredRulebook.usersMissingPayRate(
                [sam, own], organizationId: open, privatePay: privatePay, payProfiles: profiles
            ).map(\.id)
        }
        XCTAssertEqual(missing(true), ["U-SAM", "U-OWN"])
        XCTAssertEqual(missing(true, ["U-SAM": ["payBasis": "hourly", "hourlyRate": 21]]), ["U-OWN"])
        XCTAssertEqual(missing(false), ["U-OWN"])
    }

    func testARateOfAnotherCompanyIsChangedThere() {
        func text(home: String, privatePay: Bool) -> String? {
            CanonicalBusinessEngine.homeCompanyEditRefusal(
                organizationId: open, homeOrganizationId: home, changedFields: ["payBasis", "dayRate", "hourlyRate"],
                firstName: "Sam", privatePay: privatePay, isSelf: false
            )
        }
        XCTAssertEqual(text(home: "TEST-B", privatePay: false), "Change this in Sam's own company.")
        XCTAssertNil(text(home: "TEST-B", privatePay: true), "their rate here can be set")
        XCTAssertNil(text(home: open, privatePay: false))
    }
}
