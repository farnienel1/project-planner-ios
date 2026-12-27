import XCTest
@testable import Project_Planner

/// RULEBOOK §37 (1.159.0, owner 23 and 24 Dec): Book labour's Start and End wheels go in quarter hours, 00:00 to 23:45,
/// as every other booking screen. They went in half hours, up to 24:00.
@MainActor
final class BookLabourClockWheelTests: XCTestCase {
    func testTheWheelsOfferEveryQuarterHourToQuarterToMidnight() {
        XCTAssertEqual(BookLabourClockWheels.step, 15)
        XCTAssertEqual(BookLabourClockWheels.latest, 23 * 60 + 45)
        XCTAssertEqual(BookLabourClockWheels.minutes.count, 96)
        XCTAssertEqual(BookLabourClockWheels.minutes.first, 0)
        XCTAssertEqual(BookLabourClockWheels.minutes.last, 23 * 60 + 45)
        XCTAssertTrue(BookLabourClockWheels.minutes.contains(7 * 60 + 45))
        XCTAssertFalse(BookLabourClockWheels.minutes.contains(24 * 60))
    }

    func testAFinishStaysOneStepAfterTheStart() {
        XCTAssertEqual(BookLabourClockWheels.startRange(end: 8 * 60).upperBound, 7 * 60 + 45)
        XCTAssertEqual(BookLabourClockWheels.endRange(start: 8 * 60, end: 16 * 60).lowerBound, 8 * 60 + 15)
        let kept = BookLabourClockWheels.kept(start: 8 * 60, end: 8 * 60 + 15)
        XCTAssertEqual(kept.start, 8 * 60)
        XCTAssertEqual(kept.end, 8 * 60 + 15)
    }

    /// A leave cover up to midnight keeps 24:00 while only the start is moved.
    func testAFinishAtMidnightIsKeptUntilItsOwnWheelMoves() {
        let kept = BookLabourClockWheels.kept(start: 20 * 60 + 15, end: 24 * 60)
        XCTAssertEqual(kept.start, 20 * 60 + 15)
        XCTAssertEqual(kept.end, 24 * 60)
        XCTAssertEqual(BookLabourClockWheels.startRange(end: 24 * 60).upperBound, 23 * 60 + 45)
    }

    /// Somebody already booked up to midnight, or past it: the wheel's range ran backwards, which stops the app.
    func testABookingUpToMidnightOrPastItOpensInsideTheDay() {
        for latestEnd in [24 * 60, 26 * 60] {
            let opened = BookLabourClockWheels.kept(start: latestEnd, end: 24 * 60)
            XCTAssertEqual(opened.start, 23 * 60 + 45)
            XCTAssertEqual(opened.end, 24 * 60)
            let ends = BookLabourClockWheels.endRange(start: opened.start, end: opened.end)
            XCTAssertEqual(ends, 24 * 60...24 * 60)
        }
    }

    /// The End wheel shows the finish Save writes. Booked until 23:00, the next hour ends at 24:00: it showed 23:45.
    func testTheEndWheelShowsTheFinishThatIsSaved() {
        for (start, end) in [(23 * 60, 24 * 60), (23 * 60 + 45, 24 * 60), (23 * 60, 23 * 60 + 45), (7 * 60 + 30, 16 * 60)] {
            let range = BookLabourClockWheels.endRange(start: start, end: end)
            XCTAssertTrue(range.contains(end))
            XCTAssertTrue(BookLabourClockWheels.offered(in: range).contains(end))
            XCTAssertEqual(BookLabourClockWheels.offered(in: range).last, end == 24 * 60 ? 24 * 60 : 23 * 60 + 45)
        }
        // The Start wheel never offers midnight.
        XCTAssertEqual(BookLabourClockWheels.offered(in: BookLabourClockWheels.startRange(end: 24 * 60)).last, 23 * 60 + 45)
    }

    /// The page can only hold a pair the rulebook accepts (`customHoursTimesError`).
    func testEveryPairTheWheelsCanHoldIsAccepted() {
        func clock(_ minutes: Int) -> String { String(format: "%02d:%02d", minutes / 60, minutes % 60) }
        for (start, end) in [(0, 15), (7 * 60 + 45, 8 * 60), (23 * 60 + 30, 23 * 60 + 45)] {
            let answer = CanonicalBusinessEngine.callJSON("customHoursTimesError", arguments: [clock(start), clock(end)])
            XCTAssertTrue(answer is NSNull, "\(clock(start)) to \(clock(end))")
        }
    }

    /// Working hours from 07:20: the time has no row, so the wheel showed its first one (00:00). The nearest is shown.
    func testATimeOffTheQuarterHourShowsItsNearestRow() {
        let starts = BookLabourClockWheels.startRange(end: 15 * 60 + 50)
        XCTAssertEqual(BookLabourClockWheels.nearestRow(7 * 60 + 20, in: starts), 7 * 60 + 15)
        XCTAssertEqual(BookLabourClockWheels.nearestRow(7 * 60 + 30, in: starts), 7 * 60 + 30)
        let ends = BookLabourClockWheels.endRange(start: 7 * 60 + 20, end: 15 * 60 + 50)
        XCTAssertEqual(BookLabourClockWheels.nearestRow(15 * 60 + 50, in: ends), 15 * 60 + 45)
        XCTAssertTrue(BookLabourClockWheels.offered(in: ends).contains(BookLabourClockWheels.nearestRow(7 * 60 + 21, in: ends)))
    }
}
