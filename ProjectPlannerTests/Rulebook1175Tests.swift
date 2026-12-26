import XCTest
@testable import Project_Planner

/// RULEBOOK 1.175.0: three things this app worked out or worded itself are asked of the packed script: the offline Replace
/// refusals (§2), a job type typed again (§1) and the overtime requests still waiting (§25).
@MainActor
final class Rulebook1175Tests: XCTestCase {
    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("Project Planner/\(path)"), encoding: .utf8)
    }

    func testTheOfflineReplaceRefusalsAreTheRulebooks() throws {
        XCTAssertEqual(
            OfflineOutboxStore.replaceOfUnsentReplaceMessage,
            CanonicalBusinessEngine.constant("OFFLINE_REPLACE_OF_UNSENT_REPLACE_MESSAGE", as: String.self)
        )
        XCTAssertEqual(
            OfflineOutboxStore.replaceWhileSendingMessage,
            CanonicalBusinessEngine.constant("OFFLINE_REPLACE_WHILE_SENDING_MESSAGE", as: String.self)
        )
        XCTAssertEqual(OfflineOutboxStore.replaceWhileSendingMessage, "That booking is being sent right now. Try Replace again in a moment.")
        XCTAssertFalse(try source("Core/OfflineOutboxStore.swift").contains("Try Replace again in a moment."), "no second copy of the words")
    }

    func testAJobTypeTypedAgainIsRefused() throws {
        XCTAssertEqual(CanonicalBusinessEngine.jobTypeNameRefusal("  ", shown: ["TEST-Fit out"]), "Job type name cannot be empty")
        XCTAssertEqual(CanonicalBusinessEngine.jobTypeNameRefusal(" TEST-Fit out ", shown: ["TEST-Fit out"]), "This job type already exists")
        XCTAssertNil(CanonicalBusinessEngine.jobTypeNameRefusal("TEST-Fit Out", shown: ["TEST-Fit out"]))
        XCTAssertTrue(try source("Views/JobTypesManagementView.swift").contains("jobTypeNameRefusal(jobTypeName, shown: Array(projectStore.jobTypes))"))
    }

    /// Point 132 (RULEBOOK 1.197.0 `jobTypeDeleteRefusal`): a standard job type, and one a job still has, would only come back.
    func testAJobTypeThatWouldComeBackIsNotDeletedAndSaysWhy() throws {
        let standard = "This is a standard job type. It always stays in the list."
        let first = try XCTUnwrap(CanonicalBusinessEngine.jobTypeDeleteRefusal("CAT A", onJobs: []))
        XCTAssertEqual(first.title, "\"CAT A\" was not deleted")
        XCTAssertEqual(first.message, standard)
        XCTAssertEqual(CanonicalBusinessEngine.jobTypeDeleteRefusal("Decarbonisation", onJobs: ["Decarbonisation"])?.message, standard)
        XCTAssertEqual(
            CanonicalBusinessEngine.jobTypeDeleteRefusal("TEST-Fit out", onJobs: ["CAT A", "test-fit out"])?.message,
            "A project or small works job still has this job type. Give that job another job type first, then delete this one."
        )
        XCTAssertNil(CanonicalBusinessEngine.jobTypeDeleteRefusal("TEST-Fit out", onJobs: ["CAT A"]), "it stays deleted")
    }

    /// The question first, for every job type; then the reason, and only without one the delete.
    func testAJobTypeIsAskedAboutBeforeItsReasonIsSaid() throws {
        let screen = try source("Views/JobTypesManagementView.swift")
        XCTAssertFalse(screen.contains(".onDelete"), "never without the question")
        XCTAssertTrue(screen.contains("Button(\"Delete\") { jobTypeToDelete = jobType }"))
        XCTAssertEqual(screen.components(separatedBy: "projectStore.removeJobType(").count, 2)
        let refusal = try XCTUnwrap(screen.range(of: "if let refusal = await projectStore.jobTypeDeleteRefusal(jobType) {"))
        let removal = try XCTUnwrap(screen.range(of: "projectStore.removeJobType(jobType)"))
        XCTAssertLessThan(refusal.lowerBound, removal.lowerBound)
        XCTAssertFalse(try source("Core/Rulebook+OperationsDocuments.swift").contains("It always stays in the list."), "no second copy of the words")
    }

    /// While the jobs could not be read, one of them may still have it: nothing is deleted.
    func testNoJobTypeIsDeletedWhileTheJobsAreNotRead() async {
        let refusal = await ProjectStore().jobTypeDeleteRefusal("TEST-Fit out")
        XCTAssertEqual(refusal?.message, OfflinePolicy.onlineOnlyMessage)
    }

    private func request(_ id: String, _ status: String, _ start: String, _ end: String, seconds: Int?) throws -> OvertimeRequestRecord {
        var data: [String: Any] = ["userId": "jo", "status": status, "rangeStart": start, "rangeEnd": end, "lines": [[String: Any]]()]
        if let seconds { data["createdAt"] = ["seconds": seconds, "nanoseconds": 0] }
        return try XCTUnwrap(CanonicalBusinessEngine.parseOvertimeRequestDocument(docId: id, data: data))
    }

    func testTheRequestsStillWaiting() throws {
        let requests = [
            try request("a", "pending", "2026-12-01", "2026-12-07", seconds: 10),
            try request("b", "approved", "2026-12-01", "2026-12-07", seconds: 30),
            try request("c", "pending", "2026-12-08", "2026-12-14", seconds: 20),
            try request("d", "pending", "2026-12-01", "2026-12-07", seconds: nil),
        ]
        XCTAssertEqual(CanonicalBusinessEngine.overtimePendingRequests(requests).map(\.id), ["c", "a", "d"], "newest first")
        XCTAssertEqual(
            CanonicalBusinessEngine.overtimePendingRequests(requests, range: (start: "2026-12-07", end: "2026-12-07")).map(\.id),
            ["a", "d"],
            "only the requests that share a day with the page's range"
        )
        XCTAssertEqual(CanonicalBusinessEngine.overtimePendingRequests([]).count, 0)
        let screens = try source("Views/Overtime/OvertimeViews.swift")
        XCTAssertEqual(screens.components(separatedBy: "CanonicalBusinessEngine.overtimePendingRequests(requests").count, 3)
        XCTAssertFalse(screens.contains("isPending"))
    }
}
