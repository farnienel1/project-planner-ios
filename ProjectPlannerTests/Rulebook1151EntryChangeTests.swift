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

    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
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
        let unsigned = TimesheetOwnerChange.clearing(["operativeSignedAt", "operativeSignedByName", "operativeSignatureImageBase64"], in: before)
        let elsewhere = try XCTUnwrap(answer(adding(to: unsigned), stored: stored(before), loaded: unsigned, lineManager: true))
        XCTAssertTrue(elsewhere.cleared["operativeSignedAt"] is NSNull)

        // Fault 32 (owner 24 Dec): it was taken off without a word. They were not asked, so they are told once it is saved,
        // in the rulebook's words; on this device they were asked first.
        XCTAssertTrue(result.signatureRemoved)
        XCTAssertNil(TimesheetOwnerChange.signatureRemovedNotice(result, loaded: before))
        XCTAssertTrue(elsewhere.signatureRemoved)
        XCTAssertEqual(
            TimesheetOwnerChange.signatureRemovedNotice(elsewhere, loaded: unsigned),
            "Your change is saved. You had signed this timesheet on another device, so that signature was removed. Please sign it again."
        )
        let unsignedEverywhere = try XCTUnwrap(answer(adding(to: unsigned), stored: stored(unsigned), loaded: unsigned, lineManager: true))
        XCTAssertFalse(unsignedEverywhere.signatureRemoved)
        XCTAssertNil(TimesheetOwnerChange.signatureRemovedNotice(unsignedEverywhere, loaded: unsigned))
    }

    /// Fault 32: a line manager's signature that was not saved stayed on the screen and on the phone. It comes off; what
    /// they decided stays, and an earlier sign-off is back.
    func testAFailedSignOffComesOffTheScreen() throws {
        for earlier in [false, true] {
            let before = signedDraft(lineManager: earlier)
            var signed = before
            XCTAssertTrue(TimesheetDraftStore.applySignOff(
                to: &signed, role: "manager", signedAt: managerAt.addingTimeInterval(3_600), signedByName: "TEST-Second",
                signedByUserId: "lm2", signatureImageBase64: "CCC"
            ))
            signed.weeklyReportOverride = TimesheetWeeklyReportOverride(
                approvedAt: managerAt, approvedByUserId: "lm2", approvedByName: "TEST-Second", selfSigned: false, lines: [],
                priceWork: [], expenses: []
            )
            var shown = signed
            shown.expenseEntries[0].managerDecision = .declined
            let after = TimesheetDraftStore.withoutFailedSignOff(shown, signed: signed, before: before)
            XCTAssertEqual(after.managerSignedAt, before.managerSignedAt)
            XCTAssertEqual(after.managerSignedByName, before.managerSignedByName)
            XCTAssertEqual(after.managerSignedByUserId, before.managerSignedByUserId)
            XCTAssertEqual(after.managerSignatureImageBase64, before.managerSignatureImageBase64)
            XCTAssertNil(after.weeklyReportOverride)
            XCTAssertEqual(after.operativeSignedAt, signedAt, "the person's own stays")
            XCTAssertEqual(after.expenseEntries[0].managerDecision, .declined)

            // Read again meanwhile: what the server has stays.
            let readAgain = TimesheetDraftStore.withoutFailedSignOff(before, signed: signed, before: signedDraft())
            XCTAssertEqual(readAgain.managerSignedAt, before.managerSignedAt)
        }
        let view = try source("Project Planner/Views/InvoicingView.swift")
        XCTAssertTrue(view.contains(
            "let message = await counterSignSave.value\n                        if message != nil { takeOffFailedSignOff(signed: signedDraft, before: beforeSigning) }"
        ))
        XCTAssertTrue(view.contains("if signatures.signatureRemoved { onSignatureRemoved?(signatureRemovedNotice) }"))
        XCTAssertTrue(view.contains("TimesheetNoticeRow(id: \"signatureRemoved\", tone: \"amber\", text: notice.text)"))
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
            TimesheetOwnerChange.takesSignatureOff(draft, selfSigned: selfSigned)
        }
        XCTAssertTrue(warns(signedDraft(), selfSigned: false))
        XCTAssertTrue(warns(signedDraft(lineManager: true), selfSigned: true), "an older sign-off")
        XCTAssertFalse(warns(signedDraft(lineManager: true), selfSigned: false), "closed: late extras are separate")
        XCTAssertFalse(warns(TimesheetDraft(), selfSigned: false))
        // Only the earlier line manager's signature is left on it.
        var onlyManager = signedDraft(lineManager: true)
        onlyManager.operativeSignedAt = nil
        onlyManager.operativeSignedByName = nil
        onlyManager.operativeSignatureImageBase64 = nil
        XCTAssertTrue(warns(onlyManager, selfSigned: true))
        XCTAssertEqual(
            TimesheetOwnerChange.warning(onlyManager, selfSigned: true),
            "Adding, changing or deleting price work or an expense removes the signature from this timesheet. You will need to sign it again."
        )
        XCTAssertFalse(warns(onlyManager, selfSigned: false), "their line manager signs: closed")
        var exported = signedDraft()
        exported.exportedAt = managerAt
        XCTAssertFalse(warns(exported, selfSigned: true))
    }

    /// Point 53 (RULEBOOK 1.197.0): a sheet the person signs themselves takes no price work or expense once exported, and Add,
    /// Edit and Delete are off before a form opens, with the sentence the save refuses with.
    func testAnExportedSheetTakesNoEntriesAndSaysWhy() throws {
        func answers(_ exportedAt: Date?, _ invoiceGeneratedAt: Date? = nil) -> [RulebookTimesheetExtrasPermission] {
            [
                CanonicalBusinessEngine.timesheetOwnerCanAddExtras(
                    managerSignedAt: nil, approvedAt: nil, exportedAt: exportedAt, invoiceGeneratedAt: invoiceGeneratedAt, selfSigned: true
                ),
                CanonicalBusinessEngine.canEditTimesheetEntry(
                    managerSignedAt: nil, approvedAt: nil, exportedAt: exportedAt, invoiceGeneratedAt: invoiceGeneratedAt,
                    viewerIsOwner: true, selfSigned: true
                ),
            ]
        }
        XCTAssertTrue(answers(nil).allSatisfy(\.allowed), "signed, not exported: still open")
        for answer in answers(managerAt) {
            XCTAssertFalse(answer.allowed)
            XCTAssertEqual(answer.message, "This timesheet has been exported — add it to your next timesheet.")
        }
        XCTAssertTrue(
            answers(managerAt, managerAt.addingTimeInterval(-30)).allSatisfy(\.allowed),
            "a time left by an older build's own PDF is not an export"
        )
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let page = try String(contentsOf: root.appendingPathComponent("Project Planner/Views/InvoicingView.swift"), encoding: .utf8)
        for rule in ["timesheetOwnerCanAddExtras(", "canEditTimesheetEntry("] {
            let call = try XCTUnwrap(page.range(of: "return CanonicalBusinessEngine.\(rule)"))
            let given = page[call.upperBound...].prefix(300)
            XCTAssertTrue(given.contains("exportedAt: draft.exportedAt,") && given.contains("invoiceGeneratedAt: draft.invoiceGeneratedAt,"), rule)
        }
    }

    /// The stored sheet, an earlier line manager's decision inside its only expense.
    private func storedWithDecision(_ decision: String, revised: Double? = nil, withId: Bool = true) -> [String: Any] {
        var row: [String: Any] = [
            "title": "TEST-Parking", "details": "", "jobNumber": "J1", "date": ["seconds": 1_796_000_000, "nanoseconds": 0],
            "amount": 40.0, "managerDecision": decision,
        ]
        if withId { row["id"] = "EX1" }
        if let revised { row["managerRevisedAmount"] = revised }
        return ["__documentId": "timesheet_op_1794787200", "userId": "op", "expenseEntries": [row]]
    }

    func testAnEarlierLineManagersDecisionStaysOnTheStoredEntry() throws {
        let next: [String: Any] = ["managerNote": "TEST-Note", "expenseEntries": [
            ["id": "ex1", "amount": 40.0, "managerDecision": "approved"],
            ["id": "EX2", "amount": 25.0, "managerDecision": "approved"],
        ] as [[String: Any]]]
        let kept = TimesheetOwnerChange.keepingStoredDecisions(in: next, stored: storedWithDecision("declined"))
        let rows = try XCTUnwrap(kept["expenseEntries"] as? [[String: Any]])
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0]["managerDecision"] as? String, "declined", "a declined £40.00 is not paid by the person's own save")
        XCTAssertEqual(rows[1]["managerDecision"] as? String, "approved")
        XCTAssertEqual(kept["managerNote"] as? String, "TEST-Note")
    }

    func testADecisionOnAnEntryStoredWithoutAnIdStays() throws {
        let server = storedWithDecision("edited", revised: 20, withId: false)
        let storedRow = try XCTUnwrap((server["expenseEntries"] as? [[String: Any]])?.first)
        let id = try XCTUnwrap(CanonicalBusinessEngine.timesheetEntryId(
            sheetDocumentId: "timesheet_op_1794787200", kind: "expense", index: 0, entry: storedRow
        ))
        let read = try XCTUnwrap(CanonicalBusinessEngine.parseTimesheetEntries(
            sheetDocumentId: "timesheet_op_1794787200", sheet: server, ownerUserIds: ["op"]
        )?.rows("expenseEntries").first)
        XCTAssertEqual(read.id, id, "the id this app reads the entry under, and saves it with")

        let next: [String: Any] = ["expenseEntries": [["id": id, "amount": 40.0, "managerDecision": "approved"]] as [[String: Any]]]
        let kept = TimesheetOwnerChange.keepingStoredDecisions(in: next, stored: server)
        let row = try XCTUnwrap((kept["expenseEntries"] as? [[String: Any]])?.first)
        XCTAssertEqual(row["managerDecision"] as? String, "edited")
        XCTAssertEqual(row["managerRevisedAmount"] as? Double, 20)
    }

    /// Owner, 24 Dec ("Yes"; the pay row of 23 Dec): also for a person whose line manager signs.
    func testThePersonsChangeNeverPaysAnotherEntryThatWasDeclined() throws {
        // An older sheet: the decline is inside the entry. Only the person's own signature is on it now.
        var before = signedDraft()
        before.expenseEntries[0].managerDecision = .declined
        before.priceWorkEntries = [TimesheetPriceWorkEntry(
            id: UUID(), title: "TEST-Doors", details: "", jobNumber: "J1", agreedManagerName: "TEST-Manager", startDate: signedAt, amount: 300
        )]
        before.payrollLineReviews = ["L1": TimesheetPayrollLineReview(decision: .declined, revisedAmount: nil)]

        let changes: [(inout TimesheetDraft) -> Void] = [
            { $0.priceWorkEntries[0].amount = 350 },
            { $0.priceWorkEntries.removeAll() },
            { $0.expenseEntries.append(self.expense("TEST-Fuel", 25)) },
        ]
        for selfSigned in [false, true] {
            for change in changes {
                let after = try XCTUnwrap(TimesheetOwnerChange.applying(change, to: before, selfSigned: selfSigned))
                XCTAssertNil(after.operativeSignedAt)
                XCTAssertEqual(after.expenseEntries[0].managerDecision, .declined)
                XCTAssertEqual(after.payrollLineReviews["L1"]?.decision, .declined)
            }
        }
    }

    /// 1.167.0: the declined entry the person edits is paid only once a reviewer approves it, on the screen and in the write.
    func testTheDeclinedEntryThePersonEditsWaitsForAReviewer() throws {
        for selfSigned in [false, true] {
            var before = signedDraft()
            before.expenseEntries[0].managerDecision = .declined
            var other = expense("TEST-Tolls", 10)
            other.managerDecision = .edited
            other.managerRevisedAmount = 5
            before.expenseEntries.append(other)
            let after = try XCTUnwrap(TimesheetOwnerChange.applying(
                { $0.expenseEntries[0].amount = 45 }, to: before, selfSigned: selfSigned
            ))
            XCTAssertEqual(after.expenseEntries.map(\.managerDecision), [.pending, .edited])
            XCTAssertEqual(after.expenseEntries.map(\.managerRevisedAmount), [0, 5])
            XCTAssertEqual(after.expenseEntries.map(\.amount), [45, 10])

            // And in the write: the other entry keeps the decision it is stored with, this one takes the plan's.
            let server = stored(before)
            let changed = try XCTUnwrap(TimesheetOwnerChange.changedEntryIds(
                from: TimesheetDraftStore.asFirestoreMap(before), to: TimesheetDraftStore.asFirestoreMap(after)
            ))
            XCTAssertEqual(changed["expenseEntries"], [before.expenseEntries[0].id.uuidString.lowercased()])
            XCTAssertEqual(changed["priceWorkEntries"], [])
            var next = TimesheetDraftStore.asFirestoreMap(after)
            var rows = try XCTUnwrap(next["expenseEntries"] as? [[String: Any]])
            rows[0]["managerDecision"] = "approved"
            rows[1]["managerDecision"] = "approved"
            next["expenseEntries"] = rows
            let planned = try XCTUnwrap(answer(after, stored: server, loaded: before, lineManager: !selfSigned)).entries
            let kept = TimesheetOwnerChange.keepingStoredDecisions(in: next, stored: server, except: changed, planned: planned)
            let written = try XCTUnwrap(kept["expenseEntries"] as? [[String: Any]])
            XCTAssertEqual(written.map { $0["managerDecision"] as? String }, ["pending", "edited"])
            XCTAssertEqual((written[0]["managerRevisedAmount"] as? NSNumber)?.doubleValue, 0)
        }
    }

    func testAnEditSavedWithNothingChangedKeepsTheSignature() throws {
        for selfSigned in [false, true] {
            var before = signedDraft()
            before.expenseEntries[0].managerDecision = .declined
            // Edit gives the entry back with the same fields (its fingerprint is always dropped).
            let same = try XCTUnwrap(TimesheetOwnerChange.applying(
                { $0.expenseEntries[0].reviewFingerprint = nil }, to: before, selfSigned: selfSigned
            ))
            XCTAssertEqual(same.operativeSignedAt, signedAt)
            XCTAssertEqual(same.operativeSignedByName, "TEST-Person")
            XCTAssertEqual(same.operativeSignatureImageBase64, "AAA")
            XCTAssertEqual(same.expenseEntries[0].managerDecision, .declined)

            let edited = try XCTUnwrap(TimesheetOwnerChange.applying(
                { $0.expenseEntries[0].amount = 41 }, to: before, selfSigned: selfSigned
            ))
            XCTAssertNil(edited.operativeSignedAt)
            XCTAssertEqual(edited.expenseEntries[0].amount, 41)
        }
    }

    func testASecondSaveKeepsAFileThisScreenNeverSawAndTheSignature() throws {
        // Opened before the people list loaded: the stored expense has a file under the person's other id, not shown here.
        let screen = signedDraft()
        var withFile = screen
        let file = PayeClaimEvidence(
            path: "organizations/TEST-ORG/payeClaims/older-id/TEST-a.jpg", name: "TEST-a.jpg", kind: "photo", contentType: nil, auditId: nil
        )
        withFile.expenseEntries[0].evidence = [file]
        let server = stored(withFile)
        var note = screen
        note.managerNote = "TEST-Note"

        // What a save remembers is the sheet as this screen has it (`edited`), so the next save starts from the same place.
        let view = try source("Project Planner/Views/InvoicingView.swift")
        XCTAssertTrue(view.contains("var written = TimesheetOwnerChange.clearing(Set(signatures.cleared.keys), in: edited)"))
        let second = TimesheetDraftStore.preparedForSave(note, server: server, loaded: screen, rosterLoaded: true)
        XCTAssertEqual(second.draft?.expenseEntries[0].evidence.map(\.path), [file.path], "the file stays on the sheet")
        let result = try XCTUnwrap(answer(note, stored: server, loaded: screen, lineManager: true))
        XCTAssertNil(result.refusal)
        XCTAssertTrue(result.cleared.isEmpty, "a note is not an entry change")

        // Remembering the sheet with the file added back did both.
        let before = TimesheetDraftStore.preparedForSave(note, server: server, loaded: withFile, rosterLoaded: true)
        XCTAssertEqual(before.draft?.expenseEntries[0].evidence, [])
        XCTAssertEqual(answer(note, stored: server, loaded: withFile, lineManager: true)?.cleared.isEmpty, false)
    }

    /// The save needs a backend and the questions are private to the screen, so this checks that each still asks the
    /// functions the tests above call.
    func testTheSaveAndTheScreenUseTheseAnswers() throws {
        let view = try source("Project Planner/Views/InvoicingView.swift")
        func part(_ from: String, to end: String) throws -> String { try self.part(of: view, from, to: end) }

        let save = try part("static func saveToCloud(", to: "static let rosterNotLoadedMessage")
        for line in [
            "if !reviewer {\n            guard let answer = TimesheetOwnerChange.signatureAnswer(\n                draft: edited,",
            // Fault 32 with 1.171.0: what they are told is judged on the sheet this page was read from, as the answer is.
            "signatureRemovedNotice = TimesheetOwnerChange.signatureRemovedNotice(answer, loaded: loadedSheet)",
            "if let refusal = answer.refusal { return refusal }\n            signatures = answer",
            "for (key, blank) in signatures.cleared { fields[key] = blank }",
            "guard let changedEntryIds = TimesheetOwnerChange.changedEntryIds(from: entriesBefore, to: asFirestoreMap(edited)) else {",
            "fields = TimesheetOwnerChange.keepingStoredDecisions(\n                in: fields, stored: server, except: changedEntryIds, planned: signatures.entries\n            )",
            "if !reviewer { base = TimesheetOwnerChange.keepingStoredDecisions(in: base, stored: server) }",
        ] {
            XCTAssertTrue(save.contains(line), line)
        }
        // Of several presses only the save that is sent tells them (`TimesheetSaveOrder`), so the page's one save call asks it.
        XCTAssertEqual(view.components(separatedBy: "onSignatureRemoved?(").count, 2)
        XCTAssertTrue(view.contains("turn: turn,\n                onSignatureRemoved: {"))

        let change = try part("private func applyEntryChangeSaving(", to: "private func saveDraft(")
        XCTAssertTrue(change.contains(
            "guard let next = TimesheetOwnerChange.applying(\n                change, to: previous, selfSigned: selfSigned\n"
        ))
        XCTAssertTrue(change.contains("draft = next\n"))

        let question = try part("private var entryChangeTakesSignatureOff: Bool {", to: "private func beginEditingEntry(")
        XCTAssertTrue(question.contains("return TimesheetOwnerChange.takesSignatureOff(signatureBeingSaved ?? draft, selfSigned: selfSigned)"))
        let adding = try part("private func beginAddingExtra(", to: "private var signedSheetFullyApproved")
        XCTAssertTrue(adding.contains("if signedSheetFullyApproved || entryChangeTakesSignatureOff {\n            showPostSignExtraWarning = true\n            return"))
        let editing = try part("private func beginEditingEntry(", to: "private func openEntryEditor(")
        XCTAssertTrue(editing.contains("guard entryChangeTakesSignatureOff else {\n            openEntryEditor(target)\n            return"))
        XCTAssertTrue(editing.contains("showPostSignExtraWarning = true"))
        XCTAssertTrue(view.contains("beginEditingEntry(.priceWork(item.id))"))
        XCTAssertTrue(view.contains("beginEditingEntry(.expense(item.id))"))
        XCTAssertTrue(view.contains("Text(entryEditClearsSignatures || entryChangeTakesSignatureOff\n"))
    }

    /// Fault 31 (owner 24 Dec): Accept on "Re-sign required" took the signature off and saved, then opened the form, so
    /// Cancel on the form left the sheet unsigned. It only opens the form; the new entry's own save takes it off.
    func testAcceptOnlyOpensTheForm() throws {
        let view = try source("Project Planner/Views/InvoicingView.swift")
        let start = try XCTUnwrap(view.range(of: "Button(pendingEntryEdit == nil ? \"Accept — add anyway\" : \"Accept\") {"))
        let end = try XCTUnwrap(view.range(of: "Button(\"Decline\", role: .cancel) {", range: start.upperBound..<view.endIndex))
        let accept = view[start.upperBound..<end.lowerBound]
        XCTAssertTrue(accept.contains("openPendingExtraSheet()"))
        XCTAssertTrue(accept.contains("guard extrasPermission.allowed else {"), "still never once the line manager signed")
        for write in ["saveDraft(", "draft = ", "TimesheetDraftStore.save("] {
            XCTAssertFalse(accept.contains(write), write)
        }
        // The save of the new entry takes every signature off a sheet signed off in full (a person who signs their own).
        var approved = signedDraft(lineManager: true)
        approved.approvedAt = managerAt
        let after = try XCTUnwrap(TimesheetOwnerChange.applying(
            { $0.expenseEntries.append(self.expense("TEST-Fuel", 25)) }, to: approved, selfSigned: true
        ))
        XCTAssertNil(after.operativeSignedAt)
        XCTAssertNil(after.managerSignedAt)
        XCTAssertNil(after.approvedAt)
        XCTAssertNil(after.weeklyReportOverride)
        XCTAssertEqual(after.expenseEntries.count, 2)
    }

    /// The check a line manager's save carries when they sign `screen` off, as the save makes it from the fields it writes.
    private func signingOff(_ screen: TimesheetDraft, lineManager: Bool = true) throws -> TimesheetNewSignature {
        var draft = screen
        XCTAssertTrue(TimesheetDraftStore.applySignOff(
            to: &draft, role: "manager", signedAt: managerAt, signedByName: "TEST-Manager", signedByUserId: "lm", signatureImageBase64: "BBB"
        ))
        return try XCTUnwrap(counterSign(changed: TimesheetDraftStore.asFirestoreMap(draft), draft: draft, lineManager: lineManager))
    }

    private func counterSign(changed: [String: Any], draft: TimesheetDraft, lineManager: Bool = true) -> TimesheetNewSignature? {
        TimesheetOwnerChange.newSignature(
            changed: changed, draft: draft, signing: nil, writerId: "lm", writerIsReviewer: true, organizationId: "TEST-ORG", userId: "op",
            subjectHasLineManager: lineManager, weekStart: start, weekEnd: end
        )
    }

    /// Owner, 24 Dec ("Ok"): refused when the person changed or signed the timesheet again meanwhile.
    func testALineManagersSignatureIsSavedOnlyBesideTheOneTheySaw() throws {
        let screen = signedDraft()
        func refusal(_ stored: TimesheetDraft, lineManager: Bool = true) throws -> String? {
            try signingOff(screen, lineManager: lineManager).refusal(
                stored: TimesheetDraftStore.asFirestoreMap(stored), documentId: "timesheet_op_1794787200"
            )
        }
        let changed = "This timesheet changed while you were reviewing it, so your signature was not saved. "
            + "Reload it: you can sign it off once the person has signed it."
        XCTAssertEqual(CanonicalBusinessEngine.timesheetCounterSignChangedMessage, changed)

        XCTAssertNil(try refusal(screen), "a normal sign-off")
        var note = screen
        note.managerNote = "TEST-Note"
        XCTAssertNil(try refusal(note), "their signature is still the one on the screen")
        var partSecond = screen
        partSecond.operativeSignedAt = signedAt.addingTimeInterval(0.4)
        XCTAssertNil(try refusal(partSecond), "a copy that lost part of a second")

        var again = screen
        again.operativeSignedAt = signedAt.addingTimeInterval(60)
        XCTAssertEqual(try refusal(again), changed, "signed again")
        XCTAssertNil(try refusal(again, lineManager: false), "a person who signs their own needs nobody else's")
        let edited = try XCTUnwrap(TimesheetOwnerChange.applying(
            { $0.expenseEntries[0].amount = 45 }, to: screen, selfSigned: false
        ))
        XCTAssertEqual(try refusal(edited), changed, "changed, not signed again yet")

        // Signing off again over an older sign-off is checked too; the same sign-off already stored is not a new one.
        var signedOff = again
        signedOff.managerSignedAt = managerAt.addingTimeInterval(-600)
        XCTAssertEqual(try refusal(signedOff), changed)
        signedOff.managerSignedAt = managerAt
        XCTAssertNil(try refusal(signedOff))
    }

    func testOnlyASaveThatSignsOffIsChecked() throws {
        let draft = signedDraft(lineManager: true)
        XCTAssertNil(counterSign(changed: ["managerNote": "TEST-Note"], draft: draft), "a sign-off that was there already")
        XCTAssertNil(counterSign(changed: ["managerSignedAt": NSNull()], draft: draft))
        XCTAssertNil(counterSign(changed: TimesheetDraftStore.asFirestoreMap(signedDraft()), draft: signedDraft()))
        XCTAssertNotNil(counterSign(changed: TimesheetDraftStore.asFirestoreMap(draft), draft: draft))
    }

    /// The write needs a backend, so this checks the order inside its transaction and what the screen does with a refusal.
    func testASignOffIsDecidedInItsOwnWriteAndARefusedOneIsNotShown() throws {
        let backend = try source("Project Planner/FirebaseBackend.swift")
        let save = try part(of: backend, "func saveTimesheetState(", to: "nonisolated private static func runTimesheetSignature(")
        XCTAssertTrue(save.contains("if let newSignature {\n            let refusal = try await Self.runTimesheetSignature("))
        XCTAssertTrue(save.contains("if let refusal { throw TimesheetSignatureRefused(message: refusal) }\n        } else if exists {\n            try await ref.updateData(stamped)"))
        let write = try part(of: backend, "nonisolated private static func runTimesheetSignature(", to: "Export's stamp.")
        let read = try XCTUnwrap(write.range(of: "snapshot = try transaction.getDocument(ref)"))
        let refuse = try XCTUnwrap(write.range(of: "let refusal = newSignature.refusal(stored: snapshot.data(), documentId: snapshot.documentID) {\n                return \"refused|\" + refusal"))
        let update = try XCTUnwrap(write.range(of: "transaction.updateData(fields.object, forDocument: ref)"))
        XCTAssertTrue(read.upperBound < refuse.lowerBound && refuse.upperBound < update.lowerBound)

        let view = try source("Project Planner/Views/InvoicingView.swift")
        let cloud = try part(of: view, "static func saveToCloud(", to: "static let rosterNotLoadedMessage")
        XCTAssertTrue(cloud.contains("newSignature: TimesheetOwnerChange.newSignature(\n                    changed: changed,\n                    draft: edited,\n                    signing: signing,"))
        XCTAssertTrue(cloud.contains("catch let refused as TimesheetSignatureRefused {\n            return refused.message"))
        let review = try part(of: view, "private struct OperativeTimesheetReviewView: View {", to: "private struct OperativeTimesheetReviewSheetsModifier")
        XCTAssertTrue(review.contains("saveErrorMessage = message\n            // The sign-off was not saved"))
        XCTAssertTrue(review.contains("message == CanonicalBusinessEngine.timesheetCounterSignChangedMessage {\n                await refreshDraftFromCloud()"))
        XCTAssertTrue(view.contains(
            "guard let counterSignSave, await counterSignSave.value == nil else { return }\n                    await notificationService.notifyTimesheetCounterSigned("
        ))
    }

    private func part(of text: String, _ from: String, to end: String) throws -> String {
        let start = try XCTUnwrap(text.range(of: from), from)
        let stop = try XCTUnwrap(text.range(of: end, range: start.upperBound..<text.endIndex), end)
        return String(text[start.upperBound..<stop.lowerBound])
    }

    func testARaisedAmountGoesBackToTheEntrysOwnWithTheOldSignOff() throws {
        var before = signedDraft(lineManager: true)
        before.expenseEntries[0].managerDecision = .edited
        before.expenseEntries[0].managerRevisedAmount = 60
        let after = try XCTUnwrap(TimesheetOwnerChange.applying(
            { $0.expenseEntries.append(self.expense("TEST-Fuel", 25)) }, to: before, selfSigned: true
        ))
        XCTAssertNil(after.managerSignedAt)
        XCTAssertEqual(after.expenseEntries[0].managerDecision, .approved, "as the sheet reads once it is saved")
        XCTAssertNil(after.expenseEntries[0].managerRevisedAmount)
        XCTAssertEqual(after.expenseEntries.map(\.amount), [40, 25])
    }
}
