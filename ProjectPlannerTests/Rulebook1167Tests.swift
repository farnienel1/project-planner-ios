//
//  Rulebook1167Tests.swift
//  RULEBOOK 1.166.0 and 1.167.0 (owner decisions 24 Dec): the person signs the figures they saw, a declined entry changed
//  since waits at £0, an exported sheet keeps its figures. The shared samples run in `DailyOverviewDayContractTests`; these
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

        // Exported with neither a line manager's signature nor a signed copy: what rulebook 1.166.0 gave.
        draft.exportedAt = signedAt.addingTimeInterval(600)
        XCTAssertFalse(TimesheetDraftAdjustments.decisionsApply(draft))
        XCTAssertEqual(try page(draft), 490, accuracy: 0.001)
        XCTAssertEqual(try list(draft), 450, accuracy: 0.001)
        draft.managerSignedAt = signedAt
        XCTAssertEqual(try page(draft), 250, accuracy: 0.001)
        XCTAssertEqual(try list(draft), 250, accuracy: 0.001)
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
