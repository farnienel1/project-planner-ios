import XCTest
@testable import Project_Planner

/// A list that could not be read says so, never that there is nothing in it; a search without a match says that.
final class ListNotReadTests: XCTestCase {
    func testAnEmptyListSaysWhyItIsEmpty() {
        XCTAssertEqual(ListNotRead.title("No wholesalers yet", list: "wholesalers", notRead: false), "No wholesalers yet")
        XCTAssertEqual(ListNotRead.message("Add your first wholesaler.", notRead: false), "Add your first wholesaler.")
        XCTAssertEqual(ListNotRead.title("No wholesalers yet", list: "wholesalers", notRead: true), "Couldn\u{2019}t load wholesalers")
        XCTAssertEqual(ListNotRead.message("Add your first wholesaler.", notRead: true), "Check your connection and try again.")
    }

    func testNothingFromThePhonesOwnCopyIsNotAnAnswer() {
        XCTAssertTrue(ListNotRead.notRead(rows: 0, fromServer: false))
        XCTAssertFalse(ListNotRead.notRead(rows: 0, fromServer: true))
        XCTAssertFalse(ListNotRead.notRead(rows: 3, fromServer: false))
    }

    func testRowsHiddenByTheSearchAreNotMissing() {
        XCTAssertEqual(
            ListNotRead.title("No sub contractors yet", list: "sub contractors", notRead: true, hidden: true),
            "No sub contractors match your search."
        )
        XCTAssertEqual(ListNotRead.message("Add your first sub contractor.", notRead: true, hidden: true), "Try another word.")
    }
}
