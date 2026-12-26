import Foundation

extension CanonicalBusinessEngine {
    /// RULEBOOK 1.190.0 `healthSafetyCategoryText`: what a H&S document's `category` reads: "site_wide" is "Site Wide".
    nonisolated static func healthSafetyCategoryText(_ category: String) -> String {
        callJSON("healthSafetyCategoryText", arguments: [category]) as? String ?? category
    }

    /// RULEBOOK 1.190.0 `healthSafetyDocumentSearch`: the ids of the documents to show for the text typed, in the list's order.
    /// Nil when the script did not answer.
    nonisolated static func healthSafetyDocumentSearch(kind: String, documents: [[String: Any]], search: String) -> [String]? {
        callJSON("healthSafetyDocumentSearch", arguments: [["kind": kind, "documents": documents, "search": search] as [String: Any]]) as? [String]
    }
}

extension Array where Element == HSRamsDocument {
    /// The RAMS the search shows: by title, trade, the status shown and file name.
    func matching(_ search: String) -> [HSRamsDocument] {
        guard !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return self }
        let rows: [[String: Any]] = map {
            ["id": $0.id, "title": $0.title, "trade": $0.trade, "status": $0.shownStatus.text, "fileName": $0.fileName ?? ""]
        }
        let ids = Set(CanonicalBusinessEngine.healthSafetyDocumentSearch(kind: "rams", documents: rows, search: search) ?? map(\.id))
        return filter { ids.contains($0.id) }
    }
}

extension Array where Element == HSOtherDocument {
    /// The other H&S documents the search shows: by title, trade, category as stored and file name.
    func matching(_ search: String) -> [HSOtherDocument] {
        guard !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return self }
        let rows: [[String: Any]] = map {
            ["id": $0.id, "title": $0.title, "trade": $0.trade ?? "", "category": $0.category, "fileName": $0.fileName ?? ""]
        }
        let ids = Set(CanonicalBusinessEngine.healthSafetyDocumentSearch(kind: "other", documents: rows, search: search) ?? map(\.id))
        return filter { ids.contains($0.id) }
    }
}
