//
//  MaterialCatalogDuplicateDetection.swift
//  Project Planner
//

import Foundation

enum MaterialCatalogDuplicateKind {
    case exactCatalogueMatch(MaterialCatalogItem)
    case batchRowConflict(rowIndex: Int, existing: MaterialCatalogItem)
    case batchRowDuplicate(rowIndexA: Int, rowIndexB: Int)
}

struct MaterialCatalogDuplicateCandidate: Identifiable, Hashable {
    let id: String
    let incomingName: String
    let incomingCode: String
    let existingName: String
    let existingCode: String
    let existingItemId: UUID?
    let batchRowIndex: Int?
    var include: Bool

    init(
        id: String = UUID().uuidString,
        incomingName: String,
        incomingCode: String,
        existingName: String,
        existingCode: String,
        existingItemId: UUID? = nil,
        batchRowIndex: Int? = nil,
        include: Bool = false
    ) {
        self.id = id
        self.incomingName = incomingName
        self.incomingCode = incomingCode
        self.existingName = existingName
        self.existingCode = existingCode
        self.existingItemId = existingItemId
        self.batchRowIndex = batchRowIndex
        self.include = include
    }
}

enum MaterialCatalogDuplicateDetection {
    static func normalizeName(_ raw: String) -> String {
        raw.lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
    }

    static func normalizeCode(_ raw: String?) -> String {
        normalizeName(raw ?? "")
    }

    static func identityKey(name: String, productCode: String?) -> String {
        "\(normalizeName(name))|\(normalizeCode(productCode))"
    }

    /// Duplicate when material name and product code both match (`materialCatalogueDuplicate`; manufacturer/brand is ignored).
    static func findCatalogueMatch(
        name: String,
        productCode: String?,
        in catalogue: [MaterialCatalogItem]
    ) -> MaterialCatalogItem? {
        guard let id = CanonicalBusinessEngine.materialCatalogueDuplicateId(
            name: name,
            productCode: productCode,
            catalogue: catalogue.map { (id: $0.id.uuidString, name: $0.name, productCode: $0.productCode) }
        ) else { return nil }
        return catalogue.first { $0.id.uuidString == id }
    }

    static func buildBatchDuplicateReview(
        incomingRows: [MaterialCatalogCSVRow],
        existingCatalogue: [MaterialCatalogItem]
    ) -> [MaterialCatalogDuplicateCandidate] {
        var results: [MaterialCatalogDuplicateCandidate] = []
        var seenIncoming: [(index: Int, row: MaterialCatalogCSVRow)] = []

        for (index, row) in incomingRows.enumerated() {
            let normalizedIncomingName = normalizeName(row.name)
            if let match = existingCatalogue.first(where: { normalizeName($0.name) == normalizedIncomingName }) {
                results.append(
                    MaterialCatalogDuplicateCandidate(
                        incomingName: row.name,
                        incomingCode: row.productCode ?? "",
                        existingName: match.name,
                        existingCode: match.productCode ?? "",
                        existingItemId: match.id,
                        batchRowIndex: index,
                        include: false
                    )
                )
                continue
            }

            if let prior = seenIncoming.first(where: { prior in
                normalizeName(prior.row.name) == normalizedIncomingName
            }) {
                results.append(
                    MaterialCatalogDuplicateCandidate(
                        incomingName: row.name,
                        incomingCode: row.productCode ?? "",
                        existingName: prior.row.name,
                        existingCode: prior.row.productCode ?? "",
                        batchRowIndex: index,
                        include: false
                    )
                )
            } else {
                seenIncoming.append((index, row))
            }
        }

        return results
    }
}

