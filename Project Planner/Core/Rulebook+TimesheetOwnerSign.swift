//
//  Rulebook+TimesheetOwnerSign.swift
//  Project Planner
//
//  RULEBOOK 1.151.0 §8 (owner decisions 23 Dec): what the person's change to price work or an expense does to the
//  signatures on their timesheet — web `lib/canonical/timesheetOwnerSign.ts` (`timesheetOwnerEntriesNext`) and the
//  signature part of `timesheetSavePlan`. Swift passes the sheet and takes the answer back; nothing is decided here.
//

import Foundation
import FirebaseFirestore

/// What one save by the sheet's person does to the signatures on the stored sheet, read from `timesheetSavePlan`. Only
/// this part of the plan is used: the save itself is still `TimesheetDraftStore.saveToCloud`.
nonisolated struct RulebookTimesheetSignatureAnswer {
    /// Why the change may not be saved, in words to show; nil when it may.
    let refusal: String?
    /// The signature fields this save blanks on the stored sheet, each with its blank value (`NSNull` or "").
    let cleared: [String: Any]

    init(refusal: String? = nil, cleared: [String: Any] = [:]) {
        self.refusal = refusal
        self.cleared = cleared
    }

    init?(plan value: Any?, signatureFields: [String]) {
        guard let plan = value as? [String: Any], let action = plan["action"] as? String else { return nil }
        if action == "refused" {
            guard let refusal = plan["refusal"] as? String, !refusal.isEmpty else { return nil }
            self.init(refusal: refusal)
            return
        }
        let update = plan["update"] as? [String: Any] ?? [:]
        let removed = Set((plan["deleteKeys"] as? [Any] ?? []).compactMap { $0 as? String })
        var cleared: [String: Any] = [:]
        for key in signatureFields {
            if removed.contains(key) || update[key] is NSNull {
                cleared[key] = NSNull()
            } else if let text = update[key] as? String, text.isEmpty {
                cleared[key] = ""
            }
        }
        self.init(cleared: cleared)
    }
}

/// A line manager's new signature, as `FirebaseBackend.saveTimesheetState` checks it on the stored sheet in the transaction
/// that writes it (owner decision 24 Dec): refused when the person's signature it would stand beside is gone, or is another
/// one (`counterSignRefusal` in `timesheetSavePlan`). `nonisolated`: the transaction never runs on the main actor.
nonisolated struct TimesheetCounterSign: @unchecked Sendable {
    /// The sheet as it was on the line manager's screen, with their signature.
    let sheet: [String: Any]
    let writerUserId: String
    let organizationId: String
    let userId: String
    let subjectHasLineManager: Bool
    let startDayKey: String
    let endDayKey: String

    /// Why the signature is not saved, in words to show; nil when it may be. `stored` is the document as just read.
    func refusal(stored: [String: Any], documentId: String) -> String? {
        var sheetNow = CanonicalBusinessEngine.peopleDocumentJSON(stored)
        sheetNow["__documentId"] = documentId
        // No loaded copy is passed: a refresh while the signature is being sent replaces it with the changed sheet, which
        // would hide the change. The signature compared is the one on the line manager's screen.
        guard let answer = CanonicalBusinessEngine.timesheetSignatureAnswer(
            stored: sheetNow,
            loaded: nil,
            next: sheet,
            writerUserId: writerUserId,
            writerIsReviewer: true,
            organizationId: organizationId,
            userId: userId,
            subjectHasLineManager: subjectHasLineManager,
            startDayKey: startDayKey,
            endDayKey: endDayKey,
            nowMs: Date().timeIntervalSince1970 * 1000
        ) else { return "Couldn't save your timesheet: the timesheet rules did not load. Try again." }
        return answer.refusal
    }
}

/// `TimesheetCounterSign.refusal`, thrown by the save: nothing was written.
nonisolated struct TimesheetCounterSignRefused: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

extension CanonicalBusinessEngine {
    /// `TIMESHEET_COUNTER_SIGN_CHANGED_MESSAGE`: the person changed or signed the timesheet again while the line manager was
    /// signing it off. Nil when the script did not answer.
    nonisolated static var timesheetCounterSignChangedMessage: String? {
        constant("TIMESHEET_COUNTER_SIGN_CHANGED_MESSAGE", as: String.self)
    }

    /// `TIMESHEET_PERSON_SIGNATURE_FIELDS`, `TIMESHEET_LINE_MANAGER_SIGNATURE_FIELDS` and the signed copy. Nil when the
    /// script did not answer.
    nonisolated static var timesheetSignatureFields: [String]? {
        guard let person = constant("TIMESHEET_PERSON_SIGNATURE_FIELDS", as: [String].self),
              let manager = constant("TIMESHEET_LINE_MANAGER_SIGNATURE_FIELDS", as: [String].self) else { return nil }
        return person + manager + ["weeklyReportOverride"]
    }

    /// `timesheetEntryChangeWarning(sheet, { selfSigned })`: the sentence when the person's next price work or expense
    /// change takes a signature off this sheet, else nil.
    nonisolated static func timesheetEntryChangeWarning(sheet: [String: Any], selfSigned: Bool) -> String? {
        callJSON("timesheetEntryChangeWarning", arguments: [sheet, ["selfSigned": selfSigned]]) as? String
    }

    /// `timesheetOwnerEntriesNext({ before, sheet, selfSigned })`: the sheet after the person changed its price work or
    /// expenses, with the signature that change takes off. Nil when the script did not answer.
    nonisolated static func timesheetOwnerEntriesNext(before: [String: Any], sheet: [String: Any], selfSigned: Bool) -> [String: Any]? {
        let input: [String: Any] = ["before": before, "sheet": sheet, "selfSigned": selfSigned]
        let answer = callJSON("timesheetOwnerEntriesNext", arguments: [input]) as? [String: Any]
        return answer?["sheet"] as? [String: Any]
    }

    /// `timesheetOwnerTouchedEntries(previous, next, kind)`: the ids (lowercased) of the entries the person added or changed
    /// in one of their own fields. Entries are the stored shape, `kind` "expense" or "priceWork". Nil when the script did
    /// not answer.
    nonisolated static func timesheetOwnerTouchedEntryIds(previous: [Any], next: [Any], kind: String) -> Set<String>? {
        let arguments: [Any] = [FirebaseBackend.firestoreJSON(previous), FirebaseBackend.firestoreJSON(next), kind]
        guard let rows = callJSON("timesheetOwnerTouchedEntries", arguments: arguments) as? [[String: Any]] else { return nil }
        return Set(rows.compactMap { ($0["id"] as? String)?.lowercased() })
    }

    /// `timesheetClearedSignatures(sheet)`: the sheet with every signature cleared; the decisions a line manager made stay.
    /// Nil when the script did not answer.
    nonisolated static func timesheetClearedSignatures(_ sheet: [String: Any]) -> [String: Any]? {
        callJSON("timesheetClearedSignatures", arguments: [sheet]) as? [String: Any]
    }

    /// `timesheetEntryId(sheetDocId, kind, index, entry)`: a stored entry's id, or the one it is read under when it was
    /// stored without one. `entry` is the stored row (Firestore values), `kind` "expense" or "priceWork".
    nonisolated static func timesheetEntryId(sheetDocumentId: String, kind: String, index: Int, entry: [String: Any]) -> String? {
        callJSON("timesheetEntryId", arguments: [sheetDocumentId, kind, index, peopleDocumentJSON(entry)]) as? String
    }

    /// `timesheetSavePlan(…)`, asked only what the save does to the signatures (see `RulebookTimesheetSignatureAnswer`): for
    /// the sheet's own person, or for a line manager signing it off (`writerIsReviewer`). Every sheet is the stored field
    /// shape as JSON (`FirebaseBackend.firestoreJSON`). Nil when the script did not answer.
    nonisolated static func timesheetSignatureAnswer(
        stored: [String: Any],
        loaded: [String: Any]?,
        next: [String: Any],
        writerUserId: String,
        writerIsReviewer: Bool = false,
        organizationId: String,
        userId: String,
        subjectHasLineManager: Bool,
        startDayKey: String,
        endDayKey: String,
        nowMs: Double,
        timeZone: String = OrganizationRulebookContext.timeZoneIdentifier
    ) -> RulebookTimesheetSignatureAnswer? {
        guard let signatureFields = timesheetSignatureFields else { return nil }
        let documentId = stored["__documentId"] as? String
        let input: [String: Any] = [
            "stored": stored.filter { $0.key != "__documentId" },
            "loaded": RulebookJSON.orNull(loaded),
            "next": next,
            "writerUserId": writerUserId,
            "writerIsReviewer": writerIsReviewer,
            "organizationId": organizationId,
            "userId": userId,
            "documentId": RulebookJSON.orNull(documentId),
            "subjectHasLineManager": subjectHasLineManager,
            "timeZone": timeZone,
            "period": ["startDayKey": startDayKey, "endDayKey": endDayKey],
            "nowMs": nowMs,
            // The entries themselves are checked in `saveToCloud` (`timesheetOwnerEntriesError`).
            "refusalChecked": true
        ]
        return RulebookTimesheetSignatureAnswer(
            plan: callJSON("timesheetSavePlan", arguments: [input]),
            signatureFields: signatureFields
        )
    }
}

/// `TimesheetDraft` in and out of the functions above. A mapping only.
enum TimesheetOwnerChange {
    /// The draft as the rulebook reads a sheet: the stored fields, with the read-only ones its signature rules look at.
    static func sheet(_ draft: TimesheetDraft) -> [String: Any] {
        var sheet = FirebaseBackend.firestoreJSON(TimesheetDraftStore.asFirestoreMap(draft)) as? [String: Any] ?? [:]
        if draft.managerSignedAt == nil, let approvedAt = draft.approvedAt {
            sheet["approvedAt"] = approvedAt.timeIntervalSince1970 * 1000
        }
        if let generatedAt = draft.invoiceGeneratedAt { sheet["invoiceGeneratedAt"] = generatedAt.timeIntervalSince1970 * 1000 }
        if let revision = draft.revision, revision > 0 { sheet["revision"] = revision }
        let reviews = TimesheetLateExtrasSupport.storedReviews(draft)
        if !(reviews is NSNull) { sheet["extraEntryReviews"] = reviews }
        return sheet
    }

    /// Whether the person's next price work or expense change takes a signature off this sheet, so the screen asks first
    /// (`timesheetEntryChangeWarning`).
    static func takesSignatureOff(_ draft: TimesheetDraft, selfSigned: Bool) -> Bool {
        warning(draft, selfSigned: selfSigned) != nil
    }

    /// The rulebook's sentence for that question.
    static func warning(_ draft: TimesheetDraft, selfSigned: Bool) -> String? {
        // No signature on it, so none to take off: the script is not called each time the screen redraws.
        guard draft.operativeSignedAt != nil || draft.managerSignedAt != nil || draft.approvedAt != nil else { return nil }
        return CanonicalBusinessEngine.timesheetEntryChangeWarning(sheet: sheet(draft), selfSigned: selfSigned)
    }

    /// The draft with the signature fields named in `keys` (as stored) blank. Nothing else on it changes.
    static func clearing(_ keys: Set<String>, in draft: TimesheetDraft) -> TimesheetDraft {
        var out = draft
        if keys.contains("operativeSignedAt") {
            out.operativeSignedAt = nil
            out.operativeSignedBookingsAtPending = nil
        }
        if keys.contains("operativeSignedByName") { out.operativeSignedByName = nil }
        if keys.contains("operativeSignatureImageBase64") { out.operativeSignatureImageBase64 = nil }
        if keys.contains("operativeSignedBookings") { out.operativeSignedBookings = nil }
        if keys.contains("operativeSignedBookingsSignedAt") { out.operativeSignedBookingsSignedAt = nil }
        if keys.contains("operativeSignedBookingsAt") { out.operativeSignedBookingsAt = nil }
        if keys.contains("managerSignedAt") { out.managerSignedAt = nil }
        if keys.contains("managerSignedByName") { out.managerSignedByName = nil }
        if keys.contains("managerSignedByUserId") { out.managerSignedByUserId = nil }
        if keys.contains("managerSignatureImageBase64") { out.managerSignatureImageBase64 = nil }
        if keys.contains("approvedAt") { out.approvedAt = nil }
        if keys.contains("weeklyReportOverride") { out.weeklyReportOverride = nil }
        return out
    }

    /// The draft the person's price work or expense change leaves: `after`, without the signature the rulebook takes off.
    /// Nil when the script did not answer: nothing may then be saved.
    static func afterEntryChange(before: TimesheetDraft, after: TimesheetDraft, selfSigned: Bool) -> TimesheetDraft? {
        guard let next = CanonicalBusinessEngine.timesheetOwnerEntriesNext(
            before: sheet(before),
            sheet: sheet(after),
            selfSigned: selfSigned
        ) else { return nil }
        return takingDecisions(from: next, in: clearing(Set(next.keys.filter { next[$0] is NSNull }), in: after))
    }

    /// The stored lists of a sheet's own entries, with the kind the rulebook gives each.
    private static let entryLists = [("expenseEntries", "expense"), ("priceWorkEntries", "priceWork")]

    /// The entries of `next` the person added or changed since `previous`: lowercased ids by stored list
    /// (`timesheetOwnerTouchedEntries`). Both are the stored shape. Nil when the script did not answer.
    static func changedEntryIds(from previous: [String: Any], to next: [String: Any]) -> [String: Set<String>]? {
        var changed: [String: Set<String>] = [:]
        for (key, kind) in entryLists {
            guard let ids = CanonicalBusinessEngine.timesheetOwnerTouchedEntryIds(
                previous: previous[key] as? [Any] ?? [], next: next[key] as? [Any] ?? [], kind: kind
            ) else { return nil }
            changed[key] = ids
        }
        return changed
    }

    /// `before` after the person added, edited or deleted price work or an expense (`change`), without the signatures that
    /// takes off; an edit saved with nothing changed takes none. The line manager's decisions stay on every other entry;
    /// the one the person changed goes back to its own amount, as web's form saves it (`timesheetEntryDraft`). Nil when
    /// the script did not answer: nothing may then be saved.
    static func applying(
        _ change: (inout TimesheetDraft) -> Void,
        to before: TimesheetDraft,
        selfSigned: Bool
    ) -> TimesheetDraft? {
        var after = before
        change(&after)
        guard let changed = changedEntryIds(from: sheet(before), to: sheet(after)) else { return nil }
        func isChanged(_ key: String, _ storedId: String?, _ id: UUID) -> Bool {
            changed[key]?.contains((storedId ?? WorkDocumentKeys.storedId(for: id)).lowercased()) == true
        }
        for index in after.expenseEntries.indices
        where isChanged("expenseEntries", after.expenseEntries[index].storedId, after.expenseEntries[index].id) {
            after.expenseEntries[index].managerDecision = .approved
            after.expenseEntries[index].managerRevisedAmount = nil
        }
        for index in after.priceWorkEntries.indices
        where isChanged("priceWorkEntries", after.priceWorkEntries[index].storedId, after.priceWorkEntries[index].id) {
            after.priceWorkEntries[index].managerDecision = .approved
            after.priceWorkEntries[index].managerRevisedAmount = nil
        }
        return afterEntryChange(before: before, after: after, selfSigned: selfSigned)
    }

    /// The sheet with its signatures cleared, before a change to a signed sheet. The line manager's decisions stay, each
    /// as `timesheetClearedSignatures` reads it.
    static func signaturesCleared(_ draft: TimesheetDraft) -> TimesheetDraft {
        var out = draft
        TimesheetApprovalPolicy.clearSignatures(draft: &out)
        out.payrollLineReviews = draft.payrollLineReviews
        out.expenseEntries = draft.expenseEntries
        out.priceWorkEntries = draft.priceWorkEntries
        return takingDecisions(from: CanonicalBusinessEngine.timesheetClearedSignatures(sheet(draft)), in: out)
    }

    /// The draft with each entry's decision as `sheet` (this draft, answered by the rulebook) has it.
    private static func takingDecisions(from sheet: [String: Any]?, in draft: TimesheetDraft) -> TimesheetDraft {
        func decision(_ row: [String: Any]) -> (decision: TimesheetManagerDecision, revised: Double?)? {
            guard let text = row["managerDecision"] as? String,
                  let decision = TimesheetManagerDecision(rawValue: text) else { return nil }
            return (decision, (row["managerRevisedAmount"] as? NSNumber)?.doubleValue)
        }
        var out = draft
        let expenses = sheet?["expenseEntries"] as? [[String: Any]] ?? []
        for (index, row) in expenses.enumerated() where index < out.expenseEntries.count {
            guard let read = decision(row) else { continue }
            out.expenseEntries[index].managerDecision = read.decision
            out.expenseEntries[index].managerRevisedAmount = read.revised
        }
        let priceWork = sheet?["priceWorkEntries"] as? [[String: Any]] ?? []
        for (index, row) in priceWork.enumerated() where index < out.priceWorkEntries.count {
            guard let read = decision(row) else { continue }
            out.priceWorkEntries[index].managerDecision = read.decision
            out.priceWorkEntries[index].managerRevisedAmount = read.revised
        }
        return out
    }

    /// `fields` (stored shape) with each price work and expense entry's decision exactly as on the stored sheet (`server`).
    /// An older sheet keeps the line manager's decision inside the entry. An entry stored without an id is found by the id
    /// it is read under. An entry not stored yet, and one the person changed (`changed`, from `changedEntryIds`), stay as
    /// they are.
    static func keepingStoredDecisions(
        in fields: [String: Any],
        stored server: [String: Any]?,
        except changed: [String: Set<String>] = [:]
    ) -> [String: Any] {
        guard let server else { return fields }
        let sheetDocumentId = TimesheetDraftStore.timesheetSheetDocumentId(server)
        var out = fields
        for (key, kind) in entryLists {
            guard let rows = fields[key] as? [[String: Any]], let storedRows = server[key] as? [[String: Any]] else { continue }
            var storedById: [String: [String: Any]] = [:]
            for (index, row) in storedRows.enumerated() {
                guard let id = CanonicalBusinessEngine.timesheetEntryId(
                    sheetDocumentId: sheetDocumentId, kind: kind, index: index, entry: row
                ) else { continue }
                storedById[id.lowercased()] = row
            }
            out[key] = rows.map { row -> [String: Any] in
                guard let id = row["id"] as? String, changed[key]?.contains(id.lowercased()) != true,
                      let old = storedById[id.lowercased()],
                      let decision = old["managerDecision"] as? String else { return row }
                var kept = row
                kept["managerDecision"] = decision
                kept["managerRevisedAmount"] = old["managerRevisedAmount"] ?? NSNull()
                return kept
            }
        }
        return out
    }

    /// The check a reviewer's save needs in its write: only when it puts a line manager's signature on the sheet (`changed`,
    /// the fields it writes). `draft` is the sheet as on their screen. Nil: no new signature, saved as any other change.
    static func counterSign(
        changed: [String: Any],
        draft: TimesheetDraft,
        writerId: String,
        organizationId: String,
        userId: String,
        subjectHasLineManager: Bool,
        weekStart: Date,
        weekEnd: Date
    ) -> TimesheetCounterSign? {
        guard changed["managerSignedAt"] is Timestamp else { return nil }
        return TimesheetCounterSign(
            sheet: sheet(draft),
            writerUserId: writerId,
            organizationId: organizationId,
            userId: userId,
            subjectHasLineManager: subjectHasLineManager,
            // The save refuses a period without its days before it writes.
            startDayKey: CanonicalBusinessEngine.dayKeyInOrganizationZone(weekStart) ?? "",
            endDayKey: CanonicalBusinessEngine.dayKeyInOrganizationZone(weekEnd) ?? ""
        )
    }

    /// What the person's save does to the signatures on the stored sheet (`server`). Asked only when their price work or
    /// expenses differ from the sheet as this editor loaded it (`loaded`, else as stored): no other save touches a
    /// signature here. Nil when the script did not answer: nothing may then be saved.
    static func signatureAnswer(
        draft: TimesheetDraft,
        server: [String: Any],
        loaded: TimesheetDraft?,
        writerId: String,
        organizationId: String,
        userId: String,
        subjectHasLineManager: Bool,
        weekStart: Date,
        weekEnd: Date
    ) -> RulebookTimesheetSignatureAnswer? {
        let next = TimesheetDraftStore.asFirestoreMap(draft)
        let known = loaded.map { TimesheetDraftStore.asFirestoreMap($0) } ?? server
        let same = ["priceWorkEntries", "expenseEntries"].allSatisfy {
            TimesheetDraftStore.firestoreValuesEqual(next[$0], known[$0])
        }
        if same { return RulebookTimesheetSignatureAnswer() }
        guard var stored = FirebaseBackend.firestoreJSON(server) as? [String: Any],
              let startDayKey = CanonicalBusinessEngine.dayKeyInOrganizationZone(weekStart),
              let endDayKey = CanonicalBusinessEngine.dayKeyInOrganizationZone(weekEnd) else { return nil }
        if stored["revision"] == nil,
           let revision = CanonicalBusinessEngine.parseTimesheetRevisionDocId(server["__documentId"] as? String)?.revision, revision > 0 {
            stored["revision"] = revision
        }
        return CanonicalBusinessEngine.timesheetSignatureAnswer(
            stored: stored,
            loaded: loaded.map { sheet($0) },
            next: sheet(draft),
            writerUserId: writerId,
            organizationId: organizationId,
            userId: userId,
            subjectHasLineManager: subjectHasLineManager,
            startDayKey: startDayKey,
            endDayKey: endDayKey,
            nowMs: Date().timeIntervalSince1970 * 1000
        )
    }
}
