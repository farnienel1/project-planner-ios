import XCTest
import FirebaseFirestore
@testable import Project_Planner

/// RULEBOOK 1.122.0 §21 job list cards (P19 Part B): the iPhone's cards, Clients rows, job workspace header and list
/// search pass the rulebook the job as `parseJobDocument` read it — the stored `jobType` string, the stored manager ids,
/// the stored one-line address and client name — and show its answer. The fixtures themselves run in
/// `CrossPlatformContractTests.testEveryWorksCardsCaseMatchesThePackedScript`.
@MainActor
final class WorksCardsRulebookTests: XCTestCase {
    private let london = "Europe/London"
    /// 2026-12-08 10:00 UTC, the fixtures' `now`.
    private let now = Date(timeIntervalSince1970: 1_796_724_000)

    override func setUp() {
        super.setUp()
        JobAccessContext.updateViewer(nil)
    }

    override func tearDown() {
        JobAccessContext.updateViewer(nil)
        super.tearDown()
    }

    /// Noon UTC on a day: the same calendar day in London and New York, whatever zone an earlier test left behind.
    private func noon(_ key: String) throws -> Timestamp {
        let formatter = ISO8601DateFormatter()
        return Timestamp(date: try XCTUnwrap(formatter.date(from: "\(key)T12:00:00Z")))
    }

    private func read(_ id: String, _ data: [String: Any], smallWorks: Bool = false) throws -> Project {
        var fields = data
        if fields["startDate"] == nil { fields["startDate"] = try noon("2026-12-01") }
        if fields["endDate"] == nil { fields["endDate"] = try noon("2026-12-11") }
        let row = try XCTUnwrap(
            CanonicalBusinessEngine.parseJobDocument(documentId: id, data: fields, smallWorks: smallWorks, timeZone: london),
            "\(id): parseJobDocument did not answer"
        )
        return FirebaseBackend.job(fromCanonical: row, smallWorks: smallWorks)
    }

    // MARK: - What the call sites pass

    func testCardJSONCarriesTheStoredTypeManagerIdsAddressAndClient() throws {
        let job = try read("TEST-P-1", [
            "jobNumber": "TEST-401",
            "siteName": "TEST-Kitchen refit",
            "jobType": "regular",
            "managerId": "MGR-1",
            "managerIds": ["user:user-carl", "MGR-1"],
            "manager": "Ada North",
            "usesMapPinForLocation": true,
            "latitude": 51.50735,
            "longitude": -0.12776,
        ])
        let json = job.worksCardJSON()
        XCTAssertEqual(json["jobType"] as? String, "regular", "the stored word, not the decoded JobType (CAT A)")
        XCTAssertEqual(job.jobType, .catA, "the picker value still decodes as before")
        XCTAssertEqual(json["managerIds"] as? [String], ["user:user-carl", "MGR-1"], "stored spellings")
        XCTAssertEqual(json["managerId"] as? String, "MGR-1")
        XCTAssertEqual(json["managerName"] as? String, "Ada North")
        XCTAssertEqual((json["client"] as? [String: Any])?["name"] as? String, "", "no stored client: not \"Unknown Client\"")
        XCTAssertEqual(job.client.name, "Unknown Client", "the screen's own text is unchanged")
        XCTAssertEqual(json["siteAddress"] as? String, "", "a map pin's coordinates are never the address")
        XCTAssertEqual(json["collection"] as? String, "projects")
        XCTAssertEqual(json["startDayKey"] as? String, "2026-12-01")
        XCTAssertEqual(json["endDayKey"] as? String, "2026-12-11")
    }

    func testStoredFieldsSurviveTheOnDeviceCache() throws {
        let job = try read("TEST-P-2", ["jobNumber": "TEST-402", "siteName": "TEST-Site", "jobType": "New Build", "siteAddress": "Old Mill, Leeds"])
        let copy = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(job))
        XCTAssertEqual(copy.storedJobType, "New Build")
        XCTAssertEqual(copy.storedSiteAddress, "Old Mill, Leeds")
        XCTAssertEqual(copy.storedClientName, "")
    }

    // MARK: - Type chip (Q5, Q6)

    func testTypeChipShowsTheStoredTypeWhateverTheCollection() throws {
        let smallWorksAsCatA = try read("TEST-SW-1", ["jobNumber": "TEST-SW-1", "siteName": "TEST-Site", "jobType": "CAT A"], smallWorks: true)
        XCTAssertEqual(smallWorksAsCatA.jobType, .smallWorks)
        XCTAssertEqual(CanonicalBusinessEngine.jobTypeDisplay(smallWorksAsCatA)?.label, "CAT A")
        XCTAssertEqual(CanonicalBusinessEngine.jobTypeDisplay(smallWorksAsCatA)?.swatch, .proj)

        let projectAsSmallWorks = try read("TEST-P-3", ["jobNumber": "TEST-403", "siteName": "TEST-Site", "jobType": "Small Works"])
        XCTAssertEqual(projectAsSmallWorks.jobType, .catA)
        XCTAssertEqual(CanonicalBusinessEngine.jobTypeDisplay(projectAsSmallWorks)?.label, "Small Works")
        XCTAssertEqual(CanonicalBusinessEngine.jobTypeDisplay(projectAsSmallWorks)?.swatch, .sw)

        let customEnum = try read("TEST-P-4", ["jobNumber": "TEST-404", "siteName": "TEST-Site", "jobType": "CAT A", "customJobType": "cat_b"])
        XCTAssertEqual(CanonicalBusinessEngine.jobTypeDisplay(customEnum)?.label, "CAT B")
        XCTAssertEqual(CanonicalBusinessEngine.jobTypeDisplay(customEnum)?.swatch, .blue)

        let unknown = try read("TEST-P-5", ["jobNumber": "TEST-405", "siteName": "TEST-Site", "jobType": "regular"])
        XCTAssertEqual(CanonicalBusinessEngine.jobTypeDisplay(unknown)?.label, "regular")
        XCTAssertEqual(CanonicalBusinessEngine.jobTypeDisplay(unknown)?.swatch, .slate)
    }

    func testAPickerTypeChosenHereReplacesTheStoredType() throws {
        var job = try read("TEST-P-6", ["jobNumber": "TEST-406", "siteName": "TEST-Site", "jobType": "regular"])
        job.jobType = .maintenance
        XCTAssertNil(job.storedJobType)
        XCTAssertEqual(job.worksCardJSON()["jobType"] as? String, "Maintenance")
        XCTAssertEqual(CanonicalBusinessEngine.jobTypeDisplay(job)?.swatch, .amber)
    }

    // MARK: - Ring and days chip (Q1–Q4)

    func testRingAndDaysChipFollowOrganisationDays() throws {
        let live = try read("TEST-P-7", ["jobNumber": "TEST-407", "siteName": "TEST-Site", "jobType": "CAT A"])
        XCTAssertEqual(CanonicalBusinessEngine.worksCardProgress(live, now: now, timeZone: london), 70)
        let chip = try XCTUnwrap(CanonicalBusinessEngine.worksCardDeadline(live, now: now, timeZone: london))
        XCTAssertEqual(chip.kind, .remaining)
        XCTAssertEqual(chip.days, 3)
        XCTAssertEqual(chip.label, "3 days left")
        XCTAssertEqual(chip.tone, .soon)

        let endsToday = try read("TEST-P-8", ["jobNumber": "TEST-408", "siteName": "TEST-Site", "endDate": try noon("2026-12-08")])
        XCTAssertEqual(CanonicalBusinessEngine.worksCardDeadline(endsToday, now: now, timeZone: london)?.label, "Ends today")
        XCTAssertEqual(CanonicalBusinessEngine.worksCardProgress(endsToday, now: now, timeZone: london), 100)

        let later = try read("TEST-P-9", ["jobNumber": "TEST-409", "siteName": "TEST-Site", "endDate": try noon("2026-12-31")])
        XCTAssertEqual(CanonicalBusinessEngine.worksCardDeadline(later, now: now, timeZone: london)?.tone, .ok)

        let inactive = try read("TEST-P-10", ["jobNumber": "TEST-410", "siteName": "TEST-Site", "isLive": false])
        XCTAssertEqual(CanonicalBusinessEngine.worksCardProgress(inactive, now: now, timeZone: london), 100)
        let closed = try XCTUnwrap(CanonicalBusinessEngine.worksCardDeadline(inactive, now: now, timeZone: london))
        XCTAssertEqual(closed.kind, .inactive)
        XCTAssertEqual(closed.label, "Inactive")
        XCTAssertEqual(closed.tone, .done)

        let pastEnd = try read("TEST-P-11", ["jobNumber": "TEST-411", "siteName": "TEST-Site", "endDate": try noon("2026-12-05")])
        XCTAssertEqual(CanonicalBusinessEngine.worksCardDeadline(pastEnd, now: now, timeZone: london)?.label, "Completed")
    }

    // MARK: - Search (Q8)

    func testSearchUsesTheRulebookFields() throws {
        let street = try read("TEST-P-12", [
            "jobNumber": "TEST-412",
            "siteName": "TEST-Shop",
            "addressLine1": "1 High Street",
            "townCity": "London",
            "client": ["id": "TEST-client-1", "name": "TEST-Acme"],
        ])
        let pin = try read("TEST-P-13", [
            "jobNumber": "TEST-413",
            "siteName": "TEST-Yard",
            "usesMapPinForLocation": true,
            "latitude": 51.50735,
            "longitude": -0.12776,
        ])
        let jobs = [street, pin]
        func kept(_ query: String) -> [String] {
            CanonicalBusinessEngine.worksListSearch(jobs, query: query).map(\.documentId)
        }
        XCTAssertEqual(kept(""), ["TEST-P-12", "TEST-P-13"])
        XCTAssertEqual(kept("high street london"), ["TEST-P-12"], "address lines joined by spaces")
        XCTAssertEqual(kept("  TEST-ACME "), ["TEST-P-12"])
        XCTAssertEqual(kept("51.507"), [], "coordinates are not searched")
        XCTAssertEqual(kept("unknown client"), [], "a missing client is not the words \"Unknown Client\"")
        XCTAssertEqual(kept("test-413"), ["TEST-P-13"])
    }

    // MARK: - Manager line (Q7)

    private func manager(_ id: String, _ first: String, _ last: String) -> Manager {
        Manager(firstName: first, lastName: last, email: "\(id)@example.test", mobileNumber: "", firestoreDocumentId: id)
    }

    private func account(_ id: String, _ first: String, _ last: String, active: Bool = true, organizationId: String = "TEST-org") -> AppUser {
        var user = AppUser(
            id: id,
            email: "\(id)@example.test",
            organizationId: organizationId,
            role: .manager,
            firstName: first,
            surname: last,
            isActive: active,
            passwordSet: true,
            permissions: UserPermissions(manager: true)
        )
        user.storedOrganizationId = organizationId
        return user
    }

    func testManagerLineNamesEveryCurrentManagerOrHidesTheRow() throws {
        let managers = [manager("TEST-mgr-1", "Ada", "North"), manager("TEST-mgr-2", "Ben", "South")]
        let users = [
            account("TEST-mgr-1", "Ada", "North"),
            account("TEST-mgr-2", "Ben", "South", active: false),
            account("TEST-other", "Olga", "Else", organizationId: "TEST-other-org"),
        ]
        let loaded = RulebookJobManagerRoster.current(managers: managers, users: users, organizationId: "TEST-org")
        let notLoaded = RulebookJobManagerRoster.current(managers: managers, users: [], organizationId: "TEST-org")

        let both = try read("TEST-P-14", ["jobNumber": "TEST-414", "siteName": "TEST-Site", "managerId": "TEST-mgr-1", "managerIds": ["TEST-mgr-1", "TEST-mgr-2"]])
        XCTAssertEqual(CanonicalBusinessEngine.jobManagerDisplayName(both, roster: notLoaded), "Ada North, Ben South")
        XCTAssertEqual(CanonicalBusinessEngine.jobManagerDisplayName(both, roster: loaded), "Ada North", "an inactive manager is left out")

        let formerOnly = try read("TEST-P-15", ["jobNumber": "TEST-415", "siteName": "TEST-Site", "managerIds": ["TEST-mgr-2"], "manager": "Ben South"])
        XCTAssertEqual(CanonicalBusinessEngine.jobManagerDisplayName(formerOnly, roster: loaded), "", "hidden, never N/A")

        let otherCompany = try read("TEST-P-16", ["jobNumber": "TEST-416", "siteName": "TEST-Site", "managerIds": ["TEST-other"]])
        XCTAssertEqual(CanonicalBusinessEngine.jobManagerDisplayName(otherCompany, roster: loaded), "Olga Else", "a manager here whose own company is another one")
        XCTAssertNil(RulebookJobManagerRoster.accountRow(users[2])["organizationId"])
        XCTAssertEqual(
            CanonicalBusinessEngine.jobManagerCandidates(roster: JobManagerRulebook.roster([users[2]]))?.count, 1, "the picker offers her too"
        )

        let placeholder = try read("TEST-P-17", ["jobNumber": "TEST-417", "siteName": "TEST-Site", "manager": "Custom"])
        XCTAssertEqual(CanonicalBusinessEngine.jobManagerDisplayName(placeholder, roster: loaded), "", "never \"Custom Manager\"")

        let storedName = try read("TEST-P-18", ["jobNumber": "TEST-418", "siteName": "TEST-Site", "manager": "Adam"])
        XCTAssertEqual(CanonicalBusinessEngine.jobManagerDisplayName(storedName, roster: loaded), "Adam", "never the old fixed short name")

        let roster = RulebookJobManagerRoster.current(managers: managers, users: users, organizationId: "TEST-org")
        XCTAssertEqual(roster.key, loaded.key, "rebuilt only when an input changes")
        XCTAssertNotEqual(roster.key, notLoaded.key)
    }
}
