//
//  Rulebook1104Tests.swift
//  RULEBOOK 1.104.0 §5 (web `canonical.test.ts` "1.104.0"): `bookingLeaveConflicts` also matches leave whose `userId` /
//  `operativeId` is one of the person's emails (`personEmailSet`, without case), as older iOS builds stored it. Every
//  answer comes from the packed script through `CanonicalBusinessEngine`; the app only passes the email.
//

import XCTest
@testable import Project_Planner

@MainActor
final class Rulebook1104Tests: XCTestCase {
    private let org = "org-1104"
    private let dayKey = "2026-11-02"

    private func leave(userId: String?, operativeId: String? = nil) throws -> HolidayBooking {
        let day = try XCTUnwrap(CanonicalBusinessEngine.date(fromDayKey: dayKey))
        return HolidayBooking(
            organizationId: org, userId: userId, operativeIdRaw: operativeId,
            startDate: day, endDate: day, startDayKey: dayKey, endDayKey: dayKey,
            status: .approved, timeSlot: .fullDay
        )
    }

    private func conflicts(person: BookingLeaveConflictInputs.Person, holidays: [HolidayBooking], users: [AppUser] = []) throws
        -> [BookingLeaveConflict] {
        let day = try XCTUnwrap(CanonicalBusinessEngine.date(fromDayKey: dayKey))
        return BookingLeaveConflictInputs.conflicts(
            people: [person], dates: [day], holidays: holidays, users: users, policy: .default, timeSlot: "FULL DAY"
        )
    }

    func testRulebookIsAtLeast1104() {
        XCTAssertTrue(CanonicalBusinessEngine.exportNames().contains("personEmailSet"), "the packed script exports 1.104.0")
    }

    /// Leave stored under the person's email (another letter case) is a conflict row; a stranger's email is not.
    func testLeaveStoredUnderThePersonsEmailIsAConflict() throws {
        let rowId = "7D3E4F50-6172-4C83-9D94-B5C6D7E8F901"
        let person = BookingLeaveConflictInputs.Person(id: rowId, userId: nil, operativeIds: [], email: "jo@example.test")
        XCTAssertFalse(try conflicts(person: person, holidays: [leave(userId: "Jo@Example.TEST")]).isEmpty,
                       "leave whose userId is the person's email, in another case")
        XCTAssertFalse(try conflicts(person: person, holidays: [leave(userId: nil, operativeId: "JO@example.test")]).isEmpty,
                       "leave whose operativeId is the person's email")
        XCTAssertTrue(try conflicts(person: person, holidays: [leave(userId: "someone@example.test")]).isEmpty,
                      "a stranger's email is never this person's leave")
    }

    /// Quick Add (week grid) passes the person's email, found from their Operatives row or users document, so leave under
    /// the email reaches the rule even for an Operatives row with no account (not on the roster).
    func testQuickAddPassesTheEmailOfARowWithNoAccount() throws {
        var row = Operative(firstName: "TEST-Jo", lastName: "Nel", email: " jo@example.test ", startDate: Date())
        row.firestoreDocumentId = "7D3E4F50-6172-4C83-9D94-B5C6D7E8F901"
        let email = BookingLeaveConflictItems.email(operativeIds: [row.id], userIds: [], operatives: [row], users: [])
        XCTAssertEqual(email, "jo@example.test")
        let person = BookingLeaveConflictItems.person(operativeIds: [row.id], userIds: [], email: email)
        XCTAssertFalse(try conflicts(person: person, holidays: [leave(userId: "JO@example.test")]).isEmpty)
        // Without the email (before 1.104.0's adoption), nothing ties that leave to the row.
        let withoutEmail = BookingLeaveConflictItems.person(operativeIds: [row.id], userIds: [], email: nil)
        XCTAssertTrue(try conflicts(person: withoutEmail, holidays: [leave(userId: "JO@example.test")]).isEmpty)

        var user = AppUser(id: "uid-jo", email: "jo@example.test", organizationId: org, role: .operative,
                           firstName: "TEST-Jo", surname: "Nel", passwordSet: true)
        user.storedOrganizationId = org
        XCTAssertEqual(BookingLeaveConflictItems.email(operativeIds: [], userIds: ["UID-JO"], operatives: [], users: [user]),
                       "jo@example.test", "a users id, matched without case")
        XCTAssertNil(BookingLeaveConflictItems.email(operativeIds: [], userIds: ["nobody"], operatives: [row], users: [user]))
    }

    func testEveryLeaveConflictCallerPassesAnEmailOrTheRoster() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let detail = try String(contentsOf: root.appendingPathComponent("Project Planner/Views/ProjectDetailView.swift"), encoding: .utf8)
        XCTAssertTrue(detail.contains("email: BookingLeaveConflictItems.email("), "Quick Add passes the person's email")
        let inputs = try String(contentsOf: root.appendingPathComponent("Project Planner/Core/Rulebook+BookingLeaveConflicts.swift"),
                                encoding: .utf8)
        XCTAssertTrue(inputs.contains("\"roster\": RulebookPeople.roster(users)"), "every call carries the users' emails")
    }
}
