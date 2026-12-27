import XCTest
@testable import Project_Planner

/// What the built app carries: old copies of server files that no page reads stay out, the toolbox talks stay in.
final class AppBundleFilesTests: XCTestCase {
    func testServerFilesAreNotInTheApp() {
        for (name, type) in [("firestore", "rules"), ("storage", "rules"), ("firestore.indexes", "json")] {
            XCTAssertNil(Bundle.main.url(forResource: name, withExtension: type), "\(name).\(type)")
        }
    }

    /// Read when the toolbox talks are filled for the first time.
    func testTheFilesTheAppReadsAreStillThere() {
        XCTAssertNotNil(Bundle.main.url(forResource: "TOOLBOX-TALK-LIBRARY", withExtension: "md"))
        XCTAssertNotNil(Bundle.main.url(forResource: "canonical-business", withExtension: "js"))
    }
}
