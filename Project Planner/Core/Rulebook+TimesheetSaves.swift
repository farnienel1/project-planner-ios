//
//  Rulebook+TimesheetSaves.swift
//  Project Planner
//
//  RULEBOOK 1.171.0 §8 (Android launch P763, P764): what a timesheet save keeps of what another device stored since this
//  phone loaded the sheet — web `lib/canonical/timesheetEntryRows.ts` and `timesheetSavePlan` — and whether the line
//  manager's decisions count (`timesheetDecisionsApply`). Swift passes the copies and builds the list the rulebook
//  describes; nothing is decided here.
//

import FirebaseAuth
import FirebaseFirestore
import Foundation
import UIKit

// MARK: - The rulebook's answers

/// Where one row of the list a save writes comes from (`TimesheetEntryRowSource`). Numbers are positions in the lists given.
nonisolated struct RulebookTimesheetSaveRow: Equatable {
    /// The row of the page's list; nil: the stored row is kept as it is.
    let next: Int?
    let stored: Int?
    /// Fields another device changed and this page did not: taken from the stored row.
    let storedFields: [String]
    /// Files of the stored row this page has not seen, kept after its own.
    let storedFiles: [Int]
    /// What was decided on has changed since, so the decision does not count: the entry waits for a review.
    let waits: Bool

    init?(_ value: Any?) {
        guard let row = value as? [String: Any],
              let fields = row["storedFields"] as? [String],
              let files = row["storedFiles"] as? [NSNumber] else { return nil }
        next = (row["next"] as? NSNumber)?.intValue
        stored = (row["stored"] as? NSNumber)?.intValue
        guard next != nil || stored != nil else { return nil }
        storedFields = fields
        storedFiles = files.map(\.intValue)
        waits = row["waits"] as? Bool ?? false
    }

    /// Whether the answer is the page's own list, unchanged.
    static func isAsGiven(_ rows: [RulebookTimesheetSaveRow], count: Int) -> Bool {
        rows.count == count && rows.allSatisfy { $0.next != nil && $0.stored == nil }
    }
}

nonisolated struct RulebookTimesheetDecisionsApply {
    /// On the lines: their amounts and their status words.
    let onLines: Bool
    /// In the total and the invoice: on a revision always.
    let inTotals: Bool
}

extension CanonicalBusinessEngine {
    /// `TIMESHEET_REVIEW_CHANGED_MESSAGE`: a line manager's save would pay from figures that are no longer the sheet's. Nil
    /// when the script did not answer.
    nonisolated static var timesheetReviewChangedMessage: String? {
        constant("TIMESHEET_REVIEW_CHANGED_MESSAGE", as: String.self)
    }

    /// `timesheetEntryRowsForSave({ stored, loaded, next })`: the rows a save writes for one list, the three copies read by
    /// the same reader. `loaded` nil: this phone never loaded the sheet. Nil when the script did not answer.
    nonisolated static func timesheetEntryRowsForSave(
        stored: [[String: Any]], loaded: [[String: Any]]?, next: [[String: Any]]
    ) -> [RulebookTimesheetSaveRow]? {
        let input: [String: Any] = ["stored": stored, "loaded": RulebookJSON.orNull(loaded), "next": next]
        guard let rows = callJSON("timesheetEntryRowsForSave", arguments: [input]) as? [Any] else { return nil }
        let read = rows.compactMap { RulebookTimesheetSaveRow($0) }
        return read.count == rows.count ? read : nil
    }

    /// `timesheetDecisionKey(entry)`: the decision inside an entry, to compare two as one thing. Nil when the script did not
    /// answer.
    nonisolated static func timesheetDecisionKey(decision: String, revisedAmount: Double?) -> String? {
        let entry: [String: Any] = ["managerDecision": decision, "managerRevisedAmount": RulebookJSON.orNull(revisedAmount)]
        return callJSON("timesheetDecisionKey", arguments: [entry]) as? String
    }

    /// `timesheetEmptyFields(fields)`: the fields of a save (stored shape) that are empty. Nil when the script did not answer.
    nonisolated static func timesheetEmptyFields(_ fields: [String: Any]) -> [String]? {
        callJSON("timesheetEmptyFields", arguments: [peopleDocumentJSON(fields)]) as? [String]
    }

    /// `timesheetDecisionsApply(sheet, { viewerIsReviewer })`: whether the line manager's decisions count on the person's own
    /// timesheet, and (1.190.0, `viewerIsReviewer`) in the total a reviewer sees. Asked for every line of a redraw, so its
    /// answers are kept, a reviewer's apart from anybody else's. Nil when the script did not answer.
    nonisolated static func timesheetDecisionsApply(_ sheet: [String: Any], viewerIsReviewer: Bool = false) -> RulebookTimesheetDecisionsApply? {
        guard let data = try? JSONSerialization.data(withJSONObject: sheet, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return nil }
        let key = viewerIsReviewer ? "reviewer|\(text)" : text
        return decisionsApplyMemo.value(for: key) {
            let arguments: [Any] = viewerIsReviewer ? [sheet, ["viewerIsReviewer": true]] : [sheet]
            guard let answer = callJSON("timesheetDecisionsApply", arguments: arguments) as? [String: Any],
                  let onLines = answer["onLines"] as? Bool, let inTotals = answer["inTotals"] as? Bool else { return nil }
            return RulebookTimesheetDecisionsApply(onLines: onLines, inTotals: inTotals)
        }
    }

    private nonisolated static let decisionsApplyMemo = RulebookLRUMemo<RulebookTimesheetDecisionsApply>(limit: 64)
}

// MARK: - What another device stored

/// A save's entry lists with what another device changed in them still there. A mapping only: the rulebook says where each
/// row comes from, and the values are the native ones, so a Timestamp stays a Timestamp.
enum TimesheetSavedElsewhere {
    /// The stored sheet (`stored`) with the day of an entry or late extra as `sheet`, this phone's copy, has it when both are
    /// the same instant. Before `TimesheetDraftStore.entryTimestamp` this app wrote a `Date` of 123 ms as a `Timestamp` just
    /// under it, so its own save read back as 122 ms: another day than on the page, and than the one its review was made on.
    /// That is no other device's change.
    nonisolated static func aligned(_ stored: [String: Any], to sheet: [String: Any]) -> [String: Any] {
        func instant(_ value: Any?) -> Double? {
            if let time = value as? Timestamp { return Double(time.seconds) * 1000 + Double(time.nanoseconds) / 1_000_000 }
            if let time = value as? [String: Any], let seconds = time["seconds"] as? NSNumber, let nanos = time["nanoseconds"] as? NSNumber {
                return seconds.doubleValue * 1000 + nanos.doubleValue / 1_000_000
            }
            return (value as? NSNumber)?.doubleValue
        }
        var out = stored
        for key in ["expenseEntries", "priceWorkEntries", "lateExtras"] {
            guard let rows = stored[key] as? [Any], let own = sheet[key] as? [[String: Any]] else { continue }
            var ownById: [String: [String: Any]] = [:]
            for row in own { ownById[TimesheetLateExtrasSupport.lateExtraKey(row["id"] as? String ?? "")] = row }
            out[key] = rows.map { value -> Any in
                guard var row = value as? [String: Any], let id = row["id"] as? String,
                      let mine = ownById[TimesheetLateExtrasSupport.lateExtraKey(id)] else { return value }
                for field in ["date", "startDate", "endDate"] {
                    guard let there = instant(row[field]), let here = instant(mine[field]) else { continue }
                    let shown = (here + 0.0005).rounded(.down)
                    guard there < shown, shown - there < 0.0015 else { continue }
                    let seconds = (shown / 1000).rounded(.down)
                    row[field] = Timestamp(seconds: Int64(seconds), nanoseconds: Int32((shown - seconds * 1000) * 1_000_000))
                }
                return row
            }
        }
        return out
    }

    /// `fields` with its price work and expenses as `timesheetEntryRowsForSave` answers, and the loaded copy to compare them
    /// with. `base`: the sheet as this phone loaded it (stored shape), nil when it never did. `edited`: the sheet as it is on
    /// the page. `server`: the stored sheet, `read`: the same one as the reader gives it, in the shape of `fields`. A list this
    /// page did not change is the same in both, so it is not written. When nothing else changed a list, or the script did not
    /// answer, the list is the one given. The page shows a kept row when it reads the sheet again: its listener tells it of
    /// this save too.
    static func keepingEntries(
        in fields: [String: Any], base: [String: Any]?, edited: TimesheetDraft, stored server: [String: Any], read: [String: Any]?
    ) -> (fields: [String: Any], base: [String: Any]?) {
        guard let read else { return (fields, base) }
        var kept = fields
        var keptBase = base
        let own = TimesheetDraftStore.asFirestoreMap(edited)
        for key in ["priceWorkEntries", "expenseEntries"] {
            guard let given = fields[key] as? [[String: Any]],
                  let ownRows = own[key] as? [[String: Any]], ownRows.count == given.count,
                  let readRows = read[key] as? [[String: Any]] else { continue }
            // The reader skips only an entry without a title, so these are its rows, one for one.
            let stored = (server[key] as? [Any] ?? []).compactMap { $0 as? [String: Any] }.filter { !text($0["title"]).isEmpty }
            guard stored.count == readRows.count else { continue }
            // Its files as they are on the page: one the save put back (`keepingEvidenceUnseenByEditor`) is not its change.
            let next = zip(given, ownRows).map { row, ownRow -> [String: Any] in
                var row = row
                row["evidence"] = ownRow["evidence"]
                return row
            }
            let before = base.map { $0[key] as? [[String: Any]] ?? [] }
            guard let list = rows(stored: stored, read: readRows, before: before, next: next, given: given) else { continue }
            kept[key] = list
            if let before, TimesheetDraftStore.firestoreValuesEqual(before, next) { keptBase?[key] = list }
        }
        return (kept, keptBase)
    }

    /// The person's late extras to write (stored shape). `loaded`: as this phone loaded them, nil when it never loaded the
    /// sheet. `storedRows`: the stored list, `read`: the ones the reader shows. The hidden ones are put back by
    /// `TimesheetLateExtrasSupport.lateExtrasForWrite`.
    static func keepingLateExtras(
        _ late: [TimesheetLateExtra], loaded: [TimesheetLateExtra]?, storedRows: [Any], read: [TimesheetLateExtra]
    ) -> [[String: Any]] {
        let given = late.map(TimesheetLateExtrasSupport.storedRow)
        let all: [[String: Any]?] = storedRows.map { $0 as? [String: Any] }
        var storedById: [String: [String: Any]] = [:]
        for index in TimesheetLateExtrasSupport.lateExtraReadIndexes(storedRows: all, returnedIds: read.map(\.id)) {
            if let row = all[index] { storedById[TimesheetLateExtrasSupport.lateExtraKey(text(row["id"]))] = row }
        }
        let stored = read.compactMap { storedById[TimesheetLateExtrasSupport.lateExtraKey($0.id)] }
        guard stored.count == read.count else { return given }
        return rows(
            stored: stored,
            read: read.map(TimesheetLateExtrasSupport.storedRow),
            before: loaded?.map(TimesheetLateExtrasSupport.storedRow),
            next: given,
            given: given
        ) ?? given
    }

    /// The entries and late extras (`reviewKey`) whose decision another device changed since this reviewer loaded the sheet,
    /// while theirs is still the one they loaded: that review stays as it is stored.
    static func decided(_ draft: TimesheetDraft, loaded: TimesheetDraft, stored: TimesheetDraft) -> Set<String> {
        let was = decisions(loaded)
        let now = decisions(stored)
        var out = Set<String>()
        for (key, own) in decisions(draft) {
            guard let before = was[key], let after = now[key], before != after,
                  let loadedKey = before.key, let storedKey = after.key, storedKey != loadedKey, own.key == loadedKey else { continue }
            out.insert(key)
        }
        return out
    }

    static func reviewKey(_ id: String, lateExtra: Bool) -> String { "\(lateExtra)|\(id.lowercased())" }

    private struct Decision: Equatable {
        let decision: TimesheetManagerDecision
        let revised: Double?
        var key: String? { CanonicalBusinessEngine.timesheetDecisionKey(decision: decision.rawValue, revisedAmount: revised) }
    }

    private static func decisions(_ draft: TimesheetDraft) -> [String: Decision] {
        var out: [String: Decision] = [:]
        func add(_ key: String, _ decision: TimesheetManagerDecision, _ revised: Double?) {
            if out[key] == nil { out[key] = Decision(decision: decision, revised: revised) }
        }
        for entry in draft.expenseEntries {
            let id = entry.storedId ?? WorkDocumentKeys.storedId(for: entry.id)
            add(reviewKey(id, lateExtra: false), entry.managerDecision, entry.managerRevisedAmount)
        }
        for entry in draft.priceWorkEntries {
            let id = entry.storedId ?? WorkDocumentKeys.storedId(for: entry.id)
            add(reviewKey(id, lateExtra: false), entry.managerDecision, entry.managerRevisedAmount)
        }
        for entry in draft.lateExtras ?? [] {
            add(reviewKey(entry.id, lateExtra: true), entry.managerDecision, entry.managerRevisedAmount)
        }
        return out
    }

    /// One list. `stored`: its rows exactly as stored, `read`: the same rows as the reader gives them, one for one.
    /// `next`: the page's rows as compared, `given`: as they are written when nothing else changed them. Nil when the script
    /// did not answer.
    private static func rows(
        stored: [[String: Any]], read: [[String: Any]], before: [[String: Any]]?, next: [[String: Any]], given: [[String: Any]]
    ) -> [[String: Any]]? {
        /// A stored row as read, with all its files: the reader leaves out one under an id of the person's it was not given.
        let now = zip(stored, read).map { storedRow, readRow -> [String: Any] in
            var row = readRow
            let files = storedRow["evidence"] as? [[String: Any]] ?? []
            if !files.isEmpty, files.map({ text($0["path"]) }) != (readRow["evidence"] as? [[String: Any]] ?? []).map({ text($0["path"]) }) {
                row["evidence"] = files
            }
            // The reader shows a row stored without a date with today's: that is not a change.
            for field in ["date", "startDate"] where row[field] != nil && firestoreDate(storedRow[field]) == nil {
                row[field] = NSNull()
            }
            return row
        }
        func plan(_ rows: [[String: Any]]) -> [RulebookTimesheetSaveRow]? {
            CanonicalBusinessEngine.timesheetEntryRowsForSave(
                stored: zip(rows, stored).map { row, storedRow -> [String: Any] in
                    var row = compared(row)
                    row["idStored"] = !text(storedRow["id"]).isEmpty
                    return row
                },
                loaded: before?.map(compared),
                next: next.map(compared)
            )
        }
        guard let sources = plan(now) else { return nil }
        if RulebookTimesheetSaveRow.isAsGiven(sources, count: next.count) { return given }
        // A file the reader does not show does not make a decision wait: the line manager saw all there is to see.
        var waiting = Set<Int>()
        if sources.contains(where: \.waits) {
            guard let shown = plan(zip(now, read).map { row, readRow -> [String: Any] in
                var row = row
                row["evidence"] = readRow["evidence"]
                return row
            }) else { return nil }
            waiting = Set(shown.filter(\.waits).compactMap(\.next))
        }
        return sources.compactMap { source -> [String: Any]? in
            guard let index = source.next else { return source.stored.map { stored[$0] } }
            guard let at = source.stored else { return given[index] }
            var row = next[index]
            for field in source.storedFields {
                let isInstant = stored[at][field] is Timestamp
                row[field] = isInstant ? stored[at][field] : now[at][field]
            }
            if source.waits, waiting.contains(index), let key = CanonicalBusinessEngine.timesheetDecisionKey(
                decision: text(row["managerDecision"]), revisedAmount: (row["managerRevisedAmount"] as? NSNumber)?.doubleValue
            ) {
                row["managerDecision"] = TimesheetManagerDecision.pending.rawValue
                row["managerRevisedAmount"] = NSNull()
                if ["declined", "pending at 0"].contains(key) { row["managerRevisedAmount"] = Double(0) }
            }
            if !source.storedFiles.isEmpty {
                let files = now[at]["evidence"] as? [[String: Any]] ?? []
                row["evidence"] = (row["evidence"] as? [[String: Any]] ?? []) + source.storedFiles.map { files[$0] }
            }
            return row
        }
    }

    /// A row as JSON with its days in whole milliseconds, as the rulebook reads a stored one: a `Date` made from 123 ms and
    /// written as a `Timestamp` again lands just under it (`TimesheetOwnerChange.sheet`).
    private static func compared(_ row: [String: Any]) -> [String: Any] {
        var out = CanonicalBusinessEngine.peopleDocumentJSON(row)
        for (field, value) in row {
            guard let time = value as? Timestamp else { continue }
            out[field] = (Double(time.seconds) * 1000 + Double(time.nanoseconds) / 1_000_000 + 0.0005).rounded(.down)
        }
        return out
    }

    private static func text(_ value: Any?) -> String {
        (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}

extension TimesheetOwnerChange {
    /// Why a line manager's save that puts no new sign-off on the sheet is not saved, in words to show (`reviewerCopyRefusal` in
    /// `timesheetSavePlan`): it would pay from figures another device changed. `loaded`: the sheet the page was read from, as this
    /// page last saved it (`TimesheetSaveOrder.Save.base`), so a line manager is not refused for their own press before this one;
    /// nil when this phone never loaded it. Nil when it may be saved, and when the script did not answer. (A sign-off is checked
    /// in its own write, `TimesheetNewSignature`.)
    static func reviewRefusal(
        draft: TimesheetDraft,
        server: [String: Any],
        loaded: TimesheetDraft?,
        writerId: String,
        organizationId: String,
        userId: String,
        subjectHasLineManager: Bool,
        weekStart: Date,
        weekEnd: Date
    ) -> String? {
        // Without a signed copy on either sheet there is nothing to pay from: the script is not called.
        guard server["weeklyReportOverride"] is [String: Any] || draft.weeklyReportOverride != nil,
              let startDayKey = CanonicalBusinessEngine.dayKeyInOrganizationZone(weekStart),
              let endDayKey = CanonicalBusinessEngine.dayKeyInOrganizationZone(weekEnd) else { return nil }
        guard let message = CanonicalBusinessEngine.timesheetSignatureAnswer(
            stored: CanonicalBusinessEngine.peopleDocumentJSON(server),
            loaded: loaded.map { sheet($0) },
            next: sheet(draft),
            writerUserId: writerId,
            writerIsReviewer: true,
            organizationId: organizationId,
            userId: userId,
            ownerUserIds: RulebookRosterSnapshot.personIds(forUserId: userId),
            subjectHasLineManager: subjectHasLineManager,
            startDayKey: startDayKey,
            endDayKey: endDayKey,
            nowMs: Date().timeIntervalSince1970 * 1000
        )?.refusal else { return nil }
        let changed = [CanonicalBusinessEngine.timesheetReviewChangedMessage, CanonicalBusinessEngine.timesheetSignChangedMessage]
        return changed.contains(message) ? message : nil
    }
}

// MARK: - One save after the other

/// The stored sheet a page's copy was read from, as it was then or as this phone last saved it: what the page's next save is
/// compared with. It goes with the copy, because a list may read the sheet again while the person is still typing, and the
/// loaded copy on this phone is then not the one on their page. Never stored.
final class TimesheetLoadedSheet: Codable {
    private(set) var sheet: TimesheetDraft?
    private var savedBy = 0

    init(_ sheet: TimesheetDraft) { self.sheet = Self.alone(sheet) }

    init(from decoder: Decoder) throws {}

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encodeNil()
    }

    /// `draft` as just read, with the sheet it was read from.
    static func attached(to draft: TimesheetDraft) -> TimesheetDraft {
        var out = draft
        out.loadedSheet = TimesheetLoadedSheet(draft)
        return out
    }

    fileprivate func save(_ sheet: TimesheetDraft, number: Int) {
        guard number > savedBy else { return }
        savedBy = number
        self.sheet = Self.alone(sheet)
    }

    fileprivate static func alone(_ sheet: TimesheetDraft) -> TimesheetDraft {
        var out = sheet
        out.loadedSheet = nil
        return out
    }
}

/// The saves of each timesheet (`TimesheetDraftStore.key`), one after the other, each compared with what the one before it left
/// (RULEBOOK 1.171.0 §8). Side by side, a person's second press could be taken for another device's change, or the other way
/// round. Offline nothing waits for an answer that cannot come: Firestore has the write and sends them in order. The page shows
/// a press at once; only its sending waits. Until Firestore has it, the stored sheet is not read over it (`sent`, `takesRead`).
final class TimesheetSaveOrder {
    static let shared = TimesheetSaveOrder(signedIn: { Auth.auth().currentUser?.uid })
    /// What a save answers that was dropped because its person signed out; its page is gone by then.
    static let signedOutMessage = "You are not signed in."
    /// What a save answers whose time was up before it could be written, when the one that took its place is not known to have
    /// its change too.
    static let tookTooLongMessage =
        "This took too long to save. Check the timesheet and, if your change is missing, make it again."

    /// How long the next save waits for the answer of a write Firestore already has, and how long a signature and Cancel
    /// changes do (they are checked on the server, which must have the presses before them).
    private static let answerSeconds: Double = 5
    private static let signatureSeconds: Double = 15
    /// How long the ones behind it wait for a save whose turn it is at most, whatever becomes of it. One that still reads the
    /// stored sheet then is not written any more once the next one begins (`Save.isTakenOver`).
    private let turnSeconds: Double

    final class Save {
        fileprivate let draft: TimesheetDraft
        fileprivate let key: String?
        fileprivate let number: Int
        /// The page it was pressed on, and who was signed in.
        private let page: AnyObject?
        private let person: String?
        /// The page saves by itself, nobody pressed anything.
        fileprivate let byItself: Bool
        fileprivate var joins = false
        fileprivate var makingChanges = false
        fileprivate var isDropped = false
        fileprivate let nextMayGo = Gate()
        fileprivate let ended = Gate()
        fileprivate var answer: String?
        fileprivate var isSaved = false
        /// The sheet as this save leaves it, once Firestore has it; nil again when the write was refused.
        fileprivate var left: TimesheetDraft?
        /// The saves of the sheet sent before this one that had no answer when its turn came.
        fileprivate var before: [Save] = []
        /// The one of them it was compared with, and whether what it left can be compared with in turn.
        private var countedOn: Save?
        fileprivate var counts = true
        /// Its write went to Firestore.
        private var isSent = false
        /// The later save that began when this one's time was up.
        private var takenOverBy: Save?

        fileprivate init(_ draft: TimesheetDraft, key: String?, number: Int, page: AnyObject?, person: String?, byItself: Bool) {
            self.draft = draft
            self.key = key
            self.number = number
            self.page = page
            self.person = person
            self.byItself = byItself
        }

        /// Whether this one has all that `earlier` would save: a later press of the same person on the same page and the same
        /// copy of the sheet. Never one that signs, nor over a sign-off put on or taken off between them, nor over the start or
        /// the end of Make changes (what Cancel changes puts back is recorded with each save).
        fileprivate func carries(_ earlier: Save) -> Bool {
            joins && earlier.joins && person == earlier.person && page === earlier.page
                && draft.loadedSheet === earlier.draft.loadedSheet
                && draft.managerSignedAt == earlier.draft.managerSignedAt && makingChanges == earlier.makingChanges
        }

        /// False once its person signed out: it is not sent under whoever signs in next.
        func mayBeSent(by signedIn: String?) -> Bool { !isDropped && (person == nil || person == signedIn) }

        /// One Firestore has and has not answered yet: from this page, or the last when the page was opened from the copy on
        /// this phone, which has them all.
        private var unanswered: Save? {
            before.last { $0.left != nil && (draft.loadedSheet == nil || $0.draft.loadedSheet === draft.loadedSheet) }
        }

        /// The sheet this save is compared with; nil when only the loaded copy on this phone is known. Asked when it is
        /// compared: a write before it may have been refused while this one read the stored sheet.
        var base: TimesheetDraft? { unanswered?.left ?? draft.loadedSheet?.sheet }

        /// The write goes to Firestore now. What a signature leaves (`signs`) counts only once the server has taken it.
        func isSending(_ sheet: TimesheetDraft, signs: Bool = false) {
            isSent = true
            guard !signs else { return }
            countedOn = unanswered
            left = TimesheetLoadedSheet.alone(sheet)
            guard SmartCacheService.lastKnownOnline else { return nextMayGo.open() }
            nextMayGo.open(after: TimesheetSaveOrder.answerSeconds)
        }

        /// The write was taken. False when one it counted on was refused after all: what is stored now is no copy this phone
        /// has, so the next save is not compared with this one's.
        func isSaved(as sheet: TimesheetDraft) -> Bool {
            isSaved = true
            counts = countedOn?.counts ?? true
            left = counts ? TimesheetLoadedSheet.alone(sheet) : nil
            return counts
        }

        /// This one begins: those before it that are not sent by now never are. Written after this one, theirs is the older sheet
        /// and would undo it; written while this one reads the stored sheet, theirs would look like another device's change.
        fileprivate func takesOver() {
            for one in before where !one.isSent && (one.takenOverBy == nil || carries(one)) { one.takenOverBy = self }
        }

        /// Whether a later save of the sheet took this one's place: it must not be written (`run` then answers for it). Asked once
        /// it has read the stored sheet, with no `await` from there to the write.
        var isTakenOver: Bool { takenOverBy != nil }

        /// What a save that was taken over answers, also when its read failed in the end: what the later one does when that one
        /// has its change too, else that it took too long.
        fileprivate func answerOfTheLaterOne() async -> String? {
            guard let later = takenOverBy, later.carries(self) else { return TimesheetSaveOrder.tookTooLongMessage }
            await later.ended.wait()
            return later.answer
        }

        /// Why the one it counted on was refused, however late.
        fileprivate var refusedBefore: String? { isSaved && !counts ? countedOn?.answer : nil }

        fileprivate func end() {
            if !isSaved {
                counts = false
                left = nil
            }
            before = []
            countedOn = nil
            takenOverBy = nil
            nextMayGo.open()
            ended.open()
        }
    }

    /// Opens once; whoever waits goes on.
    fileprivate final class Gate {
        private(set) var isOpen = false
        private var waiting: [CheckedContinuation<Void, Never>] = []

        func open() {
            isOpen = true
            let all = waiting
            waiting = []
            for one in all { one.resume() }
        }

        func open(after seconds: Double) {
            Task {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                self.open()
            }
        }

        func wait() async {
            guard !isOpen else { return }
            await withCheckedContinuation { waiting.append($0) }
        }
    }

    /// When a read of the stored sheet began (`takesRead`).
    struct Moment {
        fileprivate let count: Int
        fileprivate let busy: Set<String>
    }

    private var saves: [String: [Save]] = [:]
    /// The number of each sheet's last save.
    private var newest: [String: Int] = [:]
    private var count = 0
    private let signedIn: () -> String?
    let backgroundTime = TimesheetSaveBackgroundTime()

    /// `signedIn`: who is signed in now.
    init(turnSeconds: Double = 30, signedIn: @escaping () -> String? = { nil }) {
        self.turnSeconds = turnSeconds
        self.signedIn = signedIn
    }

    /// The save of `draft`, from the moment the person presses. `page`: what is that page's alone. `byItself`: the page saves,
    /// nobody pressed anything.
    func begin(_ draft: TimesheetDraft, for key: String?, page: AnyObject? = nil, byItself: Bool = false) -> Save {
        count += 1
        let save = Save(draft, key: key, number: count, page: page, person: signedIn(), byItself: byItself)
        if let key {
            saves[key, default: []].append(save)
            newest[key] = count
            backgroundTime.begin()
        }
        return save
    }

    /// Whether `save` may still be sent (`Save.mayBeSent`); asked again once it has read the stored sheet.
    func maySend(_ save: Save) -> Bool { save.mayBeSent(by: signedIn()) }

    /// Runs `save` when the ones of this sheet pressed before it are done. `joins`: when a later one that has its change too
    /// waits already (`Save.carries`), this one is not sent: the later one's answer is this one's. `turn`: the save as it began
    /// (`begin`).
    func run(
        _ draft: TimesheetDraft, for key: String?, joins: Bool, signs: Bool, makingChanges: Bool = false, turn: Save? = nil,
        _ save: (Save) async -> String?
    ) async -> String? {
        let mine = turn ?? begin(draft, for: key)
        guard let key = mine.key else { return await save(mine) }
        mine.joins = joins && !signs
        mine.makingChanges = makingChanges
        await sent(for: key, before: mine.number)
        if !maySend(mine) {
            mine.answer = Self.signedOutMessage
        } else if let later = saves[key]?.first(where: { $0.number > mine.number }), later.carries(mine) {
            mine.nextMayGo.open()
            await later.ended.wait()
            mine.answer = later.answer
        } else {
            backgroundTime.begin()
            mine.nextMayGo.open(after: turnSeconds)
            mine.before = saves[key]?.filter { $0.number < mine.number } ?? []
            if signs { try? await Self.ended(mine.before) }
            if maySend(mine) {
                mine.takesOver()
                mine.answer = await save(mine)
                if mine.isTakenOver {
                    mine.answer = await mine.answerOfTheLaterOne()
                } else if mine.answer == nil {
                    // What it counted on was refused after all: the page shows a decision that is not stored, so that is said.
                    mine.answer = mine.refusedBefore
                }
            } else {
                mine.answer = Self.signedOutMessage
            }
        }
        saves[key]?.removeAll { $0 === mine }
        if saves[key]?.isEmpty == true { saves[key] = nil }
        if mine.isSaved, let left = mine.left { mine.draft.loadedSheet?.save(left, number: mine.number) }
        mine.end()
        if saves.isEmpty { backgroundTime.end() }
        return mine.answer
    }

    /// Sign-out (`TimesheetDraftStore.clearAll`): the next person on this phone neither waits for what this one left on its way
    /// nor is compared with it, and what still waits is not sent. Another company's sheets have other keys.
    func clear() {
        for save in saves.values.joined() { save.isDropped = true }
        saves = [:]
        backgroundTime.end()
    }

    /// Before another company is opened: a save is worked out with the people and the time zone of the open one, so those on
    /// their way end in the company they were pressed in. Throws when one was not saved or has no answer in `signatureSeconds`:
    /// that company then stays open and the reason is shown.
    func endInThisCompany() async throws {
        let all = saves.values.flatMap { $0 }
        try await Self.ended(all)
        if let message = all.first(where: { !$0.byItself && $0.answer != nil })?.answer {
            throw TimesheetSignatureRefused(message: message)
        }
    }

    // MARK: Reading the sheet while saves wait

    /// Whether a save of the sheet waits, or runs and is not with Firestore yet: what is stored is older than the page.
    func isBusy(for key: String?) -> Bool {
        guard let key, let all = saves[key] else { return false }
        return all.contains { !$0.nextMayGo.isOpen }
    }

    /// Waits until Firestore has every save of the sheet, or has refused it; `before`: only the ones before that number. It
    /// always ends: a save lets the others go on within `turnSeconds` of its turn. True when it had to wait.
    @discardableResult
    func sent(for key: String?, before number: Int = .max) async -> Bool {
        var waited = false
        while let key, let next = saves[key]?.first(where: { $0.number < number && !$0.nextMayGo.isOpen }) {
            waited = true
            await next.nextMayGo.wait()
        }
        return waited
    }

    /// Waits for the answers of the sheet's saves; throws when they do not come in `signatureSeconds`. For what is decided on
    /// the server (Cancel changes, a revision sent or cancelled): a press before it must be there, not come after it.
    func answered(for key: String?) async throws {
        guard let key, let all = saves[key] else { return }
        try await Self.ended(all)
    }

    /// Waits until each of `all` has its answer (one refused at once can end before an earlier one that is still on its way);
    /// throws when they do not come in `signatureSeconds`.
    private static func ended(_ all: [Save]) async throws {
        guard !all.isEmpty else { return }
        try await BoundedWait.run(seconds: signatureSeconds) { () async -> Void in
            for one in all { await one.ended.wait() }
        }
    }

    /// A read of the stored sheets begins now.
    var now: Moment { Moment(count: count, busy: Set(saves.keys.filter { isBusy(for: $0) })) }

    /// Whether what a read that began at `moment` answered may be shown and kept on this phone: no press was on its way then,
    /// nor made since.
    func takesRead(for key: String?, begunAt moment: Moment) -> Bool {
        guard let key else { return true }
        return !isBusy(for: key) && !moment.busy.contains(key) && (newest[key] ?? 0) <= moment.count
    }
}

/// Time from iOS for the saves on their way when the person leaves the app (as `SiteAuditBackgroundUpload`; about half a
/// minute): from the first press until the last save is over, or until iOS ends it.
final class TimesheetSaveBackgroundTime {
    private var id: UIBackgroundTaskIdentifier = .invalid

    var isHeld: Bool { id != .invalid }

    func begin() {
        guard !isHeld else { return }
        id = UIApplication.shared.beginBackgroundTask(withName: "TimesheetSave") {
            // iOS calls the expiration handler on the main thread.
            MainActor.assumeIsolated { self.end() }
        }
    }

    func end() {
        guard isHeld else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}

/// A page's refresh while saves of its sheet are on their way: once, when Firestore has the last of them or refused it, however
/// many ask for it meanwhile.
final class TimesheetHeldRefresh {
    private var waiting: Task<Void, Never>?

    func run(for key: String?, in order: TimesheetSaveOrder, _ refresh: @escaping @MainActor () async -> Void) async {
        if let waiting { return await waiting.value }
        let held = Task {
            await order.sent(for: key)
            self.waiting = nil
            await refresh()
        }
        waiting = held
        await held.value
    }
}
