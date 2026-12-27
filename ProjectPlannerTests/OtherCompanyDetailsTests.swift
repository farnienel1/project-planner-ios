import FirebaseFirestore
import XCTest
@testable import Project_Planner

/// RULEBOOK 1.195.0 §11 on iOS: the mobile number, photo, trade, start date, leave settings and Timesheets switch of
/// somebody whose own company is another one are the open company's (`organizations/{orgId}/memberDetails/{uid}`). For
/// everybody else nothing changes. Expected values were checked in node against the packed `canonical-business.js`.
@MainActor
final class OtherCompanyDetailsTests: XCTestCase {
    private let open = "TEST-open"

    override func setUp() {
        super.setUp()
        OtherCompanyDetails.held = HeldMemberDetails(organizationId: open)
    }

    override func tearDown() {
        OtherCompanyDetails.held = HeldMemberDetails()
        super.tearDown()
    }

    private func person(_ id: String = "U-VIS", home: String?) -> AppUser {
        var user = LogicFixtures.selfEmployedUser(id: id, email: "\(id.lowercased())@site.example")
        user.organizationId = open
        user.storedOrganizationId = home
        user.mobileNumber = "07 ACCOUNT"
        user.profilePhotoURL = "https://photo.example/account"
        user.tradeTypePreset = "Plumber"
        user.employmentStartDate = "2020-01-01"
        user.annualLeaveEnabled = false
        user.annualLeaveDaysPerYear = 9
        user.annualLeaveYearAllowance = 3
        user.annualLeaveYearAllowanceKey = "2026-01-01"
        user.timesheetsEnabled = false
        return user
    }

    private func hold(_ documents: [(id: String, data: [String: Any])], fromCache: Bool = false, remembered: Set<String>? = nil, offline: Bool = false) {
        OtherCompanyDetails.held.answered(documents, fromCache: fromCache, remembered: remembered, offline: offline)
    }

    private func laid(_ user: AppUser) -> AppUser {
        OtherCompanyDetails.lay(user, organizationId: open, home: user.storedOrganizationId)
    }

    // MARK: Whose details

    func testPeopleOfTheOpenCompanyAreReturnedAsTheyWere() {
        hold([("U-1", ["mobileNumber": "07 HERE"]), ("U-2", ["mobileNumber": "07 HERE"])])
        let roster = [person("U-1", home: open), person("U-2", home: nil)]
        XCTAssertNil(OtherCompanyDetails.lay(roster, organizationId: open))
        for user in roster {
            XCTAssertEqual(laid(user), user)
            XCTAssertFalse(user.detailsNotReadHere)
            XCTAssertEqual(user.detailShown(user.mobileNumber, empty: "—"), "07 ACCOUNT")
            XCTAssertEqual(user.detailShown(" ", empty: "—"), "—")
        }
        XCTAssertEqual(CanonicalBusinessEngine.constant("MEMBER_DETAILS_COLLECTION", as: String.self), CanonicalBusinessEngine.memberDetailsCollection)
    }

    func testAVisitorHasWhatThisCompanyKeeps() {
        let account = person(home: "TEST-B")
        hold([("u-vis", [
            "mobileNumber": "07 HERE", "tradeTypePreset": "Joiner", "employmentStartDate": "2026-05-01", "annualLeaveEnabled": true,
            "annualLeaveDaysPerYear": 12, "timesheetsEnabled": true, "profilePhotoUpdatedAt": Timestamp(seconds: 1_700_000_000, nanoseconds: 0),
        ])])
        let here = laid(account)
        XCTAssertEqual(here.mobileNumber, "07 HERE")
        XCTAssertEqual(here.tradeTypePreset, "Joiner")
        XCTAssertEqual(here.employmentStartDate, "2026-05-01")
        XCTAssertTrue(here.annualLeaveEnabled)
        XCTAssertEqual(here.annualLeaveDaysPerYear, 12)
        XCTAssertTrue(here.timesheetsEnabled)
        XCTAssertNil(here.profilePhotoURL, "never the photo of the other company")
        XCTAssertEqual(here.profilePhotoUpdatedAt, Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertNil(here.annualLeaveYearAllowance)
        XCTAssertEqual(here.otherCompanyDetails?.read, .loaded)
        XCTAssertEqual(laid(here), here, "doing it again changes nothing")
        XCTAssertEqual(here.withAccountDetails, account, "the account's own are kept aside")
    }

    func testAVisitorWithoutARecordHasNothingSet() {
        hold([])
        let here = laid(person(home: "TEST-B"))
        XCTAssertNil(here.mobileNumber)
        XCTAssertNil(here.tradeTypePreset)
        XCTAssertFalse(here.detailsNotReadHere)
        XCTAssertEqual(here.detailShown(here.mobileNumber, empty: "—"), "Not set")
        XCTAssertTrue(here.timesheetsEnabled, "an operative logs timesheets unless this company says otherwise")
    }

    func testAnUnreadRecordShowsNothingOfTheAccount() {
        for (read, text) in [(MemberDetailsRead.loading, "…"), (.failed, "Not loaded")] {
            OtherCompanyDetails.held = HeldMemberDetails(organizationId: open)
            if read == .failed { OtherCompanyDetails.held.stopped(refused: true) }
            let here = laid(person(home: "TEST-B"))
            XCTAssertEqual(here.otherCompanyDetails?.read, read)
            XCTAssertTrue(here.detailsNotReadHere)
            XCTAssertNil(here.mobileNumber)
            XCTAssertNil(here.employmentStartDate)
            XCTAssertNotEqual(here.annualLeaveDaysPerYear, 9)
            XCTAssertEqual(here.detailShown(here.mobileNumber, empty: "—"), text)
        }
    }

    /// The records of one company say nothing in another, and the account's own come back in the person's own company.
    func testDetailsGoWithTheCompany() {
        hold([("U-VIS", ["mobileNumber": "07 HERE"])])
        let account = person(home: "TEST-B")
        let here = laid(account)
        let third = OtherCompanyDetails.lay(here, organizationId: "TEST-C", home: "TEST-B")
        XCTAssertEqual(third.otherCompanyDetails?.read, .loading)
        XCTAssertNil(third.mobileNumber)
        XCTAssertEqual(OtherCompanyDetails.lay(here, organizationId: "TEST-B", home: "TEST-B"), account)
        XCTAssertEqual(OtherCompanyDetails.lay(here, organizationId: nil, home: "TEST-B"), account)
    }

    /// The copy saved on this phone holds the account as stored.
    func testTheSavedCopyHoldsTheAccountsDetails() throws {
        hold([("U-VIS", ["mobileNumber": "07 HERE"])])
        let read = try JSONDecoder().decode(AppUser.self, from: JSONEncoder().encode(laid(person(home: "TEST-B"))))
        XCTAssertEqual(read.mobileNumber, "07 ACCOUNT")
        XCTAssertEqual(read.annualLeaveDaysPerYear, 9)
        XCTAssertFalse(read.timesheetsEnabled)
    }

    // MARK: The people list

    func testThePeopleListAndTheSignedInPersonHaveThisCompanysDetails() {
        hold([("U-VIS", ["mobileNumber": "07 HERE"])])
        let store = UserStore()
        store.organizationUsers = [person("U-1", home: open), person(home: "TEST-B")]
        XCTAssertEqual(store.organizationUsers.map(\.mobileNumber), ["07 ACCOUNT", "07 HERE"])
        store.currentUser = person(home: "TEST-B")
        XCTAssertEqual(store.currentUser?.mobileNumber, "07 HERE")
        store.currentUser = person("U-1", home: open)
        XCTAssertEqual(store.currentUser?.mobileNumber, "07 ACCOUNT")
        store.applyRosterDocumentsForTesting([person(home: "TEST-B")], organizationId: open)
        XCTAssertEqual(store.organizationUserDocuments.map(\.mobileNumber), ["07 HERE"])
    }

    // MARK: Without a signal

    func testWithoutASignalThePhonesCopyIsShown() {
        func read(_ id: String) -> MemberDetailsRead { OtherCompanyDetails.held.answer(organizationId: open, userId: id).read }
        // This phone never had the server's answer: what it holds of one person says nothing of another.
        hold([("U-1", ["mobileNumber": "1"])], fromCache: true, offline: true)
        XCTAssertEqual(read("u-1"), .loaded)
        XCTAssertEqual(read("U-2"), .failed)
        // It had one: whoever had no record then has none now, and a copy without one of them is not whole.
        hold([("U-1", ["mobileNumber": "1"])], fromCache: true, remembered: ["u-1", "u-3"], offline: true)
        XCTAssertEqual(read("U-1"), .loaded)
        XCTAssertEqual(read("U-2"), .loaded)
        XCTAssertEqual(read("U-3"), .failed)
        // With a signal the rest is on its way.
        hold([], fromCache: true)
        XCTAssertEqual(read("U-1"), .loading)
        OtherCompanyDetails.held.wentOffline()
        XCTAssertEqual(read("U-1"), .failed)
        hold([("U-1", [:])])
        XCTAssertEqual(read("U-1"), .loaded)
        XCTAssertEqual(read("U-2"), .loaded)
        // After the server's answer the signal goes: it stays as heard. A refusal takes it away.
        OtherCompanyDetails.held.wentOffline()
        OtherCompanyDetails.held.stopped(refused: false)
        XCTAssertEqual(read("U-2"), .loaded)
        OtherCompanyDetails.held.stopped(refused: true)
        XCTAssertEqual(read("U-1"), .failed)
    }
}
