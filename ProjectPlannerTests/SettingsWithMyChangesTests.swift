import XCTest
@testable import Project_Planner

/// RULEBOOK 1.190.0 §1 on iOS: a settings page saves only what was changed on it (`settingsWithMyChanges`), judged against
/// what the page showed when the person began to change it. Expected values were checked in node against the packed script.
@MainActor
final class SettingsWithMyChangesTests: XCTestCase {
    private func warnings(_ days: Int, excluded: [String], clashes: Bool = true) -> OrgWarningDetectionSettings {
        OrgWarningDetectionSettings(
            detectClashes: clashes, clashLookaheadMode: .numberOfDays, clashLookaheadDays: days,
            includeWeekendsForUnbookedLabour: false, excludedUserIdsFromUnbookedWarnings: excluded
        )
    }

    private func laid(opened: OrgWarningDetectionSettings?, stored: OrgWarningDetectionSettings, draft: OrgWarningDetectionSettings) throws -> OrgWarningDetectionSettings {
        try XCTUnwrap(CanonicalBusinessEngine.settingsWithMyChanges(
            opened: opened, stored: stored, draft: draft, sets: ["excludedUserIdsFromUnbookedWarnings"]
        ))
    }

    func testWhatAColleagueSavedMeanwhileStays() throws {
        let opened = warnings(7, excluded: ["al"])
        // This page changed the days and left Bo out; a colleague left Cy out and turned the clash warnings off.
        let saved = try laid(
            opened: opened, stored: warnings(7, excluded: ["al", "cy"], clashes: false), draft: warnings(14, excluded: ["al", "bo"])
        )
        XCTAssertEqual(saved.clashLookaheadDays, 14)
        XCTAssertFalse(saved.detectClashes)
        XCTAssertEqual(saved.excludedUserIdsFromUnbookedWarnings, ["al", "cy", "bo"])
    }

    func testNobodyElseSavedOrNothingKnownOfTheOpenedPageSavesTheDraft() throws {
        let opened = warnings(7, excluded: ["al"]), draft = warnings(3, excluded: [])
        XCTAssertEqual(try laid(opened: opened, stored: opened, draft: draft), draft)
        XCTAssertEqual(try laid(opened: nil, stored: opened, draft: draft), draft)
    }

    /// The fault found on Android: a page that keeps listening moves its opened value to the newest settings while there are
    /// unsaved changes. The person a colleague added then reads as taken off here, and Save removes them.
    func testTheOpenedValueStaysWhileSomethingIsChanged() throws {
        var opened = warnings(7, excluded: ["al"]), draft = opened
        func arrives(_ server: OrgWarningDetectionSettings) {
            guard OpenedSettings.takesNewer(draft: draft, opened: opened, saving: false) else { return }
            draft = server
            opened = server
        }
        // Nothing changed here: draft and opened value move together.
        arrives(warnings(7, excluded: ["al", "bo"]))
        XCTAssertEqual(draft, warnings(7, excluded: ["al", "bo"]))
        XCTAssertEqual(opened, draft)
        // Changed here, then a colleague adds Cy: neither moves, and Cy is still there after Save.
        draft.clashLookaheadDays = 14
        let stored = warnings(7, excluded: ["al", "bo", "cy"])
        arrives(stored)
        XCTAssertEqual(opened, warnings(7, excluded: ["al", "bo"]))
        XCTAssertEqual(try laid(opened: opened, stored: stored, draft: draft), warnings(14, excluded: ["al", "bo", "cy"]))
        // What would happen with the opened value moved alone.
        XCTAssertEqual(try laid(opened: stored, stored: stored, draft: draft).excludedUserIdsFromUnbookedWarnings, ["al", "bo"])
        XCTAssertFalse(OpenedSettings.takesNewer(draft: opened, opened: opened, saving: true))
    }

    func testOwnPlacesInMySchedule() throws {
        let opened = MyScheduleOptions(customItems: ["Yard", "Depot"], customItemEnabled: ["Yard": true, "Depot": true])
        // A colleague added Workshop and switched Yard off; Depot was taken off here.
        let stored = MyScheduleOptions(
            customItems: ["Yard", "Depot", "Workshop"], customItemEnabled: ["Yard": false, "Depot": true, "Workshop": true]
        )
        let draft = MyScheduleOptions(showOffice: false, customItems: ["Yard"], customItemEnabled: ["Yard": true])
        let saved = try XCTUnwrap(CanonicalBusinessEngine.settingsWithMyChanges(
            opened: opened, stored: stored, draft: draft, sets: ["customItems"]
        ))
        XCTAssertEqual(saved.customItems, ["Yard", "Workshop"])
        XCTAssertEqual(saved.customItemEnabled, ["Yard": false, "Workshop": true])
        XCTAssertFalse(saved.showOffice)
    }

    func testPaymentRunsKeepTheirPlaces() throws {
        let opened = OrganizationInvoicingSettings.default
        var stored = opened, draft = opened
        stored.noteToUsers = "TEST-Send by noon"
        stored.paymentRunDateRanges = [PaymentRunDateRange(startDay: 1, endDay: 15), PaymentRunDateRange(startDay: 16, endDay: 30)]
        draft.paymentRunDateRanges[0].endDay = 14
        let saved = try XCTUnwrap(CanonicalBusinessEngine.settingsWithMyChanges(opened: opened, stored: stored, draft: draft))
        XCTAssertEqual(saved.noteToUsers, "TEST-Send by noon")
        XCTAssertEqual(saved.paymentRunDateRanges.map(\.endDay), [14, 30])
    }

    func testCompanyDetails() throws {
        func form(_ name: String, line1: String, city: String = "Leeds", country: String = "GB", region: String? = "england-and-wales") -> CompanyDetailsForm {
            CompanyDetailsForm(
                fields: CompanyDetailsForm.Fields(
                    name: name, hasOfficeAddress: !line1.isEmpty, documentAbbreviation: "TST", officeAddressLine1: line1,
                    officeAddressLine2: "", officeCity: line1.isEmpty ? "" : city, officeCounty: "", officePostcode: ""
                ),
                countryCode: country, bankHolidayRegionId: region
            )
        }
        let opened = form("TEST-One", line1: "1 High Street")
        // Only the name was changed here; the address and the region a colleague saved stay, and the map does not move.
        let renamed = try XCTUnwrap(form("TEST-Two", line1: "1 High Street").laid(
            over: form("TEST-One", line1: "2 Low Road", region: "scotland"), opened: opened
        ))
        XCTAssertEqual(renamed.form.fields.name, "TEST-Two")
        XCTAssertEqual(renamed.form.fields.officeAddressLine1, "2 Low Road")
        XCTAssertNil(renamed.form.bankHolidayRegionId, "not written")
        XCTAssertFalse(renamed.addressChanged || renamed.placeChanged)
        // The address was changed here while a colleague took it off: it is there.
        let moved = try XCTUnwrap(form("TEST-One", line1: "3 New Lane").laid(over: form("TEST-One", line1: ""), opened: opened))
        XCTAssertTrue(moved.form.fields.hasOfficeAddress)
        XCTAssertEqual(moved.form.fields.officeAddressLine1, "3 New Lane")
        // The country and its region are one answer.
        let abroad = try XCTUnwrap(form("TEST-One", line1: "1 High Street", country: "IE", region: "ireland").laid(
            over: form("TEST-One", line1: "1 High Street", region: "scotland"), opened: opened
        ))
        XCTAssertEqual(abroad.form.countryCode, "IE")
        XCTAssertEqual(abroad.form.bankHolidayRegionId, "ireland")
    }
}
