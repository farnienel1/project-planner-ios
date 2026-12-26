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
    /// `subcontractorFirmFields(firm, { nowMs, storedContacts, opened })` for an edit. `storedContacts` is the stored
    /// `contacts` list as it is. RULEBOOK 1.174.0 §30: with `opened`, the firm as the editor opened it, `fields` holds the
    /// name, trade, website and address only when this person changed them, and of an operative only the boxes they
    /// changed. Nil without a name or a trade, or when the script did not answer.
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
        func input(_ firm: Subcontractor) -> [String: Any] {
            [
                "id": firm.documentId,
                "name": firm.name,
                "subcontractorType": firm.subcontractorType,
                "website": firm.website ?? "",
                "address": firm.address ?? "",
                "contacts": rows(firm.contacts),
                "createdAtMs": firm.createdAt.timeIntervalSince1970 * 1000,
            ]
        }
        var context: [String: Any] = ["nowMs": now.timeIntervalSince1970 * 1000]
        if let storedContacts { context["storedContacts"] = FirebaseBackend.firestoreJSON(storedContacts) }
        if let opened { context["opened"] = input(opened) }
        return CanonicalSubcontractorFirmFields(callJSON("subcontractorFirmFields", arguments: [input(firm), context]))
    }
}

// MARK: - The Wholesalers and Sub contractors lists (RULEBOOK 1.187.0, point 120)

extension CanonicalBusinessEngine {
    /// `wholesalerList`: the ids of the wholesalers the search shows, by name. The name, trade, town and a contact's name,
    /// email or phone are searched. Nil when the script did not answer.
    nonisolated static func wholesalerListIds(_ rows: [[String: Any]], query: String) -> [String]? {
        guard let shown = callJSON("wholesalerList", arguments: [rows, query]) as? [[String: Any]] else { return nil }
        return shown.compactMap { $0["id"] as? String }
    }

    /// `subcontractorTrades`: the trades of the company's own firms, each once, A to Z.
    nonisolated static func subcontractorTrades(_ firmTrades: [String]) -> [String] {
        callJSON("subcontractorTrades", arguments: [firmTrades.map { ["subcontractorType": $0] }]) as? [String] ?? []
    }
}

extension Wholesaler {
    /// The part of a wholesaler the search reads.
    var searchRow: [String: Any] {
        [
            "id": id.uuidString, "name": name, "trade": trade ?? "", "address": address ?? "",
            "contacts": contacts.map { ["name": $0.name, "email": $0.email, "phone": $0.phone ?? ""] },
        ]
    }

    /// The wholesalers the search shows, in the order of the list; all of them when the script did not answer.
    static func shown(_ wholesalers: [Wholesaler], query: String) -> [Wholesaler] {
        guard let ids = CanonicalBusinessEngine.wholesalerListIds(wholesalers.map(\.searchRow), query: query) else {
            return wholesalers
        }
        let byId = Dictionary(wholesalers.map { ($0.id.uuidString, $0) }, uniquingKeysWith: { first, _ in first })
        return ids.compactMap { byId[$0] }
    }
}
