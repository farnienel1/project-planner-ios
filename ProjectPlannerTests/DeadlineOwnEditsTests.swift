import XCTest
@testable import Project_Planner

/// A person's own quick changes to a deadline are never refused as "changed on another device" (RULEBOOK 1.155.0 §23).
@MainActor
final class DeadlineOwnEditsTests: XCTestCase {
    private let jobKey = "JOB-1"

    private func deadline(_ title: String, progress: Double = 0) -> DLDeadline {
        DLDeadline(title: title, due: Date(timeIntervalSince1970: 1_800_000_000), progress: progress)
    }

    /// RULEBOOK 1.190.0 §23 `deadlineFormKept`: somebody deactivated, and a site audit that cannot be found, stay on the deadline.
    func testAnEditKeepsWhoIsNoLongerOffered() {
        var item = deadline("Roof")
        item.assigneeUserIds = ["TEST-ANN", "TEST-GONE"]
        item.assignees = ["Ann Lee", "Bo Hall"]
        item.siteAuditId = UUID()
        item.siteAuditTitle = "TEST-Walk round"
        let ann = DLPerson(id: "test-ann", name: "Ann Lee", subtitle: "Staff", isLive: false)
        let kept = item.keptOnForm(people: [ann], audits: [])
        XCTAssertEqual(kept.people, [DLPerson(id: "TEST-GONE", name: "Bo Hall", subtitle: "Already on this deadline", isLive: false)])
        XCTAssertEqual(kept.auditTitle, "TEST-Walk round")
        let nothing = deadline("Roof").keptOnForm(people: [ann], audits: [])
        XCTAssertTrue(nothing.people.isEmpty && nothing.auditTitle == nil)
    }

    private func rows(_ items: [DLDeadline]) throws -> [[String: Any]] {
        try items.map { try XCTUnwrap(CanonicalBusinessEngine.deadlineItemWriteFields($0.saveDocument), "the script answered") }
    }

    /// What `saveDeadlineChanges` would store for this change.
    private func plan(_ edit: DLDeadlineEdit, _ own: DeadlineOwnEdits, stored: [Any]) throws -> RulebookDeadlineSavePlan {
        try XCTUnwrap(FirebaseBackend.deadlineSavePlan(
            projectKey: jobKey,
            stored: stored,
            opened: own.opened(by: edit).map { ["base": $0.map { [$0.saveDocument] } ?? []] as [String: Any] },
            next: [edit.to.saveDocument]
        ), "the script answered")
    }

    private func read(_ raw: [Any]) throws -> [DLDeadline] {
        try XCTUnwrap(FirebaseBackend.deadlines(fromDocument: "deadlines_projects_JOB-1", data: ["items": raw], projectKey: jobKey))
    }

    /// Failure before: Edit saved with a file, progress pressed while the file uploaded, and the edit and its file were
    /// refused as somebody else's change.
    func testAnEditWhoseFileUploadsWhileProgressIsPressedKeepsBoth() throws {
        let opened = deadline("Roof")
        var own = DeadlineOwnEdits()
        let progress = DLDeadlineEdit(from: opened, to: deadline("Roof", progress: 0.5).withId(opened.id))
        own.made(progress)
        XCTAssertEqual(own.newest(of: opened), progress.to, "also while that save is still on its way")

        let saved = try XCTUnwrap(try read(try plan(progress, own, stored: try rows([opened])).items).first)
        own.saved(progress, as: saved)

        var form = opened
        form.title = "Roof tiles"
        form.fileURL = "https://example.test/roof.pdf"
        let base = own.newest(of: opened)
        let edit = DLDeadlineEdit(from: base, to: form.changes(since: opened, on: base))
        own.made(edit)
        let result = try plan(edit, own, stored: try rows([saved]))
        XCTAssertNil(result.message)
        let stored = try XCTUnwrap(try read(result.items).first)
        XCTAssertEqual(stored.title, "Roof tiles")
        XCTAssertEqual(stored.fileURL, "https://example.test/roof.pdf")
        XCTAssertEqual(stored.progress, 0.5)
    }

    /// Somebody else's change is still not this person's: the form keeps the copy it was opened on, and is refused.
    func testSomebodyElsesChangeIsStillRefused() throws {
        let opened = deadline("Roof")
        let theirs = deadline("Roof", progress: 0.5).withId(opened.id)
        var own = DeadlineOwnEdits()
        XCTAssertEqual(own.newest(of: opened), opened)
        let edit = DLDeadlineEdit(from: opened, to: deadline("Roof tiles").withId(opened.id))
        own.made(edit)
        XCTAssertNotNil(try plan(edit, own, stored: try rows([theirs])).message)
        own.notSaved(edit)
        XCTAssertEqual(own.newest(of: opened), opened)
    }

    /// Two presses the person was told were not saved never come along with a later edit of the title.
    func testPressesThatWereNotSavedAreNotBroughtAlong() {
        let opened = deadline("Roof")
        let half = DLDeadlineEdit(from: opened, to: deadline("Roof", progress: 0.5).withId(opened.id))
        let done = DLDeadlineEdit(from: half.to, to: deadline("Roof", progress: 1).withId(opened.id))
        for order in [[half, done], [done, half]] {
            var own = DeadlineOwnEdits()
            own.made(half)
            own.made(done)
            order.forEach { own.notSaved($0) }
            XCTAssertEqual(own.newest(of: opened), opened)
        }
        // The second was made on top of the first and is still on its way: it carries both.
        var own = DeadlineOwnEdits()
        own.made(half)
        own.made(done)
        own.notSaved(half)
        XCTAssertEqual(own.newest(of: opened), done.to)
    }

    /// An older build's queued list without the time it was loaded could delete everybody else's deadlines.
    func testAnOldQueuedListWithoutItsTimeOnlyAdds() throws {
        XCTAssertTrue(FirebaseBackend.queuedDeadlinesOnlyAdd(loadedMs: nil, storedMs: 5_000))
        XCTAssertTrue(FirebaseBackend.queuedDeadlinesOnlyAdd(loadedMs: nil, storedMs: nil))
        XCTAssertTrue(FirebaseBackend.queuedDeadlinesOnlyAdd(loadedMs: 1_000, storedMs: 5_000))
        XCTAssertFalse(FirebaseBackend.queuedDeadlinesOnlyAdd(loadedMs: 5_000, storedMs: 5_000))
        XCTAssertFalse(FirebaseBackend.queuedDeadlinesOnlyAdd(loadedMs: 5_000, storedMs: nil))

        let mine = deadline("Mine"), theirs = deadline("Theirs")
        let result = try XCTUnwrap(CanonicalBusinessEngine.deadlineListSavePlan(
            projectId: jobKey, stored: try rows([theirs]), base: nil, next: [mine.saveDocument], addOnly: true
        ))
        XCTAssertEqual(Set(try read(result.items).map(\.title)), ["Mine", "Theirs"])
    }

    /// Failure before: a new deadline whose first save failed was refused as deleted when progress was pressed
    /// meanwhile, and disappeared.
    func testProgressOnANewDeadlineWhoseFirstSaveFailedAddsIt() throws {
        let new = deadline("Handover")
        var own = DeadlineOwnEdits()
        let create = DLDeadlineEdit(from: nil, to: new)
        own.made(create)
        XCTAssertTrue(own.opened(by: create).isEmpty)
        let progress = DLDeadlineEdit(from: new, to: deadline("Handover", progress: 0.5).withId(new.id))
        own.made(progress)
        own.notSaved(create)

        let added = try plan(progress, own, stored: [])
        XCTAssertNil(added.message)
        XCTAssertEqual(try read(added.items).map(\.progress), [0.5])
        // The first save did go through and only its answer was lost: still one deadline.
        XCTAssertEqual(try read(try plan(progress, own, stored: try rows([new])).items).map(\.progress), [0.5])

        // Listed again from the server, so it is stored: one that is gone was deleted, and is not added again.
        var listed = own
        listed.readBack([new])
        XCTAssertNotNil(try plan(progress, listed, stored: []).message)

        // The same after a save that went through.
        own.saved(progress, as: progress.to)
        let later = DLDeadlineEdit(from: progress.to, to: deadline("Handover", progress: 1).withId(new.id))
        own.made(later)
        XCTAssertNotNil(try plan(later, own, stored: []).message)
    }

    /// A change put back by hand ends where it started, not on the copy in between.
    func testAChangePutBackByHandIsTheNewestCopy() {
        let first = deadline("A")
        let second = deadline("B").withId(first.id)
        var own = DeadlineOwnEdits()
        own.made(DLDeadlineEdit(from: first, to: second))
        own.made(DLDeadlineEdit(from: second, to: first))
        XCTAssertEqual(own.newest(of: first), first)
        XCTAssertEqual(own.newest(of: second), first)
    }

    /// Every field a form can change is carried over; a new field left out of `changes(since:on:)` fails here.
    func testEveryFieldOfTheFormIsCarried() {
        let opened = deadline("A")
        var form = opened
        form.title = "B"
        form.location = "1st"
        form.locations = ["1st"]
        form.trade = "Electrical"
        form.detail = "Detail"
        form.start = Date(timeIntervalSince1970: 1)
        form.due = nil
        form.completedAt = Date(timeIntervalSince1970: 2)
        form.assignees = ["Bo"]
        form.assigneeUserIds = ["BO"]
        form.company = "Firm"
        form.status = .blocked
        form.progress = 0.25
        form.isCritical = true
        form.dependsOn = [UUID()]
        form.blockedReason = "Rain"
        form.reminderDaysBefore = 5
        form.originalDue = Date(timeIntervalSince1970: 3)
        form.history = [DLChange(at: Date(timeIntervalSince1970: 4), author: "Bo", kind: .note("Moved"))]
        form.contextKind = "Small Work"
        form.projectId = UUID()
        form.createdByUserId = "BO"
        form.fileURL = "https://example.test/a.pdf"
        form.fileName = "a.pdf"
        form.siteAuditId = UUID()
        form.siteAuditTitle = "Audit"
        let same = zip(Mirror(reflecting: opened).children, Mirror(reflecting: form).children)
            .filter { String(describing: $0.value) == String(describing: $1.value) }
            .compactMap { $0.0.label }
        XCTAssertEqual(same, ["id"], "the test changes every field")
        XCTAssertEqual(form.changes(since: opened, on: opened), form)
    }

    func testTheScreenUsesThem() throws {
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Project Planner/Views/ProjectDeadlinesView.swift")
        let screen = try String(contentsOf: path, encoding: .utf8)
        XCTAssertTrue(screen.contains("ownEdits.newest(of: opened)"))
        XCTAssertTrue(screen.contains("item.changes(since: opened, on: newest)"))
        XCTAssertTrue(screen.contains("store.upsert(item, opened: base)"))
        XCTAssertTrue(screen.contains("opened: ownEdits.opened(by: edit), next: edit.to).map"))
    }
}

private extension DLDeadline {
    func withId(_ id: UUID) -> DLDeadline {
        var copy = self
        copy.id = id
        return copy
    }
}
