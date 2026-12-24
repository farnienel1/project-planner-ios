//
//  Rulebook+SubcontractorForms.swift
//  Project Planner
//
//  RULEBOOK 1.156.0 §30: the sub contractor firm save (`subcontractorFirmFields`). Swift passes the firm, the firm as
//  the editor opened it and the stored operatives, and writes the result.
//

import Foundation

/// `subcontractorFirmFields(firm, context)`: the whole stored firm. Instants are epoch milliseconds in
/// `timestampFields`, and in `contactTimestampFields` of each operative.
nonisolated struct CanonicalSubcontractorFirmFields {
    let fields: [String: Any]
    let timestampFields: [String]
    let contactTimestampFields: [String]

    init?(_ value: Any?) {
        guard let row = value as? [String: Any], let fields = row["fields"] as? [String: Any] else { return nil }
        self.fields = fields
        timestampFields = (row["timestampFields"] as? [Any])?.compactMap { $0 as? String } ?? []
        contactTimestampFields = (row["contactTimestampFields"] as? [Any])?.compactMap { $0 as? String } ?? []
    }
}

extension CanonicalBusinessEngine {
    /// `subcontractorFirmFields(firm, { nowMs, storedContacts, openedContacts })` for an edit. `storedContacts` is the
    /// stored `contacts` list as it is. Nil without a name or a trade, or when the script did not answer.
    @MainActor static func subcontractorFirmFields(
        _ firm: Subcontractor,
        opened: Subcontractor?,
        storedContacts: Any?,
        now: Date
    ) -> CanonicalSubcontractorFirmFields? {
        func rows(_ contacts: [SubcontractorContact]) -> [[String: Any]] {
            contacts.map { contact -> [String: Any] in
                [
                    "id": WorkDocumentKeys.storedId(for: contact.id),
                    "name": contact.name,
                    "email": contact.email,
                    "contactNumber": contact.contactNumber,
                    "position": contact.position.rawValue,
                    "tradeType": contact.displayTrade,
                    "createdAtMs": contact.createdAt.timeIntervalSince1970 * 1000,
                ]
            }
        }
        let input: [String: Any] = [
            "id": firm.documentId,
            "name": firm.name,
            "subcontractorType": firm.subcontractorType,
            "website": firm.website ?? "",
            "address": firm.address ?? "",
            "contacts": rows(firm.contacts),
            "createdAtMs": firm.createdAt.timeIntervalSince1970 * 1000,
        ]
        var context: [String: Any] = ["nowMs": now.timeIntervalSince1970 * 1000]
        if let storedContacts { context["storedContacts"] = FirebaseBackend.firestoreJSON(storedContacts) }
        if let opened { context["openedContacts"] = rows(opened.contacts) }
        return CanonicalSubcontractorFirmFields(callJSON("subcontractorFirmFields", arguments: [input, context]))
    }
}
