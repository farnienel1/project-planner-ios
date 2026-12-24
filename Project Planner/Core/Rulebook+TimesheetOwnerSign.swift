//
//  Rulebook+TimesheetOwnerSign.swift
//  Project Planner
//
//  RULEBOOK 1.151.0 §8 (owner decisions 23 Dec): what the person's change to price work or an expense does to the
//  signatures on their timesheet — web `lib/canonical/timesheetOwnerSign.ts` (`timesheetOwnerEntriesNext`) and the
//  signature part of `timesheetSavePlan`. Swift passes the sheet and takes the answer back; nothing is decided here.
//

import Foundation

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

extension CanonicalBusinessEngine {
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

    /// `timesheetSavePlan(…)` for the sheet's own person, asked only what the save does to the signatures (see
    /// `RulebookTimesheetSignatureAnswer`). Every sheet is the stored field shape as JSON (`FirebaseBackend.firestoreJSON`).
    /// Nil when the script did not answer.
    nonisolated static func timesheetSignatureAnswer(
        stored: [String: Any],
        loaded: [String: Any]?,
        next: [String: Any],
        writerUserId: String,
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
            "writerIsReviewer": false,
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
        return clearing(Set(next.keys.filter { next[$0] is NSNull }), in: after)
    }

    /// `entries` (stored shape) with the decision each one has on the stored sheet. An older sheet keeps the line manager's
    /// decision inside the entry; the person's save never changes it. An entry not stored yet stays as it is.
    static func keepingStoredDecisions(_ entries: Any?, stored: Any?) -> Any? {
        guard let rows = entries as? [[String: Any]], let storedRows = stored as? [[String: Any]] else { return entries }
        var storedById: [String: [String: Any]] = [:]
        for row in storedRows {
            if let id = row["id"] as? String { storedById[id.lowercased()] = row }
        }
        return rows.map { row -> [String: Any] in
            guard let id = row["id"] as? String, let old = storedById[id.lowercased()],
                  let decision = old["managerDecision"] as? String else { return row }
            var out = row
            out["managerDecision"] = decision
            out["managerRevisedAmount"] = old["managerRevisedAmount"] ?? NSNull()
            return out
        }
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
