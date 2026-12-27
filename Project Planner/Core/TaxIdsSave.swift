import FirebaseFirestore
import Foundation

/// RULEBOOK 1.190.0 §12: a save of the UTR and VAT number sends only the number that was typed; the other one stays as it is
/// stored at that moment, so two people who each change one keep both.
nonisolated enum TaxIdsSave {
    /// `sensitiveProfileChangeFields`: the whole `users/{uid}/private/taxIds` document. A number that is nil was not touched and
    /// stays as stored, "" takes it off. `ok` false: a number is too long. Nil when the script did not answer.
    static func fields(
        privateDoc: [String: Any]?,
        legacyUser: [String: Any]?,
        utrNumber: String?,
        vatNumber: String?,
        updatedByUserId: String
    ) -> (ok: Bool, fields: [String: String])? {
        func numbers(_ document: [String: Any]?) -> Any {
            guard let document else { return NSNull() }
            return document.filter { ["utrNumber", "vatNumber"].contains($0.key) && $0.value is String }
        }
        let input: [String: Any] = [
            "privateDoc": numbers(privateDoc),
            "legacyUser": numbers(legacyUser),
            "changed": ["utrNumber": RulebookJSON.orNull(utrNumber), "vatNumber": RulebookJSON.orNull(vatNumber)],
            "updatedByUserId": updatedByUserId,
        ]
        guard let answer = CanonicalBusinessEngine.callJSON("sensitiveProfileChangeFields", arguments: [input]) as? [String: Any] else { return nil }
        return ((answer["ok"] as? NSNumber)?.boolValue ?? false, answer["fields"] as? [String: String] ?? [:])
    }

    /// Reads the stored numbers and writes the document in one transaction. The numbers as they then stand.
    static func write(
        db: Firestore,
        ref: DocumentReference,
        userRef: DocumentReference,
        utrNumber: String?,
        vatNumber: String?,
        updatedByUserId: String
    ) async throws -> [String: String] {
        let saved = try await db.runTransaction { transaction, errorPointer -> Any? in
            do {
                let stored = try transaction.getDocument(ref)
                // The numbers an older version kept on the users document count only while there is no private document.
                let legacy = stored.exists ? nil : try transaction.getDocument(userRef).data()
                guard let write = TaxIdsSave.fields(
                    privateDoc: stored.exists ? (stored.data() ?? [:]) : nil, legacyUser: legacy,
                    utrNumber: utrNumber, vatNumber: vatNumber, updatedByUserId: updatedByUserId
                ), write.ok else {
                    throw NSError(domain: "TaxIdsSave", code: 400, userInfo: [NSLocalizedDescriptionKey: "Could not save UTR and VAT number. Try again."])
                }
                var document: [String: Any] = write.fields
                document["updatedAt"] = FieldValue.serverTimestamp()
                transaction.setData(document, forDocument: ref)
                return write.fields
            } catch {
                errorPointer?.pointee = error as NSError
                return nil
            }
        }
        return saved as? [String: String] ?? [:]
    }
}
