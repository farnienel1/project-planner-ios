import Foundation

// RULEBOOK §1 (1.8.0, 1.9.0): a job's Health & Safety lists are saved with `healthSafetyDocumentWriteFields` and
// `healthSafetySignatureRemovalWrites`. The first keeps only the rows it is given, so the rows here are the job's document
// as it is stored at that moment (`FirebaseBackend.saveHealthSafetyChange` reads it in the same transaction), never the
// phone's copy: a talk, person, document or signature another device added since is kept.

/// One press that changes a job's Health & Safety lists.
nonisolated enum HealthSafetyListChange: Sendable {
    /// New rows for each list ("talks", "issues", "signatures", "ramsDocuments", "otherDocuments"), put before the
    /// stored ones.
    case add(RulebookJSONBox)
    /// A talk or RAMS sent for signature, with every signature for it.
    case removeIssue(issueId: String)
    /// One person from it, with their signature for it.
    case removeRecipient(issueId: String, userId: String)
    /// Each issue's status from the signatures stored now.
    case issueStatuses

    /// `.add` with Firestore maps.
    static func adding(_ rows: [String: [[String: Any]]]) -> HealthSafetyListChange {
        .add(RulebookJSONBox(object: rows))
    }

    /// Whether the answer depends on what an older copy of the job's document holds: an issue, or somebody's signature.
    var readsOlderCopies: Bool {
        switch self {
        case .add, .removeIssue: return false
        case .removeRecipient, .issueStatuses: return true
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
        case .add(let added):
            for (field, value) in added.object {
                let storedRows = rows(stored, field)
                let storedKeys = Set(storedRows.map { healthSafetyIdKey($0["id"]) })
                // A row already stored stays as stored: the transaction may run again after its first save went through.
                let new = (value as? [[String: Any]] ?? []).filter { !storedKeys.contains(healthSafetyIdKey($0["id"])) }
                if !new.isEmpty { next[field] = new + storedRows }
            }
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
        if !removals.isEmpty, stored != nil {
            guard let removal = healthSafetySignatureRemovalWrites(stored: stored, removals: removals) else { return nil }
            if let removal {
                removeFieldPaths = removal.removeFieldPaths
                if let kept = removal.signatures { set["signatures"] = ScriptFirestoreValue.native(kept) }
            }
        }
        return HealthSafetyListWrite(set: set, deleteKeys: write.remove, removeFieldPaths: removeFieldPaths)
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
