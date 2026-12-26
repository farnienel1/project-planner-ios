import XCTest
@testable import Project_Planner

/// Fixes from the 16 Nov full platform scan (iOS findings). Each test names the failure it locks out.
@MainActor
final class IOSScanFixesTests: XCTestCase {
    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }

    private func source(_ path: String) throws -> String {
        try String(contentsOf: repoRoot.appendingPathComponent(path), encoding: .utf8)
    }

    /// The text of `func <name>(` up to the next function at the same indent.
    private func functionBody(_ name: String, in text: String) throws -> String {
        let start = try XCTUnwrap(text.range(of: "func \(name)("), "func \(name) not found")
        let rest = text[start.upperBound...]
        let ends = ["\n    func ", "\n    private func ", "\n    static func ", "\n    nonisolated static func ", "\n    @discardableResult"]
            .compactMap { rest.range(of: $0)?.lowerBound }
        return String(rest[..<(ends.min() ?? rest.endIndex)])
    }

    override func setUp() async throws {
        OfflineOutboxStore.shared.clearAll()
    }

    override func tearDown() async throws {
        OfflineOutboxStore.shared.clearAll()
    }

    // MARK: 1. Writes go to the open organisation, never the home company (AGENTS rule 2, RULEBOOK §14)

    /// Failure before: a member of companies A (home, `users/{uid}.organizationId`) and B who switched to B had their
    /// clients, job types, health & safety, deadlines, variations and catalogue items written into A.
    func testAPersonWhoSwitchedToTheirSecondCompanyWritesThere() {
        XCTAssertEqual(FirebaseBackend.openOrganizationIdForWrites(requested: "ORG-B", openOrganizationId: "ORG-B"), "ORG-B")
        // A queued record names its own company: that one, whatever is open now.
        XCTAssertEqual(FirebaseBackend.openOrganizationIdForWrites(requested: " ORG-B ", openOrganizationId: "ORG-C"), "ORG-B")
        // No company named: the open one.
        XCTAssertEqual(FirebaseBackend.openOrganizationIdForWrites(requested: nil, openOrganizationId: "ORG-B"), "ORG-B")
        XCTAssertEqual(FirebaseBackend.openOrganizationIdForWrites(requested: "  ", openOrganizationId: "ORG-B"), "ORG-B")
    }

    func testWithNoOrganisationOpenTheWriteIsRefused() {
        XCTAssertNil(FirebaseBackend.openOrganizationIdForWrites(requested: nil, openOrganizationId: nil))
        XCTAssertNil(FirebaseBackend.openOrganizationIdForWrites(requested: "", openOrganizationId: "  "))
    }

    func testTheResolverNeverReadsTheUsersDocument() throws {
        let backend = try source("Project Planner/FirebaseBackend.swift")
        let body = try functionBody("resolveOrganizationIdForFirebaseWrites", in: backend)
        XCTAssertFalse(body.contains("collection(\"users\")"), "the home company in users/{uid} is never a write target")
        XCTAssertFalse(body.contains("organizationIdFromFirestore"))
        let materials = try functionBody("resolveOrganizationIdForMaterials", in: backend)
        XCTAssertFalse(materials.contains("Falling back"), "no second company when the open one cannot be read")
        let store = try source("Project Planner/Core/VariationStore.swift")
        XCTAssertFalse(store.contains("resolveOrganizationIdForFirebaseWrites(preferredFallback: nil)"))
        for path in ["Project Planner/Views/ProjectDeadlinesView.swift", "Project Planner/Views/ProjectHealthSafetyView.swift"] {
            XCTAssertFalse(try source(path).contains("?? userStore.currentUser?.organizationId"), path)
        }
    }

    // MARK: 2. Every email goes through the authenticated `sendEmail` function

    /// Failure before: invites, reset links, timesheet exports and leave emails posted HTML to the open
    /// `sendProjectPlannerEmail` with no ID token, so the open relay could not be retired.
    func testNoCodeCallsTheOpenEmailFunction() throws {
        let fileManager = FileManager.default
        let root = repoRoot.appendingPathComponent("Project Planner")
        let enumerator = try XCTUnwrap(fileManager.enumerator(at: root, includingPropertiesForKeys: nil))
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            let code = text.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
            XCTAssertFalse(code.contains("sendProjectPlannerEmail"), url.lastPathComponent)
            XCTAssertFalse(code.contains("api.resend.com"), url.lastPathComponent)
            XCTAssertFalse(code.contains("ResendEmailService"), url.lastPathComponent)
            // The legacy senders (direct SMTP / Resend / SendGrid with a placeholder key) are gone for good.
            for legacy in ["EmailService.shared", "CloudEmailService", "SendGridEmailService", "smtp.office365", "raccordmep", "nodemailer"] {
                XCTAssertFalse(code.contains(legacy), "\(url.lastPathComponent): \(legacy)")
            }
        }
    }

    func testInviteAndResetSendOnlyTheInvitationId() {
        let body = AppEmailPayload.body(
            organizationId: "ORG-B",
            template: .inviteSetup,
            to: [" Ada@Example.com "],
            data: AppEmailPayload.invitationData(invitationId: "550E8400-E29B-41D4-A716-446655440000")
        )
        XCTAssertEqual(body["template"] as? String, "invite_setup")
        XCTAssertEqual(body["orgId"] as? String, "ORG-B")
        XCTAssertEqual(body["to"] as? [String], ["ada@example.com"])
        XCTAssertEqual((body["data"] as? [String: Any])?["invitationId"] as? String, "550E8400-E29B-41D4-A716-446655440000")
        XCTAssertNil(body["html"], "the phone never sends HTML")
        XCTAssertNil(body["subject"])
        XCTAssertNil(body["fromName"])
        XCTAssertNil(body["attachments"])
        XCTAssertEqual(AppEmailTemplate.passwordResetLink.rawValue, "password_reset_link")
    }

    func testTimesheetExportCarriesItsFieldsAndOnlyStorageLinks() {
        let data = AppEmailPayload.timesheetExportData(
            weekTitle: "26 Oct - 1 Nov",
            paymentRunStamp: "26.10.26 01.11.26",
            timesheetCount: 2,
            downloadLinks: [
                (fileName: "a.pdf", url: "https://firebasestorage.googleapis.com/v0/b/x/o/a.pdf"),
                (fileName: "b.pdf", url: "https://example.com/b.pdf"),
            ]
        )
        XCTAssertEqual(data["weekTitle"] as? String, "26 Oct - 1 Nov")
        XCTAssertEqual(data["paymentRunStamp"] as? String, "26.10.26 01.11.26")
        XCTAssertEqual(data["timesheetCount"] as? Int, 2)
        let links = data["downloadLinks"] as? [[String: Any]] ?? []
        XCTAssertEqual(links.count, 1, "the function refuses any link that is not Firebase Storage")
        let pdf = Data("%PDF-1.4".utf8)
        let body = AppEmailPayload.body(
            organizationId: "ORG-B",
            template: .timesheetExport,
            to: ["me@example.com"],
            data: data,
            attachments: [(fileName: "a.pdf", data: pdf)],
            requestId: "1234567890-abcdef"
        )
        let rows = body["attachments"] as? [[String: Any]] ?? []
        XCTAssertEqual(rows.first?["filename"] as? String, "a.pdf")
        XCTAssertEqual(rows.first?["content"] as? String, pdf.base64EncodedString())
        XCTAssertEqual(body["requestId"] as? String, "1234567890-abcdef")
        XCTAssertTrue(AppEmailPayload.attachmentsFit([(fileName: "a.pdf", data: pdf)]))
        XCTAssertFalse(AppEmailPayload.attachmentsFit([(fileName: "big.pdf", data: Data(count: AppEmailPayload.maxAttachmentBytes + 1))]))
    }

    func testLeaveCancelledSendsOnlyTheDates() {
        let data = AppEmailPayload.leaveCancelledData(dateText: " 3 Nov 2026 ")
        XCTAssertEqual(data["dateText"] as? String, "3 Nov 2026")
        XCTAssertEqual(data.count, 1)
    }

    // MARK: 3. Material line edits (RULEBOOK §1 partial writes, `editOfMissingDocumentIsRefused`)

    /// Failure before: an edit of a line deleted on web re-created it (whole `setData`).
    func testAMaterialEditIsNeverACreate() {
        let line = MaterialItem(quantity: 2, unit: .number, material: "Pipe", addedBy: "TEST-User", projectId: UUID(), date: Date())
        XCTAssertEqual(FirebaseBackend.materialSaveMode(material: line, opened: nil), .create)
        XCTAssertEqual(FirebaseBackend.materialSaveMode(material: line, opened: line), .update)
        var queuedEdit = line
        queuedEdit.editedAt = Date()
        XCTAssertEqual(FirebaseBackend.materialSaveMode(material: queuedEdit, opened: nil), .update, "an older queued edit")
        XCTAssertEqual(RecordWritePlan.action(mode: .update, documentExists: false), .refuseDeletedElsewhere)
    }

    func testAMaterialEditDiffsAgainstTheCopyTheUserOpened() throws {
        let body = try functionBody("saveMaterialItem", in: try source("Project Planner/FirebaseBackend.swift"))
        XCTAssertTrue(body.contains("refuseDeletedElsewhere"))
        XCTAssertTrue(body.contains("materialLinePayload(opened"), "only the user's own changes are written")
        for path in ["Project Planner/Views/EditMaterialView.swift", "Project Planner/Views/MaterialsAddWithCatalogueSheet.swift"] {
            XCTAssertTrue(try source(path).contains("opened:"), path)
        }
    }

    // MARK: 4. Materials, material emails and deadlines are online only (RULEBOOK §2 `OFFLINE_ACTIONS`)

    func testUnlistedActionsAreOnlineOnly() {
        // RULEBOOK 1.96.0 §2: toolbox talk signing is allowed offline; every other unlisted action stays online only.
        for action in UnlistedOfflineAction.allCases where action != .signToolboxTalk {
            XCTAssertEqual(OfflinePolicy.availability(action), .onlineOnly, action.rawValue)
            XCTAssertFalse(OfflinePolicy.isEnabled(action, isOnline: false), action.rawValue)
            XCTAssertTrue(OfflinePolicy.isEnabled(action, isOnline: true), action.rawValue)
            XCTAssertThrowsError(try OfflinePolicy.requireAvailable(action, isOnline: false))
        }
        XCTAssertEqual(OnlineOnlyActionError(actionId: "x").localizedDescription, "Connect to the internet to change this")
    }

    func testOfflineMaterialAndDeadlineWritesAreNeverQueued() throws {
        let service = try source("Project Planner/Core/MaterialOfflineService.swift")
        XCTAssertFalse(service.contains("enqueueSaveMaterialItem"))
        XCTAssertFalse(service.contains("enqueueDeleteMaterialItem"))
        XCTAssertFalse(service.contains("enqueueSendMaterialRequest"))
        XCTAssertFalse(try source("Project Planner/Views/ProjectDeadlinesView.swift").contains("enqueueSaveDeadlines"))
    }

    // MARK: 5. Deadline saves write only the person's changes and never drop them silently

    private func deadline(_ id: UUID, _ title: String, progress: Double = 0, due: Date = Date(timeIntervalSince1970: 1_800_000_000)) -> DLDeadline {
        DLDeadline(id: id, title: title, due: due, progress: progress)
    }

    private let docId = "deadlines_projects_JOB-1"
    private let jobKey = "JOB-1"

    /// The stored rows of `items`, as this app writes them.
    private func rows(_ items: [DLDeadline]) throws -> [[String: Any]] {
        try items.map { try XCTUnwrap(CanonicalBusinessEngine.deadlineItemWriteFields($0.saveDocument), "the script answered") }
    }

    /// RULEBOOK 1.155.0 `deadlineListSavePlan`, as `saveDeadlineChanges` calls it.
    private func plan(stored: [Any], base: [DLDeadline], next: [DLDeadline]) throws -> RulebookDeadlineSavePlan {
        try XCTUnwrap(CanonicalBusinessEngine.deadlineListSavePlan(
            projectId: jobKey, stored: stored, base: base.map(\.saveDocument), next: next.map(\.saveDocument)
        ), "the script answered")
    }

    /// One change, from the copies `saveDeadlineChanges` is given (newest first).
    private func plan(stored: [Any], opened: [DLDeadline], next: DLDeadline) throws -> RulebookDeadlineSavePlan {
        try XCTUnwrap(FirebaseBackend.deadlineSavePlan(
            projectKey: jobKey,
            stored: stored,
            opened: opened.map { ["base": [$0.saveDocument]] as [String: Any] },
            next: [next.saveDocument]
        ), "the script answered")
    }

    private func read(_ raw: [Any]) throws -> [DLDeadline] {
        try XCTUnwrap(FirebaseBackend.deadlines(fromDocument: docId, data: ["items": raw], projectKey: jobKey))
    }

    private func notSaved(_ title: String) -> String {
        "Not saved — changed or deleted on another device: \(title). Check it and try again."
    }

    /// Failure before: a save wrote the whole list; when the server was newer every local edit was dropped silently.
    func testOnlyThePersonsChangesAreLaidOverTheStoredList() throws {
        let a = UUID(), b = UUID(), c = UUID()
        let base = [deadline(a, "A"), deadline(b, "B")]
        // Someone else edited B and added C after this person loaded.
        let stored = try rows([deadline(a, "A"), deadline(b, "B", progress: 0.5), deadline(c, "C")])
        // This person edited A.
        let next = [deadline(a, "A", progress: 1), deadline(b, "B")]
        let result = try plan(stored: stored, base: base, next: next)
        XCTAssertTrue(result.changed)
        XCTAssertNil(result.message)
        let items = try read(result.items)
        XCTAssertEqual(items.first { $0.id == a }?.progress, 1)
        XCTAssertEqual(items.first { $0.id == b }?.progress, 0.5, "the other person's edit is kept")
        XCTAssertNotNil(items.first { $0.id == c }, "the other person's new deadline is kept")
    }

    func testAConflictingEditIsReportedNotDropped() throws {
        let a = UUID()
        let result = try plan(
            stored: try rows([deadline(a, "A", progress: 0.5)]),
            base: [deadline(a, "A")],
            next: [deadline(a, "A", progress: 1)]
        )
        XCTAssertFalse(result.changed)
        XCTAssertEqual(result.message, notSaved("A"))
        XCTAssertEqual(try read(result.items).first?.progress, 0.5)
    }

    func testDeletesAndAddsApplyAndAnEditOfADeletedDeadlineIsReported() throws {
        let a = UUID(), b = UUID(), d = UUID()
        let base = [deadline(a, "A"), deadline(b, "B")]
        let stored = try rows([deadline(a, "A")]) // B was deleted elsewhere.
        let next = [deadline(b, "B", progress: 1), deadline(d, "D")] // This person deleted A, edited B, added D.
        let result = try plan(stored: stored, base: base, next: next)
        XCTAssertTrue(result.changed)
        let items = try read(result.items)
        XCTAssertNil(items.first { $0.id == a }, "A deleted")
        XCTAssertNotNil(items.first { $0.id == d }, "D added")
        XCTAssertNil(items.first { $0.id == b }, "B is never re-created")
        XCTAssertEqual(result.message, notSaved("B"))
    }

    /// Review of #242 (HIGH): after a save the base was this device's own copy (dates to the nanosecond) while the
    /// stored list is read to the millisecond, so a second edit of the same deadline was refused as "changed on another
    /// device". Both are now whole milliseconds, stored exactly: also for a second press made before the first is saved.
    func testEditingTheSameDeadlineTwiceWithFractionalSecondDatesIsNeverAConflict() throws {
        let a = UUID()
        for ms in stride(from: 0, to: 1_000, by: 37) {
            let original = deadline(a, "A", due: Date(timeIntervalSince1970: 1_800_000_000 + Double(ms) / 1_000 + 0.000_456_789))
            let stored0 = try rows([original])
            var first = try XCTUnwrap(try read(stored0).first)
            let opened = first
            first.progress = 0.5
            first.completedAt = Date(timeIntervalSince1970: 1_800_000_100.987_654_321)
            let save1 = try plan(stored: stored0, opened: [opened], next: first)
            XCTAssertTrue(save1.changed)
            XCTAssertNil(save1.message)

            var second = first
            second.progress = 1
            second.completedAt = Date(timeIntervalSince1970: 1_800_000_200.555_555_555)
            let save2 = try plan(stored: save1.items, opened: [first, opened], next: second)
            XCTAssertTrue(save2.changed, "the second edit is applied")
            XCTAssertNil(save2.message, "never \"changed on another device\"")
            XCTAssertEqual(try read(save2.items).first?.progress, 1)
        }
    }

    /// Failure before: the list refreshed behind an open Edit form, the save was compared with the refreshed copy, and
    /// the form's older values replaced the other person's change without a word.
    func testAFormOpenWhileSomebodyElseSavesDoesNotReplaceTheirs() throws {
        let opened = deadline(UUID(), "Roof")
        var theirs = opened
        theirs.progress = 0.5
        var mine = opened
        mine.title = "Roof tiles"

        let store = DLStore(items: [opened])
        var edits: [DLDeadlineEdit] = []
        store.onItemsChanged = { _, edit in edits.append(edit) }
        store.replaceAll([theirs]) // The live refresh.
        store.upsert(mine, opened: opened)
        XCTAssertEqual(edits.first?.from, opened, "compared with the copy the form was opened on")

        let result = try plan(stored: try rows([theirs]), opened: [opened], next: mine)
        XCTAssertFalse(result.changed)
        XCTAssertEqual(result.message, notSaved("Roof tiles"))
        XCTAssertEqual(try read(result.items).first?.progress, 0.5)
    }

    /// Failure before: a second press waiting for the first was the whole list from before, so a deadline somebody else
    /// added in between looked deleted, and was.
    func testAWaitingPressSavesItsOwnDeadlineOnly() throws {
        let a = deadline(UUID(), "A", progress: 1), b = deadline(UUID(), "B"), c = deadline(UUID(), "C")
        let store = DLStore(items: [a, b])
        var edits: [DLDeadlineEdit] = []
        store.onItemsChanged = { _, edit in edits.append(edit) }
        store.setProgress(b, to: 50, author: "Dan")
        let edit = try XCTUnwrap(edits.first)
        XCTAssertEqual(edits.count, 1)
        XCTAssertEqual(edit.from, b)

        let result = try plan(stored: try rows([a, b, c]), opened: [b], next: edit.to)
        XCTAssertNil(result.message)
        let saved = try read(result.items)
        XCTAssertEqual(Set(saved.map(\.title)), ["A", "B", "C"])
        XCTAssertEqual(saved.first { $0.title == "B" }?.progress, 0.5)
    }

    /// A first press that did not save is not somebody else's change: the second carries both.
    func testASecondPressAfterAFailedFirstSavesBoth() throws {
        let opened = deadline(UUID(), "A")
        var first = opened
        first.progress = 0.5
        var second = first
        second.isCritical = true
        XCTAssertNotNil(try plan(stored: try rows([opened]), opened: [first], next: second).message)
        let result = try plan(stored: try rows([opened]), opened: [first, opened], next: second)
        XCTAssertNil(result.message)
        let saved = try XCTUnwrap(try read(result.items).first)
        XCTAssertEqual(saved.progress, 0.5)
        XCTAssertTrue(saved.isCritical)
    }

    /// Failure before: when the answer to a save was lost and it ran again, the person was told it was not saved.
    func testASaveAlreadyStoredIsNotRefused() throws {
        let opened = deadline(UUID(), "A")
        var next = opened
        next.progress = 1
        let result = try plan(stored: try rows([next]), opened: [opened], next: next)
        XCTAssertFalse(result.changed)
        XCTAssertNil(result.message)
    }

    func testANewDeadlineIsAdded() throws {
        let result = try plan(stored: try rows([deadline(UUID(), "A")]), opened: [], next: deadline(UUID(), "B"))
        XCTAssertNil(result.message)
        XCTAssertEqual(try read(result.items).map(\.title).sorted(), ["A", "B"])
    }

    func testUntouchedStoredItemsAreWrittenBackAsStored() throws {
        let a = UUID(), b = UUID()
        var storedB = try rows([deadline(b, "B")])[0]
        storedB["webOnlyField"] = "kept"
        var stored: [Any] = try rows([deadline(a, "A")])
        stored.append(storedB)
        stored.append("not a deadline")
        let result = try plan(stored: stored, opened: [deadline(a, "A")], next: deadline(a, "A", progress: 1))
        XCTAssertTrue(result.changed)
        XCTAssertEqual(result.items.count, 3, "a row this app cannot read stays in the list")
        let kept = result.items.compactMap { $0 as? [String: Any] }.first { ($0["id"] as? String)?.lowercased() == key(b) }
        XCTAssertEqual(kept?["webOnlyField"] as? String, "kept")
    }

    private func key(_ id: UUID) -> String { WorkDocumentKeys.storedId(for: id).lowercased() }

    func testDeadlinesUseServerTimeAndNoWholeListOverwrite() throws {
        let backend = try source("Project Planner/FirebaseBackend.swift")
        XCTAssertFalse(backend.contains("mergeDeadlinesFirstWriterWins"))
        let body = try functionBody("runDeadlineSaveTransaction", in: backend)
        XCTAssertTrue(body.contains("db.runTransaction"), "read, merge and write in one transaction")
        XCTAssertTrue(body.contains("FieldValue.serverTimestamp()"))
        XCTAssertFalse(body.contains("Timestamp(date: Date())"))
    }

    // MARK: 5b. Opening Health & Safety saves nothing (RULEBOOK 1.162.0 §39)

    /// Failure before: the first person to open a job's Health & Safety saved every built-in talk into the job, and any
    /// later save of its lists did the same.
    func testTheBuiltInTalksAreListedAndNeverSaved() throws {
        let builtIn = ToolboxTalkLibrary.bundledTalks()
        XCTAssertGreaterThanOrEqual(builtIn.count, 20)
        XCTAssertEqual(ToolboxTalkLibrary.listed(stored: []).map(\.id), builtIn.map(\.id))

        var own = try XCTUnwrap(builtIn.last)
        own.title = "Our own words"
        let listed = ToolboxTalkLibrary.listed(stored: [own])
        XCTAssertEqual(listed.last?.title, "Our own words", "the job's copy is shown as stored")
        XCTAssertEqual(listed.map(\.id), builtIn.map(\.id), "in its usual place, and not listed twice")

        let screen = try source("Project Planner/Views/ProjectHealthSafetyView.swift")
        let load = try functionBody("load", in: screen)
        XCTAssertTrue(load.contains("loadHealthSafetyData"))
        XCTAssertFalse(load.contains("saveHealthSafetyData"))
        XCTAssertFalse(load.contains("saveHealthSafetyChange"))
        XCTAssertFalse(load.contains("saveChange"))
        XCTAssertFalse(screen.contains("data.talks += "))
    }

    /// "My uploads" is newest first. A built-in talk is dated when this phone reads the library, so by date alone it would
    /// beat a manager's upload.
    func testUploadsAreListedFirstAndAnIssuedTalkKeepsItsPlace() throws {
        let builtIn = ToolboxTalkLibrary.bundledTalks()
        func upload(_ id: String, daysAgo: Double) -> HSToolboxTalk {
            HSToolboxTalk(
                id: id, title: id, category: .trade, isGeneral: false, trades: [], purpose: "", keyPoints: [],
                source: .uploaded, ownerOrganizationId: nil, status: .approved, version: 1,
                updatedAt: Date().addingTimeInterval(-daysAgo * 86_400), fileURL: nil
            )
        }
        var issued = builtIn[5]
        issued.updatedAt = Date().addingTimeInterval(86_400)
        let listed = ToolboxTalkLibrary.listed(stored: [issued, upload("OLD", daysAgo: 9), upload("NEW", daysAgo: 1)])
        XCTAssertEqual(ToolboxTalkLibrary.uploadsFirst(listed).map(\.id), ["NEW", "OLD"] + builtIn.map(\.id))
    }

    /// Owner list point 134: "Issue a toolbox talk" opens with no talk chosen. Only the talk whose own Issue button was
    /// pressed is chosen, and it is forgotten when the screen closes.
    func testTheIssueScreenOpensWithNoTalkChosen() throws {
        let screen = try source("Project Planner/Views/ProjectHealthSafetyView.swift")
        XCTAssertTrue(screen.contains("if selectedTalkId == nil { selectedTalkId = preselectedTalkId }"))
        XCTAssertTrue(screen.contains(".sheet(isPresented: $showingIssueSheet, onDismiss: { selectedTalkForIssue = nil })"))
        XCTAssertTrue(screen.contains(".disabled(selectedTalkId == nil || selectedRecipientIds.isEmpty)"))
    }

    // MARK: 6. "Assigned to me" is the rulebook's `tasksAssignedToViewer`

    /// Failure before: the iPhone matched the first `operatives` row on the email only, so a task assigned to the
    /// person's second row was missing from "Assigned to me" while Home and web counted it.
    func testATaskOnTheSecondOperativesRowIsTheViewers() {
        let viewer = LogicFixtures.selfEmployedUser(id: "user-1", email: "ada@example.com")
        let first = LogicFixtures.operative(id: UUID(), email: "ada@example.com")
        let second = LogicFixtures.operative(id: UUID(), email: "Ada@Example.com")
        let other = LogicFixtures.operative(id: UUID(), email: "someone@example.com")
        let mine = ProjectTask(projectId: UUID(), title: "Mine", createdBy: "TEST", assignedOperativeIds: [second.id])
        let theirs = ProjectTask(projectId: UUID(), title: "Theirs", createdBy: "TEST", assignedOperativeIds: [other.id])
        let assigned = TaskAssignmentRulebook.assignedTasks(
            [mine, theirs],
            viewer: viewer,
            organizationUsers: [viewer],
            operatives: [first, second, other],
            managers: []
        )
        XCTAssertEqual(assigned.map(\.id), [mine.id])
        XCTAssertTrue(TaskAssignmentRulebook.isAssigned(mine, viewer: viewer, organizationUsers: [viewer], operatives: [first, second, other], managers: []))
        XCTAssertFalse(TaskAssignmentRulebook.isAssigned(theirs, viewer: viewer, organizationUsers: [viewer], operatives: [first, second, other], managers: []))
        XCTAssertTrue(TaskAssignmentRulebook.assignedTasks([mine], viewer: nil, organizationUsers: [], operatives: [second], managers: []).isEmpty)
    }

    func testTheOwnTaskMatcherIsGone() throws {
        XCTAssertFalse(try source("Project Planner/Models/ProjectTask.swift").contains("func isAssignedToUser("))
        for path in ["Project Planner/Views/TasksDetailView.swift", "Project Planner/Views/ProjectDetailView.swift",
                     "Project Planner/Views/HomeView.swift", "Project Planner/Core/WorkAccess.swift"] {
            XCTAssertFalse(try source(path).contains("isAssignedToUser("), path)
        }
    }

    // MARK: 7. Low

    /// Failure before: with the script silent or the profile not loaded, a manager's Warnings and Daily Overview
    /// showed the whole company (`{ kind: 'all' }`).
    func testTheScopeFailsClosed() {
        let none = CanonicalBusinessEngine.noWarningScope
        XCTAssertNotEqual(none["kind"] as? String, "all")
        XCTAssertEqual((none["personIds"] as? [Any])?.count, 0)
        XCTAssertFalse(CanonicalBusinessEngine.isDailyOverviewRowInScope(none, personIds: ["user-1"], email: "a@example.com"))
        let previousViewer = JobAccessContext.readViewer
        let previousSignedIn = JobAccessContext.signedIn
        defer {
            JobAccessContext.updateSignedIn(previousSignedIn)
            JobAccessContext.updateViewer(previousViewer)
        }
        // Signed in, profile still loading.
        JobAccessContext.updateViewer(nil)
        JobAccessContext.updateSignedIn(true)
        XCTAssertTrue(JobAccessContext.viewerPending)
        let daily = DailyOverviewScopeSupport.scope(users: [], operatives: [])
        XCTAssertNotNil(daily, "nil would mean everyone")
        XCTAssertFalse(DailyOverviewScopeSupport.isRowInScope(daily, personIds: ["user-1"], email: nil))
        XCTAssertNotNil(WarningScopeSupport.scope(bookings: [], managerBookings: [], users: [], operatives: []))
        // Nobody signed in (as in unit tests): nothing to wait for, the unscoped rules apply as before.
        JobAccessContext.updateSignedIn(false)
        XCTAssertFalse(JobAccessContext.viewerPending)
        XCTAssertNil(DailyOverviewScopeSupport.scope(users: [], operatives: []))
    }

    /// RULEBOOK 1.89.0 §34: the job Tasks tile counts with `TaskRulebook.tabCounts` / `tabs(for:)` (the rulebook's
    /// `taskTabKeys`, which calls the same `isTaskOverdue`) instead of calling `isTaskOverdue` directly; the rule is
    /// unchanged — overdue is judged on the organisation day, never the phone's.
    func testTheJobTasksTileUsesTheOrganisationDay() throws {
        let page = try source("Project Planner/Views/ProjectDetailView.swift")
        XCTAssertFalse(page.contains("return cal.startOfDay(for: due) < startOfToday"))
        XCTAssertFalse(page.contains("Calendar.current.startOfDay(for: due)"))
        XCTAssertTrue(page.contains("TaskRulebook.tabCounts(myProjectTasksAfterFilters())"))
        XCTAssertTrue(page.contains("TaskRulebook.tabs(for: $0).contains(.overdue)"))
        // The wrapper reads the organisation zone unless told otherwise (`tabs(for:)` and `sorted`).
        let rules = try source("Project Planner/Core/Rulebook+Tasks.swift")
        let tabsBody = try functionBody("tabs", in: rules)
        XCTAssertTrue(tabsBody.contains("taskTabKeys"))
        XCTAssertTrue(rules.contains("timeZone: String = OrganizationRulebookContext.timeZoneIdentifier"))
        // Behaviour: due 23:00 on 24 Nov in London, checked at 00:30 on 25 Nov London (19:30 on 24 Nov in New York).
        // On the London organisation day it is overdue; on a New York day it would not be.
        let due = Date(timeIntervalSince1970: 1_795_561_200) // 2026-11-24T23:00:00Z
        let now = Date(timeIntervalSince1970: 1_795_566_600) // 2026-11-25T00:30:00Z
        let task = ProjectTask(projectId: UUID(), title: "Fit board", createdBy: "Test", dueDate: due)
        XCTAssertTrue(TaskRulebook.tabs(for: task, now: now, timeZone: "Europe/London").contains(.overdue))
        XCTAssertFalse(TaskRulebook.tabs(for: task, now: now, timeZone: "America/New_York").contains(.overdue))
        XCTAssertEqual(
            TaskRulebook.tabs(for: task, now: now, timeZone: "Europe/London").contains(.overdue),
            CanonicalBusinessEngine.isTaskOverdue(status: task.status.rawValue, dueDate: due, now: now, timeZone: "Europe/London")
        )
    }

    func testTheBookingLoadStartUsesTheOrganisationWeek() throws {
        let body = try functionBody("launchScheduleLowerBound", in: try source("Project Planner/FirebaseBackend.swift"))
        XCTAssertTrue(body.contains("organizationWeekStartDayKey"))
        // 18 Nov 2026 is a Wednesday: its organisation week starts on Monday 16 Nov (London).
        let wednesday = Date(timeIntervalSince1970: 1_795_000_000) // 2026-11-18T11:06:40Z
        XCTAssertEqual(CanonicalBusinessEngine.organizationWeekStartDayKey(containing: wednesday, timeZone: "Europe/London"), "2026-11-16")
    }

    /// Failure before: a save put back after a failed delete lost the copy before the first edit, so the PAYE person
    /// was never told their overtime line reopened.
    func testARequeuedSaveKeepsTheCopyBeforeTheFirstEdit() throws {
        let outbox = OfflineOutboxStore.shared
        let synced = LogicFixtures.booking(on: Date(), slot: .customHours, start: "07:30", end: "18:00")
        var first = synced
        first.workEndTime = "17:00"
        outbox.enqueueSaveBooking(first, changedFields: ["workEndTime"], organizationId: "TEST-ORG", previous: synced)
        let taken = outbox.takeQueuedBookingSaves(bookingId: synced.id)
        XCTAssertTrue(outbox.entries.isEmpty)
        var second = first
        second.workStartTime = "08:00"
        outbox.enqueueSaveBooking(second, changedFields: ["workStartTime"], organizationId: "TEST-ORG", previous: first)
        outbox.requeueBookingSaves(taken.entries)
        XCTAssertEqual(outbox.entries.count, 1)
        let payload = try JSONDecoder().decode(OfflineSaveBookingPayload.self, from: try XCTUnwrap(outbox.entries.first).payload)
        XCTAssertEqual(payload.previousBooking?.workEndTime, "18:00", "the copy the server had before the first edit")
        XCTAssertEqual(payload.booking.workStartTime, "08:00")
    }

    func testAnOfflineDeleteIsComparedInItsOwnCompanysZone() {
        XCTAssertEqual(
            FirebaseBackend.offlineDeleteTimeZone(sameOrganization: true, openTimeZone: "Europe/London", entryCountryCode: .none),
            "Europe/London"
        )
        XCTAssertEqual(
            FirebaseBackend.offlineDeleteTimeZone(sameOrganization: false, openTimeZone: "Europe/London", entryCountryCode: .some("IE")),
            CanonicalBusinessEngine.organizationTimeZoneIdentifier(countryCode: "IE")
        )
        XCTAssertNil(
            FirebaseBackend.offlineDeleteTimeZone(sameOrganization: false, openTimeZone: "Europe/London", entryCountryCode: .none),
            "unknown zone: the fingerprint check is skipped, never run in the wrong zone"
        )
    }

    func testASiteAuditPhotoNeverStoresAGsAddress() throws {
        let body = try functionBody("uploadSiteAuditImage", in: try source("Project Planner/FirebaseBackend.swift"))
        XCTAssertFalse(body.contains("gs://"))
        XCTAssertTrue(body.contains("downloadURLOrRemoveUpload"))
    }

    // MARK: Review of #242

    /// A scan before the signed-in person's profile loads would publish the empty scope as a real "all clear".
    func testWarningsWaitForTheViewer() throws {
        var readiness = WarningInputsReadiness.allLoaded
        XCTAssertTrue(readiness.storeInputsReady)
        readiness.viewerLoaded = false
        XCTAssertEqual(readiness.missing, [.viewer])
        XCTAssertFalse(readiness.storeInputsReady, "no scan publishes before the viewer is known")
        let helper = try source("Project Planner/Core/WarningsRefreshHelper.swift")
        XCTAssertTrue(helper.contains("viewerLoaded: !JobAccessContext.viewerPending"))
        XCTAssertTrue(helper.contains(".jobAccessViewerDidChange"), "a viewer change re-scans")
        XCTAssertTrue(try source("Project Planner/Views/BookLabourFlowView.swift").contains("JobAccessContext.viewerPending"))
        XCTAssertTrue(try source("Project Planner/Views/DailyOverviewView.swift").contains("JobAccessContext.viewerPending"))
    }

    /// The invitation and reset emails no longer report "sent" when `sendEmail` refused them.
    func testEmailFailuresReachManageUsers() throws {
        let backend = try source("Project Planner/FirebaseBackend.swift")
        XCTAssertTrue(backend.contains("invitationId: String, organizationId: String? = nil) async -> String? {"))
        XCTAssertTrue(backend.contains("organizationId: String) async -> String? {"), "the reset link email returns its problem")
        let manage = try source("Project Planner/Views/ManageUsersView.swift")
        // Every resend (the row's, the person's page and its Resend Invitation) takes the problem and shows it.
        XCTAssertEqual(manage.components(separatedBy: "let emailProblem = await userStore.").count - 1, 3)
        XCTAssertEqual(manage.components(separatedBy: "showSignUpEmailResult(problem: emailProblem)").count - 1, 2)
        XCTAssertEqual(manage.components(separatedBy: "❌ The sign-up email was not sent: \\(problem). Please try again.").count - 1, 2)
        XCTAssertTrue(manage.contains("resendEmailMessage = emailProblem.map { \"❌ The email was not sent: \\($0). Please try again.\" }"))
        XCTAssertFalse(manage.contains("\"❌ Failed to send password reset email.\""))
        // Resend invitations are written for the open organisation, never the person's home company.
        XCTAssertFalse(manage.contains("\"organizationId\": user.organizationId"))
        XCTAssertFalse(manage.contains("organizationId: user.organizationId,"))
        XCTAssertFalse(try source("Project Planner/Views/HolidayView.swift").contains("?? userStore.currentUser?.organizationId"))
    }

    func testATimedOutMaterialSendSaysItMayHaveGone() {
        let message = MaterialSendUnconfirmedError.message
        XCTAssertTrue(message.contains("may already have been sent"))
        XCTAssertTrue(message.contains("Pressing Send again is safe"))
        XCTAssertFalse(message.contains("Connect to the internet"))
        XCTAssertTrue(MaterialRequestSendRetry.isTimeout(MaterialRequestEmailError.timedOut))
    }

    /// Web #334 / rulebook 1.54.1: the export email goes to the sign-in email, and the backup is stored under the
    /// uploader's uid so a non-admin's upload is not refused.
    func testTimesheetExportGoesToTheSignInEmailAndIsStoredUnderTheUploader() {
        XCTAssertEqual(TimesheetExportRecipient.email(authEmail: " me@sign.in ", profileEmail: "old@profile.test"), "me@sign.in")
        XCTAssertEqual(TimesheetExportRecipient.email(authEmail: nil, profileEmail: " old@profile.test "), "old@profile.test")
        let stored = CanonicalBusinessEngine.timesheetExportStoragePath(
            organizationId: "ORG-1", fileName: "Ada timesheet.pdf", stampSeconds: 1_800_000_000, uploaderUid: "uid123"
        )
        XCTAssertEqual(stored, "organizations/ORG-1/timesheetExports/uid123_1800000000_Ada_timesheet.pdf")
        let body = try? functionBody("uploadTimesheetExportPDF", in: (try? source("Project Planner/FirebaseBackend.swift")) ?? "")
        XCTAssertTrue(body?.contains("uploaderUid: uid") == true)
        XCTAssertFalse((try? source("Project Planner/FirebaseBackend.swift"))?.contains("timesheetExportPathWithUploader") ?? true, "the stopgap is gone")
    }

    /// Rulebook 1.54.1 hand-off: every row a person causes carries the actor; scheduled rows never do.
    func testNotificationsCarryTheActorExceptScheduledOnes() {
        XCTAssertEqual(FirebaseBackend.notificationActorUserId(type: "task_created", passed: nil, signedInUid: "uid-1"), "uid-1")
        XCTAssertEqual(FirebaseBackend.notificationActorUserId(type: "task_created", passed: "uid-2", signedInUid: "uid-1"), "uid-2")
        for type in ["timesheet_submission_reminder", "deadline_reminder", "deadline_due"] {
            XCTAssertNil(FirebaseBackend.notificationActorUserId(type: type, passed: "uid-1", signedInUid: "uid-1"), type)
        }
        XCTAssertNil(FirebaseBackend.notificationActorUserId(type: "task_created", passed: nil, signedInUid: nil))
    }

    /// Re-review of #242 (a): a save that finishes while a newer edit is queued never puts the older copy back.
    func testAFinishedSaveNeverUndoesANewerEdit() {
        let a = UUID(), b = UUID(), c = UUID()
        let sent = [deadline(a, "A", progress: 0.5), deadline(b, "B")]
        // The save stored A at 0.5 (read back) and someone else added C.
        let saved = [deadline(a, "A", progress: 0.5), deadline(b, "B"), deadline(c, "C")]
        // Meanwhile the person edited A again (0.9) and deleted B — a newer save is queued.
        let onScreen = [deadline(a, "A", progress: 0.9)]
        let screen = DeadlineScreenMerge.screenAfterSave(sent: sent, saved: saved, onScreen: onScreen)
        XCTAssertEqual(screen.first { $0.id == a }?.progress, 0.9, "the newer edit stays")
        XCTAssertNil(screen.first { $0.id == b }, "the newer delete stays")
        XCTAssertNotNil(screen.first { $0.id == c }, "another device's new deadline appears")
        // A failed save puts back only what it sent and the person has not changed since.
        let failed = DeadlineScreenMerge.screenAfterSave(sent: sent, saved: [deadline(a, "A"), deadline(b, "B")], onScreen: sent)
        XCTAssertEqual(failed.first { $0.id == a }?.progress, 0)
        let source = (try? source("Project Planner/Views/ProjectDeadlinesView.swift")) ?? ""
        XCTAssertFalse(source.contains("store.replaceAll(serverBaseItems)"))
        XCTAssertFalse(source.contains("store.replaceAll(result.items)"))
    }

    /// Re-review of #242 (b): the admin-shaped launch placeholder is never the viewer.
    func testTheProvisionalProfileIsNeverTheViewer() throws {
        let access = try source("Project Planner/Core/Rulebook+JobAccess.swift")
        XCTAssertTrue(access.contains("$0.isProvisional ? nil : jobAccessViewer(for: $0)"))
        XCTAssertEqual(JobAccessContext.viewerPendingMessage(isOnline: false), "Your profile hasn't loaded — connect to the internet.")
        XCTAssertEqual(JobAccessContext.viewerPendingMessage(isOnline: true), "Loading your team…")
    }

    /// Re-review of #242 (c): Add User's first email and the menu's password reset report their failures.
    func testFirstInviteEmailAndMenuResetReportFailures() throws {
        XCTAssertTrue(try source("Project Planner/FirebaseBackend.swift").contains("lastInviteEmailProblem = await sendInvitationEmail("))
        XCTAssertTrue(try source("Project Planner/Views/AddUserView.swift").contains("firebaseBackend.lastInviteEmailProblem"))
        XCTAssertFalse(try source("Project Planner/Views/HomeView.swift").contains("try? await firebaseBackend.resetPassword"))
    }
}
