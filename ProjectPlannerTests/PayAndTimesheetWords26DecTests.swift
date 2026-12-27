import SwiftUI
import XCTest
@testable import Project_Planner

/// Owner list of 26 Dec, points 5, 7, 24, 28, 107, 108, 119, 143, 147, 154 and 160 (pay, timesheets, payment runs and their
/// words). Point 8 is in `Rulebook1167Tests`, point 13 in `TimesheetExportEmailTests`.
@MainActor
final class PayAndTimesheetWords26DecTests: XCTestCase {
    // MARK: 5. A manager's day rate stays off their Operatives entry

    func testAManagersDayRateIsNotCopiedOntoTheirOperativesEntry() throws {
        let store = try source("Core/UserStore.swift")
        XCTAssertFalse(store.contains("syncOperativeDayRateFromStaffUser"))
        let start = try XCTUnwrap(store.range(of: "func updateManagerDayRate("))
        let end = try XCTUnwrap(store.range(of: "\n    }\n", range: start.upperBound..<store.endIndex))
        XCTAssertFalse(store[start.upperBound..<end.lowerBound].contains("operativeStore"))
    }

    // MARK: 7. A day booked while PAYE has no £0.00 line

    func testAPayeDayHasNoLineAndTheOthersStay() {
        func line(_ id: String, _ amount: Double, paye: Bool) -> TimesheetPayrollLineItem {
            TimesheetPayrollLineItem(
                id: id, date: LogicFixtures.day(2026, 10, 20), jobNumber: "J1", projectName: "TEST-Site", details: "Full day", paidHours: 8,
                payrollBasis: .dayRate, dayRate: amount, hourlyRate: nil, amount: amount, isPayeDay: paye, isOvertimeLine: false
            )
        }
        let paye = line("op-B1-normal", 0, paye: true)
        let paid = line("op-B2-normal", 200, paye: false)
        XCTAssertEqual(TimesheetLineDisplayOrder.payrollLines([paye, paid], draft: TimesheetDraft()).map(\.item.id), ["op-B2-normal"])
        XCTAssertTrue(TimesheetLineDisplayOrder.payrollLines([paye], draft: TimesheetDraft()).isEmpty)
    }

    // MARK: 24. Pay runs start with the company

    func testPayRunsBeforeTheCompanyWasCreatedAreNotListed() throws {
        let created = LogicFixtures.day(2026, 11, 10)
        let from = try XCTUnwrap(TimesheetPayrollPolicy.payRunListStartDayKey(createdAt: created))
        XCTAssertEqual(from, "2026-11-10")
        func runs(observed: [CanonicalBusinessEngine.CanonicalTimesheetPeriod] = [], from: String?) -> [String] {
            TimesheetPayrollPolicy.selectablePayPeriods(
                settings: .default, observed: observed, referenceDate: LogicFixtures.day(2026, 12, 20), notBeforeDayKey: from
            ).map { OrganizationWeekSupport.dayKey($0.start) }
        }
        XCTAssertEqual(Set(runs(from: from)), ["2026-11-01", "2026-11-16", "2026-12-01", "2026-12-16"], "the run they started in is listed")
        // One with a stored sheet always is.
        let old = CanonicalBusinessEngine.CanonicalTimesheetPeriod(startDayKey: "2026-09-01", endDayKey: "2026-09-15")
        let withOld = runs(observed: [old], from: from)
        XCTAssertTrue(withOld.contains("2026-09-01"))
        XCTAssertFalse(withOld.contains("2026-09-16"))
        // No stored date: no bound, as before.
        XCTAssertNil(TimesheetPayrollPolicy.payRunListStartDayKey(createdAt: nil))
        XCTAssertTrue(runs(from: nil).contains("2026-09-16"))
    }

    // MARK: 28. A full stop on every phone's money field

    func testAPhoneThatWritesACommaGetsAKeyboardWithAFullStop() {
        XCTAssertEqual(UIKeyboardType.forMoney(decimalSeparator: "."), .decimalPad)
        XCTAssertEqual(UIKeyboardType.forMoney(decimalSeparator: nil), .decimalPad)
        XCTAssertEqual(UIKeyboardType.forMoney(decimalSeparator: ","), .numbersAndPunctuation)
    }

    // MARK: 107. The dates on an exported timesheet

    func testTheExportedTimesheetHasTheWebsitesDates() throws {
        XCTAssertEqual(
            CanonicalBusinessEngine.paymentRunPeriodText(startDayKey: "2026-09-16", endDayKey: "2026-09-30"), "16 – 30 September 2026"
        )
        XCTAssertTrue(try source("Views/InvoicingView.swift").contains("periodDateRange: paymentRunText(for: week),"))
    }

    // MARK: 108. A run saved with no days

    func testARunWithNoDaysLeavesItsDaysNotCovered() throws {
        XCTAssertFalse(PaymentRunDateRange.unset.isSet)
        XCTAssertFalse((1...31).contains { PaymentRunDateRange.unset.contains(day: $0) })
        var settings = OrganizationInvoicingSettings.default
        settings.paymentRunDateRanges = [PaymentRunDateRange(startDay: 1, endDay: 15), .unset]
        let invoicing = settings.canonicalInvoicingSettings()
        XCTAssertEqual(
            PaymentRunMonthCoverage.legend(for: PaymentRunMonthCoverage.days(in: invoicing.paymentRunDateRanges)).text, "16 days not covered"
        )
        XCTAssertEqual(CanonicalBusinessEngine.validateInvoicingSettings(invoicing), "Payment run 2 needs a start and end day (1–31).")
        XCTAssertTrue(try source("Views/OrganisationInvoicingSettingsView.swift").contains("draft.paymentRunDateRanges.append(.unset)"))
    }

    // MARK: 119. Finding an exported timesheet by its month

    func testAPayRunIsFoundByEitherWayOfWritingItsMonth() {
        let run = WeekRange(start: LogicFixtures.day(2026, 11, 16), end: LogicFixtures.day(2026, 11, 30), title: "16 Nov 2026 - 30 Nov 2026")
        for needle in ["november", "30 november 2026", "nov 2026", "16 nov"] { XCTAssertTrue(run.matchesSearch(needle), needle) }
        XCTAssertFalse(run.matchesSearch("december"))
    }

    // MARK: 143. The words of a leave request

    func testLeaveHasTheWebsitesWords() throws {
        func words(_ status: HolidayStatus, cancelling: Bool = false) -> String {
            CanonicalBusinessEngine.leaveRowStatusText(status: status, cancellationRequested: cancelling)
        }
        XCTAssertEqual(words(.pending), "Awaiting approval")
        XCTAssertEqual(words(.approved), "Approved")
        XCTAssertEqual(words(.rejected), "Declined")
        XCTAssertEqual(words(.approved, cancelling: true), "Cancellation pending")
        let view = try source("Views/HolidayView.swift")
        for old in ["\"Pending approval\"", "\"Rejected\"", "\"Cancellation requested\""] { XCTAssertFalse(view.contains(old), old) }
    }

    // MARK: Words only a developer can use

    /// A refused "add a person" listed the account's flags and sent the person to a developer's page; others asked for new rules, or
    /// for a "Force Reload Data" button that Settings does not have.
    func testNobodyIsSentToADevelopersPage() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Project Planner")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil))
        let words = ["Firebase Console", "Firestore rules", "Firebase permissions", "report in console", "Force Reload", "Organization ID is", "Firebase not available"]
        var read = 0
        for case let file as URL in files where file.pathExtension == "swift" {
            read += 1
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
            for (index, line) in lines.enumerated() where ["rrorMessage = ", "NSLocalizedDescriptionKey:", "Message = ", "Text(\""].contains(where: line.contains) {
                for word in words { XCTAssertFalse(line.contains(word), "\(file.lastPathComponent):\(index + 1) \(word)") }
            }
        }
        XCTAssertGreaterThan(read, 100)
        XCTAssertTrue(try source("Core/UserStore.swift").contains("errorMessage = \"You can't add people in this company. Ask an admin.\""))
        XCTAssertEqual(FirebaseBackend.companyNotOpenedMessage, "This company could not be opened. Check your connection and try again.")
        XCTAssertFalse(ManageUsersLeaveCopy.changeUserTypeIntro.contains("Firestore"))
        // Both company loads leave the recovery alone while the words say offline (`recoverMissingOrganizationLink`).
        XCTAssertTrue(try source("FirebaseBackend.swift").contains("errorMessage = \"This phone appears to be offline. Reconnect and try again.\""))
        XCTAssertFalse(FirebaseBackend.companyNotOpenedMessage.lowercased().contains("offline"))
    }

    // MARK: 147. Before a signed timesheet is changed

    func testChangingASignedTimesheetAsksWithTheWebsitesSentence() throws {
        XCTAssertEqual(
            CanonicalBusinessEngine.constant("TIMESHEET_ENTRY_CHANGE_CLEARS_SIGNATURE_MESSAGE", as: String.self),
            "Adding, changing or deleting price work or an expense removes the signature from this timesheet. You will need to sign it again."
        )
        XCTAssertEqual(
            CanonicalBusinessEngine.timesheetEntryChangeClearsSignatureMessage,
            CanonicalBusinessEngine.constant("TIMESHEET_ENTRY_CHANGE_CLEARS_SIGNATURE_MESSAGE", as: String.self)
        )
        XCTAssertFalse(try source("Views/InvoicingView.swift").contains("If you add price work or expenses"))
    }

    // MARK: 154. "At a glance" on Payment runs

    func testAtAGlanceHasTheWebsitesLines() {
        var weekly = OrganizationInvoicingSettings.default
        weekly.paymentRunMode = .recurringTimeframe
        weekly.paymentDateMode = .recurringDate
        XCTAssertEqual(
            CanonicalBusinessEngine.paymentRunGlanceLines(weekly),
            ["Weekly in arrears: work Monday to Sunday", "Paid on the Friday after the week ends"]
        )
        var ranges = OrganizationInvoicingSettings.default
        ranges.paymentDates = [18, 3]
        XCTAssertEqual(
            CanonicalBusinessEngine.paymentRunGlanceLines(ranges),
            ["Run 1: work from the 1st–15th, paid on the 18th", "Run 2: work from the 16th–31st, paid on the 3rd"]
        )
    }

    // MARK: 160. An overtime booking with no times

    func testABookingWithNoTimesReadsFullDay() throws {
        XCTAssertEqual(CanonicalBusinessEngine.bookingShiftLabel("FULL DAY"), "Full day")
        XCTAssertEqual(CanonicalBusinessEngine.bookingShiftLabel("AM"), "Morning (AM)")
        XCTAssertTrue(try source("Views/Overtime/OvertimeViews.swift").contains("CanonicalBusinessEngine.bookingShiftLabel(line.timeSlot)"))
    }

    private func source(_ path: String) throws -> String {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Project Planner")
        return try String(contentsOf: app.appendingPathComponent(path), encoding: .utf8)
    }
}
