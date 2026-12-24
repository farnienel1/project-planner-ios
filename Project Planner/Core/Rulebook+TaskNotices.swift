//
//  Rulebook+TaskNotices.swift
//  Project Planner
//
//  RULEBOOK 1.155.0 §13 (`taskCreatedNotices`, `taskCompletedNotices`, `deadlineAssignedNotices`) and §24
//  (`taskFileStoragePath`, `healthSafetyFileStoragePath`). Only passes inputs to the script and reads its answer.
//

import Foundation

/// One inbox row the script answers: written once at its `id`.
nonisolated struct RulebookNoticeRow: Equatable, Sendable {
    var recipientUserId: String
    var id: UUID
    var title: String
    var message: String
}

extension CanonicalBusinessEngine {
    nonisolated private static func noticeRows(_ function: String, _ input: [String: Any]) -> [RulebookNoticeRow] {
        let rows = callJSON(function, arguments: [input]) as? [[String: Any]] ?? []
        return rows.compactMap { row in
            guard let recipient = row["recipientUserId"] as? String, !recipient.isEmpty,
                  let idText = row["id"] as? String, let id = UUID(uuidString: idText),
                  let title = row["title"] as? String,
                  let message = row["message"] as? String else { return nil }
            return RulebookNoticeRow(recipientUserId: recipient, id: id, title: title, message: message)
        }
    }

    /// "New Task Assigned", one row per account. `accountIds`: the assignees' accounts, already found by the caller.
    nonisolated static func taskCreatedNotices(
        taskId: String,
        title: String,
        createdBy: String,
        accountIds: [String],
        actor: Any,
        roster: [[String: Any]]
    ) -> [RulebookNoticeRow] {
        let task: [String: Any] = [
            "id": taskId, "title": title, "createdBy": createdBy, "assignedOperativeIds": accountIds,
        ]
        return noticeRows("taskCreatedNotices", ["task": task, "actor": actor, "roster": roster])
    }

    /// "Task Completed" for the task's creator, never the person who completed it.
    nonisolated static func taskCompletedNotices(
        taskId: String,
        title: String,
        createdBy: String,
        createdByUserId: String?,
        completedBy: String,
        actor: Any,
        roster: [[String: Any]]
    ) -> [RulebookNoticeRow] {
        let task: [String: Any] = [
            "id": taskId, "title": title, "createdBy": createdBy,
            "createdByUserId": RulebookJSON.orNull(createdByUserId), "completedBy": completedBy,
        ]
        return noticeRows("taskCompletedNotices", ["task": task, "actor": actor, "roster": roster])
    }

    /// "Deadline assigned" for each newly added assignee. `deadlineId`: the id in its stored case, as web writes it.
    nonisolated static func deadlineAssignedNotices(
        deadlineId: String,
        title: String,
        addedAssigneeIds: [String],
        projectName: String,
        createdBy: String,
        actor: Any,
        roster: [[String: Any]]
    ) -> [RulebookNoticeRow] {
        let deadline: [String: Any] = ["id": deadlineId, "title": title, "assigneeUserIds": addedAssigneeIds]
        return noticeRows("deadlineAssignedNotices", [
            "deadline": deadline, "previousAssigneeIds": [String](), "projectName": projectName,
            "createdBy": createdBy, "actor": actor, "roster": roster,
        ])
    }

    /// Where a task's photo (`image`) or file (`file`) is stored: the iPhone's folders. Nil when a part is not usable.
    nonisolated static func taskFileStoragePath(
        kind: String,
        organizationId: String,
        taskId: String,
        uid: String,
        fileName: String,
        nowMs: Int64
    ) -> String? {
        let input: [String: Any] = [
            "kind": kind, "organizationId": organizationId, "taskId": taskId, "uid": uid, "fileName": fileName, "nowMs": nowMs,
        ]
        guard let path = callJSON("taskFileStoragePath", arguments: [input]) as? String, !path.isEmpty else { return nil }
        return path
    }

    /// Where a job's health & safety or deadline file is stored. Nil when a part is not usable.
    nonisolated static func healthSafetyFileStoragePath(
        organizationId: String,
        jobId: String,
        category: String,
        uid: String,
        fileName: String,
        nowMs: Int64
    ) -> String? {
        let input: [String: Any] = [
            "organizationId": organizationId, "jobId": jobId, "category": category, "uid": uid, "fileName": fileName,
            "nowMs": nowMs,
        ]
        guard let path = callJSON("healthSafetyFileStoragePath", arguments: [input]) as? String, !path.isEmpty else { return nil }
        return path
    }
}
