//
//  DeadlineReminderRows.swift
//  Project Planner
//
//  RULEBOOK 1.188.0 §13 (point 67): the inbox rows of a deadline's reminder and due morning. Which rows, for whom, in what
//  words and under which ids is the packed `deadlineReminderRowPlan` and `deadlineReminderRowsToDelete`; this file passes
//  the inputs and stores the answer. Web: `lib/deadlines/notify.ts`.
//

import FirebaseFirestore
import Foundation

/// One row `deadlineReminderRowPlan` answers: created once at `id`, shown from `showsAt`.
nonisolated struct RulebookDeadlineReminderRow: Equatable, Sendable {
    var id: UUID
    var isDue: Bool
    var title: String
    var message: String
    var userId: String
    var relatedId: String
    var showsAt: Date
    /// Where the same row goes when one stands under `id` already.
    var ifTakenId: UUID?
}

/// A reminder or due morning row as it is stored now.
nonisolated struct StoredDeadlineReminderRow: Equatable, Sendable {
    var id: String
    var type: String
    var userId: String
    var showsAt: Date?

    var json: [String: Any] {
        ["id": id, "type": type, "userId": userId, "createdAtMs": RulebookJSON.orNull(showsAt.map(CanonicalBusinessEngine.epochMs))]
    }
}

/// What both functions read. `deadline`: as `parseDeadlineItem` gives it (`DLDeadline.saveDocument`).
nonisolated struct DeadlineReminderRowsInput {
    var organizationId: String
    var deadline: [String: Any]
    var jobName: String
    var timeZone: String
    var roster: [[String: Any]]
    var catalogue: [[String: Any]]
    var now: Date

    fileprivate var json: [String: Any] {
        [
            "organizationId": organizationId, "deadline": deadline, "jobName": jobName, "timeZone": timeZone,
            "roster": roster, "catalogue": catalogue, "nowMs": CanonicalBusinessEngine.epochMs(now),
        ]
    }
}

extension CanonicalBusinessEngine {
    /// `deadlineReminderRowPlan`. `stored`: for an admin's save, the rows that stand now. `previous`: the deadline as the
    /// person opened it. Neither when Deadlines is only opened.
    nonisolated static func deadlineReminderRowPlan(
        _ input: DeadlineReminderRowsInput,
        previous: [String: Any]? = nil,
        stored: [StoredDeadlineReminderRow]? = nil
    ) -> [RulebookDeadlineReminderRow] {
        var fields = input.json
        fields["previous"] = RulebookJSON.orNull(previous)
        fields["stored"] = RulebookJSON.orNull(stored.map { $0.map(\.json) })
        let rows = callJSON("deadlineReminderRowPlan", arguments: [fields]) as? [[String: Any]] ?? []
        return rows.compactMap { row in
            guard let id = (row["id"] as? String).flatMap({ UUID(uuidString: $0) }),
                  let set = row["set"] as? [String: Any],
                  let title = set["title"] as? String, let message = set["message"] as? String,
                  let userId = set["userId"] as? String, let relatedId = set["relatedId"] as? String,
                  let showsAt = (set["createdAt"] as? NSNumber)?.doubleValue else { return nil }
            let taken = (row["ifTaken"] as? [String: Any])?["id"] as? String
            return RulebookDeadlineReminderRow(
                id: id, isDue: set["type"] as? String == "deadline_due", title: title, message: message, userId: userId,
                relatedId: relatedId, showsAt: Date(timeIntervalSince1970: showsAt / 1000),
                ifTakenId: taken.flatMap { UUID(uuidString: $0) }
            )
        }
    }

    /// `deadlineReminderRowsToDelete`, for an admin's save only: the ids of the rows it takes back first.
    nonisolated static func deadlineReminderRowsToDelete(
        _ input: DeadlineReminderRowsInput, stored: [StoredDeadlineReminderRow]
    ) -> [String] {
        var fields = input.json
        fields["stored"] = stored.map(\.json)
        return callJSON("deadlineReminderRowsToDelete", arguments: [fields]) as? [String] ?? []
    }
}

extension FirebaseBackend {
    /// The notices about one record, as the server has them now. Admins only (§16).
    func inboxRowsAbout(relatedId: String, organizationId: String) async throws -> [StoredDeadlineReminderRow] {
        let found = try await db.collection("organizations").document(organizationId).collection("notifications")
            .whereField("relatedId", isEqualTo: relatedId)
            .getDocuments(source: .server)
        return found.documents.map { document in
            let data = document.data()
            return StoredDeadlineReminderRow(
                id: document.documentID, type: data["type"] as? String ?? "", userId: data["userId"] as? String ?? "",
                showsAt: (data["createdAt"] as? Timestamp)?.dateValue()
            )
        }
    }

    /// Takes back a notice written ahead of its time that has not been shown yet. Admins only (§16). True once the server
    /// says it is gone; false when it has been shown meanwhile.
    func deleteInboxRowToCome(id: String, organizationId: String) async throws -> Bool {
        let ref = db.collection("organizations").document(organizationId).collection("notifications").document(id)
        let answer = try await db.runTransaction { transaction, errorPointer -> Any? in
            do {
                let stored = try transaction.getDocument(ref)
                guard stored.exists else { return true }
                guard let showsAt = (stored.data()?["createdAt"] as? Timestamp)?.dateValue(), showsAt > Date() else { return false }
                transaction.deleteDocument(ref)
                return true
            } catch {
                errorPointer?.pointee = error as NSError
                return nil
            }
        }
        return answer as? Bool ?? false
    }
}
