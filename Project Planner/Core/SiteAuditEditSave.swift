import FirebaseFirestore
import Foundation

/// RULEBOOK 1.190.0 §29 (P836): a change to a saved site audit writes only what this person changed since the form opened
/// (`siteAuditEditFields` with `itemsOpened` and `itemsNow`), over the audit as it is stored now, so a colleague's change and
/// photos stay. An audit deleted elsewhere is refused, never made again.
nonisolated enum SiteAuditEditSave {
    nonisolated struct Answer {
        /// The fields to write, for `siteAuditWriteFields`. Empty: nothing was changed.
        let fields: [String: Any]
        /// The items this person changed that somebody else took off meanwhile: their change to them is not saved.
        let droppedItemIds: [String]
        /// Why nothing may be written: the audit would be left without a photo.
        let error: String?
    }

    /// What `siteAuditEditFields` takes, `stored` aside. `user` nil: nobody here can be asked (another company is open).
    @MainActor
    static func input(opened: SiteAudit, next: SiteAudit, user: [String: Any]?) -> RulebookJSONBox {
        func edit(_ audit: SiteAudit) -> [String: Any] {
            [
                "type": audit.storedTypeText,
                "customTitle": audit.customTitle,
                "dateKey": OrganizationRulebookContext.dayKey(audit.date),
                "visibleToOperatives": audit.visibleToOperatives,
                "items": [Any](),
            ]
        }
        func items(_ audit: SiteAudit) -> [[String: Any]] {
            audit.items.map { FirebaseBackend.siteAuditItemRow($0) }
        }
        return RulebookJSONBox(object: [
            "auditId": WorkDocumentKeys.storedId(for: next.id),
            "opened": edit(opened),
            "next": edit(next),
            "user": RulebookJSON.orNull(user),
            "itemsOpened": items(opened),
            "itemsNow": items(next),
        ])
    }

    /// Nil when the script did not answer. `date`: the audit's day as this phone stores it, written only when it was changed.
    static func answer(_ input: RulebookJSONBox, stored: [String: Any], date: Date) -> Answer? {
        var asked = input.object
        asked["stored"] = stored
        guard let answer = CanonicalBusinessEngine.callJSON("siteAuditEditFields", arguments: [CanonicalBusinessEngine.peopleDocumentJSON(asked)]) as? [String: Any],
              let changed = answer["fields"] as? [String: Any] else { return nil }
        var fields = changed.mapValues { ScriptFirestoreValue.native($0) }
        if answer["dateKey"] is String { fields["date"] = Timestamp(date: date) }
        // Who may hide an audit was asked when the change was made (`siteAuditVisibilityToSave`).
        if asked["user"] is NSNull, let was = (asked["opened"] as? [String: Any])?["visibleToOperatives"] as? Bool,
           let now = (asked["next"] as? [String: Any])?["visibleToOperatives"] as? Bool, was != now {
            fields["visibleToOperatives"] = now
        }
        return Answer(fields: fields, droppedItemIds: answer["droppedItemIds"] as? [String] ?? [], error: answer["error"] as? String)
    }

    /// `siteAuditDroppedItemsText`: what is said after the save when a colleague took off items this person changed.
    static func droppedItemsText(_ ids: [String]) -> String? {
        CanonicalBusinessEngine.callJSON("siteAuditDroppedItemsText", arguments: [ids]) as? String
    }

    /// Why a change can never be saved, else nil: the audit was deleted elsewhere, or would be left without a photo. Another
    /// try gets the same answer.
    static func finalRefusal(_ error: Error) -> String? {
        if error is RecordDeletedElsewhereError { return RecordDeletedElsewhereError.message }
        return (error as? RecordEditRefusedError)?.message
    }

    /// Reads the audit and writes the change in one transaction. The ids of the items dropped (`Answer.droppedItemIds`).
    static func write(db: Firestore, ref: DocumentReference, input: RulebookJSONBox, date: Date, userId: String?) async throws -> [String] {
        let dropped = try await db.runTransaction { transaction, errorPointer -> Any? in
            do {
                let snapshot = try transaction.getDocument(ref)
                guard let stored = snapshot.data() else {
                    throw RecordDeletedElsewhereError(collection: "siteAudits", documentId: ref.documentID)
                }
                guard let answer = SiteAuditEditSave.answer(input, stored: stored, date: date) else {
                    throw CanonicalWriteUnavailableError(function: "siteAuditEditFields")
                }
                if let error = answer.error { throw RecordEditRefusedError(message: error) }
                guard !answer.fields.isEmpty else { return answer.droppedItemIds }
                guard let write = CanonicalBusinessEngine.peopleDocumentWrite("siteAuditWriteFields", before: stored, next: answer.fields) else {
                    throw CanonicalWriteUnavailableError(function: "siteAuditWriteFields")
                }
                let changes = write.firestoreFields(from: answer.fields)
                if !changes.isEmpty { transaction.updateData(WriteMetadata.stamped(changes, userId: userId), forDocument: ref) }
                return answer.droppedItemIds
            } catch {
                errorPointer?.pointee = error as NSError
                return nil
            }
        }
        return dropped as? [String] ?? []
    }
}
