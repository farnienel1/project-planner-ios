import XCTest
@testable import Project_Planner

/// Code audit of 27 Dec 2026, iPhone data layer: a deleted booking that came back, a booking made without a signal that
/// went, a tapped push that opened another page, a waiting limit that did not work, bookings that stayed away after the
/// signal came back, and older days asked for during launch.
@MainActor
final class Audit4DataLayerTests: XCTestCase {
    private let company = "TEST-org"
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func booking(daysFromStart days: Double, slot: TimeSlot = .fullDay) -> Booking {
        Booking(
            operativeId: UUID(), projectId: UUID(), date: start.addingTimeInterval(days * 86_400), timeSlot: slot, bookedBy: "TEST-admin"
        )
    }

    private var loaded: BookingServerCoverage { BookingServerCoverage(organizationId: company, fromDate: start) }

    // MARK: 1 and 2. The list after a read

    func testTheServersNoneIsTheAnswer() {
        XCTAssertEqual(BookingListReads.shown(answerIsEmpty: true, authoritative: true, newCompany: false, listenerAnsweredSince: false), .answer)
        XCTAssertEqual(BookingListReads.shown(answerIsEmpty: false, authoritative: false, newCompany: false, listenerAnsweredSince: true), .answer)
    }

    func testNoAnswerIsNotNone() {
        XCTAssertEqual(BookingListReads.shown(answerIsEmpty: true, authoritative: false, newCompany: false, listenerAnsweredSince: false), .noAnswer)
        // Another company just opened: nothing kept on this phone is shown.
        XCTAssertEqual(BookingListReads.shown(answerIsEmpty: true, authoritative: false, newCompany: true, listenerAnsweredSince: false), .answer)
    }

    func testANoneOlderThanTheLiveListDoesNotEmptyIt() {
        XCTAssertEqual(BookingListReads.shown(answerIsEmpty: true, authoritative: true, newCompany: false, listenerAnsweredSince: true), .screen)
    }

    func testADeletedBookingDoesNotComeBackFromThisPhone() {
        let deleted = booking(daysFromStart: 3)
        let older = booking(daysFromStart: -30)
        XCTAssertEqual(BookingListReads.phoneCopyAfterNone([deleted, older], askedFrom: start).map(\.id), [older.id], "the days not asked for stay")
        XCTAssertTrue(BookingListReads.phoneCopyAfterNone([deleted, older], askedFrom: nil).isEmpty)
        // And while the server does not answer, a list that was read is newer than the copy on this phone.
        XCTAssertTrue(BookingListReads.withoutAnswer(screen: [], loaded: loaded, organizationId: company, phoneCopy: [deleted]).isEmpty)
    }

    func testWithoutAnAnswerTheCopyGivesWhatWasNeverRead() {
        let kept = booking(daysFromStart: 1)
        let older = booking(daysFromStart: -30)
        let shown = booking(daysFromStart: 2)
        XCTAssertEqual(
            BookingListReads.withoutAnswer(screen: [], loaded: nil, organizationId: company, phoneCopy: [kept]).map(\.id), [kept.id], "first start"
        )
        XCTAssertEqual(
            BookingListReads.withoutAnswer(screen: [shown], loaded: loaded, organizationId: company, phoneCopy: [kept, older]).map(\.id),
            [shown.id, older.id], "a past week"
        )
        XCTAssertEqual(
            BookingListReads.withoutAnswer(screen: [shown], loaded: nil, organizationId: company, phoneCopy: []).map(\.id), [shown.id]
        )
        let whole = BookingServerCoverage(organizationId: company, fromDate: nil)
        XCTAssertEqual(
            BookingListReads.withoutAnswer(screen: [shown], loaded: whole, organizationId: company, phoneCopy: [older]).map(\.id), [shown.id]
        )
        let other = BookingServerCoverage(organizationId: "TEST-other", fromDate: start)
        XCTAssertEqual(
            BookingListReads.withoutAnswer(screen: [], loaded: other, organizationId: company, phoneCopy: [kept]).map(\.id), [kept.id]
        )
    }

    /// Every list a load puts on screen has this phone's waiting changes on it.
    func testEveryListALoadShowsHasTheWaitingChangesOnIt() throws {
        let load = try declaration("    func loadData() {", in: "Core/BookingStore.swift")
        XCTAssertTrue(load.contains("self.bookings = self.withQueuedChanges(firebaseBookings)"))
        XCTAssertFalse(load.contains("self.bookings = firebaseBookings"))
        XCTAssertFalse(load.contains("self.bookings = cached"))
        XCTAssertEqual(load.components(separatedBy: "withQueuedChanges(copy)").count - 1, 2)
        XCTAssertEqual(load.components(separatedBy: "await self.showWithoutAnswer(").count - 1, 2)
        let without = try declaration("    private func showWithoutAnswer(", in: "Core/BookingStore.swift")
        XCTAssertTrue(without.contains("withQueuedChanges(BookingListReads.withoutAnswer("))
        XCTAssertTrue(without.contains("guard discardEpoch == epoch"), "never into another company")
    }

    // MARK: 3. A push tapped with the app closed

    func testATapWaitsForThePersonsOwnProfileAndCompany() {
        func step(_ provisional: Bool?, _ company: String?, tappedBy: String? = "TEST-u1", now: String? = "TEST-u1") -> NotificationDeepLink.WaitingTapStep {
            NotificationDeepLink.waitingTapStep(
                tappedBy: tappedBy, signedInUserId: now, profileIsProvisional: provisional, openOrganizationId: company
            )
        }
        XCTAssertEqual(step(nil, nil), .wait, "launch")
        XCTAssertEqual(step(true, company), .wait, "the stand-in has an admin's rights")
        XCTAssertEqual(step(false, nil), .wait)
        XCTAssertEqual(step(false, company), .open)
        XCTAssertEqual(step(false, company, now: "TEST-u2"), .drop, "somebody else signed in")
        XCTAssertEqual(step(false, company, tappedBy: nil), .drop, "nobody was signed in")
    }

    func testOneTapOpensOnce() {
        defer { NotificationDeepLink.waitingTap = nil }
        func take(_ provisional: Bool) -> [String: Any]? {
            NotificationDeepLink.takeWaitingTap(
                signedInUserId: "TEST-u1", profileIsProvisional: provisional, openOrganizationId: company
            )
        }
        NotificationDeepLink.waitingTap = ("TEST-u1", ["type": "booking_added"])
        XCTAssertNil(take(true))
        XCTAssertEqual(take(false)?["type"] as? String, "booking_added", "kept until then")
        XCTAssertNil(take(false))
        NotificationDeepLink.waitingTap = ("TEST-u2", ["type": "booking_added"])
        XCTAssertNil(take(false))
        XCTAssertNil(NotificationDeepLink.waitingTap)
    }

    func testTheTapIsKeptAndNotSyncedStillOpensItsOwnPage() throws {
        let app = try source("Project_PlannerApp.swift")
        let notSynced = try XCTUnwrap(app.range(of: "OfflineSyncResultNotification.pendingOpen = true"))
        let kept = try XCTUnwrap(app.range(of: "NotificationDeepLink.waitingTap = ("))
        XCTAssertLessThan(notSynced.upperBound, kept.lowerBound)
        XCTAssertTrue(app[notSynced.upperBound..<kept.lowerBound].contains("return"))
        let shell = try source("ContentView.swift")
        XCTAssertTrue(shell.contains(".onAppear { openWaitingNotificationTap() }"))
        XCTAssertTrue(shell.contains(".onChange(of: userStore.currentUser?.isProvisional) { _, _ in openWaitingNotificationTap() }"))
    }

    // MARK: 4. The waiting limit

    private struct Limit: Error {}

    /// A read that takes no notice of being stopped, as Firestore's.
    private func slow(_ seconds: Double, _ answer: String) async -> String {
        await withCheckedContinuation { done in
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { done.resume(returning: answer) }
        }
    }

    func testTheLimitDoesNotWaitForTheRead() async throws {
        let began = Date()
        var stopped: Bool?
        do {
            _ = try await FirestoreWriteAck.answer(timeoutSeconds: 0.2, timeoutError: Limit()) { () -> String in
                let late = await self.slow(1.5, "late")
                stopped = Task.isCancelled
                return late
            }
            XCTFail("the limit passed")
        } catch is Limit {}
        XCTAssertLessThan(Date().timeIntervalSince(began), 1)
        try await Task.sleep(nanoseconds: 1_800_000_000)
        XCTAssertEqual(stopped, true, "a late answer knows that nobody waits for it")
    }

    func testAnAnswerOrARefusalInTimeIsPassedOn() async throws {
        let answer = try await FirestoreWriteAck.answer(timeoutSeconds: 5, timeoutError: Limit()) { await self.slow(0.05, "yes") }
        XCTAssertEqual(answer, "yes")
        do {
            _ = try await FirestoreWriteAck.answer(timeoutSeconds: 5, timeoutError: Limit()) { () -> String in throw URLError(.badURL) }
            XCTFail("refused")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .badURL)
        }
    }

    func testNoServerReadHasALimitThatWaits() throws {
        for path in ["FirebaseBackend.swift", "Core/ProjectStore.swift", "Core/OperativeStore.swift", "Core/FirebaseBackend+OrganizationMembership.swift"] {
            XCTAssertFalse(try source(path).contains("withThrowingTaskGroup("), path)
        }
    }

    // MARK: 5. The signal comes back

    func testBookingsThatWereNotReadAreReadAgainWhenTheSignalReturns() {
        typealias R = BookingSignalReturn
        XCTAssertEqual(R.decide(launched: true, isLoading: false, lastLoadFailed: true, listens: false), .readAgain)
        XCTAssertEqual(R.decide(launched: true, isLoading: false, lastLoadFailed: true, listens: true), .readAgain)
        XCTAssertEqual(R.decide(launched: true, isLoading: false, lastLoadFailed: false, listens: false), .readAgain, "opened from the phone's copy")
        XCTAssertEqual(R.decide(launched: true, isLoading: false, lastLoadFailed: false, listens: true), .nothing)
        XCTAssertEqual(R.decide(launched: true, isLoading: true, lastLoadFailed: false, listens: false), .readAgainIfThisFails)
        XCTAssertEqual(R.decide(launched: false, isLoading: false, lastLoadFailed: true, listens: false), .nothing, "the launch loads them")
    }

    func testBothListsHearThatTheSignalIsBack() throws {
        let shell = try source("ProjectPlannerRootView.swift")
        let online = try XCTUnwrap(shell.range(of: ".onChange(of: smartCache.isOnline)"))
        let after = shell[online.upperBound...].prefix(900)
        XCTAssertTrue(after.contains("openCompanyAgain()"))
        XCTAssertTrue(after.contains("bookingStore.signalReturned()"))
        XCTAssertTrue(after.contains("managerScheduleStore.signalReturned()"))
    }

    // MARK: 7. Older days asked for during launch

    func testOlderDaysAskedForDuringLaunchAreReadAfterIt() {
        func next(
            _ askedDuringLaunch: Bool = true, afterwards: Bool = false, launched: Bool = true, launching: Bool = true,
            read: BookingServerCoverage?, wanted: BookingServerCoverage?
        ) -> BookingFollowUpLoad {
            BookingFollowUpLoad.decide(
                askedMeanwhile: afterwards, askedDuringLaunch: askedDuringLaunch, launched: launched, launching: launching, read: read, wanted: wanted
            )
        }
        let older = BookingServerCoverage(organizationId: company, fromDate: start.addingTimeInterval(-30 * 86_400))
        XCTAssertEqual(next(read: loaded, wanted: older), .afterLaunch)
        XCTAssertEqual(next(read: loaded, wanted: loaded), .none, "the same days are not read twice during launch")
        XCTAssertEqual(next(launching: false, read: loaded, wanted: loaded), .none, "nor when this load outlasts the launch")
        XCTAssertEqual(next(launching: false, read: loaded, wanted: older), .now)
        XCTAssertEqual(next(false, afterwards: true, launching: false, read: loaded, wanted: loaded), .now, "asked after the launch: as before")
        XCTAssertEqual(next(false, read: loaded, wanted: older), .none)
        XCTAssertEqual(next(launched: false, read: loaded, wanted: older), .none, "the launch reads them itself")
    }

    // MARK: Reading the app's own files

    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("Project Planner").appendingPathComponent(path), encoding: .utf8)
    }

    private func declaration(_ start: String, in path: String) throws -> String {
        String(try XCTUnwrap(AddUserSavedDataGuardTests.declaration(startingAt: start, in: try source(path))))
    }
}
