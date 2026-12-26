//
//  Rulebook+OfflinePendingBookings.swift
//  Project Planner
//
//  RULEBOOK 1.170.0 / 1.190.0 §2 `offlinePendingBookingOverlay` (web `lib/canonical/offlinePendingBookings.ts`): the
//  server's bookings with this phone's own waiting changes laid over them. Only ids go in; Swift keeps the bookings.
//

import Foundation

/// One row of the answer: a booking the server has, or this phone's waiting copy of one.
nonisolated struct RulebookPendingOverlayRow: Equatable, Sendable {
    let id: String
    let isWaitingCopy: Bool
}

extension CanonicalBusinessEngine {
    /// `offlinePendingBookingOverlay({ stored, queue, collection, organizationId, userId })` over ids. Nil when the
    /// script did not answer.
    nonisolated static func offlinePendingBookingRows(
        storedIds: [String],
        queue: [[String: Any]],
        collection: String,
        organizationId: String,
        userId: String?
    ) -> [RulebookPendingOverlayRow]? {
        let input: [String: Any] = [
            "stored": storedIds.map { ["id": $0] },
            "queue": queue,
            "collection": collection,
            "organizationId": organizationId,
            "userId": userId ?? NSNull(),
        ]
        guard JSONSerialization.isValidJSONObject([input]),
              let rows = callJSON("offlinePendingBookingOverlay", arguments: [input]) as? [[String: Any]] else { return nil }
        return rows.compactMap { row in
            guard let id = row["id"] as? String else { return nil }
            return RulebookPendingOverlayRow(id: id, isWaitingCopy: row["waiting"] as? Bool ?? false)
        }
    }
}
