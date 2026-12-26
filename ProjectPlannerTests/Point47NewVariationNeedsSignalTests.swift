import XCTest
@testable import Project_Planner

/// Point 47 of the owner's list: a new variation with no signal is refused, as on the website, so two people never get
/// the same VO number. An edit still waits for the signal.
@MainActor
final class Point47NewVariationNeedsSignalTests: XCTestCase {
    /// Kept: releasing a main-actor store at the end of a test crashes this test host (`VariationLogicTests`).
    private static var retained: [AnyObject] = []

    func testAddingAVariationIsOnlineOnly() {
        XCTAssertFalse(OfflinePolicy.isEnabled(.createVariation, isOnline: false))
        XCTAssertTrue(OfflinePolicy.isEnabled(.createVariation, isOnline: true))
        XCTAssertEqual(
            OnlineOnlyActionError(actionId: UnlistedOfflineAction.createVariation.rawValue).localizedDescription,
            "Connect to the internet to change this"
        )
    }

    /// Another phone used VO-002 after this page opened: the number read from the server is refused.
    func testANumberUsedElsewhereMeanwhileIsRefused() {
        let store = VariationStore(parentId: "project-a", parentType: .project)
        Self.retained.append(store)
        store.variations = [LogicFixtures.variation(id: "1", voNumber: "VO-001", sequence: 1)]
        XCTAssertNil(store.newVariationNumberChoice("VO-002", excludingId: "new").error)
        let elsewhere = LogicFixtures.variation(id: "2", voNumber: "VO-002", sequence: 2)
        XCTAssertNotNil(store.newVariationNumberChoice("VO-002", excludingId: "new", alsoStored: [elsewhere]).error)
        // This page's own first save is not somebody else's.
        XCTAssertNil(store.newVariationNumberChoice("VO-002", excludingId: "2", alsoStored: [elsewhere]).error)
    }

    /// Only a new one: an edit is saved as before, with or without a signal.
    func testOnlyANewVariationAsksForTheSignal() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let editor = try String(
            contentsOf: root.appendingPathComponent("Project Planner/Views/Variations/VariationEditorSheet.swift"), encoding: .utf8
        )
        XCTAssertTrue(editor.contains("if voNumberEditable, !OfflinePolicy.isEnabled(.createVariation, isOnline: smartCache.isOnline) {"))
        let asked = try XCTUnwrap(editor.range(of: "storedVariationsOfJob("))
        let checked = try XCTUnwrap(editor.range(of: "alsoStored: stored)"))
        let saved = try XCTUnwrap(editor.range(of: "firebaseBackend.saveVariation(variation, opened: baseline"))
        XCTAssertLessThan(asked.lowerBound, checked.lowerBound)
        XCTAssertLessThan(checked.lowerBound, saved.lowerBound)
    }
}
