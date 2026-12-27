//
//  Rulebook1145DeclinedAmountTests.swift
//  RULEBOOK 1.145.0 §8 (owner decision 23 Dec, "yes pay £25"): a price work entry, an expense or a late extra the line
//  manager declined and then gave a new amount pays the amount typed. Before, the iPhone paid the original £40.00.
//

import XCTest
@testable import Project_Planner

@MainActor
final class Rulebook1145DeclinedAmountTests: XCTestCase {
    /// What an entry of £40.00 pays after the ⚙ (`timesheetEntryEffectiveAmount`), and the decision saved with it.
    private func pays(_ prior: TimesheetManagerDecision, typed: Double) throws -> (decision: TimesheetManagerDecision, amount: Double) {
        let edit = try XCTUnwrap(TimesheetDraftAdjustments.reviewerAmountEdit(prior: prior, originalAmount: 40, enteredAmount: typed))
        let amount = try XCTUnwrap(CanonicalBusinessEngine.timesheetEntryEffectiveAmount(
            decision: edit.decision.rawValue,
            revisedAmount: edit.revisedAmount,
            amount: 40
        ))
        return (edit.decision, amount)
    }

    func testADeclinedEntryGivenANewAmountPaysThatAmount() throws {
        let lower = try pays(.declined, typed: 25)
        XCTAssertEqual(lower.decision, .edited)
        XCTAssertEqual(lower.amount, 25, accuracy: 0.0001, "declined, then £25.00 typed")

        let higher = try pays(.declined, typed: 55.5)
        XCTAssertEqual(higher.decision, .edited)
        XCTAssertEqual(higher.amount, 55.5, accuracy: 0.0001)

        let aPennyMore = try pays(.declined, typed: 40.01)
        XCTAssertEqual(aPennyMore.decision, .edited)
        XCTAssertEqual(aPennyMore.amount, 40.01, accuracy: 0.0001, "the 1p tolerance does not apply after a decline")
    }

    func testTheOriginalAmountTypedAfterADeclineApprovesIt() throws {
        let edit = try XCTUnwrap(TimesheetDraftAdjustments.reviewerAmountEdit(prior: .declined, originalAmount: 40, enteredAmount: 40))
        XCTAssertEqual(edit.decision, .approved)
        XCTAssertNil(edit.revisedAmount)
        XCTAssertEqual(try pays(.declined, typed: 40).amount, 40, accuracy: 0.0001)
    }

    /// An entry that was not declined is `edited` at another amount, one penny included (RULEBOOK 1.190.0 §8, owner 26 Dec).
    func testAnEntryThatWasNotDeclinedIsAsBefore() throws {
        for prior in [TimesheetManagerDecision.approved, .pending, .edited] {
            XCTAssertEqual(try pays(prior, typed: 25).amount, 25, accuracy: 0.0001, prior.rawValue)
            let aPennyMore = try pays(prior, typed: 40.01)
            XCTAssertEqual(aPennyMore.decision, .edited, prior.rawValue)
            XCTAssertEqual(aPennyMore.amount, 40.01, accuracy: 0.0001, prior.rawValue)
            XCTAssertEqual(try pays(prior, typed: 40).decision, .approved, prior.rawValue)
        }
    }

    /// Price work, expenses and late extras: the reader gives the stored decision, the ⚙ uses it, and the reader gives
    /// the new amount back.
    func testTheThreeKindsOfEntryKeepTheNewAmountAfterAReload() throws {
        let sheet: [String: Any] = [
            "userId": "TEST-OP",
            "weekStartKey": "2026-12-01",
            "expenseEntries": [["id": "ex1", "title": "Parking", "amount": 40, "jobNumber": "J1", "date": "2026-12-02"]],
            "priceWorkEntries": [["id": "pw1", "title": "Fit doors", "amount": 40, "jobNumber": "J1", "startDate": "2026-12-02"]],
        ]
        for (list, id) in [("expenseEntries", "ex1"), ("priceWorkEntries", "pw1")] {
            let entry = try XCTUnwrap((sheet[list] as? [[String: Any]])?.first)
            func reviewed(_ decision: TimesheetManagerDecision, _ revised: Double?) throws -> [String: Any] {
                let written = try XCTUnwrap(CanonicalBusinessEngine.timesheetEntryReviewWriteFields(
                    storedSheet: sheet,
                    entries: [(id: id, amount: 40, managerDecision: decision.rawValue, managerRevisedAmount: revised)],
                    reviewedByUserId: "TEST-LM",
                    reviewedAtMs: 1_797_000_000_000
                ))
                let review = try XCTUnwrap(written["extraEntryReviews.\(id)"])
                var out = sheet
                out["extraEntryReviews"] = [id: review]
                return out
            }
            let declined = try XCTUnwrap(CanonicalBusinessEngine.timesheetEntryDecision(sheet: try reviewed(.declined, nil), entry: entry))
            XCTAssertEqual(declined.decision, "declined", list)
            let prior = try XCTUnwrap(TimesheetManagerDecision(rawValue: declined.decision))
            let edit = try XCTUnwrap(TimesheetDraftAdjustments.reviewerAmountEdit(
                prior: prior,
                originalAmount: 40,
                enteredAmount: 25
            ))
            let after = try XCTUnwrap(CanonicalBusinessEngine.timesheetEntryDecision(
                sheet: try reviewed(edit.decision, edit.revisedAmount),
                entry: entry
            ))
            XCTAssertEqual(after.decision, "edited", list)
            XCTAssertEqual(after.revisedAmount ?? 0, 25, accuracy: 0.0001, list)
        }
    }

    /// The three ways in all ask the rulebook: no Swift copy of the test is left.
    func testTheReviewScreenHasNoCopyOfTheRule() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Project Planner/Views/InvoicingView.swift")
        let source = try String(contentsOf: url, encoding: .utf8)
        XCTAssertEqual(source.components(separatedBy: "TimesheetDraftAdjustments.reviewerAmountEdit(").count - 1, 3)
        XCTAssertFalse(source.contains("prior == .declined"))
    }
}
