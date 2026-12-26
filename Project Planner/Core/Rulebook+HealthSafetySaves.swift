import Foundation

// RULEBOOK §1 (1.8.0, 1.9.0): a job's Health & Safety lists are saved with `healthSafetyDocumentWriteFields` and
// `healthSafetySignatureRemovalWrites`. The first keeps only the rows it is given, so the rows here are the job's document
// as it is stored at that moment (`FirebaseBackend.saveHealthSafetyChange` reads it in the same transaction), never the
// phone's copy: a talk, person, document or signature another device added since is kept.
// §1 (1.184.0, P709): what an upload stores is `newRamsDocument`, `newOtherHealthSafetyDocument` or
// `newCompanyToolboxTalk`. An upload saves the document only: nobody is asked to sign (§39, P710).

/// RULEBOOK §1 (1.198.0): a save refused because the job's Health & Safety document would be over Firestore's 1 MiB.
nonisolated enum HealthSafetyPageFull {
    /// `HEALTH_SAFETY_PAGE_FULL_MESSAGE` when `error` is that refusal (invalid argument, and its message names the bytes),
    /// else nil. Shown alone: nothing was saved, and trying again gives the same answer.
    static func text(for error: Error) -> String? {
        let error = error as NSError
        guard error.domain == "FIRFirestoreErrorDomain", error.code == 3,
              error.localizedDescription.range(of: "\\bbytes\\b", options: .regularExpression) != nil else { return nil }
        return CanonicalBusinessEngine.constant("HEALTH_SAFETY_PAGE_FULL_MESSAGE", as: String.self)
            ?? "This job's Health & Safety page is full. Nothing was saved. Please contact support."
    }
}

/// One new upload on a job's Health & Safety page. Its `id` is made once a press, so a save tried again stores it once.
nonisolated struct HealthSafetyUpload: Sendable {
    nonisolated enum Kind: Sendable {
        case rams, otherDocument, talk

        /// The rulebook function that builds the row.
        var function: String {
            switch self {
            case .rams: return "newRamsDocument"
            case .otherDocument: return "newOtherHealthSafetyDocument"
            case .talk: return "newCompanyToolboxTalk"
            }
        }

        /// The list of the job's document it goes in.
        var field: String {
            switch self {
            case .rams: return "ramsDocuments"
            case .otherDocument: return "otherDocuments"
            case .talk: return "talks"
            }
        }
    }

    let kind: Kind
    /// What the function is given, without the stored rows (`healthSafetyUploadRow` adds them).
    let input: RulebookJSONBox

    static func rams(
        id: String,
        title: String,
        trade: String,
        reviewDate: Date?,
        attachedDocTitles: [String],
        fileURL: String?,
        fileName: String?,
        now: Date
    ) -> HealthSafetyUpload {
        HealthSafetyUpload(kind: .rams, input: RulebookJSONBox(object: [
            "id": id,
            "title": title,
            "nowMs": CanonicalBusinessEngine.epochMilliseconds(now),
            "fileURL": RulebookJSON.orNull(fileURL),
            "fileName": RulebookJSON.orNull(fileName),
            "trade": trade,
            "reviewDateMs": RulebookJSON.orNull(reviewDate.map { CanonicalBusinessEngine.epochMilliseconds($0) }),
            "attachedDocTitles": attachedDocTitles,
        ]))
    }

    /// `siteWide`: for the whole site, not for one trade.
    static func otherDocument(
        id: String,
        title: String,
        trade: String?,
        siteWide: Bool,
        issuableToClient: Bool,
        fileURL: String?,
        fileName: String?,
        now: Date
    ) -> HealthSafetyUpload {
        HealthSafetyUpload(kind: .otherDocument, input: RulebookJSONBox(object: [
            "id": id,
            "title": title,
            "nowMs": CanonicalBusinessEngine.epochMilliseconds(now),
            "fileURL": RulebookJSON.orNull(fileURL),
            "fileName": RulebookJSON.orNull(fileName),
            "trade": RulebookJSON.orNull(trade),
            "siteWide": siteWide,
            "issuableToClient": issuableToClient,
        ]))
    }

    static func talk(
        id: String,
        title: String,
        category: String,
        general: Bool,
        trades: [String],
        purpose: String,
        keyPoints: [String],
        ownerOrganizationId: String?,
        fileURL: String?,
        now: Date
    ) -> HealthSafetyUpload {
        HealthSafetyUpload(kind: .talk, input: RulebookJSONBox(object: [
            "id": id,
            "title": title,
            "nowMs": CanonicalBusinessEngine.epochMilliseconds(now),
            "fileURL": RulebookJSON.orNull(fileURL),
            "category": category,
            "general": general,
            "trades": trades,
            "purpose": purpose,
            "keyPoints": keyPoints,
            "ownerOrganizationId": RulebookJSON.orNull(ownerOrganizationId),
        ]))
    }
}

/// One press that changes a job's Health & Safety lists.
nonisolated enum HealthSafetyListChange: Sendable {
    /// A new document or talk, put before the stored ones.
    case upload(HealthSafetyUpload)
    /// A talk or RAMS sent for signature, with every signature for it.
    case removeIssue(issueId: String)
    /// One person from it, with their signature for it.
    case removeRecipient(issueId: String, userId: String)
    /// Each issue's status from the signatures stored now.
    case issueStatuses

    /// Whether the answer depends on what an older copy of the job's document holds: an issue, somebody's signature, or
    /// the versions of a RAMS.
    var readsOlderCopies: Bool {
        switch self {
        case .removeIssue: return false
        case .upload, .removeRecipient, .issueStatuses: return true
        }
    }
}

/// What one `HealthSafetyListChange` writes.
nonisolated struct HealthSafetyListWrite {
    /// The fields to write, every time as a Firestore time.
    let set: [String: Any]
    let deleteKeys: [String]
    /// `['signatureRecords', key]` entries to delete, each by its field path.
    let removeFieldPaths: [[String]]
    /// The pictures of the removed signatures that are documents of their own, under `organizations/{orgId}/`.
    let deletePaths: [String]

    var isEmpty: Bool { self.set.isEmpty && deleteKeys.isEmpty && removeFieldPaths.isEmpty }
}

extension CanonicalBusinessEngine {
    /// What `change` writes to the job's document as it is stored now (nil: there is none yet). `olderCopies`: the job's
    /// document under an older id, as the reader merges it. Nil when the script did not answer: write nothing.
    nonisolated static func healthSafetyListWrite(
        _ change: HealthSafetyListChange,
        stored: [String: Any]?,
        olderCopies: [[String: Any]] = []
    ) -> HealthSafetyListWrite? {
        func rows(_ document: [String: Any]?, _ field: String) -> [[String: Any]] {
            (document?[field] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
        }
        func everyCopy() -> [String: Any] {
            guard !olderCopies.isEmpty else { return stored ?? [:] }
            var copies = olderCopies
            if let stored { copies.insert(stored, at: 0) }
            return FirebaseBackend.mergedHealthSafetyDocuments(copies)
        }
        var next: [String: [[String: Any]]] = [:]
        var removedIds: [String: [String]] = [:]
        var removals: [(issueId: String, userId: String?)] = []

        switch change {
        case .upload(let upload):
            let field = upload.kind.field
            guard let answer = healthSafetyUploadRow(upload, stored: rows(everyCopy(), field)) else { return nil }
            // No row: it is stored already. The transaction may run again after its first save went through.
            if let row = answer { next[field] = [row] + rows(stored, field) }
        case .removeIssue(let issueId):
            let storedRows = rows(stored, "issues")
            let kept = storedRows.filter { healthSafetyIdKey($0["id"]) != healthSafetyIdKey(issueId) }
            if kept.count < storedRows.count {
                next["issues"] = kept
                removedIds["issues"] = [issueId]
            }
            removals = [(issueId: issueId, userId: nil)]
        case .removeRecipient(let issueId, let userId):
            removals = [(issueId: issueId, userId: userId)]
            var document = everyCopy()
            guard let removal = healthSafetySignatureRemovalWrites(stored: document, removals: removals) else { return nil }
            if let removal {
                if let kept = removal.signatures { document["signatures"] = kept }
                var records = document["signatureRecords"] as? [String: Any] ?? [:]
                for path in removal.removeFieldPaths { records.removeValue(forKey: path[1]) }
                document["signatureRecords"] = records
            }
            let issues = rows(document, "issues").map { row -> [String: Any] in
                guard healthSafetyIdKey(row["id"]) == healthSafetyIdKey(issueId) else { return row }
                var changed = row
                changed["recipientUserIds"] = (row["recipientUserIds"] as? [Any] ?? [])
                    .filter { healthSafetyIdKey($0) != healthSafetyIdKey(userId) }
                return changed
            }
            guard let withStatus = healthSafetyIssuesWithStatus(issues, signaturesIn: document) else { return nil }
            if !withStatus.isEmpty { next["issues"] = withStatus }
        case .issueStatuses:
            let document = everyCopy()
            guard let withStatus = healthSafetyIssuesWithStatus(rows(document, "issues"), signaturesIn: document) else { return nil }
            if !withStatus.isEmpty { next["issues"] = withStatus }
        }

        guard let write = healthSafetyDocumentWriteFields(stored: stored, next: next, removedIds: removedIds) else { return nil }
        var set = write.set.mapValues { ScriptFirestoreValue.native($0) }
        var removeFieldPaths: [[String]] = []
        var deletePaths: [String] = []
        if !removals.isEmpty, stored != nil {
            guard let removal = healthSafetySignatureRemovalWrites(stored: stored, removals: removals) else { return nil }
            if let removal {
                removeFieldPaths = removal.removeFieldPaths
                deletePaths = removal.deletePaths
                if let kept = removal.signatures { set["signatures"] = ScriptFirestoreValue.native(kept) }
            }
        }
        return HealthSafetyListWrite(set: set, deleteKeys: write.remove, removeFieldPaths: removeFieldPaths, deletePaths: deletePaths)
    }

    /// The row `upload` stores, its times as Firestore times. `stored`: the job's rows in that list, both copies read as
    /// one: a RAMS counts its version up from the highest one with the same title. `.some(nil)`: a row with that id is
    /// there already. Nil when the script did not answer: write nothing.
    nonisolated static func healthSafetyUploadRow(_ upload: HealthSafetyUpload, stored: [[String: Any]]) -> [String: Any]?? {
        var input = upload.input.object
        input["stored"] = stored.map { row in
            peopleDocumentJSON(row.filter { ["id", "title", "version"].contains($0.key) })
        }
        guard let value = callJSON(upload.kind.function, arguments: [input]) else { return nil }
        if value is NSNull { return .some(nil) }
        guard let answer = value as? [String: Any], var row = answer["row"] as? [String: Any] else { return nil }
        for field in answer["timestampFields"] as? [String] ?? [] {
            guard let instant = ScriptFirestoreValue.timestamp(ms: row[field]) else { return nil }
            row[field] = instant
        }
        return .some(.some(row))
    }

    /// `ramsDocumentStatus`: a stored RAMS status as shown. "live" and "Active" are the same one. Nil when the script did
    /// not answer.
    nonisolated static func ramsDocumentStatus(_ status: String) -> (text: String, active: Bool)? {
        guard let answer = callJSON("ramsDocumentStatus", arguments: [status]) as? [String: Any],
              let text = answer["text"] as? String,
              let active = answer["active"] as? Bool else { return nil }
        return (text: text, active: active)
    }

    /// `issues` with the status the signatures in `document` give each (`healthSafetyIssueStatus`), both read as the
    /// screens read them (`parseHealthSafetyDocument`). Nil when the script did not answer.
    nonisolated private static func healthSafetyIssuesWithStatus(
        _ issues: [[String: Any]],
        signaturesIn document: [String: Any]
    ) -> [[String: Any]]? {
        guard !issues.isEmpty else { return [] }
        var reading: [String: Any] = ["issues": issues]
        reading["signatures"] = document["signatures"]
        reading["signatureRecords"] = document["signatureRecords"]
        guard let parsed = parseHealthSafetyDocument(reading, projectId: "") else { return nil }
        let signatures = parsed.rows("signatures").map {
            (issueId: $0.text("issueId"), userId: $0.text("userId"), status: $0.text("status"))
        }
        var statuses: [String: String] = [:]
        for issue in parsed.rows("issues") {
            guard let status = healthSafetyIssueStatus(
                issueId: issue.id,
                status: issue.text("status"),
                recipientUserIds: issue.strings("recipientUserIds"),
                signatures: signatures
            ) else { return nil }
            statuses[healthSafetyIdKey(issue.id)] = status
        }
        return issues.map { row -> [String: Any] in
            guard let status = statuses[healthSafetyIdKey(row["id"])] else { return row }
            var changed = row
            changed["status"] = status
            return changed
        }
    }

    /// A stored id compared without case (`normalizeDocumentId`: trimmed, lower case).
    nonisolated private static func healthSafetyIdKey(_ id: Any?) -> String {
        ((id as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

extension HSRamsDocument {
    private static let statusMemo = RulebookAnswerMemo<String, (text: String, active: Bool)>(limit: 32)

    /// The status on screen (`ramsDocumentStatus`), kept so a redraw does not ask again. As stored when the script does
    /// not answer.
    var shownStatus: (text: String, active: Bool) {
        Self.statusMemo.value(for: status) { CanonicalBusinessEngine.ramsDocumentStatus(status) }
            ?? (text: status.capitalized, active: true)
    }
}
