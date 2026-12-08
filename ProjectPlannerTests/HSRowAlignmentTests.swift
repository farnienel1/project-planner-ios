import XCTest
import SwiftUI
@testable import Project_Planner

/// Owner request 7 Dec: on H&S → Toolbox → My toolbox talks the buttons must not be stepped. The primary button
/// ("Sign now" / "View signed") is as wide whichever title it shows, and a document row's "No file" takes the View
/// button's width, so the controls beside them sit in the same place on every row.
@MainActor
final class HSRowAlignmentTests: XCTestCase {
    private func size<V: View>(_ view: V) -> CGSize {
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        return renderer.uiImage?.size ?? .zero
    }

    func testToolboxPrimaryTitleIsTheSameSizeSignedOrNot() {
        let titles = ["Sign now", "View signed"]
        let pending = size(HSWidestTitle(title: "Sign now", reserving: titles).font(HSFont.buttonSm))
        let signed = size(HSWidestTitle(title: "View signed", reserving: titles).font(HSFont.buttonSm))
        XCTAssertGreaterThan(pending.width, 0)
        XCTAssertEqual(pending, signed)
        // Without reserving, the two titles differ (the stepped rows the owner reported).
        let bare = size(HSWidestTitle(title: "Sign now").font(HSFont.buttonSm))
        XCTAssertLessThan(bare.width, signed.width)
    }

    func testDocumentRowNoFileTakesTheViewButtonWidth() throws {
        let url = try XCTUnwrap(URL(string: "https://example.test/TEST-rams.pdf"))
        let withFile = size(HSRowFileButton(fileURL: url, identifier: "test.view") { _ in })
        let noFile = size(HSRowFileButton(fileURL: nil, identifier: "test.view") { _ in })
        XCTAssertGreaterThan(withFile.width, 0)
        XCTAssertEqual(withFile.width, noFile.width)
    }
}
