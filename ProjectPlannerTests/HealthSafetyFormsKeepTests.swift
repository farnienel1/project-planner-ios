import XCTest
@testable import Project_Planner

/// The five Health & Safety forms closed before the save had begun: a refused one lost everything typed, the chosen file
/// or the drawn signature, and trying again could publish the same RAMS twice. A form now closes only once it is saved.
final class HealthSafetyFormsKeepTests: XCTestCase {
    private func screen() throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("Project Planner/Views/ProjectHealthSafetyView.swift"), encoding: .utf8)
    }

    private func body(_ start: String, in text: String) throws -> String {
        String(try XCTUnwrap(AddUserSavedDataGuardTests.declaration(startingAt: start, in: text), start))
    }

    func testEachFormClosesOnlyOnceItIsSavedAndSaysWhyNot() throws {
        let screen = try screen()
        let forms = [
            (form: "HSAddRecipientsSheet", save: "onSave", prefix: "hsAddRecipients"),
            (form: "HSSignTalkView", save: "onSubmit", prefix: "hsSignTalk"),
            (form: "HSUploadTalkSheet", save: "onSave", prefix: "hsUploadTalk"),
            (form: "HSRamsUploadSheet", save: "onSave", prefix: "hsRamsUpload"),
            (form: "HSOtherDocumentUploadSheet", save: "onSave", prefix: "hsOtherDocumentUpload"),
        ]
        for (form, save, prefix) in forms {
            let source = try body("private struct \(form): View {", in: screen)
            let pressed = try XCTUnwrap(source.range(of: "isSaving = true"), form)
            let saved = try XCTUnwrap(source.range(of: "saveRefusal = await \(save)(", range: pressed.upperBound..<source.endIndex), form)
            let ended = try XCTUnwrap(source.range(of: "isSaving = false\n", range: saved.upperBound..<source.endIndex), form)
            let closed = try XCTUnwrap(source.range(of: "if saveRefusal == nil { dismiss() }", range: ended.upperBound..<source.endIndex), form)
            XCTAssertFalse(source[..<closed.lowerBound].contains("\n                        dismiss()"), form)
            // A second press while it is being saved does nothing.
            XCTAssertTrue(source[..<pressed.lowerBound].contains("!isSaving else { return }"), form)
            XCTAssertTrue(source.contains("|| isSaving)"), form)
            XCTAssertTrue(source.contains("if isSaving { ProgressView()"), form)
            XCTAssertTrue(source.contains(".hsNotSavedAlert($saveRefusal, identifier: \"\(prefix).notSavedOk\")"), form)
            XCTAssertTrue(source.contains("async -> String?"), form)
        }
    }

    /// The form shows the reason while it is open; closed meanwhile, the page does.
    func testThePageHandsTheReasonToTheOpenForm() throws {
        let screen = try screen()
        for open in [
            "selectedIssueToAddRecipients?.id == issue.id", "selectedIssueToSign?.id == issue.id",
            "selectedRamsToSend?.id == rams.id", "showingUploadTalkSheet", "showingAddRams", "showingAddOtherDoc",
        ] {
            XCTAssertTrue(screen.contains("vm.refusal(formIsOpen: \(open))"), open)
        }
        let refusal = try body("func refusal(formIsOpen: Bool) -> String {", in: screen)
        XCTAssertTrue(refusal.contains("errorMessage = formIsOpen ? nil : reason"))
    }

    /// Nobody hears of people added to a talk or a RAMS that was not saved, and the form does not wait for the notices.
    func testTheNoticesFollowAGoodSaveOnly() throws {
        let screen = try screen()
        for (guarded, notice) in [
            ("guard added.saved else { return vm.refusal(", "Task { await notifyToolboxTalkRecipientsAdded(issue: issue, added: added) }"),
            ("guard issued.saved else { return vm.refusal(", "Task { await notificationService.writeToolboxNotices(issued.notices"),
        ] {
            let refused = try XCTUnwrap(screen.range(of: guarded), guarded)
            XCTAssertNotNil(screen.range(of: notice, range: refused.upperBound..<screen.endIndex), notice)
        }
    }

    /// One document per open form, and its file goes up once.
    func testASecondPressAddsNoSecondDocumentAndSendsNoFileTwice() throws {
        let screen = try screen()
        for (form, id) in [("HSUploadTalkSheet", "newTalkId"), ("HSRamsUploadSheet", "newRamsId"), ("HSOtherDocumentUploadSheet", "newDocumentId")] {
            let source = try body("private struct \(form): View {", in: screen)
            XCTAssertTrue(source.contains("@State private var \(id) = "), form)
            XCTAssertTrue(source.contains("await onSave(\n                                \(id),"), form)
        }
        for name in ["addUploadedTalk", "addRams", "addOtherDoc"] {
            let source = try body("    func \(name)(", in: screen)
            XCTAssertTrue(source.contains("            id: id,\n"), name)
            XCTAssertTrue(source.contains("if let sent = localFileURL.flatMap({ sentFiles[$0] }) {"), name)
            XCTAssertTrue(source.contains("if let localFileURL { sentFiles[localFileURL] = uploadedURL }"), name)
        }
    }

    /// The rulebook writes an id that is stored already no second time, whatever the first press was told.
    func testTheSameUploadIsStoredOnce() throws {
        let upload = HealthSafetyUpload.rams(
            id: "TEST-RAMS-1", title: "TEST-Ceiling grid", trade: "General", reviewDate: nil, attachedDocTitles: [],
            fileURL: "https://example.com/rams.pdf", fileName: "rams.pdf", now: Date(timeIntervalSince1970: 1_800_000_000)
        )
        let first = try XCTUnwrap(CanonicalBusinessEngine.healthSafetyListWrite(.upload(upload), stored: nil))
        let rows = try XCTUnwrap(first.set["ramsDocuments"] as? [[String: Any]])
        XCTAssertEqual(rows.count, 1)
        let second = try XCTUnwrap(CanonicalBusinessEngine.healthSafetyListWrite(.upload(upload), stored: ["ramsDocuments": rows]))
        XCTAssertTrue(second.isEmpty)
    }
}
