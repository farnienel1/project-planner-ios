//
//  TaskNoticesAndFilePathsTests.swift
//  ProjectPlannerTests
//
//  RULEBOOK 1.155.0 §13, §24: the task and deadline notices and the file paths come from the script, with the same row
//  ids, words, people and folders the iPhone wrote before.
//

import XCTest
@testable import Project_Planner

final class TaskNoticesAndFilePathsTests: XCTestCase {
    private let taskId = "0E5C7B1A-1111-4222-8333-444455556666"
    private let roster: [[String: Any]] = [
        ["id": "ANN", "email": "ann@x.co", "isActive": true, "passwordSet": true, "manager": true],
        ["id": "BOB", "email": "bob@x.co", "isActive": true, "passwordSet": true, "operativeMode": true],
        ["id": "CAT", "email": "cat@x.co", "isActive": false, "passwordSet": true, "operativeMode": true],
    ]

    func testATaskNoticeKeepsItsRowIdWordsAndPeople() {
        let bob = UUID(), cat = UUID(), ann = UUID()
        let rows = CanonicalBusinessEngine.taskCreatedNotices(
            taskId: taskId, title: "Fix door", createdBy: "Ann B",
            assigned: (operatives: [bob, cat], managers: [ann]), actor: "ANN", roster: roster,
            operatives: [["id": bob.uuidString, "email": "BOB@x.co"], ["id": cat.uuidString, "email": "cat@x.co"]],
            managers: [["id": ann.uuidString, "email": "ann@x.co"]]
        )
        XCTAssertEqual(rows, [RulebookNoticeRow(
            recipientUserId: "BOB",
            id: NotificationService.syntheticNotificationId(fromKey: "taskCreated|\(taskId)|BOB"),
            title: "New Task Assigned",
            message: "Ann B assigned you a new task: Fix door"
        )], "never the creator, never an inactive person")
    }

    func testTheCreatorIsToldATaskIsDone() {
        let rows = CanonicalBusinessEngine.taskCompletedNotices(
            taskId: taskId, title: "Fix door", createdBy: "Ann B", createdByUserId: "ANN", completedBy: "Bob C",
            actor: "BOB", roster: roster
        )
        XCTAssertEqual(rows, [RulebookNoticeRow(
            recipientUserId: "ANN",
            id: NotificationService.syntheticNotificationId(fromKey: "taskCompleted|\(taskId)|ANN"),
            title: "Task Completed",
            message: "Bob C completed the task: Fix door"
        )])
    }

    func testADeadlineNoticeUsesTheStoredId() {
        let stored = taskId.lowercased()
        let rows = CanonicalBusinessEngine.deadlineAssignedNotices(
            deadlineId: stored, title: "Handover", addedAssigneeIds: ["BOB", "ANN"], projectName: "Job 1",
            createdBy: "Ann B", actor: "ANN", roster: roster
        )
        XCTAssertEqual(rows, [RulebookNoticeRow(
            recipientUserId: "BOB",
            id: NotificationService.syntheticNotificationId(fromKey: "deadlineAssigned|\(stored)|BOB"),
            title: "Deadline assigned",
            message: "Ann B assigned you a deadline on Job 1: Handover"
        )])
    }

    func testFilesKeepTheirFolders() {
        let name = "Uid1_1766570000123.pdf"
        XCTAssertEqual(
            CanonicalBusinessEngine.taskFileStoragePath(
                kind: "file", organizationId: "ORG", taskId: taskId, uid: "Uid1", fileName: name, nowMs: 1_766_570_000_123
            ),
            "organizations/ORG/tasks/\(taskId)/files/\(name)"
        )
        XCTAssertEqual(
            CanonicalBusinessEngine.taskFileStoragePath(
                kind: "image", organizationId: "ORG", taskId: taskId, uid: "Uid1", fileName: "Uid1_5.jpg", nowMs: 5
            ),
            "organizations/ORG/tasks/\(taskId)/images/Uid1_5.jpg"
        )
        XCTAssertEqual(
            CanonicalBusinessEngine.healthSafetyFileStoragePath(
                organizationId: "ORG", jobId: "JOB", category: "deadlines", uid: "Uid1", fileName: name, nowMs: 1_766_570_000_123
            ),
            "organizations/ORG/healthSafety/JOB/deadlines/\(name)"
        )
    }
}
