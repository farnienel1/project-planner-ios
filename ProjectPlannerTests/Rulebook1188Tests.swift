import CoreLocation
import FirebaseFirestore
import XCTest
@testable import Project_Planner

/// RULEBOOK 1.188.0 on iOS (web hand-off note v1.188.0): who is told and once each, and the smaller words and figures.
/// Expected values were checked in node against the packed `canonical-business.js`.
@MainActor
final class Rulebook1188Tests: XCTestCase {
    private let open = "TEST-open"
    private let now = Date(timeIntervalSince1970: 1_798_383_900.123)
    private var sent: [[UUID]] = []

    private func user(_ id: String, _ firstName: String, manager: Bool = false) -> AppUser {
        AppUser(
            id: id, email: "\(id.lowercased())@site.example", organizationId: open, role: manager ? .manager : .operative,
            firstName: firstName, surname: "Lee", passwordSet: true,
            permissions: UserPermissions(manager: manager, operativeMode: !manager)
        )
    }

    // MARK: RAMS sent for signatures (point 69)

    private func ramsNotices(
        _ rams: String, to people: [String], signed: [String] = ["U-BOB"], earlierTry: ToolboxAddTry? = nil
    ) throws -> [RulebookToolboxNotice] {
        let ann = user("U-ANN", "Ann", manager: true)
        let roster = RulebookPeople.roster([ann, user("U-BOB", "Bob"), user("U-CAT", "Cat")])
        let stored: [String: Any] = [
            "ramsDocuments": [["id": "R1", "title": "Roof"], ["id": "R2", "title": "Lift"]],
            "issues": [[
                "id": "I1", "talkId": "", "ramsDocumentId": "R1", "recipientUserIds": signed, "status": "awaiting",
                "issuedAt": Timestamp(seconds: 1_798_000_000, nanoseconds: 0),
            ] as [String: Any]],
            "signatures": signed.map { ["id": "S-\($0)", "issueId": "I1", "userId": $0, "status": "pending"] },
        ]
        let write = CanonicalBusinessEngine.toolboxTalkWrite(
            .ramsSignatures(
                issueId: "I9", ramsDocumentId: rams, recipientUserIds: people, sender: RulebookPeople.namedPerson(ann),
                job: RulebookToolboxChange.job(id: "JOB", isSmallWorks: false, siteName: "Station Road", roster: roster),
                now: now, earlierTry: earlierTry
            ),
            stored: stored
        )
        return try XCTUnwrap(write).notices
    }

    func testEachPersonNewlyAskedGetsOneNotice() throws {
        let first = try ramsNotices("R2", to: ["U-BOB", "U-CAT"])
        XCTAssertEqual(first.map(\.userId), ["U-BOB", "U-CAT"])
        XCTAssertEqual(first.first?.title, "RAMS to sign")
        XCTAssertEqual(first.first?.message, "Ann Lee asked you to sign Lift on Station Road.")
        XCTAssertEqual(Set(first.compactMap(\.id)).count, 2)
        XCTAssertEqual(try ramsNotices("R2", to: ["U-BOB", "U-CAT"]).map(\.id), first.map(\.id), "the same rows when pressed again")
        XCTAssertEqual(try ramsNotices("R1", to: ["U-BOB", "U-CAT"]).map(\.userId), ["U-CAT"], "never somebody asked before")
    }

    /// The first press was saved and only its answer was lost: the second still tells the person, under the same id.
    func testASecondPressTellsWhoTheFirstAdded() throws {
        let first = try ramsNotices("R1", to: ["U-CAT"])
        let earlier = ToolboxAddTry(at: now, userIds: ["U-CAT"])
        let again = try ramsNotices("R1", to: ["U-CAT"], signed: ["U-BOB", "U-CAT"], earlierTry: earlier)
        XCTAssertEqual(again.map(\.id), first.map(\.id))
        XCTAssertTrue(try ramsNotices("R1", to: ["U-CAT"], signed: ["U-BOB", "U-CAT"]).isEmpty)
    }

    func testANoticeSurvivesTheTransaction() throws {
        let notice = RulebookToolboxNotice(userId: "U-BOB", title: "RAMS to sign", message: "Sign", relatedId: "JOB", id: UUID())
        let read = try XCTUnwrap(RulebookToolboxNotice(notice.json))
        XCTAssertEqual(read.id, notice.id)
        XCTAssertEqual(read.userId, "U-BOB")
        XCTAssertEqual(read.relatedId, "JOB")
    }

    // MARK: A manager booked by somebody else (point 66)

    func testABookedManagerIsToldNeverTheBooker() throws {
        let roster = RulebookPeople.roster([user("U-ANN", "Ann", manager: true), user("U-BOB", "Bob", manager: true)])
        let rows = CanonicalBusinessEngine.bookingCreatedNotices(
            booked: [
                RulebookBookedDays(personId: "U-BOB", dayKeys: ["2026-12-28", "2026-12-29"]),
                RulebookBookedDays(personId: "U-ANN", dayKeys: ["2026-12-28"]),
            ],
            booker: roster[0], roster: roster, operatives: [], bookedBy: "Ann Lee", job: nil,
            place: ["locationType": "office", "customLocationName": NSNull()]
        )
        XCTAssertEqual(rows.map(\.recipientUserId), ["U-BOB"])
        XCTAssertEqual(rows.first?.title, "You've Been Booked")
        XCTAssertEqual(rows.first?.message, "Ann Lee booked you for Office on 28 Dec 2026, 29 Dec 2026.")
    }

    func testTheBookingsOfOneSaveAreToldTogether() async {
        let wait = ManagerBookedNotice.gatherSeconds
        ManagerBookedNotice.gatherSeconds = 0.2
        defer {
            ManagerBookedNotice.gatherSeconds = wait
            ManagerBookedNotice.sentForTesting = nil
        }
        let told = expectation(description: "told")
        ManagerBookedNotice.sentForTesting = { [weak self] bookings in
            self?.sent.append(bookings.map(\.id))
            told.fulfill()
        }
        let days = [0.0, 1.0].map { day in
            ManagerSiteBooking(
                userId: "U-BOB", date: now.addingTimeInterval(day * 86_400), timeSlot: .fullDay, locationType: .office
            )
        }
        for booking in days { ManagerBookedNotice.saved(booking, organizationId: open) }
        await fulfillment(of: [told], timeout: 5)
        XCTAssertEqual(sent, [days.map(\.id)])
    }

    // MARK: Leave, deadlines, trial

    func testASecondCancellationIsANewNotice() throws {
        func row(_ askedAt: Date) throws -> RulebookNoticeRow {
            try XCTUnwrap(CanonicalBusinessEngine.holidayRequestNotice(
                approverUserId: "U-ANN", holidayId: "H1", requesterName: "Bob Lee", startDate: now, endDate: now,
                cancellation: true, cancellationRequestedAt: askedAt
            ))
        }
        XCTAssertEqual(try row(now).id, try row(now).id)
        XCTAssertNotEqual(try row(now).id, try row(now.addingTimeInterval(5)).id)
    }

    func testTheRowsOfADeadlinesReminder() throws {
        let due = try XCTUnwrap(OrganizationRulebookContext.date(fromDayKey: "2026-12-30"))
        let item = DLDeadline(title: "First fix", due: due, assigneeUserIds: ["U-BOB"], reminderDaysBefore: 2)
        func rows(_ at: Date) -> [RulebookDeadlineReminderRow] {
            CanonicalBusinessEngine.deadlineReminderRowPlan(DeadlineReminderRowsInput(
                organizationId: open, deadline: item.saveDocument, jobName: "Station Road",
                timeZone: OrganizationRulebookContext.timeZoneIdentifier, roster: RulebookPeople.roster([user("U-BOB", "Bob")]),
                catalogue: [], now: at
            ))
        }
        let before = rows(due.addingTimeInterval(-4 * 86_400))
        XCTAssertEqual(before.map(\.isDue), [false, true])
        XCTAssertEqual(before.map(\.userId), ["U-BOB", "U-BOB"])
        XCTAssertEqual(before.last?.message, "Station Road: First fix")
        XCTAssertTrue(rows(due.addingTimeInterval(6 * 86_400)).isEmpty, "never one whose day is over")
    }

    func testAnUnreadCompanyListNeverRefusesATrial() {
        func company(_ id: String, _ created: TimeInterval) -> OrgMembershipSummary {
            OrgMembershipSummary(
                id: id, name: id, roleInOrg: "admin", isTrial: true, trialAccessBlocked: false, subscriptionHasAccess: true,
                createdAt: Date(timeIntervalSince1970: created)
            )
        }
        func refusal(complete: Bool) -> String? {
            OrganizationTrialPolicy.loginBlockMessage(
                organizationId: "LATER", orgData: ["subscriptionStatus": "trial"],
                memberships: [company("LATER", 200), company("FIRST", 100)], membershipsComplete: complete
            )
        }
        XCTAssertNotNil(refusal(complete: true))
        XCTAssertNil(refusal(complete: false))
    }

    func testOfTwoRowsWithOneEmailTheActiveOneIsUsed() {
        var old = LogicFixtures.operative(id: UUID(), email: "bob@site.example")
        old.isActive = false
        let live = LogicFixtures.operative(id: UUID(), email: "Bob@site.example")
        func mine(_ rows: [Operative]) -> UUID? {
            WorkAccess.signedInOperative(email: "bob@site.example", firstName: nil, surname: nil, operatives: rows)?.id
        }
        XCTAssertEqual(mine([old, live]), live.id)
        XCTAssertEqual(mine([old]), old.id)
    }

    // MARK: Part e

    func testLeaveDaysAsTyped() {
        XCTAssertEqual(
            CanonicalBusinessEngine.personLeaveDaysRefusal(typed: "366"),
            "Enter a valid annual leave allowance (a positive number of days, up to 365)."
        )
        XCTAssertNil(CanonicalBusinessEngine.personLeaveDaysRefusal(typed: "28"))
        XCTAssertNil(CanonicalBusinessEngine.personLeaveDaysRefusal(typed: ""))
        XCTAssertEqual(CanonicalBusinessEngine.companyLeaveDays(typed: "28.5").days, 28.5)
        XCTAssertNil(CanonicalBusinessEngine.companyLeaveDays(typed: "0").days)
        XCTAssertNotNil(CanonicalBusinessEngine.companyLeaveDays(typed: "0").message)
    }

    func testAPointTypedAsAnAddress() throws {
        for text in ["51.51278 -0.13805", "(51.51278, -0.13805)"] {
            let point = try XCTUnwrap(SiteMapPlacementRules.coordinatesFromText(text), text)
            XCTAssertEqual(point.latitude, 51.51278)
            XCTAssertEqual(point.longitude, -0.13805)
        }
        XCTAssertNil(SiteMapPlacementRules.coordinatesFromText("12, 14"))
        XCTAssertNil(SiteMapPlacementRules.coordinatesFromText("Flat 1.5, 2 High Street"))
        XCTAssertNil(SiteMapPlacementRules.coordinatesFromText(nil))
    }

    func testFigures() {
        XCTAssertEqual(CanonicalBusinessEngine.siteAuditPhotoCount([["a", ""], ["b"]]), 2)
        XCTAssertEqual(
            CanonicalBusinessEngine.organisationRoleCountsText([user("U-ANN", "Ann", manager: true), user("U-BOB", "Bob")]),
            "0 admins · 1 manager · 1 op"
        )
        func note(_ unread: [String]) -> String? {
            CanonicalBusinessEngine.payrunSnapshotUnreadNote(
                personId: "U-BOB", roster: RulebookPeople.roster([user("U-BOB", "Bob")]), unreadPersonIds: unread
            )
        }
        XCTAssertNil(note([]))
        XCTAssertNil(note(["u-ann"]))
        XCTAssertEqual(note(["u-bob"]), "One timesheet could not be checked for booking changes, so its stored sign-off is shown.")
    }

    // MARK: The talk PDF (point 151)

    func testTheTalkPDFSaysTheJobNumber() throws {
        let talk = HSToolboxTalk(
            id: "T1", title: "Ladders", category: .trade, isGeneral: true, trades: [], purpose: "Why", keyPoints: ["One"],
            source: .uploaded, ownerOrganizationId: nil, status: .approved, version: 1, updatedAt: now, fileURL: nil
        )
        let issue = HSToolboxIssue(
            id: "I1", projectId: UUID(), talkId: "T1", weekCommencing: now, issuedByUserId: "U-ANN", issuedAt: now,
            publishAt: nil, recipientUserIds: ["U-BOB"], status: .awaiting
        )
        let signature = HSToolboxSignature(
            id: "S1", issueId: "I1", userId: "U-BOB", status: .signed, readConfirmed: true, signatureImageBase64: nil,
            signedAt: now, reminderSentAt: nil
        )
        let input = ToolboxTalkPDF.input(
            talk: talk, issue: issue, signatures: [signature], users: [user("U-BOB", "Bob")], jobNumber: "J-100",
            pictureSizes: ["signature:S1": CGSize(width: 300, height: 100)]
        )
        let layout = try XCTUnwrap(CanonicalBusinessEngine.callJSONUncached("toolboxTalkPdfLayout", arguments: [input]) as? [String: Any])
        let data = try JSONSerialization.data(withJSONObject: layout)
        let text = String(decoding: data, as: UTF8.self)
        for word in ["J-100", "Bob Lee", "signature:S1", "Ladders"] { XCTAssertTrue(text.contains(word), word) }
    }
}
