import Foundation

/// Which stored timesheet document a screen opens and saves, and whether a save may write its `userId`
/// (web `timesheetSaveTarget` / `keepStoredUserId`).
///
/// RULEBOOK 1.66.0 §8: User Timesheets → Awaiting sign-off and Signed off list a person's sheets under every id they go
/// by (a former invite id, a second users document on their email). The review screen must open, listen to and save the
/// document the row lists — `timesheet_{sheetUserId}_{start}` — never `timesheet_{personId}_{start}`, which would be a
/// different (often blank) sheet, and a signature there a second copy.
///
/// RULEBOOK §16 (`timesheetSubjectFiled`, 1.54.1): an update never changes a stored `userId`; it may only add a missing
/// one that the document id names. A save that wrote a different spelling would be refused whole.
nonisolated enum TimesheetSheetTarget {
    /// The id the sheet is filed under: the listed row's stored id when it has one, else the person's own id.
    static func userId(sheetUserId: String?, personId: String) -> String {
        guard let sheetUserId, !sheetUserId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return personId }
        return sheetUserId
    }

    // MARK: A sheet stored under an older document id (fault 83, owner 24 Dec)

    /// One stored sheet of a person whose document id is not today's `timesheet_{uid}_{start}`.
    struct OlderSheet: Equatable, Sendable {
        let documentId: String
        let startDayKey: String
        let hasActivity: Bool
    }

    /// The day a stored sheet's pay run starts, on the organisation's calendar: its `weekStartKey`, else its `weekStart`.
    @MainActor static func startDayKey(of data: [String: Any]) -> String? {
        let key = (data["weekStartKey"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !key.isEmpty, CanonicalBusinessEngine.date(fromDayKey: key) != nil { return key }
        return firestoreDate(data["weekStart"]).flatMap { CanonicalBusinessEngine.dayKeyInOrganizationZone($0) }
    }

    /// The sheets among one person's stored documents (`userId ==`) that `timesheetDocumentId` would not name. A revision
    /// belongs to the sheet it corrects and is read with it.
    @MainActor static func olderSheets(in documents: [(documentId: String, data: [String: Any])], userId: String) -> [OlderSheet] {
        documents.compactMap { row -> OlderSheet? in
            guard let version = CanonicalBusinessEngine.parseTimesheetRevisionDocId(row.documentId), version.revision == 0,
                  let start = startDayKey(of: row.data),
                  row.documentId != CanonicalBusinessEngine.timesheetDocumentId(userId: userId, startDayKey: start) else { return nil }
            let stored = FirebaseBackend.firestoreJSON(row.data)
            let active = CanonicalBusinessEngine.callJSON("timesheetSheetHasActivity", arguments: [stored]) as? Bool
            return OlderSheet(documentId: row.documentId, startDayKey: start, hasActivity: active ?? false)
        }
    }

    /// The document the pay run starting on `startDayKey` is stored in, among the person's older sheets
    /// (`pickTimesheetRowForPeriod`, as web `loadTimesheetDraft`). On this phone a pay run is known by the day it starts, as
    /// today's document id is. Nil when there is none.
    @MainActor static func olderDocumentId(in sheets: [OlderSheet], startDayKey: String) -> String? {
        let sameStart = sheets.filter { $0.startDayKey == startDayKey }
        guard !sameStart.isEmpty else { return nil }
        let index = CanonicalBusinessEngine.pickTimesheetRowForPeriod(
            rows: sameStart.map { .init(startDayKey: $0.startDayKey, endDayKey: nil, hasActivity: $0.hasActivity) },
            period: .init(startDayKey: startDayKey, endDayKey: startDayKey)
        ) ?? -1
        return sameStart.indices.contains(index) ? sameStart[index].documentId : nil
    }

    /// The document a save goes to when the sheet it read (`stored`) is an older one of this person and pay run: that same
    /// document, never a second one under today's id. Nil when `stored` is not one.
    @MainActor static func olderCopyId(stored: [String: Any]?, userId: String, startDayKey: String) -> String? {
        guard let stored, let documentId = stored["__documentId"] as? String,
              CanonicalBusinessEngine.parseTimesheetRevisionDocId(documentId) != nil,
              let owner = (stored["userId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              owner.lowercased() == userId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              self.startDayKey(of: stored) == startDayKey else { return nil }
        return documentId
    }

    /// The `userId` a save writes, or nil to write none. A new document gets it; an existing one only when it has no
    /// `userId` key at all (the document id was built from `userId`, so it names it). A stored `userId` — any value,
    /// any letter case — is never rewritten. An existing document whose stored copy is not known gets none.
    static func userIdWrite(stored: [String: Any]?, exists: Bool, userId: String) -> String? {
        guard exists else { return userId }
        guard let stored else { return nil }
        return stored.keys.contains("userId") ? nil : userId
    }
}
