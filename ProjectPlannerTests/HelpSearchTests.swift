import XCTest
@testable import Project_Planner

@MainActor
final class HelpSearchTests: XCTestCase {
    /// A word taken from the keyboard's suggestions ends with a space.
    func testSpacesAroundASearchDoNotHideItsTopics() {
        XCTAssertEqual(HelpCategory.matching("clients"), [.clients])
        XCTAssertEqual(HelpCategory.matching("Clients "), [.clients])
        XCTAssertEqual(HelpCategory.matching(" small works "), [.smallWorks])
        XCTAssertEqual(HelpCategory.matching("  "), HelpCategory.allCases)
        XCTAssertEqual(HelpCategory.matching("zzz"), [])
    }
}
