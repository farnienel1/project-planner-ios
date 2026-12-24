//
//  Rulebook1151EntryChangeTests.swift
//  RULEBOOK 1.151.0 §8 (owner decisions 23 Dec): changing price work or an expense takes the signature off the timesheet,
//  and a person who signs their own can change one an earlier line manager signed off. Before, adding kept the signature
//  and the older sheet refused the change.
//

import XCTest
@testable import Project_Planner

@MainActor
final class Rulebook1151EntryChangeTests: XCTestCase {
    private let signedAt = Date(timeIntervalSince1970: 1_796_000_000)
    private let managerAt = Date(timeIntervalSince1970: 1_796_003_600)
    private let start = Date(timeIntervalSince1970: 1_794_787_200)
    private let end = Date(timeIntervalSince1970: 1_796_083_200)

    private func expense(_ title: String, _ amount: Double) -> TimesheetExpenseEntry {
        TimesheetExpenseEntry(id: UUID(), title: title, details: "", jobNumber: "J1", date: signedAt, amount: amount)
    }

    /// One expense, signed by its person and, when asked, by a line manager.
    private func signedDraft(lineManager: Bool = false) -> TimesheetDraft {
        var draft = TimesheetDraft()
        draft.expenseEntries = [expense("TEST-Parking", 40)]
        draft.operativeSignedAt = signedAt
        draft.operativeSignedByName = "TEST-Person"
        draft.operativeSignatureImageBase64 = "AAA"
        if lineManager {
            draft.managerSignedAt = managerAt
            draft.managerSignedByName = "TEST-Manager"
            draft.managerSignedByUserId = "lm"
            draft.managerSignatureImageBase64 = "BBB"
        }
        return draft
    }

    private func adding(to draft: TimesheetDraft) -> TimesheetDraft {
        var next = draft
        next.expenseEntries.append(expense("TEST-Fuel", 25))
        return next
    }

    private func stored(_ draft: TimesheetDraft) -> [String: Any] {
        var sheet = FirebaseBackend.firestoreJSON(TimesheetDraftStore.asFirestoreMap(draft)) as? [String: Any] ?? [:]
        sheet["userId"] = "op"
        sheet["__documentId"] = "timesheet_op_1794787200"
        return sheet
    }

    private func answer(
        _ next: TimesheetDraft,
        stored server: [String: Any],
        loaded: TimesheetDraft?,
        lineManager: Bool
    ) -> RulebookTimesheetSignatureAnswer? {
        TimesheetOwnerChange.signatureAnswer(
            draft: next,
            server: server,
            loaded: loaded,
            writerId: "op",
            organizationId: "TEST-ORG",
            userId: "op",
            subjectHasLineManager: lineManager,
            weekStart: start,
            weekEnd: end
        )
    }

    func testAddingAnExpenseTakesThePersonsSignatureOff() throws {
        let before = signedDraft()
        let after = try XCTUnwrap(TimesheetOwnerChange.afterEntryChange(before: before, after: adding(to: before), selfSigned: false))
        XCTAssertNil(after.operativeSignedAt)
        XCTAssertNil(after.operativeSignedByName)
        XCTAssertNil(after.operativeSignatureImageBase64)
        XCTAssertEqual(after.expenseEntries.map(\.amount), [40, 25])

        let unchanged = try XCTUnwrap(TimesheetOwnerChange.afterEntryChange(before: before, after: before, selfSigned: false))
        XCTAssertEqual(unchanged.operativeSignedAt, signedAt, "a save that changes nothing removes nothing")
    }

    func testTheSaveBlanksTheStoredSignatureAndNeverTheLineManagers() throws {
        let before = signedDraft()
        let result = try XCTUnwrap(answer(adding(to: before), stored: stored(before), loaded: before, lineManager: true))
        XCTAssertNil(result.refusal)
        XCTAssertTrue(result.cleared["operativeSignedAt"] is NSNull)
        XCTAssertEqual(result.cleared["operativeSignedByName"] as? String, "")
        XCTAssertNil(result.cleared["managerSignedAt"])

        // Signed on another device: this screen had loaded it unsigned.
        var unsigned = before
        TimesheetApprovalPolicy.clearSignatures(draft: &unsigned)
        let elsewhere = try XCTUnwrap(answer(adding(to: unsigned), stored: stored(before), loaded: unsigned, lineManager: true))
        XCTAssertTrue(elsewhere.cleared["operativeSignedAt"] is NSNull)
    }

    func testASaveThatChangesNoEntryTouchesNoSignature() throws {
        let before = signedDraft(lineManager: true)
        var note = before
        note.managerNote = "TEST-Note"
        let result = try XCTUnwrap(answer(note, stored: stored(before), loaded: before, lineManager: true))
        XCTAssertNil(result.refusal)
        XCTAssertTrue(result.cleared.isEmpty)
    }

    func testAChangeIsRefusedOnceTheLineManagerHasSigned() throws {
        let loaded = signedDraft()
        var signedOff = loaded
        signedOff.managerSignedAt = managerAt
        let result = try XCTUnwrap(answer(adding(to: loaded), stored: stored(signedOff), loaded: loaded, lineManager: true))
        XCTAssertEqual(result.refusal, "This timesheet is signed off — add it to your next timesheet.")
        XCTAssertTrue(result.cleared.isEmpty)
    }

    func testASelfSignedPersonCanChangeAnOlderSignedOffSheet() throws {
        let before = signedDraft(lineManager: true)
        let result = try XCTUnwrap(answer(adding(to: before), stored: stored(before), loaded: before, lineManager: false))
        XCTAssertNil(result.refusal)
        XCTAssertTrue(result.cleared["operativeSignedAt"] is NSNull)
        XCTAssertTrue(result.cleared["managerSignedAt"] is NSNull)
        XCTAssertTrue(result.cleared["approvedAt"] is NSNull)
        XCTAssertEqual(result.cleared["approvedByName"] as? String, "")

        let blank = Set(result.cleared.keys)
        let keys = ["expenseEntries", "priceWorkEntries"] + Array(blank)
        let kept = try XCTUnwrap(CanonicalBusinessEngine.timesheetOwnerWritableKeys(
            keys, subjectHasLineManager: false, managerSigned: true, clearsManagerSignOff: true, blankKeys: blank
        ))
        XCTAssertEqual(kept, Set(keys), "the entries and the blank sign-off go in one write")

        // Never for someone whose line manager signs.
        let refused = try XCTUnwrap(answer(adding(to: before), stored: stored(before), loaded: before, lineManager: true))
        XCTAssertNotNil(refused.refusal)
    }

    func testTheScreenSaysSoFirstOnlyWhenASignatureWouldGo() {
        func warns(_ draft: TimesheetDraft, selfSigned: Bool) -> Bool {
            CanonicalBusinessEngine.timesheetEntryChangeWarning(sheet: TimesheetOwnerChange.sheet(draft), selfSigned: selfSigned) != nil
        }
        XCTAssertTrue(warns(signedDraft(), selfSigned: false))
        XCTAssertTrue(warns(signedDraft(lineManager: true), selfSigned: true), "an older sign-off")
        XCTAssertFalse(warns(signedDraft(lineManager: true), selfSigned: false), "closed: late extras are separate")
        XCTAssertFalse(warns(TimesheetDraft(), selfSigned: false))
        var exported = signedDraft()
        exported.exportedAt = managerAt
        XCTAssertFalse(warns(exported, selfSigned: true))
    }

    func testAnEarlierLineManagersDecisionStaysOnTheStoredEntry() throws {
        let storedRows: [[String: Any]] = [["id": "EX1", "amount": 40.0, "managerDecision": "declined"]]
        let next: [[String: Any]] = [
            ["id": "ex1", "amount": 40.0, "managerDecision": "approved"],
            ["id": "EX2", "amount": 25.0, "managerDecision": "approved"],
        ]
        let rows = try XCTUnwrap(TimesheetOwnerChange.keepingStoredDecisions(next, stored: storedRows) as? [[String: Any]])
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0]["managerDecision"] as? String, "declined", "a declined £40.00 is not paid by the person's own save")
        XCTAssertEqual(rows[1]["managerDecision"] as? String, "approved")
    }
}
