import XCTest

/// Apple refuses a store icon with an alpha channel, even when every pixel is solid.
final class AppIconFileTests: XCTestCase {
    func testTheAppIconHasNoAlphaChannel() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let icon = try Data(contentsOf: root.appendingPathComponent("Project Planner/Assets.xcassets/AppIcon.appiconset/ios-icon-A-skyline-1024px.png"))
        // PNG header: width, height, bit depth, colour type (2 is RGB, 6 is RGB with alpha).
        XCTAssertEqual(Array(icon[16..<26]), [0, 0, 4, 0, 0, 0, 4, 0, 8, 2])
    }
}
