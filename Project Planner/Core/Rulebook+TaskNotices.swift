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

    /// "New Task Assigned", one row per assignee's account (`taskAssigneeAccountIds`), never the creator. `operatives` and
    /// `managers`: `{ id, email }` of the loaded rows the assigned ids name.
    nonisolated static func taskCreatedNotices(
        taskId: String,
        title: String,
        createdBy: String,
        assigned: (operatives: [UUID], managers: [UUID]),
        actor: Any,
        roster: [[String: Any]],
        operatives: [[String: Any]],
        managers: [[String: Any]]
    ) -> [RulebookNoticeRow] {
        let task: [String: Any] = [
            "id": taskId, "title": title, "createdBy": createdBy,
            "assignedOperativeIds": assigned.operatives.map(\.uuidString), "assignedManagerIds": assigned.managers.map(\.uuidString),
        ]
        return noticeRows("taskCreatedNotices", [
            "task": task, "actor": actor, "roster": roster, "operatives": operatives, "managers": managers,
        ])
    }

    /// One leave request (or request to cancel) for one approver (`holidayRequestNotice`). `cancellationRequestedAt`: when
    /// this cancellation was asked for, part of the row's id. Nil when the script did not answer.
    nonisolated static func holidayRequestNotice(
        approverUserId: String,
        holidayId: String,
        requesterName: String,
        startDate: Date,
        endDate: Date,
        cancellation: Bool,
        cancellationRequestedAt: Date?
    ) -> RulebookNoticeRow? {
        let input: [String: Any] = [
            "approverUserId": approverUserId, "holidayId": holidayId, "requesterName": requesterName,
            "startDayKey": OrganizationRulebookContext.dayKey(startDate), "endDayKey": OrganizationRulebookContext.dayKey(endDate),
            "cancellation": cancellation,
            "cancellationRequestedAtMs": RulebookJSON.orNull(cancellationRequestedAt.map(epochMs)),
        ]
        guard let row = callJSON("holidayRequestNotice", arguments: [input]) as? [String: Any],
              let id = (row["id"] as? String).flatMap({ UUID(uuidString: $0) }),
              let title = row["title"] as? String, let message = row["message"] as? String else { return nil }
        return RulebookNoticeRow(recipientUserId: approverUserId, id: id, title: title, message: message)
    }

    /// A stored instant as the rules take it: whole milliseconds since 1970.
    nonisolated static func epochMs(_ date: Date) -> Double {
        (date.timeIntervalSince1970 * 1000).rounded(.down)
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
