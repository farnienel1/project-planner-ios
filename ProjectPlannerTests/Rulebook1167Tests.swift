//
//  Rulebook1167Tests.swift
//  RULEBOOK 1.166.0 and 1.167.0 (owner decisions 24 Dec): the person signs the figures they saw, a declined entry changed
//  since waits at £0, an exported sheet keeps its figures. 1.171.0: a save keeps what another device stored since. The shared samples run in `DailyOverviewDayContractTests`; these
//  check what the iPhone hands to the rulebook and does with its answers.
//

import FirebaseFirestore
import XCTest
@testable import Project_Planner

@MainActor
final class Rulebook1167Tests: XCTestCase {
    private let day = Date(timeIntervalSince1970: 1_796_000_000)
    private let signedAt = Date(timeIntervalSince1970: 1_796_050_000)
    private let start = Date(timeIntervalSince1970: 1_794_787_200)
    private let end = Date(timeIntervalSince1970: 1_796_083_200)
    private let documentId = "timesheet_op_1794787200"
    private let changedMessage = "This timesheet changed after you opened it. Check the new figures, then sign."
    private let booking = TimesheetSignedBookingRow(
        bookingId: "TEST-B1", collection: "bookings", fingerprint: "TEST-F1", personId: "op", place: "project:p1", amountPence: 24_000
    )

    private func expense(_ amount: Double = 40, decision: TimesheetManagerDecision = .approved, revised: Double? = nil) -> TimesheetExpenseEntry {
        TimesheetExpenseEntry(
            id: UUID(), title: "TEST-Parking", details: "", jobNumber: "J1", date: day, amount: amount,
            managerDecision: decision, managerRevisedAmount: revised
        )
    }

    private func signed(_ draft: TimesheetDraft) -> TimesheetDraft {
        var out = draft
        out.operativeSignedAt = signedAt
        out.operativeSignedByName = "TEST-Person"
        out.operativeSignatureImageBase64 = "AAA"
        out.operativeSignedBookings = [booking]
        out.operativeSignedBookingsSignedAt = signedAt
        return out
    }

    private func stored(_ draft: TimesheetDraft) -> [String: Any] {
        var sheet = TimesheetDraftStore.asFirestoreMap(draft)
        sheet["userId"] = "op"
        sheet["__documentId"] = documentId
        return sheet
    }

    /// The save's answer when the person signs `seen` with `bookings` on the page and `server` is stored now.
    private func signing(
        _ seen: TimesheetDraft, bookings: [TimesheetSignedBookingRow]? = nil, stored server: [String: Any], lineManager: Bool = true
    ) -> RulebookTimesheetSignatureAnswer? {
        TimesheetOwnerChange.signatureAnswer(
            draft: signed(seen), server: server, loaded: seen,
            signing: TimesheetSigningSeen(sheet: seen, bookings: bookings ?? [booking]),
            writerId: "op", organizationId: "TEST-ORG", userId: "op", subjectHasLineManager: lineManager, weekStart: start, weekEnd: end
        )
    }

    // MARK: Signing

    func testSigningWhatIsStoredGoesThroughAndAChangeSinceIsRefused() throws {
        XCTAssertEqual(CanonicalBusinessEngine.constant("TIMESHEET_SIGN_CHANGED_MESSAGE", as: String.self), changedMessage)
        for lineManager in [true, false] {
            var seen = TimesheetDraft()
            seen.expenseEntries = [expense()]
            XCTAssertNil(try XCTUnwrap(signing(seen, stored: stored(seen), lineManager: lineManager)).refusal)

            var declined = seen
            declined.expenseEntries[0].managerDecision = .declined
            var dearer = seen
            dearer.expenseEntries[0].amount = 45
            for now in [declined, dearer] {
                XCTAssertEqual(try XCTUnwrap(signing(seen, stored: stored(now), lineManager: lineManager)).refusal, changedMessage)
            }
            var moved = booking
            moved.amountPence = 12_000
            XCTAssertEqual(try XCTUnwrap(signing(seen, bookings: [moved], stored: stored(seen), lineManager: lineManager)).refusal, changedMessage)
            XCTAssertEqual(try XCTUnwrap(signing(seen, bookings: [], stored: stored(seen), lineManager: lineManager)).refusal, changedMessage)
        }
    }

    /// A stored time's milliseconds read back as a `Date` are not a change.
    func testAnEntryAddedAtAPartOfASecondCanBeSigned() throws {
        let time = Timestamp(seconds: 1_796_000_000, nanoseconds: 123_000_000)
        var seen = TimesheetDraft()
        seen.expenseEntries = [expense()]
        seen.expenseEntries[0].date = time.dateValue()
        var server = stored(seen)
        var rows = try XCTUnwrap(server["expenseEntries"] as? [[String: Any]])
        rows[0]["date"] = time
        server["expenseEntries"] = rows
        XCTAssertNil(try XCTUnwrap(signing(seen, stored: server)).refusal)
        let sent = try XCTUnwrap(TimesheetOwnerChange.sheet(seen)["expenseEntries"] as? [[String: Any]])
        XCTAssertEqual((sent[0]["date"] as? NSNumber)?.doubleValue, 1_796_000_000_123)
    }

    /// The write itself checks it again; a signature nobody recorded what it showed for is not a new one to check.
    func testTheTransactionRefusesTheSameWay() throws {
        var seen = TimesheetDraft()
        seen.expenseEntries = [expense()]
        func check(_ shown: TimesheetSigningSeen?) -> TimesheetNewSignature? {
            TimesheetOwnerChange.newSignature(
                changed: TimesheetDraftStore.asFirestoreMap(signed(seen)), draft: signed(seen), signing: shown, writerId: "op",
                writerIsReviewer: false, organizationId: "TEST-ORG", userId: "op", subjectHasLineManager: true, weekStart: start, weekEnd: end
            )
        }
        XCTAssertNil(check(nil))
        let signature = try XCTUnwrap(check(TimesheetSigningSeen(sheet: seen, bookings: [booking])))
        XCTAssertNil(signature.refusal(stored: TimesheetDraftStore.asFirestoreMap(seen), documentId: documentId))
        var declined = seen
        declined.expenseEntries[0].managerDecision = .declined
        XCTAssertEqual(signature.refusal(stored: TimesheetDraftStore.asFirestoreMap(declined), documentId: documentId), changedMessage)
    }

    /// A read of the stored sheet still running when the person signs is not taken: it knows nothing of the signature.
    func testAReadThatBeganBeforeTheSignatureNeverReplacesTheSheet() throws {
        let saves = TimesheetSignatureSaves()
        let begunAt = saves.sentCount(for: "TEST-K")
        XCTAssertTrue(saves.takesRead(for: "TEST-K", begunAt: begunAt))
        saves.begin(signed(TimesheetDraft()), for: "TEST-K", answer: Task { nil })
        XCTAssertFalse(saves.takesRead(for: "TEST-K", begunAt: begunAt))
        XCTAssertTrue(saves.takesRead(for: "TEST-OTHER", begunAt: 0))
        _ = saves.end(for: "TEST-K", saved: true, onPhone: TimesheetDraft())
        XCTAssertFalse(saves.takesRead(for: "TEST-K", begunAt: begunAt), "it ended after the signature was saved")
        XCTAssertTrue(saves.takesRead(for: "TEST-K", begunAt: saves.sentCount(for: "TEST-K")))

        // Asked once the read has ended, before anything it answered is kept or shown.
        let view = try invoicingView()
        let read = try part(of: view, "static func refreshFromCloudReporting(", to: "private static let managerSignOffKeys")
        let asked = try XCTUnwrap(read.range(of: "guard takes() else { return (nil, false, true) }"))
        for kept in ["clear(userId:", "save(decoded,", "rememberLoadedCopy(decoded,"] {
            XCTAssertLessThan(asked.upperBound, try XCTUnwrap(read.range(of: kept), kept).lowerBound)
        }
        let page = try part(of: myTimesheet(view), "private func refreshDraftFromCloud() async {", to: "private func loadDayRateHistory()")
        XCTAssertTrue(page.contains("takes: { signingSeen == nil && signatureSaves.takesRead(for: key, begunAt: signaturesSent) }"))
        let left = try XCTUnwrap(page.range(of: "guard !read.leftAlone else {"))
        XCTAssertFalse(page[left.upperBound...].contains("await "), "nobody can sign between the answer and the page")
    }

    /// Nothing says "Signed" before it is saved, and signing waits for no read of the bookings.
    func testTheSheetIsSignedOnlyOnceTheSignatureIsSaved() throws {
        let saves = TimesheetSignatureSaves()
        var sent = signed(TimesheetDraft())
        sent.operativeSignedBookingsAtPending = true
        XCTAssertNil(saves.signed(for: "TEST-K"))
        saves.begin(sent, for: "TEST-K", answer: Task { nil })
        XCTAssertEqual(saves.signed(for: "TEST-K")?.operativeSignedAt, signedAt)
        XCTAssertNil(saves.signed(for: "TEST-OTHER"))
        let refused = saves.end(for: "TEST-K", saved: false, onPhone: TimesheetDraft())
        XCTAssertNil(refused.page, "the page keeps the sheet without the signature")
        XCTAssertNil(saves.signed(for: "TEST-K"))

        saves.begin(sent, for: "TEST-K", answer: Task { nil })
        let page = try XCTUnwrap(saves.end(for: "TEST-K", saved: true, onPhone: TimesheetDraft()).page)
        XCTAssertEqual(page.operativeSignedAt, signedAt)
        XCTAssertNil(page.operativeSignedBookingsAtPending)

        let view = try myTimesheet(invoicingView())
        let press = try part(of: view, "private func markTimesheetSigned(", to: "private func saveSignature(")
        XCTAssertFalse(press.contains("draft = "), "the sheet on the page is not signed here")
        XCTAssertFalse(press.contains("&draft"))
        let save = try part(of: view, "private func saveSignature(", to: "private var entryEditPermission")
        for read in ["PayInputsLoad", "loadData(", "ensurePeriodBookings("] { XCTAssertFalse(save.contains(read), read) }
        XCTAssertTrue(view.contains("} else if let signedAt = draft.operativeSignedAt {"))
    }

    /// A note typed while the signature is being saved is kept, and goes after it without the signature unless that was saved.
    func testNoOtherSaveCarriesASignatureBeingSaved() throws {
        let saves = TimesheetSignatureSaves()
        XCTAssertFalse(saves.holdsBack(for: "TEST-K"))
        var typed = TimesheetDraft()
        typed.managerNote = "TEST-Note"
        for saved in [true, false] {
            saves.begin(signed(TimesheetDraft()), for: "TEST-K", answer: Task { nil })
            XCTAssertTrue(saves.holdsBack(for: "TEST-K"))
            XCTAssertFalse(saves.holdsBack(for: "TEST-OTHER"))
            let after = saves.end(for: "TEST-K", saved: saved, onPhone: typed)
            XCTAssertTrue(after.sendsHeldChange)
            XCTAssertEqual(after.page?.managerNote, "TEST-Note")
            XCTAssertEqual(after.page?.operativeSignedAt, saved ? signedAt : nil)
            XCTAssertFalse(saves.holdsBack(for: "TEST-K"))
        }
        saves.begin(signed(TimesheetDraft()), for: "TEST-K", answer: Task { nil })
        XCTAssertFalse(saves.end(for: "TEST-K", saved: true, onPhone: typed).sendsHeldChange)

        // Every save of the page goes through `saveDraft`, except the signature's own with what they were shown.
        let view = try myTimesheet(invoicingView())
        let other = try part(of: view, "private func saveDraft() -> Task<String?, Never>? {", to: "private func prepareForSave(")
        XCTAssertTrue(other.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("guard !signatureSaves.holdsBack(for: sheetKey) else {"))
        XCTAssertEqual(view.components(separatedBy: "TimesheetDraftStore.saveToCloud(").count, 2)
        XCTAssertEqual(view.components(separatedBy: " send(draft, organizationId: orgId)").count, 2)
        XCTAssertEqual(view.components(separatedBy: " send(signed, organizationId: organizationId, signing: seen)").count, 2)
        let entry = try part(of: view, "private func applyEntryChangeSaving(", to: "private func saveDraft(")
        XCTAssertLessThan(
            try XCTUnwrap(entry.range(of: "await signatureSaves.answer(for: sheetKey)?.value")).upperBound,
            try XCTUnwrap(entry.range(of: "let previous = draft")).lowerBound
        )
    }

    private func invoicingView() throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("Project Planner/Views/InvoicingView.swift"), encoding: .utf8)
    }

    private func myTimesheet(_ view: String) throws -> String {
        try part(of: view, "struct MyTimesheetView: View {", to: "private struct OperativeTimesheetReviewView: View {")
    }

    private func part(of text: String, _ from: String, to end: String) throws -> String {
        let start = try XCTUnwrap(text.range(of: from), from)
        let stop = try XCTUnwrap(text.range(of: end, range: start.upperBound..<text.endIndex), end)
        return String(text[start.upperBound..<stop.lowerBound])
    }

    // MARK: Declined, then changed

    /// An older app changed the entry: the decline no longer matches it and the entry says nothing. The signature stores it at
    /// £0, with a line manager or without (they may have none by the time it is exported).
    func testASignaturePutsAWaitingEntryAtZeroWhereItIsStored() throws {
        var seen = TimesheetDraft()
        seen.expenseEntries = [expense(160, decision: .pending, revised: 0)]
        let id = seen.expenseEntries[0].id.uuidString
        var asStored = seen
        asStored.expenseEntries[0].managerDecision = .approved
        asStored.expenseEntries[0].managerRevisedAmount = nil
        var server = stored(asStored)
        server["extraEntryReviews"] = [id: ["decision": "declined", "reviewedAmount": 100, "reviewedByUserId": "lm", "reviewedAtMs": 1] as [String: Any]]
        for lineManager in [true, false] {
            let answer = try XCTUnwrap(signing(seen, stored: server, lineManager: lineManager))
            XCTAssertNil(answer.refusal)
            let written = TimesheetOwnerChange.keepingStoredDecisions(
                in: TimesheetDraftStore.asFirestoreMap(signed(seen)), stored: server, planned: answer.entries
            )
            let row = try XCTUnwrap((written["expenseEntries"] as? [[String: Any]])?.first)
            XCTAssertEqual(row["managerDecision"] as? String, "pending")
            XCTAssertEqual((row["managerRevisedAmount"] as? NSNumber)?.doubleValue, 0)
        }
    }

    func testAWaitingEntryPaysNothingAndTheReviewerStartsFromWhatIsAskedNow() {
        let waiting = expense(150, decision: .pending, revised: 0)
        XCTAssertEqual(TimesheetDraftAdjustments.effectiveExpenseAmount(waiting, managerHasSigned: false, applyLiveReview: true), 0)
        XCTAssertEqual(TimesheetDraftAdjustments.effectiveExpenseAmount(expense(150, decision: .pending), managerHasSigned: false, applyLiveReview: true), 150)
        XCTAssertEqual(TimesheetDraftAdjustments.reviewerEditStartAmount(.pending, revised: 0, amount: 150), 150)
        XCTAssertEqual(TimesheetDraftAdjustments.reviewerEditStartAmount(.edited, revised: 90, amount: 150), 90)
        XCTAssertEqual(TimesheetDraftAdjustments.reviewerEditStartAmount(.approved, revised: nil, amount: 150), 150)
        XCTAssertEqual(TimesheetWeeklyReportOverrideBuilder.signedDecision(.pending, revised: 0), .declined)
        XCTAssertEqual(TimesheetWeeklyReportOverrideBuilder.signedDecision(.pending, revised: nil), .approved)
        XCTAssertEqual(TimesheetWeeklyReportOverrideBuilder.signedDecision(.edited, revised: 0), .edited)
    }

    func testAnApprovalAfterASelfSignedSignatureReachesTheSignedCopy() {
        func row(_ id: String, _ amount: Double, _ decision: TimesheetManagerDecision) -> TimesheetWeeklyReportMoneyLine {
            TimesheetWeeklyReportMoneyLine(id: id, title: "TEST", details: "", jobNumber: "J1", date: day, amount: amount, decision: decision)
        }
        let copy = [row("E1", 0, .declined), row("E2", 30, .approved)]
        let now = [row("e1", 160, .approved), row("e2", 45, .approved)]
        func amounts(_ takesApprovals: Bool) -> [Double] {
            TimesheetWeeklyReportOverrideBuilder.signedMoneyRows(copy, fresh: now, refresh: false, takesApprovals: takesApprovals).map(\.amount)
        }
        XCTAssertEqual(amounts(true), [160, 30], "only the declined row takes what was approved since")
        XCTAssertEqual(amounts(false), [0, 30])
    }

    func testWhatThePersonReadsUnderAnEntry() throws {
        var draft = TimesheetDraft()
        func words(_ decision: TimesheetManagerDecision, _ revised: Double? = nil) -> String? {
            TimesheetDraftAdjustments.entryStatus(decision, revised: revised, in: draft)?.text
        }
        let waiting = "Declined, changed since, waiting for review"
        XCTAssertEqual(words(.pending, 0), waiting)
        XCTAssertEqual(words(.declined), TimesheetManagerDecision.declined.label, "before the line manager signs too")
        XCTAssertNil(words(.approved))
        XCTAssertNil(words(.pending))
        draft.exportedAt = signedAt
        XCTAssertNil(words(.declined), "exported without their signature: as it was")
        XCTAssertEqual(words(.pending, 0), waiting)
        draft.managerSignedAt = signedAt
        XCTAssertEqual(words(.approved), TimesheetManagerDecision.approved.label)
    }

    // MARK: One figure everywhere, and an exported sheet keeps its own

    func testDecisionsCountBeforeAnySignatureButNeverChangeAnExportedSheet() throws {
        func line(_ id: String, _ amount: Double) -> TimesheetPayrollLineItem {
            TimesheetPayrollLineItem(
                id: id, date: day, jobNumber: "J1", projectName: "TEST-Site", details: "Full day", paidHours: 8, payrollBasis: .dayRate,
                dayRate: amount, hourlyRate: nil, amount: amount, isPayeDay: false, isOvertimeLine: false
            )
        }
        let lines = [line("op-B1-normal", 200), line("op-B2-normal", 240)]
        var draft = signed(TimesheetDraft())
        draft.expenseEntries = [expense(40, decision: .declined), expense(10)]
        draft.payrollLineReviews = ["op-B1-normal": TimesheetPayrollLineReview(decision: .declined, revisedAmount: nil)]
        func page(_ sheet: TimesheetDraft) throws -> Double {
            try XCTUnwrap(TimesheetTotalsSource.shown(lines: lines, draft: sheet, managerHasSigned: sheet.managerSignedAt != nil)).totals.total
        }
        func list(_ sheet: TimesheetDraft) throws -> Double {
            try XCTUnwrap(TimesheetTotalsSource.totals(lines: lines, draft: sheet, decided: true)).total
        }
        XCTAssertEqual(try page(draft), 250, accuracy: 0.001)
        XCTAssertEqual(try list(draft), 250, accuracy: 0.001)
        var revision = draft
        revision.revision = 1
        XCTAssertEqual(try page(revision), 250, accuracy: 0.001)
        XCTAssertEqual(try list(revision), 250, accuracy: 0.001)
        XCTAssertTrue(TimesheetDraftAdjustments.decisionsApply(draft))
        XCTAssertTrue(TimesheetDraftAdjustments.decisionsCountInTotals(draft))

        // Exported with neither a line manager's signature nor a signed copy: what rulebook 1.166.0 gave.
        draft.exportedAt = signedAt.addingTimeInterval(600)
        XCTAssertFalse(TimesheetDraftAdjustments.decisionsApply(draft))
        XCTAssertFalse(TimesheetDraftAdjustments.decisionsCountInTotals(draft))
        // A revision's total and invoice always take them; its lines do not (1.171.0, P764: as before).
        revision.exportedAt = draft.exportedAt
        XCTAssertFalse(TimesheetDraftAdjustments.decisionsApply(revision))
        XCTAssertTrue(TimesheetDraftAdjustments.decisionsCountInTotals(revision))
        XCTAssertEqual(try page(draft), 490, accuracy: 0.001)
        XCTAssertEqual(try list(draft), 450, accuracy: 0.001)
        // Point 8 (26 Dec, 1.190.0): the reviewer's own total takes them, as the invoice does; nobody else's answer changes.
        XCTAssertTrue(TimesheetDraftAdjustments.decisionsCountInTotals(draft, viewerIsReviewer: true))
        XCTAssertFalse(TimesheetDraftAdjustments.decisionsCountInTotals(draft), "the reviewer's answer is kept apart")
        XCTAssertFalse(TimesheetDraftAdjustments.decisionsApply(draft))
        XCTAssertTrue(try invoicingView().contains("decided: TimesheetDraftAdjustments.decisionsCountInTotals(draft, viewerIsReviewer: viewerIsReviewer) || canManagerReview,"))
        draft.managerSignedAt = signedAt
        XCTAssertEqual(try page(draft), 250, accuracy: 0.001)
        XCTAssertEqual(try list(draft), 250, accuracy: 0.001)
    }

    // MARK: 1.171.0: what another device stored since (P763)

    private struct SavedEntry: Equatable {
        let amount: Double
        let decision: String
        let revised: Double?
    }

    /// What `TimesheetDraftStore.saveInOrder` writes of the note and the entries: the same steps over the same functions.
    /// `loaded` nil: this phone never loaded the sheet.
    private func written(
        _ draft: TimesheetDraft, loaded: TimesheetDraft?, stored server: [String: Any], reviewer: Bool = false
    ) throws -> [String: Any] {
        let read = try XCTUnwrap(TimesheetDraftStore.decodeFirestoreMap(server))
        func kept(_ map: [String: Any]) -> [String: Any] {
            reviewer ? map : TimesheetOwnerChange.keepingStoredDecisions(in: map, stored: server)
        }
        let all = ["managerNote", "priceWorkEntries", "expenseEntries"]
        var fields = TimesheetDraftStore.asFirestoreMap(draft).filter { all.contains($0.key) }
        if !reviewer {
            let before = loaded.map { TimesheetDraftStore.asFirestoreMap($0) } ?? server
            let changed = try XCTUnwrap(TimesheetOwnerChange.changedEntryIds(from: before, to: TimesheetDraftStore.asFirestoreMap(draft)))
            fields = TimesheetOwnerChange.keepingStoredDecisions(in: fields, stored: server, except: changed)
        }
        let readFields = kept(TimesheetDraftStore.asFirestoreMap(read))
        guard let loaded else {
            let empty = try XCTUnwrap(CanonicalBusinessEngine.timesheetEmptyFields(fields))
            fields = TimesheetSavedElsewhere.keepingEntries(in: fields, base: nil, edited: draft, stored: server, read: readFields).fields
            for key in empty { fields.removeValue(forKey: key) }
            return fields.filter { !TimesheetDraftStore.firestoreValuesEqual($0.value, server[$0.key]) }
        }
        let base = kept(TimesheetDraftStore.asFirestoreMap(loaded).filter { fields[$0.key] != nil })
        let result = TimesheetSavedElsewhere.keepingEntries(in: fields, base: base, edited: draft, stored: server, read: readFields)
        let write = try XCTUnwrap(CanonicalBusinessEngine.timesheetChangedFields(base: result.base, next: result.fields))
        return write.firestoreFields(from: result.fields)
    }

    /// The expenses a save writes; nil when it writes none. Every day must still be a Timestamp.
    private func expenses(_ fields: [String: Any], file: StaticString = #filePath, line: UInt = #line) -> [SavedEntry]? {
        (fields["expenseEntries"] as? [[String: Any]])?.map { row in
            XCTAssertTrue(row["date"] is Timestamp, file: file, line: line)
            return SavedEntry(
                amount: (row["amount"] as? NSNumber)?.doubleValue ?? -1,
                decision: row["managerDecision"] as? String ?? "",
                revised: (row["managerRevisedAmount"] as? NSNumber)?.doubleValue
            )
        }
    }

    private func sheet(_ entries: [TimesheetExpenseEntry]) -> TimesheetDraft {
        var draft = TimesheetDraft()
        draft.expenseEntries = entries
        return draft
    }

    private func with(_ entry: TimesheetExpenseEntry, _ decision: TimesheetManagerDecision, _ revised: Double? = nil) -> TimesheetExpenseEntry {
        var out = entry
        out.managerDecision = decision
        out.managerRevisedAmount = revised
        return out
    }

    /// With nothing stored elsewhere a save writes what it did before: only what changed, the page's own rows.
    func testAnOrdinarySaveWritesWhatItDidBefore() throws {
        let first = expense()
        let page = sheet([first, expense(12, decision: .declined)])
        for reviewer in [false, true] {
            XCTAssertTrue(try written(page, loaded: page, stored: stored(page), reviewer: reviewer).isEmpty)
            var note = page
            note.managerNote = "TEST-Note"
            XCTAssertEqual(try written(note, loaded: page, stored: stored(page), reviewer: reviewer).keys.sorted(), ["managerNote"])
        }
        var dearer = page
        dearer.expenseEntries[0].amount = 45
        dearer.expenseEntries.append(expense(7))
        let save = try written(dearer, loaded: page, stored: stored(page))
        XCTAssertEqual(save.keys.sorted(), ["expenseEntries"])
        XCTAssertEqual(expenses(save), [
            SavedEntry(amount: 45, decision: "approved", revised: nil),
            SavedEntry(amount: 12, decision: "declined", revised: nil),
            SavedEntry(amount: 7, decision: "approved", revised: nil),
        ])
        XCTAssertTrue(TimesheetDraftStore.firestoreValuesEqual(save["expenseEntries"], TimesheetDraftStore.asFirestoreMap(dearer)["expenseEntries"]))
        XCTAssertEqual(try expenses(written(sheet([first]), loaded: page, stored: stored(page))), [SavedEntry(amount: 40, decision: "approved", revised: nil)])
    }

    func testANoteIsSavedWithoutThePriceWorkAnotherDeviceStored() throws {
        var elsewhere = TimesheetDraft()
        elsewhere.priceWorkEntries = [
            TimesheetPriceWorkEntry(
                id: UUID(), title: "TEST-Boarding", details: "", jobNumber: "J1", agreedManagerName: "TEST-Manager", startDate: day,
                endDate: nil, amount: 150, managerRevisedAmount: nil
            ),
        ]
        var page = TimesheetDraft()
        page.managerNote = "TEST-Note"
        for loaded in [nil, TimesheetDraft()] as [TimesheetDraft?] {
            let save = try written(page, loaded: loaded, stored: stored(elsewhere))
            XCTAssertEqual(save.keys.sorted(), ["managerNote"])
            XCTAssertEqual(save["managerNote"] as? String, "TEST-Note")
        }
    }

    func testAnEntryAddedOnAnotherDeviceStaysBesideThisOnes() throws {
        let first = expense()
        let other = expense(12)
        let save = try written(sheet([first, expense(7)]), loaded: sheet([first]), stored: stored(sheet([first, other])))
        XCTAssertEqual(try XCTUnwrap(expenses(save)).map(\.amount), [40, 7, 12])
        // One deleted here goes, one deleted there stays deleted.
        XCTAssertEqual(try expenses(written(sheet([]), loaded: sheet([first]), stored: stored(sheet([first, other]))))?.map(\.amount), [12])
        XCTAssertEqual(try expenses(written(sheet([first, other, expense(7)]), loaded: sheet([first, other]), stored: stored(sheet([first]))))?.map(\.amount), [40, 7])
    }

    func testADeclineAndAnEntryAddedMeanwhileBothStay() throws {
        let first = expense()
        let declined = SavedEntry(amount: 40, decision: "declined", revised: nil)
        let manager = try written(
            sheet([with(first, .declined)]), loaded: sheet([first]), stored: stored(sheet([first, expense(12)])), reviewer: true
        )
        XCTAssertEqual(expenses(manager), [declined, SavedEntry(amount: 12, decision: "approved", revised: nil)])
        let person = try written(sheet([first, expense(7)]), loaded: sheet([first]), stored: stored(sheet([with(first, .declined)])))
        XCTAssertEqual(expenses(person), [declined, SavedEntry(amount: 7, decision: "approved", revised: nil)])
    }

    func testALateExtraAddedOnAnotherDeviceStays() {
        func late(_ id: String, _ amount: Double) -> TimesheetLateExtra {
            TimesheetLateExtra(id: id, kind: "expense", title: "TEST-Late", details: "", jobNumber: "J1", date: day, amount: amount)
        }
        func written(_ page: [TimesheetLateExtra], loaded: [TimesheetLateExtra]?, stored: [TimesheetLateExtra]) -> [Double] {
            let rows = stored.map(TimesheetLateExtrasSupport.storedRow)
            let list = TimesheetSavedElsewhere.keepingLateExtras(page, loaded: loaded, storedRows: rows, read: stored)
            XCTAssertTrue(list.allSatisfy { $0["date"] is Timestamp })
            return list.compactMap { ($0["amount"] as? NSNumber)?.doubleValue }
        }
        let first = late("L1", 40)
        XCTAssertEqual(written([first, late("L3", 7)], loaded: [first], stored: [first, late("L2", 12)]), [40, 7, 12])
        XCTAssertEqual(written([late("L3", 7)], loaded: nil, stored: [first]), [7, 40])
        XCTAssertEqual(written([], loaded: [first], stored: [first]), [])
    }

    /// A new amount or a decline given on an amount the person changed since waits for another look, on the amount asked now.
    func testANewAmountOnAnAmountChangedSinceWaits() throws {
        let first = expense()
        var now = first
        now.amount = 45
        func save(_ decision: TimesheetManagerDecision, _ revised: Double? = nil) throws -> [SavedEntry]? {
            try expenses(written(sheet([with(first, decision, revised)]), loaded: sheet([first]), stored: stored(sheet([now])), reviewer: true))
        }
        XCTAssertEqual(try save(.edited, 30), [SavedEntry(amount: 45, decision: "pending", revised: nil)])
        XCTAssertEqual(try save(.declined), [SavedEntry(amount: 45, decision: "pending", revised: 0)])
        XCTAssertNil(try save(.approved), "no new decision: the stored entry is left alone")
    }

    func testAnotherReviewersDecisionIsNotReviewedAgainFromAnOlderPage() {
        let first = expense()
        let other = expense(12)
        let loaded = sheet([first, other])
        let stored = sheet([with(first, .declined), other])
        func decided(_ page: TimesheetDraft, stored: TimesheetDraft) -> Set<String> {
            TimesheetSavedElsewhere.decided(page, loaded: loaded, stored: stored)
        }
        let key = TimesheetSavedElsewhere.reviewKey(WorkDocumentKeys.storedId(for: first.id), lateExtra: false)
        XCTAssertEqual(decided(loaded, stored: stored), [key])
        XCTAssertEqual(decided(sheet([with(first, .edited, 20), other]), stored: stored), [], "decided here: this reviewer's own")
        XCTAssertEqual(decided(loaded, stored: loaded), [])
    }

    /// The second reviewer's page still shows what the copy paid before the first one's decision; a line manager's own press
    /// just before this one never refuses them.
    func testADecisionOnAnOlderSignedCopyIsRefusedButNotForTheirOwnPress() throws {
        let first = expense()
        func page(_ decision: TimesheetManagerDecision, _ revised: Double?, pays: Double) -> TimesheetDraft {
            var out = signed(sheet([with(first, decision, revised)]))
            out.managerSignedAt = signedAt.addingTimeInterval(60)
            out.managerSignedByName = "TEST-Manager"
            out.managerSignedByUserId = "lm"
            out.managerSignatureImageBase64 = "BBB"
            out.weeklyReportOverride = TimesheetWeeklyReportOverride(
                approvedAt: signedAt.addingTimeInterval(60), approvedByUserId: "lm", approvedByName: "TEST-Manager", selfSigned: false, lines: [],
                priceWork: [],
                expenses: [
                    TimesheetWeeklyReportMoneyLine(
                        id: WorkDocumentKeys.storedId(for: first.id), title: first.title, details: "", jobNumber: "J1", date: day, amount: pays,
                        decision: decision
                    ),
                ]
            )
            return out
        }
        let was = page(.approved, nil, pays: 40)
        let now = page(.declined, nil, pays: 0)
        let next = page(.edited, 20, pays: 20)
        func refusal(stored server: TimesheetDraft, loaded: TimesheetDraft?) -> String? {
            TimesheetOwnerChange.reviewRefusal(
                draft: next, server: stored(server), loaded: loaded, writerId: "lm", organizationId: "TEST-ORG",
                userId: "op", subjectHasLineManager: true, weekStart: start, weekEnd: end
            )
        }
        let message = "This timesheet changed after you opened it, so nothing was saved. Check the new figures, then do it again."
        XCTAssertEqual(CanonicalBusinessEngine.timesheetReviewChangedMessage, message)
        XCTAssertEqual(refusal(stored: now, loaded: was), message)
        XCTAssertNil(refusal(stored: now, loaded: now), "what is stored is what this page left: their own press")
        XCTAssertNil(refusal(stored: was, loaded: was))
    }

    /// Late extras 1 to 3 are approved and in the signed copy, and the page shows 1 and 2. Approving 4 there would write a copy
    /// without 3: refused, as on the website. On a page that shows all three it is saved.
    func testALateExtraIsNotApprovedOnAPageThatMissesAnEarlierOne() throws {
        let ids = ["TEST-1", "TEST-2", "TEST-3", "TEST-4"]
        func approving(_ approved: [String], on sheet: TimesheetDraft) -> TimesheetDraft {
            var out = sheet
            out.lateExtras = sheet.lateExtras?.map { late in
                var item = late
                if approved.contains(late.id) { item.managerDecision = .approved }
                return item
            }
            out.weeklyReportOverride = TimesheetWeeklyReportOverride(
                approvedAt: signedAt.addingTimeInterval(60), approvedByUserId: "lm", approvedByName: "TEST-Manager", selfSigned: false, lines: [],
                priceWork: [],
                expenses: approved.map {
                    TimesheetWeeklyReportMoneyLine(
                        id: $0, title: "TEST-Late", details: "", jobNumber: "J1", date: day, amount: 10, decision: .approved, lateExtra: true
                    )
                }
            )
            return out
        }
        var signedOff = signed(TimesheetDraft())
        signedOff.managerSignedAt = signedAt.addingTimeInterval(60)
        signedOff.managerSignedByName = "TEST-Manager"
        signedOff.managerSignedByUserId = "lm"
        signedOff.managerSignatureImageBase64 = "BBB"
        signedOff.lateExtras = ids.map {
            TimesheetLateExtra(id: $0, kind: "expense", title: "TEST-Late", details: "", jobNumber: "J1", date: day, amount: 10)
        }
        let undecided = stored(approving([], on: signedOff))
        func server(_ approved: [String]) throws -> [String: Any] {
            let page = approving(approved, on: try XCTUnwrap(TimesheetDraftStore.decodeFirestoreMap(undecided)))
            let reviews = try XCTUnwrap(CanonicalBusinessEngine.timesheetEntryReviewWriteFields(
                storedSheet: undecided,
                entryRows: TimesheetLateExtrasSupport.reviewEntryRows(page).filter { approved.contains($0["id"] as? String ?? "") },
                reviewedByUserId: "lm",
                reviewedAtMs: signedAt.timeIntervalSince1970 * 1000,
                exported: false,
                sheetDocId: documentId
            ))
            var out = undecided
            out["weeklyReportOverride"] = TimesheetDraftStore.asFirestoreMap(page)["weeklyReportOverride"]
            var kept: [String: Any] = [:]
            for (key, value) in reviews { kept[String(key.dropFirst("extraEntryReviews.".count))] = value }
            out["extraEntryReviews"] = kept
            return out
        }
        func page(_ approved: [String]) throws -> TimesheetDraft {
            try XCTUnwrap(TimesheetDraftStore.decodeFirestoreMap(server(approved)))
        }
        func refusal(stored server: [String: Any], page: TimesheetDraft, approving approved: [String]) -> String? {
            TimesheetOwnerChange.reviewRefusal(
                draft: approving(approved, on: page), server: server, loaded: page, writerId: "lm", organizationId: "TEST-ORG",
                userId: "op", subjectHasLineManager: true, weekStart: start, weekEnd: end
            )
        }
        let two = Array(ids.prefix(2)), three = Array(ids.prefix(3))
        XCTAssertEqual(try page(three).lateExtras?.map(\.managerDecision), [.approved, .approved, .approved, .pending])
        XCTAssertEqual(
            refusal(stored: try server(three), page: try page(two), approving: two + ["TEST-4"]),
            CanonicalBusinessEngine.timesheetReviewChangedMessage
        )
        XCTAssertNil(refusal(stored: try server(three), page: try page(three), approving: ids))
        XCTAssertNil(refusal(stored: try server(two), page: try page(two), approving: two + ["TEST-4"]))
    }

    /// Builds before 1.178.0 sent 7 ms to Firestore as just under 7 ms, read back as 6: this phone's own save, not another
    /// device's change.
    func testThisPhonesOwnDayAMillisecondLessIsNoChange() throws {
        var entry = expense()
        entry.date = Date(timeIntervalSince1970: 1_796_000_000.007)
        let page = sheet([entry])
        var server = stored(page)
        var rows = try XCTUnwrap(server["expenseEntries"] as? [[String: Any]])
        rows[0]["date"] = Timestamp(seconds: 1_796_000_000, nanoseconds: 6_999_000)
        rows[0]["title"] = "TEST-Changed"
        server["expenseEntries"] = rows
        func aligned(_ stored: [String: Any]) throws -> [String: Any] {
            let map = TimesheetSavedElsewhere.aligned(stored, to: TimesheetDraftStore.asFirestoreMap(page))
            return try XCTUnwrap((map["expenseEntries"] as? [[String: Any]])?.first)
        }
        let row = try aligned(server)
        XCTAssertEqual((row["date"] as? Timestamp)?.nanoseconds, 7_000_000)
        XCTAssertEqual(row["title"] as? String, "TEST-Changed")
        let later = Timestamp(seconds: 1_796_000_060, nanoseconds: 0)
        rows[0]["date"] = later
        server["expenseEntries"] = rows
        XCTAssertEqual(try aligned(server)["date"] as? Timestamp, later)
    }

    @MainActor
    private final class SaveLog {
        var sent: [String] = []
        var bases: [String?] = []
    }

    /// Three presses in a row: each is compared with what the one before it left, and a failed one leaves nothing.
    func testTheSavesOfASheetGoOneAfterTheOther() async {
        let order = TimesheetSaveOrder()
        let log = SaveLog()
        let page = TimesheetLoadedSheet.attached(to: TimesheetDraft())
        func press(_ note: String, saved: Bool = true, joins: Bool = false) -> Task<String?, Never> {
            var draft = page
            draft.managerNote = note
            let sheet = draft
            return Task {
                await order.run(sheet, for: "TEST-K", joins: joins, signs: false) { save in
                    log.sent.append(note)
                    log.bases.append(save.base?.managerNote)
                    try? await Task.sleep(nanoseconds: 20_000_000)
                    if saved { _ = save.isSaved(as: sheet) }
                    return saved ? nil : "TEST-Refused \(note)"
                }
            }
        }
        let first = press("1")
        let second = press("2", saved: false)
        let third = press("3")
        let answers = await [first.value, second.value, third.value]
        XCTAssertEqual(answers, [nil, "TEST-Refused 2", nil])
        XCTAssertEqual(log.sent, ["1", "2", "3"])
        XCTAssertEqual(log.bases, ["", "1", "1"])
        XCTAssertEqual(page.loadedSheet?.sheet?.managerNote, "3")

        // A note being typed: of the ones that wait only the last is sent, and its answer is theirs.
        let typed = ["4", "5", "6"].map { press($0, saved: $0 != "6", joins: true) }
        var said: [String?] = []
        for one in typed { said.append(await one.value) }
        XCTAssertEqual(Array(log.sent.suffix(2)), ["4", "6"])
        XCTAssertEqual(said, [nil, "TEST-Refused 6", "TEST-Refused 6"])
        XCTAssertEqual(page.loadedSheet?.sheet?.managerNote, "4")
    }

    /// From the press until Firestore has its save, nothing reads the stored sheet over it. The page then reads it once, however
    /// many asked, also when the last save failed.
    func testThePageIsReadAgainOnceWhenThePressesAreSaved() async throws {
        let order = TimesheetSaveOrder()
        let log = SaveLog()
        let key = "TEST-K"
        let opened = order.now
        XCTAssertTrue(order.takesRead(for: key, begunAt: opened))
        let first = order.begin(TimesheetDraft(), for: key)
        XCTAssertTrue(order.isBusy(for: key), "from the press, before its save runs")
        XCTAssertFalse(order.takesRead(for: key, begunAt: opened), "a read that began before the press")
        XCTAssertFalse(order.takesRead(for: key, begunAt: order.now))
        XCTAssertTrue(order.takesRead(for: "TEST-OTHER", begunAt: opened))
        let second = order.begin(TimesheetDraft(), for: key)
        let during = order.now
        func save(_ turn: TimesheetSaveOrder.Save, _ name: String, saved: Bool) -> Task<String?, Never> {
            Task {
                await order.run(TimesheetDraft(), for: key, joins: false, signs: false, turn: turn) { one in
                    try? await Task.sleep(nanoseconds: 20_000_000)
                    log.sent.append(name)
                    if saved { _ = one.isSaved(as: TimesheetDraft()) }
                    return saved ? nil : "TEST-Refused"
                }
            }
        }
        let held = TimesheetHeldRefresh()
        let asked = (0..<3).map { _ in
            Task { await held.run(for: key, in: order) { log.sent.append("read") } }
        }
        let saves = [save(first, "1", saved: true), save(second, "2", saved: false)]
        // What Cancel changes waits for: every press before it has its answer.
        try await order.answered(for: key)
        XCTAssertEqual(Array(log.sent.prefix(2)), ["1", "2"])
        for one in saves { _ = await one.value }
        for one in asked { await one.value }
        XCTAssertEqual(log.sent, ["1", "2", "read"])
        XCTAssertFalse(order.isBusy(for: key))
        XCTAssertFalse(order.takesRead(for: key, begunAt: during), "it began while they were on their way")
        XCTAssertTrue(order.takesRead(for: key, begunAt: order.now))
        let waited = await order.sent(for: key)
        XCTAssertFalse(waited)
        await held.run(for: key, in: order) { log.sent.append("read") }
        XCTAssertEqual(log.sent.count, 4, "the next one runs at once")
    }

    /// A write counts for the next save while Firestore has it, and no longer once it is refused, however late.
    func testARefusedWriteIsNotWhatTheNextSaveIsComparedWith() async {
        let online = SmartCacheService.lastKnownOnline
        // The next save goes on at once, as it does five seconds after a write that has no answer yet.
        SmartCacheService.lastKnownOnline = false
        defer { SmartCacheService.lastKnownOnline = online }
        func sheet(_ page: TimesheetDraft, _ note: String) -> TimesheetDraft {
            var out = page
            out.managerNote = note
            return out
        }
        for secondIsSent in [false, true] {
            let order = TimesheetSaveOrder()
            let log = SaveLog()
            let page = TimesheetLoadedSheet.attached(to: TimesheetDraft())
            let first = sheet(page, "1"), second = sheet(page, "2")
            let refused = Task {
                await order.run(first, for: "TEST-K", joins: false, signs: false) { save in
                    save.isSending(first)
                    try? await Task.sleep(nanoseconds: 60_000_000)
                    return "TEST-Refused"
                }
            }
            let next = Task {
                await order.run(second, for: "TEST-K", joins: false, signs: false) { save in
                    log.bases.append(save.base?.managerNote)
                    if secondIsSent { save.isSending(second) }
                    try? await Task.sleep(nanoseconds: 200_000_000)
                    log.bases.append(save.base?.managerNote)
                    XCTAssertEqual(save.isSaved(as: second), !secondIsSent)
                    return nil
                }
            }
            // A page opened meanwhile from the copy on this phone, which has every press.
            let reopened = Task {
                await order.run(sheet(TimesheetDraft(), "3"), for: "TEST-K", joins: false, signs: false) { save in
                    log.sent.append(save.base?.managerNote ?? "none")
                    return "TEST-Refused"
                }
            }
            _ = await refused.value
            let answer = await next.value
            // The page still shows the refused decision, which is not stored.
            XCTAssertEqual(answer, secondIsSent ? "TEST-Refused" : nil)
            _ = await reopened.value
            XCTAssertEqual(log.bases, ["1", ""])
            XCTAssertEqual(page.loadedSheet?.sheet?.managerNote, secondIsSent ? "" : "2")
            XCTAssertEqual(log.sent, [secondIsSent ? "2" : "none"])
        }
    }

    /// A write without an answer (pressed without a connection) is not the next person's on this phone to wait for.
    func testNothingOfTheSavesIsKeptAfterSignOut() async throws {
        let order = TimesheetSaveOrder()
        let log = SaveLog()
        let left = order.begin(TimesheetDraft(), for: "TEST-K")
        XCTAssertTrue(order.isBusy(for: "TEST-K"))
        order.clear()
        XCTAssertFalse(order.isBusy(for: "TEST-K"))
        try await order.answered(for: "TEST-K")
        let message = await order.run(TimesheetDraft(), for: "TEST-K", joins: false, signs: true) { save in
            log.bases.append(save.base?.managerNote)
            return nil
        }
        XCTAssertNil(message)
        XCTAssertEqual(log.bases, [nil])
        let dropped = await order.run(TimesheetDraft(), for: "TEST-K", joins: false, signs: false, turn: left) { _ in
            XCTFail("it waited when they signed out")
            return nil
        }
        XCTAssertEqual(dropped, TimesheetSaveOrder.signedOutMessage)
        XCTAssertFalse(order.isBusy(for: "TEST-K"), "the one left behind ends without a trace")
        let store = try part(of: invoicingView(), "static func clearAll() {", to: "static func organizationDay(")
        XCTAssertTrue(store.contains("TimesheetSaveOrder.shared.clear()"))
    }

    private func noted(_ note: String) -> TimesheetDraft {
        var out = TimesheetDraft()
        out.managerNote = note
        return out
    }

    /// Who is signed in, as the order of the saves asks it.
    private final class Person {
        var id: String? = "TEST-A"
    }

    /// Runs the saves of `sheets` at once, each as (the sheet, its page, whether it signs, Make changes); the first is on its way
    /// while the others are pressed. What was sent, by note, and every answer.
    private func sent(
        _ sheets: [(sheet: TimesheetDraft, page: AnyObject, signs: Bool, makingChanges: Bool)], refuses: String? = nil
    ) async -> (notes: [String], answers: [String?]) {
        let order = TimesheetSaveOrder()
        let log = SaveLog()
        let turns = sheets.map { order.begin($0.sheet, for: "TEST-K", page: $0.page) }
        let saves = zip(sheets, turns).map { one, turn in
            Task {
                await order.run(
                    one.sheet, for: "TEST-K", joins: true, signs: one.signs, makingChanges: one.makingChanges, turn: turn
                ) { save in
                    log.sent.append(one.sheet.managerNote)
                    try? await Task.sleep(nanoseconds: 20_000_000)
                    if one.sheet.managerNote == refuses { return "TEST-Refused" }
                    _ = save.isSaved(as: one.sheet)
                    return nil
                }
            }
        }
        var answers: [String?] = []
        for one in saves { answers.append(await one.value) }
        XCTAssertFalse(order.isBusy(for: "TEST-K"))
        return (log.sent, answers)
    }

    /// While a line manager's first press is on its way, the last of the ones behind it is sent with all they decided. Never a
    /// sign-off, nor over one, nor from another page or another copy of the sheet, nor over the start of Make changes.
    func testTheLastPressCarriesTheOnesThatWait() async {
        let pageA = SaveLog(), pageB = SaveLog()
        let loaded = TimesheetLoadedSheet.attached(to: TimesheetDraft())
        func press(
            _ note: String, on copy: TimesheetDraft? = nil, page: AnyObject? = nil, signedAt: Date? = nil, signs: Bool = false,
            makingChanges: Bool = false
        ) -> (sheet: TimesheetDraft, page: AnyObject, signs: Bool, makingChanges: Bool) {
            var sheet = copy ?? loaded
            sheet.managerNote = note
            sheet.managerSignedAt = signedAt
            return (sheet, page ?? pageA, signs, makingChanges)
        }
        let quick = await sent(["1", "2", "3", "4"].map { press($0) })
        XCTAssertEqual(quick.notes, ["1", "4"])
        XCTAssertEqual(quick.answers, [nil, nil, nil, nil])
        let failed = await sent(["1", "2", "3"].map { press($0) }, refuses: "3")
        XCTAssertEqual(failed.answers, [nil, "TEST-Refused", "TEST-Refused"], "each press is told")

        let signing = await sent([press("1"), press("2"), press("3", signedAt: signedAt, signs: true), press("4", signedAt: signedAt)])
        XCTAssertEqual(signing.notes, ["1", "2", "3", "4"])
        let signedOff = await sent([press("1"), press("2"), press("3", signedAt: signedAt)])
        XCTAssertEqual(signedOff.notes, ["1", "2", "3"], "a sign-off came between them")
        let otherPage = await sent([press("1"), press("2"), press("3", page: pageB), press("4", page: pageB)])
        XCTAssertEqual(otherPage.notes, ["1", "2", "4"])
        let otherCopy = await sent([press("1"), press("2"), press("3", on: TimesheetLoadedSheet.attached(to: TimesheetDraft()))])
        XCTAssertEqual(otherCopy.notes, ["1", "2", "3"])
        let changes = await sent([press("1"), press("2"), press("3", makingChanges: true), press("4", makingChanges: true)])
        XCTAssertEqual(changes.notes, ["1", "2", "4"])
    }

    /// Sheets of two people are saved side by side, each with its own.
    func testAPressIsNeverCarriedByAnotherSheet() async {
        let order = TimesheetSaveOrder()
        let log = SaveLog()
        let page = SaveLog()
        let saves = ["TEST-A", "TEST-B", "TEST-A", "TEST-B"].enumerated().map { index, key -> Task<String?, Never> in
            let sheet = noted("\(key) \(index)")
            let turn = order.begin(sheet, for: key, page: page)
            return Task {
                await order.run(sheet, for: key, joins: true, signs: false, turn: turn) { save in
                    log.sent.append(sheet.managerNote)
                    try? await Task.sleep(nanoseconds: 20_000_000)
                    _ = save.isSaved(as: sheet)
                    return nil
                }
            }
        }
        for one in saves { _ = await one.value }
        XCTAssertEqual(Set(log.sent), ["TEST-A 0", "TEST-A 2", "TEST-B 1", "TEST-B 3"])
    }

    /// A press that still waits when its person signs out is not sent under whoever signs in next, nor carried by their press.
    func testAPressIsNotSentUnderTheNextPerson() async {
        let person = Person()
        let order = TimesheetSaveOrder(signedIn: { person.id })
        let log = SaveLog()
        let page = SaveLog()
        func press(_ note: String) -> Task<String?, Never> {
            let sheet = noted(note)
            let turn = order.begin(sheet, for: "TEST-K", page: page)
            return Task {
                await order.run(sheet, for: "TEST-K", joins: true, signs: false, turn: turn) { save in
                    log.sent.append(note)
                    try? await Task.sleep(nanoseconds: 40_000_000)
                    // Asked again when the stored sheet was read (`saveInOrder`).
                    guard order.maySend(save) else { return TimesheetSaveOrder.signedOutMessage }
                    _ = save.isSaved(as: sheet)
                    return nil
                }
            }
        }
        let onItsWay = press("1"), waits = press("2")
        try? await Task.sleep(nanoseconds: 10_000_000)
        person.id = "TEST-B"
        let theirs = press("3")
        let answers = await [onItsWay.value, waits.value, theirs.value]
        XCTAssertEqual(answers, [TimesheetSaveOrder.signedOutMessage, TimesheetSaveOrder.signedOutMessage, nil])
        XCTAssertEqual(log.sent, ["1", "3"])
    }

    /// What a save waits for in a test: open from the start, or until `open`.
    @MainActor
    private final class Door {
        private var isOpen: Bool
        private var waiting: [CheckedContinuation<Void, Never>] = []

        init(open: Bool = false) { isOpen = open }

        func open() {
            isOpen = true
            for one in waiting { one.resume() }
            waiting = []
        }

        func wait() async {
            if !isOpen { await withCheckedContinuation { waiting.append($0) } }
        }
    }

    /// A save whose read of the stored sheet takes longer than its time, while the next press is saved: written then, the older
    /// sheet would undo the newer one. It is not written, and answers what became of its change. Nothing here depends on how fast
    /// it runs: the older read ends only once the later save is over.
    func testASaveThatReadTooLongIsNotWrittenOverALaterOne() async {
        let page = SaveLog()
        let loaded = TimesheetLoadedSheet.attached(to: TimesheetDraft())
        func late(
            _ first: TimesheetDraft, signs: Bool = false, readFails: Bool = false, then second: TimesheetDraft, refuses: String? = nil
        ) async -> (sent: [String], answers: [String?]) {
            let order = TimesheetSaveOrder(turnSeconds: 0.01)
            let log = SaveLog()
            let read = Door()
            func press(_ sheet: TimesheetDraft, signs: Bool, after read: Door, fails: Bool, answer: String?) -> Task<String?, Never> {
                let turn = order.begin(sheet, for: "TEST-K", page: page)
                return Task {
                    // As `saveInOrder`.
                    await order.run(sheet, for: "TEST-K", joins: true, signs: signs, turn: turn) { save in
                        await read.wait()
                        if fails { return "TEST-Not read" }
                        guard !save.isTakenOver else { return nil }
                        save.isSending(sheet, signs: signs)
                        if let answer { return answer }
                        log.sent.append(sheet.managerNote)
                        _ = save.isSaved(as: sheet)
                        return nil
                    }
                }
            }
            let older = press(first, signs: signs, after: read, fails: readFails, answer: nil)
            let newer = press(second, signs: false, after: Door(open: true), fails: false, answer: refuses)
            let last = await newer.value
            read.open()
            let answers = await [older.value, last]
            XCTAssertFalse(order.isBusy(for: "TEST-K"))
            XCTAssertFalse(order.backgroundTime.isHeld)
            return (log.sent, answers)
        }
        func sheet(_ note: String, on copy: TimesheetDraft? = nil, signedAt: Date? = nil) -> TimesheetDraft {
            var out = copy ?? loaded
            out.managerNote = note
            out.managerSignedAt = signedAt
            return out
        }
        // The later press has the older one too: its answer is theirs, also when the older read failed in the end.
        let both = await late(sheet("1"), then: sheet("2"))
        XCTAssertEqual(both.sent, ["2"])
        XCTAssertEqual(both.answers, [nil, nil])
        XCTAssertEqual(loaded.loadedSheet?.sheet?.managerNote, "2", "what the next save is compared with")
        let unread = await late(sheet("3"), readFails: true, then: sheet("4"))
        XCTAssertEqual(unread.answers, [nil, nil])
        let refused = await late(sheet("5"), then: sheet("6"), refuses: "TEST-Refused")
        XCTAssertEqual(refused.sent, [])
        XCTAssertEqual(refused.answers, ["TEST-Refused", "TEST-Refused"])
        // Not known to have it: a sign-off came between them, the late one is the sign-off, or the page was read again.
        let tooLong = TimesheetSaveOrder.tookTooLongMessage
        let signedSince = await late(sheet("1"), then: sheet("2", signedAt: signedAt))
        XCTAssertEqual(signedSince.sent, ["2"], "the sign-off stays")
        XCTAssertEqual(signedSince.answers, [tooLong, nil])
        let lateSignature = await late(sheet("1", signedAt: signedAt), signs: true, then: sheet("2", signedAt: signedAt))
        XCTAssertEqual(lateSignature.sent, ["2"])
        XCTAssertEqual(lateSignature.answers, [tooLong, nil])
        let readAgain = await late(sheet("1"), then: sheet("2", on: TimesheetLoadedSheet.attached(to: TimesheetDraft())))
        XCTAssertEqual(readAgain.sent, ["2"])
        XCTAssertEqual(readAgain.answers, [tooLong, nil])
    }

    /// A write Firestore has already keeps its place, however long its answer takes: a later save never says it was too late.
    func testASentSaveKeepsItsPlace() async {
        for signs in [false, true] {
            let order = TimesheetSaveOrder(turnSeconds: 0.01)
            let log = SaveLog()
            let answered = Door()
            let page = TimesheetLoadedSheet.attached(to: TimesheetDraft())
            let first = Task {
                await order.run(page, for: "TEST-K", joins: true, signs: signs) { save in
                    save.isSending(page, signs: signs)
                    log.sent.append("1")
                    await answered.wait()
                    XCTAssertFalse(save.isTakenOver)
                    _ = save.isSaved(as: page)
                    return nil
                }
            }
            while log.sent.isEmpty { await Task.yield() }
            let second = await order.run(page, for: "TEST-K", joins: true, signs: false) { save in
                log.sent.append("2")
                _ = save.isSaved(as: page)
                return nil
            }
            answered.open()
            let answer = await first.value
            XCTAssertEqual([answer, second], [nil, nil])
            XCTAssertEqual(log.sent, ["1", "2"])
        }
    }

    /// Another company opens when the saves on their way have ended; one that was not saved is said, and that company stays.
    func testTheSavesEndBeforeAnotherCompanyOpens() async throws {
        let order = TimesheetSaveOrder()
        let log = SaveLog()
        try await order.endInThisCompany()
        func save(_ key: String, byItself: Bool = false, answer: String?) -> Task<String?, Never> {
            let turn = order.begin(TimesheetDraft(), for: key, byItself: byItself)
            return Task {
                await order.run(TimesheetDraft(), for: key, joins: true, signs: false, turn: turn) { save in
                    try? await Task.sleep(nanoseconds: 20_000_000)
                    if answer == nil { _ = save.isSaved(as: TimesheetDraft()) }
                    log.sent.append(key)
                    return answer
                }
            }
        }
        // A rebuild the page made by itself is left out without a word (nobody pressed anything).
        let first = [save("TEST-A", answer: nil), save("TEST-B", byItself: true, answer: "TEST-Changed")]
        try await order.endInThisCompany()
        XCTAssertEqual(Set(log.sent), ["TEST-A", "TEST-B"])
        for one in first { _ = await one.value }
        let refused = save("TEST-C", answer: "TEST-Refused")
        do {
            try await order.endInThisCompany()
            XCTFail("it was not saved")
        } catch {
            XCTAssertEqual(error.localizedDescription, "TEST-Refused")
        }
        _ = await refused.value

        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let backend = try String(
            contentsOf: root.appendingPathComponent("Project Planner/Core/FirebaseBackend+OrganizationMembership.swift"), encoding: .utf8
        )
        let change = try part(of: backend, "func switchActiveOrganization(to organizationId: String) async throws {", to: "func rejectTrialBlockedOrganizationIfNeeded(")
        let waits = try XCTUnwrap(change.range(of: "try await TimesheetSaveOrder.shared.endInThisCompany()"))
        XCTAssertLessThan(waits.upperBound, try XCTUnwrap(change.range(of: "loadDeviceSessionProfile(")).lowerBound)
        XCTAssertLessThan(waits.upperBound, try XCTUnwrap(change.range(of: "sessionOrganizationId = chosenId")).lowerBound)
    }

    /// iOS is asked for time from the first press until the last save is over, at sign-out, and until it says the time is up.
    func testIOSGivesTimeWhileSavesAreOnTheirWay() async {
        let order = TimesheetSaveOrder()
        XCTAssertFalse(order.backgroundTime.isHeld)
        let turns = ["TEST-A", "TEST-B"].map { ($0, order.begin(TimesheetDraft(), for: $0)) }
        XCTAssertTrue(order.backgroundTime.isHeld)
        for (key, turn) in turns {
            XCTAssertTrue(order.backgroundTime.isHeld, "the last one is not over")
            _ = await order.run(TimesheetDraft(), for: key, joins: false, signs: false, turn: turn) { _ in "TEST-Refused" }
        }
        XCTAssertFalse(order.backgroundTime.isHeld, "also when the last one failed")

        _ = order.begin(TimesheetDraft(), for: "TEST-A")
        // What the expiration handler does; the next press asks again.
        order.backgroundTime.end()
        XCTAssertFalse(order.backgroundTime.isHeld)
        _ = order.begin(TimesheetDraft(), for: "TEST-A")
        XCTAssertTrue(order.backgroundTime.isHeld)
        order.clear()
        XCTAssertFalse(order.backgroundTime.isHeld)
    }

    /// The page and the lists are private to the app or need a backend, so this checks that they ask the order of the saves.
    func testNoOlderCopyIsDrawnOverAPressAndCancelComesAfterIt() throws {
        let view = try invoicingView()
        let read = try part(of: view, "static func refreshFromCloudReporting(", to: "private static let managerSignOffKeys")
        XCTAssertTrue(read.contains("await saves.sent(for: sheetKey)\n            began = saves.now"))
        XCTAssertTrue(read.contains("} while !saves.takesRead(for: sheetKey, begunAt: began)"))
        let rows = try part(of: view, "static func ingestCloudRow(", to: "static func weeksToPrefetchForManagerReview(")
        XCTAssertTrue(rows.contains("begunAt: moment\n        ) {\n            save(draft,"))

        let review = try part(of: view, "private struct OperativeTimesheetReviewView: View {", to: "private struct OperativeTimesheetReviewSheetsModifier")
        let refresh = try part(of: review, "private func refreshDraftFromCloud() async {", to: "private func loadDayRateHistory()")
        let held = try XCTUnwrap(refresh.range(of: "guard !saves.isBusy(for: key) else {\n            await heldRefresh.run(for: key, in: saves) {"))
        XCTAssertLessThan(held.upperBound, try XCTUnwrap(refresh.range(of: "refreshFromCloudReporting(")).lowerBound)
        XCTAssertTrue(refresh.contains("takes: { saves.takesRead(for: key, begunAt: began) }"))

        let save = try part(of: review, "private func saveDraft(", to: "private func playSaved(")
        let press = try XCTUnwrap(save.range(of: "let turn = TimesheetSaveOrder.shared.begin("))
        XCTAssertLessThan(press.upperBound, try XCTUnwrap(save.range(of: "return Task {")).lowerBound)
        // A save the page makes by itself is left out without a word when the timesheet changed.
        let quiet = try XCTUnwrap(save.range(of: "].contains(message) {\n                await refreshDraftFromCloud()\n                return message"))
        XCTAssertLessThan(quiet.upperBound, try XCTUnwrap(save.range(of: "saveErrorMessage = message")).lowerBound)
        XCTAssertTrue(review.contains("snapshotRebuildTried = true\n                saveDraft(byItself: true)"))
        XCTAssertTrue(save.contains("page: heldRefresh, byItself: byItself"))
        XCTAssertTrue(save.contains("makingChanges: makingChangesNow,"))
        // After the stored sheet was read and before anything is written, it is still their save.
        let steps = try part(of: view, "private static func saveInOrder(", to: "static let rosterNotLoadedMessage")
        let asks = try XCTUnwrap(steps.range(of: "guard TimesheetSaveOrder.shared.maySend(order) else {"))
        XCTAssertLessThan(try XCTUnwrap(steps.range(of: "firebaseBackend.loadTimesheetState(")).upperBound, asks.lowerBound)
        // Nor has a later save taken its place, which none can from there until its own write: nothing is waited for between them.
        let place = try XCTUnwrap(steps.range(of: "guard !order.isTakenOver else { return nil }"))
        let write = try XCTUnwrap(steps.range(of: "try await firebaseBackend.saveTimesheetState("))
        XCTAssertLessThan(asks.upperBound, place.lowerBound)
        XCTAssertLessThan(place.upperBound, write.lowerBound)
        let between = String(steps[place.upperBound..<write.lowerBound])
        XCTAssertFalse(between.contains("await "))
        XCTAssertTrue(between.contains("order.isSending(written, signs: signs)\n"))
        // Left out for a later one, the page shows the timesheet as it is now, never the older sheet again.
        XCTAssertTrue(save.contains("|| message == TimesheetSaveOrder.tookTooLongMessage {"))
        XCTAssertTrue(save.contains("timesheetCounterSignChangedMessage, TimesheetSaveOrder.tookTooLongMessage,\n            ].contains(message)"))
        XCTAssertTrue(view.contains("guard message != TimesheetSaveOrder.tookTooLongMessage else { return message }\n            draft = previous"))

        for (name, server) in [
            ("private func cancelReviewerChanges() {", "firebaseBackend.cancelTimesheetReviewerChanges("),
            ("private func cancelDraftRevision() {", "firebaseBackend.cancelTimesheetReviewerChanges("),
            ("private func sendDraftRevision() {", "firebaseBackend.sendTimesheetRevisionDraft("),
            ("private func createRevisionForPerson() {", "TimesheetDraftStore.createRevision("),
        ] {
            let from = try XCTUnwrap(review.range(of: name), name).upperBound
            let waits = try XCTUnwrap(review.range(of: "await ownPressesSaved(organizationId: orgId)", range: from..<review.endIndex), name)
            let asks = try XCTUnwrap(review.range(of: server, range: from..<review.endIndex), name)
            XCTAssertLessThan(waits.upperBound, asks.lowerBound, name)
        }
    }

    /// The sheet a draft was read from is never stored on the phone, and an older cached draft still opens.
    func testTheLoadedSheetIsNotStored() throws {
        var draft = TimesheetLoadedSheet.attached(to: sheet([expense()]))
        draft.managerNote = "TEST-Note"
        let read = try JSONDecoder().decode(TimesheetDraft.self, from: JSONEncoder().encode(draft))
        XCTAssertNil(read.loadedSheet)
        XCTAssertEqual(read.managerNote, "TEST-Note")
        XCTAssertEqual(read.expenseEntries.map(\.amount), [40])
    }

    func testTheSaveUsesTheseAnswers() throws {
        let view = try invoicingView()
        let save = try part(of: view, "static func saveToCloud(", to: "static let rosterNotLoadedMessage")
        for call in [
            "TimesheetSaveOrder.shared.run(",
            "TimesheetSavedElsewhere.keepingEntries(in: fields, base: base, edited: edited, stored: server, read: storedFields)",
            "TimesheetSavedElsewhere.keepingLateExtras(",
            "TimesheetSavedElsewhere.decided(edited, loaded: loadedSheet, stored: storedSheet)",
            "if reviewer, !signs, let server, let refusal = TimesheetOwnerChange.reviewRefusal(",
        ] {
            XCTAssertTrue(save.contains(call), call)
        }
        let refused = try XCTUnwrap(save.range(of: "TimesheetOwnerChange.reviewRefusal(")).lowerBound
        XCTAssertLessThan(refused, try XCTUnwrap(save.range(of: "firebaseBackend.saveTimesheetState(")).lowerBound)
        XCTAssertFalse(view.contains("|| (draft.revision ?? 0) > 0"), "`timesheetDecisionsApply` answers it (P764)")
    }

    // MARK: 1.166.0

    func testTheExportedFileNameIsOneTheEmailTakes() {
        let run = "16.09.26 30.09.26"
        XCTAssertEqual(
            CanonicalBusinessEngine.timesheetExportFileName(personName: "TEST-Ann Fox", paymentRunStamp: run),
            "TEST-Ann Fox timesheet for payment run date 16.09.26 30.09.26.pdf"
        )
        XCTAssertEqual(
            CanonicalBusinessEngine.timesheetExportFileName(personName: "A/B Fox \\ Sons", paymentRunStamp: run),
            "A-B Fox - Sons timesheet for payment run date 16.09.26 30.09.26.pdf"
        )
    }

    func testWhoManagesDeadlines() {
        let store = UserStore()
        XCTAssertTrue(store.canManageDeadlines(), "until the profile is in, as before")
        func person(_ role: UserRole, _ permissions: UserPermissions) -> AppUser {
            AppUser(
                id: "TEST-user", email: "test@example.com", organizationId: "org", role: role, isActive: true, passwordSet: true,
                permissions: permissions
            )
        }
        store.currentUser = person(.operative, UserPermissions(operativeMode: true))
        XCTAssertFalse(store.canManageDeadlines())
        store.currentUser = person(.manager, UserPermissions(manager: true))
        XCTAssertTrue(store.canManageDeadlines())
        store.currentUser = person(.admin, UserPermissions(adminAccess: true))
        XCTAssertTrue(store.canManageDeadlines())
    }
}
