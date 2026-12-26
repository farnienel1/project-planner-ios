//
//  Rulebook+TimesheetOwnerSign.swift
//  Project Planner
//
//  RULEBOOK 1.151.0 §8 (owner decisions 23 Dec): what the person's change to price work or an expense does to the
//  signatures on their timesheet — web `lib/canonical/timesheetOwnerSign.ts` (`timesheetOwnerEntriesNext`) and the
//  signature part of `timesheetSavePlan`. Swift passes the sheet and takes the answer back; nothing is decided here.
//

import Combine
import FirebaseFirestore
import Foundation

/// What one save by the sheet's person does to the signatures on the stored sheet, read from `timesheetSavePlan`. Only
/// this part of the plan is used: the save itself is still `TimesheetDraftStore.saveToCloud`.
nonisolated struct RulebookTimesheetSignatureAnswer {
    /// Why the change may not be saved, in words to show; nil when it may.
    let refusal: String?
    /// The signature fields this save blanks on the stored sheet, each with its blank value (`NSNull` or "").
    let cleared: [String: Any]
    /// The entry lists the plan writes, by stored key (`expenseEntries`, `priceWorkEntries`): lowercased entry id → the row,
    /// whose decision is the one to store.
    let entries: [String: [String: [String: Any]]]
    /// This save takes a signature off the stored sheet (`signatureRemoved` of the plan).
    let signatureRemoved: Bool

    init(
        refusal: String? = nil,
        cleared: [String: Any] = [:],
        entries: [String: [String: [String: Any]]] = [:],
        signatureRemoved: Bool = false
    ) {
        self.refusal = refusal
        self.cleared = cleared
        self.entries = entries
        self.signatureRemoved = signatureRemoved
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
        var entries: [String: [String: [String: Any]]] = [:]
        for key in ["expenseEntries", "priceWorkEntries"] {
            for row in update[key] as? [[String: Any]] ?? [] {
                if let id = row["id"] as? String { entries[key, default: [:]][id.lowercased()] = row }
            }
        }
        self.init(cleared: cleared, entries: entries, signatureRemoved: plan["signatureRemoved"] as? Bool ?? false)
    }
}

/// RULEBOOK 1.167.0 §8: the figures a person was shown when they opened their timesheet to sign it, recorded once
/// everything they are read from had loaded.
struct TimesheetSigningSeen {
    /// The sheet on the page.
    let sheet: TimesheetDraft
    /// The bookings behind the labour lines on the page (`signedTimesheetBookingRecord`).
    let bookings: [TimesheetSignedBookingRow]
}

/// The person's signatures on their way to the stored sheet (RULEBOOK 1.167.0 §8), by timesheet (`TimesheetDraftStore.key`).
/// Until one is saved it is only here, not on the sheet on the page or its copy on this phone: nothing says the sheet is
/// signed, and no other save can carry the signature. Shared, so a page left and opened again meanwhile does not offer Sign.
final class TimesheetSignatureSaves: ObservableObject {
    static let shared = TimesheetSignatureSaves()

    private struct Save {
        let signed: TimesheetDraft
        let answer: Task<String?, Never>
        var hasHeldChange = false
    }

    @Published private var saves: [String: Save] = [:]
    /// How many signatures of each sheet were sent.
    private var sent: [String: Int] = [:]

    func begin(_ signed: TimesheetDraft, for key: String, answer: Task<String?, Never>) {
        saves[key] = Save(signed: signed, answer: answer)
        sent[key, default: 0] += 1
    }

    /// The sheet with the signature being saved. Nil: none is. (The key is worked out only while one is: a page asks this
    /// each time it is drawn.)
    func signed(for key: @autoclosure () -> String?) -> TimesheetDraft? {
        saves.isEmpty ? nil : key().flatMap { saves[$0]?.signed }
    }

    /// Why the signature being saved was refused, nil once it is saved.
    func answer(for key: String?) -> Task<String?, Never>? { key.flatMap { saves[$0]?.answer } }

    func sentCount(for key: String?) -> Int { key.flatMap { sent[$0] } ?? 0 }

    /// Whether a read of the stored sheet that began when `count` signatures had been sent may go on the page. One that began
    /// before the person signed knows nothing of the signature.
    func takesRead(for key: String?, begunAt count: Int) -> Bool {
        signed(for: key) == nil && sentCount(for: key) == count
    }

    /// Whether another save of the sheet waits for the signature's answer; it is then remembered (`sendsHeldChange`).
    func holdsBack(for key: String?) -> Bool {
        guard let key, let save = saves[key] else { return false }
        if !save.hasHeldChange { saves[key]?.hasHeldChange = true }
        return true
    }

    /// The signature has its answer. `page`: the sheet to show, signed only when it was `saved`, with the note the person typed
    /// meanwhile, as kept on this phone (`onPhone`; a change to an entry waits for the answer). Nil: the page stays as it is.
    /// `sendsHeldChange`: a save was held back, and goes now.
    func end(for key: String, saved: Bool, onPhone: TimesheetDraft) -> (page: TimesheetDraft?, sendsHeldChange: Bool) {
        guard let save = saves.removeValue(forKey: key) else { return (nil, false) }
        guard saved else { return (save.hasHeldChange ? onPhone : nil, save.hasHeldChange) }
        var sheet = save.signed
        // Its server time went with the signature; a later save never writes it again.
        sheet.operativeSignedBookingsAtPending = nil
        if save.hasHeldChange { sheet.managerNote = onPhone.managerNote }
        return (sheet, save.hasHeldChange)
    }
}

/// A new signature, as `FirebaseBackend.saveTimesheetState` checks it on the stored sheet in the transaction that writes it
/// (owner decision 24 Dec). A line manager's is refused when the person's signature it would stand beside is gone, or is
/// another one (`counterSignRefusal` in `timesheetSavePlan`); the person's own when what it signs for is not what they were
/// shown (`ownerSignRefusal`, 1.167.0). `nonisolated`: the transaction never runs on the main actor.
nonisolated struct TimesheetNewSignature: @unchecked Sendable {
    /// The sheet as it was on the signer's screen, with their signature.
    let sheet: [String: Any]
    /// The person's own signature: the sheet and the bookings they were shown (`TimesheetSigningSeen`). Nil for a line manager.
    var shownSheet: [String: Any]?
    var shownBookings: [[String: Any]]?
    let writerUserId: String
    let writerIsReviewer: Bool
    let organizationId: String
    let userId: String
    /// Every id the sheet's person goes by: a file added under another one of them is not another device's change.
    var ownerUserIds: [String] = []
    let subjectHasLineManager: Bool
    let startDayKey: String
    let endDayKey: String

    /// Why the signature is not saved, in words to show; nil when it may be. `stored` is the document as just read, nil when
    /// there is none yet.
    func refusal(stored: [String: Any]?, documentId: String) -> String? {
        var sheetNow = stored.map { CanonicalBusinessEngine.peopleDocumentJSON(TimesheetSavedElsewhere.aligned($0, to: sheet)) }
        sheetNow?["__documentId"] = documentId
        // A line manager's: no loaded copy is passed. A refresh while the signature is being sent replaces it with the changed
        // sheet, which would hide the change. The signature compared is the one on the line manager's screen.
        guard let answer = CanonicalBusinessEngine.timesheetSignatureAnswer(
            stored: sheetNow,
            loaded: shownSheet,
            next: sheet,
            bookingsShown: shownBookings,
            writerUserId: writerUserId,
            writerIsReviewer: writerIsReviewer,
            organizationId: organizationId,
            userId: userId,
            ownerUserIds: ownerUserIds,
            subjectHasLineManager: subjectHasLineManager,
            startDayKey: startDayKey,
            endDayKey: endDayKey,
            nowMs: Date().timeIntervalSince1970 * 1000
        ) else { return "Couldn't save your timesheet: the timesheet rules did not load. Try again." }
        return answer.refusal
    }
}

/// `TimesheetNewSignature.refusal`, thrown by the save: nothing was written.
nonisolated struct TimesheetSignatureRefused: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

extension CanonicalBusinessEngine {
    /// `TIMESHEET_COUNTER_SIGN_CHANGED_MESSAGE`: the person changed or signed the timesheet again while the line manager was
    /// signing it off. Nil when the script did not answer.
    nonisolated static var timesheetCounterSignChangedMessage: String? {
        constant("TIMESHEET_COUNTER_SIGN_CHANGED_MESSAGE", as: String.self)
    }

    /// `TIMESHEET_SIGN_CHANGED_MESSAGE` (1.167.0): the timesheet changed after the person opened it to sign. Nil when the
    /// script did not answer.
    nonisolated static var timesheetSignChangedMessage: String? {
        constant("TIMESHEET_SIGN_CHANGED_MESSAGE", as: String.self)
    }

    /// `TIMESHEET_SIGNATURE_REMOVED_MESSAGE` (1.151.0): the person's change took off a signature they gave on another device.
    /// Nil when the script did not answer.
    nonisolated static var timesheetSignatureRemovedMessage: String? {
        constant("TIMESHEET_SIGNATURE_REMOVED_MESSAGE", as: String.self)
    }

    /// `timesheetEntryDeclinedWaiting(entry)` (1.167.0): a price work or expense entry a line manager declined and the person
    /// changed since. It pays nothing until a reviewer approves it.
    nonisolated static func timesheetEntryDeclinedWaiting(decision: String, revisedAmount: Double?) -> Bool {
        // Only a `pending` entry can be one: the script is not called for each row of a redraw.
        guard decision == "pending" else { return false }
        let entry: [String: Any] = ["managerDecision": decision, "managerRevisedAmount": RulebookJSON.orNull(revisedAmount)]
        return (callJSON("timesheetEntryDeclinedWaiting", arguments: [entry]) as? Bool) ?? false
    }

    /// `TIMESHEET_ENTRY_DECLINED_WAITING_LABEL`, shown on such an entry. Nil when the script did not answer.
    nonisolated static var timesheetEntryDeclinedWaitingLabel: String? {
        constant("TIMESHEET_ENTRY_DECLINED_WAITING_LABEL", as: String.self)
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

    /// `TIMESHEET_ENTRY_CHANGE_CLEARS_SIGNATURE_MESSAGE`: that sentence by itself.
    nonisolated static var timesheetEntryChangeClearsSignatureMessage: String {
        constant("TIMESHEET_ENTRY_CHANGE_CLEARS_SIGNATURE_MESSAGE", as: String.self)
            ?? "Adding, changing or deleting price work or an expense removes the signature from this timesheet. You will need to sign it again."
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

    /// `timesheetEntryId(sheetDocId, kind, index, entry)`: a stored entry's id, or the one it is read under when it was
    /// stored without one. `entry` is the stored row (Firestore values), `kind` "expense" or "priceWork".
    nonisolated static func timesheetEntryId(sheetDocumentId: String, kind: String, index: Int, entry: [String: Any]) -> String? {
        callJSON("timesheetEntryId", arguments: [sheetDocumentId, kind, index, peopleDocumentJSON(entry)]) as? String
    }

    /// `timesheetSavePlan(…)`, asked only what the save does to the signatures (see `RulebookTimesheetSignatureAnswer`): for
    /// the sheet's own person, or for a line manager signing it off (`writerIsReviewer`). Every sheet is the stored field
    /// shape as JSON (`FirebaseBackend.firestoreJSON`); `stored` nil: there is no document yet. `bookingsShown` (1.167.0): the
    /// record of the bookings the person was shown when they opened the sheet to sign it. `ownerUserIds`: every other id of the
    /// sheet's person, so their files are read as the app reads them. Nil when the script did not answer.
    nonisolated static func timesheetSignatureAnswer(
        stored: [String: Any]?,
        loaded: [String: Any]?,
        next: [String: Any],
        bookingsShown: [[String: Any]]? = nil,
        writerUserId: String,
        writerIsReviewer: Bool = false,
        organizationId: String,
        userId: String,
        ownerUserIds: [String] = [],
        subjectHasLineManager: Bool,
        startDayKey: String,
        endDayKey: String,
        nowMs: Double,
        timeZone: String = OrganizationRulebookContext.timeZoneIdentifier
    ) -> RulebookTimesheetSignatureAnswer? {
        guard let signatureFields = timesheetSignatureFields else { return nil }
        let documentId = stored?["__documentId"] as? String
        let input: [String: Any] = [
            "stored": RulebookJSON.orNull(stored?.filter { $0.key != "__documentId" }),
            "loaded": RulebookJSON.orNull(loaded),
            "next": next,
            "bookingsShown": RulebookJSON.orNull(bookingsShown),
            "writerUserId": writerUserId,
            "writerIsReviewer": writerIsReviewer,
            "organizationId": organizationId,
            "userId": userId,
            "ownerUserIds": ownerUserIds,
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
        // An entry's own days in whole milliseconds, as the rulebook reads a stored one: a `Date` made from 123 ms and written
        // as a `Timestamp` again lands just under it, which would read as a changed entry.
        func setDates(_ key: String, _ dates: [[String: Date]]) {
            guard var rows = sheet[key] as? [[String: Any]], rows.count == dates.count else { return }
            for (index, fields) in dates.enumerated() {
                for (field, date) in fields { rows[index][field] = (date.timeIntervalSince1970 * 1000 + 0.0005).rounded(.down) }
            }
            sheet[key] = rows
        }
        func dates(start: Date, end: Date?) -> [String: Date] {
            var out = ["startDate": start]
            if let end { out["endDate"] = end }
            return out
        }
        setDates("expenseEntries", draft.expenseEntries.map { ["date": $0.date] })
        setDates("priceWorkEntries", draft.priceWorkEntries.map { dates(start: $0.startDate, end: $0.endDate) })
        if let late = draft.lateExtras {
            setDates("lateExtras", late.map { $0.isPriceWork ? dates(start: $0.date, end: $0.endDate) : ["date": $0.date] })
            // What each late extra pays on this screen (1.167.0): never written, the decision is in the review map.
            if var rows = sheet["lateExtras"] as? [[String: Any]], rows.count == late.count {
                for (index, item) in late.enumerated() {
                    rows[index]["managerDecision"] = item.managerDecision.rawValue
                    rows[index]["managerRevisedAmount"] = RulebookJSON.orNull(item.managerRevisedAmount)
                }
                sheet["lateExtras"] = rows
            }
        }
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

    /// Point 53: an exported sheet takes no price work or expense any more. The save refuses it with this sentence
    /// (`timesheetSavePlan`, `TIMESHEET_EXPORTED_EXTRAS_MESSAGE`), so the page says it before a form opens. The same test as
    /// the save's, `timesheetSignaturesFrozen`; nil when not exported.
    static func exportedLock(_ draft: TimesheetDraft) -> RulebookTimesheetExtrasPermission? {
        guard let exportedAt = draft.exportedAt else { return nil }
        var sheet: [String: Any] = ["exportedAt": exportedAt.timeIntervalSince1970 * 1000]
        if let generatedAt = draft.invoiceGeneratedAt { sheet["invoiceGeneratedAt"] = generatedAt.timeIntervalSince1970 * 1000 }
        guard CanonicalBusinessEngine.callJSON("timesheetSignaturesFrozen", arguments: [sheet]) as? Bool ?? true else { return nil }
        return RulebookTimesheetExtrasPermission(allowed: false, message: CanonicalBusinessEngine.timesheetExportedExtrasMessage)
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
    /// takes off; an edit saved with nothing changed takes none. The line manager's decisions stay on every other entry. The
    /// one the person changed: a declined one stays at 0 until it is reviewed again (`timesheetOwnerEntriesNext`, 1.167.0), any
    /// other goes back to its own amount, as web's form saves it (`timesheetEntryDraft`). Nil when the script did not answer:
    /// nothing may then be saved.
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
        /// A declined entry, changed since or not: its decision is the rulebook's below, never set back here.
        func isDeclined(_ decision: TimesheetManagerDecision, _ revised: Double?) -> Bool {
            decision == .declined || CanonicalBusinessEngine.timesheetEntryDeclinedWaiting(decision: decision.rawValue, revisedAmount: revised)
        }
        for index in after.expenseEntries.indices
        where !isDeclined(after.expenseEntries[index].managerDecision, after.expenseEntries[index].managerRevisedAmount)
            && isChanged("expenseEntries", after.expenseEntries[index].storedId, after.expenseEntries[index].id) {
            after.expenseEntries[index].managerDecision = .approved
            after.expenseEntries[index].managerRevisedAmount = nil
        }
        for index in after.priceWorkEntries.indices
        where !isDeclined(after.priceWorkEntries[index].managerDecision, after.priceWorkEntries[index].managerRevisedAmount)
            && isChanged("priceWorkEntries", after.priceWorkEntries[index].storedId, after.priceWorkEntries[index].id) {
            after.priceWorkEntries[index].managerDecision = .approved
            after.priceWorkEntries[index].managerRevisedAmount = nil
        }
        return afterEntryChange(before: before, after: after, selfSigned: selfSigned)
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
    /// it is read under. An entry not stored yet stays as it is; one the person changed (`changed`, from `changedEntryIds`)
    /// takes the decision the rulebook's plan writes (`planned`): 0 and waiting for a review when it is declined on the stored
    /// sheet, whatever this device had loaded (1.167.0). So does one the plan writes as waiting that says something else
    /// where it is stored (a self-signed person's signature).
    static func keepingStoredDecisions(
        in fields: [String: Any],
        stored server: [String: Any]?,
        except changed: [String: Set<String>] = [:],
        planned: [String: [String: [String: Any]]] = [:]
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
                guard let id = (row["id"] as? String)?.lowercased() else { return row }
                let plan = planned[key]?[id]
                let takesPlan = changed[key]?.contains(id) == true || plan.map(isDeclinedWaiting) == true
                guard let old = takesPlan ? plan : storedById[id],
                      let decision = old["managerDecision"] as? String else { return row }
                var kept = row
                kept["managerDecision"] = decision
                kept["managerRevisedAmount"] = old["managerRevisedAmount"] ?? NSNull()
                return kept
            }
        }
        return out
    }

    /// `timesheetEntryDeclinedWaiting` for an entry in the stored shape.
    private static func isDeclinedWaiting(_ row: [String: Any]) -> Bool {
        CanonicalBusinessEngine.timesheetEntryDeclinedWaiting(
            decision: row["managerDecision"] as? String ?? "",
            revisedAmount: (row["managerRevisedAmount"] as? NSNumber)?.doubleValue
        )
    }

    /// Whether a save puts a new signature on the sheet (`changed`, the fields it writes): a line manager's, or the person's own
    /// with what they were shown (`signing`).
    static func putsNewSignature(changed: [String: Any], signing: TimesheetSigningSeen?, writerIsReviewer: Bool) -> Bool {
        (writerIsReviewer || signing != nil) && changed[writerIsReviewer ? "managerSignedAt" : "operativeSignedAt"] is Timestamp
    }

    /// The check a save needs in its write: only when it puts a new signature on the sheet (`changed`, the fields it writes) —
    /// a line manager's, or the person's own with what they were shown (`signing`). `draft` is the sheet as on their screen.
    /// Nil: no new signature, saved as any other change.
    static func newSignature(
        changed: [String: Any],
        draft: TimesheetDraft,
        signing: TimesheetSigningSeen?,
        writerId: String,
        writerIsReviewer: Bool,
        organizationId: String,
        userId: String,
        subjectHasLineManager: Bool,
        weekStart: Date,
        weekEnd: Date
    ) -> TimesheetNewSignature? {
        guard putsNewSignature(changed: changed, signing: signing, writerIsReviewer: writerIsReviewer) else { return nil }
        return TimesheetNewSignature(
            sheet: sheet(draft),
            shownSheet: writerIsReviewer ? nil : signing.map { sheet($0.sheet) },
            shownBookings: writerIsReviewer ? nil : signing.map { bookingRows($0.bookings) },
            writerUserId: writerId,
            writerIsReviewer: writerIsReviewer,
            organizationId: organizationId,
            userId: userId,
            ownerUserIds: RulebookRosterSnapshot.personIds(forUserId: userId),
            subjectHasLineManager: subjectHasLineManager,
            // The save refuses a period without its days before it writes.
            startDayKey: CanonicalBusinessEngine.dayKeyInOrganizationZone(weekStart) ?? "",
            endDayKey: CanonicalBusinessEngine.dayKeyInOrganizationZone(weekEnd) ?? ""
        )
    }

    private static func bookingRows(_ rows: [TimesheetSignedBookingRow]) -> [[String: Any]] {
        rows.map { FirebaseBackend.firestoreJSON($0.storedMap) as? [String: Any] ?? [:] }
    }

    /// What to say once the person's change is saved and took a signature off that this device had not loaded: they gave it
    /// on another device, so the screen could not ask first (fault 32). Nil when none was taken off, or it had loaded it.
    static func signatureRemovedNotice(_ answer: RulebookTimesheetSignatureAnswer, loaded: TimesheetDraft?) -> String? {
        guard answer.signatureRemoved, loaded?.operativeSignedAt == nil, loaded?.managerSignedAt == nil else { return nil }
        return CanonicalBusinessEngine.timesheetSignatureRemovedMessage
    }

    /// What the person's save does to the signatures on the stored sheet (`server`, nil when there is none yet). Asked when
    /// their price work or expenses differ from the sheet as this editor loaded it (`loaded`, else as stored), and when they
    /// are signing it (`signing`, 1.167.0: refused when it is not what they were shown): no other save touches a signature
    /// here. Nil when the script did not answer: nothing may then be saved.
    static func signatureAnswer(
        draft: TimesheetDraft,
        server: [String: Any]?,
        loaded: TimesheetDraft?,
        signing: TimesheetSigningSeen? = nil,
        writerId: String,
        organizationId: String,
        userId: String,
        subjectHasLineManager: Bool,
        weekStart: Date,
        weekEnd: Date
    ) -> RulebookTimesheetSignatureAnswer? {
        let next = TimesheetDraftStore.asFirestoreMap(draft)
        let known = loaded.map { TimesheetDraftStore.asFirestoreMap($0) } ?? server ?? [:]
        let same = ["priceWorkEntries", "expenseEntries"].allSatisfy {
            TimesheetDraftStore.firestoreValuesEqual(next[$0], known[$0])
        }
        if signing == nil, same || server == nil { return RulebookTimesheetSignatureAnswer() }
        guard let startDayKey = CanonicalBusinessEngine.dayKeyInOrganizationZone(weekStart),
              let endDayKey = CanonicalBusinessEngine.dayKeyInOrganizationZone(weekEnd) else { return nil }
        var stored = server.flatMap { FirebaseBackend.firestoreJSON($0) as? [String: Any] }
        if server != nil, stored == nil { return nil }
        if stored != nil, stored?["revision"] == nil,
           let revision = CanonicalBusinessEngine.parseTimesheetRevisionDocId(server?["__documentId"] as? String)?.revision, revision > 0 {
            stored?["revision"] = revision
        }
        return CanonicalBusinessEngine.timesheetSignatureAnswer(
            stored: stored,
            loaded: (signing?.sheet ?? loaded).map { sheet($0) },
            next: sheet(draft),
            bookingsShown: signing.map { bookingRows($0.bookings) },
            writerUserId: writerId,
            organizationId: organizationId,
            userId: userId,
            ownerUserIds: RulebookRosterSnapshot.personIds(forUserId: userId),
            subjectHasLineManager: subjectHasLineManager,
            startDayKey: startDayKey,
            endDayKey: endDayKey,
            nowMs: Date().timeIntervalSince1970 * 1000
        )
    }
}
