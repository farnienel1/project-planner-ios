import XCTest
@testable import Project_Planner

/// The send list's success state says whether the email went now or waits in the offline outbox.
/// Before, a request queued with no signal also read "Order placed · Sent to N recipients".
@MainActor
final class MaterialsSendConfirmationCopyTests: XCTestCase {
    func testSentOrderReadsOrderPlaced() {
        let state = MaterialsSendListSheet.SendConfirmationState(requestType: .order, itemCount: 3, recipientCount: 2)
        XCTAssertEqual(MaterialsSendConfirmationView.headline(state), "Order placed")
        XCTAssertEqual(MaterialsSendConfirmationView.detail(state), "Sent to 2 recipients · 3 items")
    }

    func testSentQuoteSingular() {
        let state = MaterialsSendListSheet.SendConfirmationState(requestType: .quote, itemCount: 1, recipientCount: 1)
        XCTAssertEqual(MaterialsSendConfirmationView.headline(state), "Quote sent")
        XCTAssertEqual(MaterialsSendConfirmationView.detail(state), "Sent to 1 recipient · 1 item")
    }

    func testQueuedOrderSaysItWaitsForSignal() {
        let state = MaterialsSendListSheet.SendConfirmationState(
            requestType: .order,
            itemCount: 3,
            recipientCount: 2,
            queuedForSync: true
        )
        XCTAssertEqual(MaterialsSendConfirmationView.headline(state), "Order not sent yet")
        XCTAssertEqual(
            MaterialsSendConfirmationView.detail(state),
            "No signal — it will be emailed to 2 recipients when you're back online · 3 items"
        )
    }

    func testQueuedWhileOnlineSaysTheConnectionDroppedNotNoSignal() {
        let state = MaterialsSendListSheet.SendConfirmationState(
            requestType: .quote,
            itemCount: 1,
            recipientCount: 1,
            queuedForSync: true,
            queuedWhileOnline: true
        )
        XCTAssertEqual(MaterialsSendConfirmationView.headline(state), "Quote not confirmed yet")
        XCTAssertEqual(
            MaterialsSendConfirmationView.detail(state),
            "Not confirmed yet — it will be checked and emailed to 1 recipient automatically · 1 item"
        )
    }

    func testQueuedSendShowsTheNotSentYetWarningAndASentOneDoesNot() {
        let queued = MaterialsSendListSheet.SendConfirmationState(requestType: .order, itemCount: 2, recipientCount: 1, queuedForSync: true)
        let warning = try? XCTUnwrap(MaterialsSendConfirmationView.queuedWarning(queued))
        XCTAssertTrue(warning?.contains("has NOT received this order yet") == true)
        XCTAssertTrue(warning?.contains("Pending sync") == true)
        let online = MaterialsSendListSheet.SendConfirmationState(
            requestType: .quote, itemCount: 2, recipientCount: 1, queuedForSync: true, queuedWhileOnline: true
        )
        XCTAssertTrue(MaterialsSendConfirmationView.queuedWarning(online)?.contains("may not have received this quote yet") == true)
        XCTAssertTrue(MaterialsSendConfirmationView.queuedWarning(online)?.contains("never emailed twice") == true)
        let noId = MaterialsSendListSheet.SendConfirmationState(
            requestType: .quote, itemCount: 2, recipientCount: 1, queuedForSync: true, queuedWhileOnline: true, hasRequestId: false
        )
        XCTAssertFalse(MaterialsSendConfirmationView.queuedWarning(noId)?.contains("never emailed twice") == true)
        let sent = MaterialsSendListSheet.SendConfirmationState(requestType: .order, itemCount: 2, recipientCount: 1)
        XCTAssertNil(MaterialsSendConfirmationView.queuedWarning(sent))
    }

    func testSyncBannerPutsUnsentMaterialEmailsFirst() {
        XCTAssertEqual(OfflineStatusBanner.withUnsentMaterialEmails("2 changes waiting.", count: 0), "2 changes waiting.")
        XCTAssertEqual(
            OfflineStatusBanner.withUnsentMaterialEmails("2 changes waiting.", count: 1),
            "1 material email has NOT been sent yet. 2 changes waiting."
        )
        XCTAssertEqual(
            OfflineStatusBanner.withUnsentMaterialEmails("x", count: 3),
            "3 material emails have NOT been sent yet. x"
        )
    }

    // MARK: An address the email service refused while the others went (owner, 26 Dec, point 2)

    func testARefusedAddressIsNamedAndNotCounted() {
        let record = MaterialSendRecord(
            projectId: UUID(),
            requestType: .order,
            sentBy: "TEST-Ann",
            recipients: [
                MaterialSendRecipientSnapshot(name: "TEST-One", email: "one@example.com", wholesalerName: nil),
                MaterialSendRecipientSnapshot(name: "TEST-Two", email: " Two@Example.com ", wholesalerName: "TEST-Trade"),
            ],
            lines: []
        )
        XCTAssertEqual(record.leavingOut(refused: []), record)
        let kept = record.leavingOut(refused: ["two@example.com"])
        XCTAssertEqual(kept.recipients.map(\.name), ["TEST-One"])
        XCTAssertEqual(kept.id, record.id)

        let state = MaterialsSendListSheet.SendConfirmationState(
            requestType: .order, itemCount: 3, recipientCount: kept.recipients.count, refused: ["two@example.com"]
        )
        XCTAssertEqual(MaterialsSendConfirmationView.detail(state), "Sent to 1 recipient · 3 items")
        XCTAssertEqual(MaterialsSendConfirmationView.refusedLine(state), "Not sent to two@example.com")
        let all = MaterialsSendListSheet.SendConfirmationState(requestType: .order, itemCount: 3, recipientCount: 2)
        XCTAssertNil(MaterialsSendConfirmationView.refusedLine(all))
    }

    /// A send record is written once: both ways of sending take the refused addresses out before they write it.
    func testBothSendPathsLeaveTheRefusedAddressOutBeforeTheRecordIsWritten() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        for path in ["Core/MaterialOfflineService.swift", "Core/OfflineSyncCoordinator.swift"] {
            let text = try String(contentsOf: root.appendingPathComponent("Project Planner/\(path)"), encoding: .utf8)
            let sent = try XCTUnwrap(text.range(of: "refused = try await firebaseBackend.sendMaterialRequest("), path)
            let taken = try XCTUnwrap(text.range(of: "ecord?.leavingOut(refused: refused) {", range: sent.upperBound..<text.endIndex), path)
            XCTAssertNotNil(text.range(of: "saveMaterialSendRecord(", range: taken.upperBound..<text.endIndex), path)
            XCTAssertEqual(text.components(separatedBy: "saveMaterialSendRecord(").count, 2, path)
        }
    }

    /// After an order's email has gone a lost signal leaves no line on "Draft": the phone's own copy answers for the
    /// server, no line ends the marking of the next, and no write is waited for without a limit. A quote is never decided
    /// from that copy: it could take a colleague's "ordered" back.
    func testEveryLineOfASentOrderIsMarkedAlsoWithoutASignal() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: root.appendingPathComponent("Project Planner/FirebaseBackend.swift"), encoding: .utf8)
        func body(from start: String, to end: String) throws -> String {
            let from = try XCTUnwrap(text.range(of: start), start)
            let until = try XCTUnwrap(text.range(of: end, range: from.upperBound..<text.endIndex), end)
            return String(text[from.upperBound..<until.lowerBound])
        }
        let marking = try body(from: "func updateMaterialWorkflowStatuses(", to: "static func materialCatalogueItemInput(")
        XCTAssertFalse(marking.contains("try await docRef.getDocument(source: .server)"))
        let ownCopy = try XCTUnwrap(marking.range(of: "try? await docRef.getDocument(source: .cache)"))
        let ordersOnly = try XCTUnwrap(marking.range(of: "guard requestType == .order else { continue }"))
        XCTAssertLessThan(ordersOnly.lowerBound, ownCopy.lowerBound, "only an order may be decided from the phone's copy")
        let write = try XCTUnwrap(marking.range(of: "try await docRef.updateData("))
        XCTAssertTrue(marking[..<write.lowerBound].hasSuffix("{\n                    "), "written inside the bounded wait")
        XCTAssertNotNil(marking.range(of: "} catch {", range: write.upperBound..<marking.endIndex), "a refused line is caught in the loop")
        let record = try body(from: "func saveMaterialSendRecord(", to: "static func materialSendRecordPayload(")
        XCTAssertTrue(record.contains("FirestoreWriteAck.run { try await ref.setData(stored) }"))
    }
}
