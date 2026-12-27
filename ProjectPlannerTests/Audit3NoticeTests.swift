import UserNotifications
import XCTest
@testable import Project_Planner

/// Audit 3 (26 Dec), notifications: who is told, and when this phone rings.
@MainActor
final class Audit3NoticeTests: XCTestCase {
    private func source(_ rel: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Project Planner")
        return try String(contentsOf: root.appendingPathComponent(rel), encoding: .utf8)
    }

    /// The text between `start` and the first `end` after it.
    private func part(from start: String, to end: String, in text: String) throws -> String {
        let from = try XCTUnwrap(text.range(of: start), start)
        let to = try XCTUnwrap(text.range(of: end, range: from.upperBound..<text.endIndex), end)
        return String(text[from.lowerBound..<to.lowerBound])
    }

    // MARK: 1. "You've Been Booked" only for a booking that was kept

    /// RULEBOOK §37 (owner decision P184): a booking kept without a signal still tells the person; a refused one never.
    func testOnlyARefusedBookingTellsNobody() {
        XCTAssertTrue(BookingSaveResult.saved.keepsBooking)
        XCTAssertTrue(BookingSaveResult.queued("Pending sync").keepsBooking)
        XCTAssertFalse(BookingSaveResult.refused("Not allowed").keepsBooking)
    }

    func testBookLabourAndQuickAddAskTheSaveBeforeTelling() throws {
        let labour = try source("Views/BookLabourFlowView.swift")
        let party = try part(from: "private func commitPartyBookings(", to: "private func saveOperativeBooking(", in: labour)
        let asked = try XCTUnwrap(party.range(of: "guard result.keepsBooking else { continue }"))
        let told = try XCTUnwrap(party.range(of: "Task {\n                        await service.notifyBookedUsers(", range: asked.upperBound..<party.endIndex), "on its own task: it never holds up the next person")
        XCTAssertLessThan(asked.lowerBound, told.lowerBound)
        let single = try part(from: "private func saveOperativeBooking(", to: "let finalResult = saveResult", in: labour)
        let kept = try XCTUnwrap(single.range(of: "if saveResult.keepsBooking {"))
        XCTAssertNotNil(single.range(of: "Task {\n                    await service.notifyBookedUsers(", range: kept.upperBound..<single.endIndex), "on its own task: Save never waits for it")
        XCTAssertFalse(labour.contains("await notificationService."), "nothing on this page waits for a notice")
        XCTAssertEqual(labour.components(separatedBy: "notifyBookedUsers(").count - 1, 2, "every notice of this page is asked for above")

        let detail = try source("Views/ProjectDetailView.swift")
        XCTAssertTrue(detail.contains("if saveResult.keepsBooking {\n                Task {\n                    await service.notifyBookedUsers("))
        XCTAssertEqual(detail.components(separatedBy: "notifyBookedUsers(").count - 1, 1)
    }

    /// A notice never holds up what comes after it: the row is Firestore's once written, and the wait for the server ends.
    func testANoticeIsNeverWaitedForWithoutLimit() async throws {
        XCTAssertLessThanOrEqual(FirebaseBackend.noticeAckSeconds(online: true), 10)
        XCTAssertLessThanOrEqual(FirebaseBackend.noticeAckSeconds(online: false), 1)
        let backend = try source("FirebaseBackend.swift")
        let save = try part(from: "    func saveNotification(\n        _ notification: AppNotification,", to: "[FIREBASE SAVE NOTIFICATION OK]", in: backend)
        XCTAssertTrue(save.contains("let ackSeconds = Self.noticeAckSeconds(online: SmartCacheService.lastKnownOnline)"))
        XCTAssertTrue(save.contains("boundedServerRead(ref, timeoutSeconds: ackSeconds)"), "the look for a row that stands already")
        XCTAssertFalse(save.contains("ref.getDocument())"), "no read without a limit")
        XCTAssertTrue(save.contains("FirestoreWriteAck.run(timeoutSeconds: ackSeconds)"))
        XCTAssertEqual(save.components(separatedBy: "ref.setData(").count - 1, 1)
        // What the wait throws when the server stays silent is the error the write takes as "kept".
        do {
            try await FirestoreWriteAck.run(timeoutSeconds: 0.05) { try await Task.sleep(nanoseconds: 1_000_000_000) }
            XCTFail("the wait ends")
        } catch {
            XCTAssertTrue(FirestoreWriteAck.isPendingInSDK(error))
        }
    }

    /// Add materials with several lines: a line's notices hold up neither the next line nor the page.
    func testAddMaterialsDoesNotWaitForItsNotices() throws {
        let page = try part(from: "private func saveAllMaterials()", to: "Feedback.saved(savedCount > 0)", in: source("Views/MaterialsView.swift"))
        XCTAssertTrue(page.contains("Task {\n                        await notifier.notifyMaterialAdded("))
        XCTAssertEqual(page.components(separatedBy: "notifyMaterialAdded(").count - 1, 1)
    }

    /// Notices that go on after the page belong to the company the save was made in, also when another one is open by then.
    func testALateNoticeStaysInItsCompany() throws {
        for page in ["Views/MaterialsView.swift", "Views/MaterialsAddWithCatalogueSheet.swift"] {
            XCTAssertTrue(try source(page).contains("inOrganizationId: organizationId"), page)
        }
        XCTAssertTrue(try source("Core/NotificationService.swift").contains("await saveNotification(notification, organizationId: organizationId)"))
        XCTAssertEqual(try source("Views/BookLabourFlowView.swift").components(separatedBy: "organizationId: bookedIn").count - 1, 2)
        XCTAssertTrue(try source("Views/ProjectDetailView.swift").contains("organizationId: bookedIn"))
    }

    /// An export that did not happen is shown in red, and names no button this page does not have.
    func testAStoppedExportIsShownAsAProblem() {
        for text in ["Failed: no organisation.", PayInputsLoad.historyFailedMessage, TimesheetDraftStore.exportStoppedMessage, TimesheetDraftStore.periodReadFailedMessage] {
            XCTAssertTrue(TimesheetExportMessages.isProblem(text), text)
        }
        XCTAssertFalse(TimesheetExportMessages.isProblem("Exported 2 timesheets."))
    }

    // MARK: 3. The phone's own alerts go with the person and the company

    /// An alert whose person signed out, or whose company was closed, while it was being set is not set.
    func testARefreshFromBeforeASignOutSetsNothingAfterIt() async {
        let alerts = LocalNotificationService.shared
        let before = alerts.alertSession
        alerts.removeAllPendingAlerts()
        XCTAssertNotEqual(alerts.alertSession, before)
        await alerts.scheduleQualificationExpiryOneShot(
            identifier: "deadline.TEST-late.due", title: "TEST", body: "TEST", fireAt: Date().addingTimeInterval(3_600), session: before
        )
        let pending = await UNUserNotificationCenter.current().pendingNotificationRequests()
        XCTAssertFalse(pending.contains { $0.identifier == "deadline.TEST-late.due" })
    }

    func testEverySignOutAndCompanySwitchTakesTheAlertsAway() throws {
        let service = try source("Core/NotificationService.swift")
        let observers = try part(from: "    init() {", to: "    func setFirebaseBackend(", in: service)
        XCTAssertTrue(observers.contains("forName: .userDidSignOut"), "also when Firebase ended the session itself")
        XCTAssertTrue(observers.contains("self?.removeOwnAlerts()"))
        let reset = try part(from: "func resetInbox(clearIconBadge: Bool = false) {", to: "\n    }\n", in: service)
        XCTAssertTrue(reset.contains("removeOwnAlerts()"), "the app's sign-out and a company switch")
        let removal = try part(from: "private func removeOwnAlerts() {", to: "\n    }\n", in: service)
        XCTAssertTrue(removal.contains("pendingScheduledDeadlineNotifications = []"))
        XCTAssertTrue(removal.contains("LocalNotificationService.shared.removeAllPendingAlerts()"))
        // The company just opened gets its own.
        let opened = try part(from: "func discardForOrganizationSwitch() {", to: "\n    }\n", in: service)
        XCTAssertTrue(opened.contains("refreshDailyMaterialCutOffReminder()"))
        XCTAssertTrue(opened.contains("refreshQualificationExpiryReminders()"))
    }

    // MARK: 4. No ring for a deadline finished or moved, nor with the switch off

    private func deadlineRow(_ deadlineId: UUID, _ type: AppNotification.NotificationType, at: Date, id: UUID = UUID()) -> AppNotification {
        AppNotification(id: id, organizationId: "TEST-org", type: type, title: "T", message: "M", userId: "sam", relatedId: deadlineId, createdAt: at)
    }

    func testThePhoneRingsForTheRowsStillToComeAndNoOther() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let (open, finished) = (UUID(), UUID())
        let row = deadlineRow(open, .deadlineDue, at: now.addingTimeInterval(86_400))
        let ringing = deadlineRow(open, .deadlineReminder, at: now.addingTimeInterval(-5))
        let pending = [
            DeadlineLocalNotifications.dueIdentifier(deadlineId: open),
            DeadlineLocalNotifications.reminderIdentifier(deadlineId: open),
            DeadlineLocalNotifications.dueIdentifier(deadlineId: finished),
            "qual-exp-v2-x",
        ]
        func plan(_ rows: [AppNotification], outdated: Set<String> = [], allowed: Bool = true, answered: Bool = true) -> (remove: [String], ring: [AppNotification]) {
            DeadlineLocalNotifications.plan(rows: rows, outdated: outdated, allowed: allowed, answered: answered, pending: pending, now: now)
        }
        // Finished elsewhere: its row is gone, so its alert goes. The one ringing this minute stays, no other kind is touched.
        XCTAssertEqual(plan([row, ringing]).remove, [DeadlineLocalNotifications.dueIdentifier(deadlineId: finished)])
        XCTAssertEqual(plan([row, ringing]).ring, [row])
        // The switch is off: none, whatever the inbox holds.
        XCTAssertEqual(plan([row, ringing], allowed: false).remove, Array(pending.prefix(3)))
        XCTAssertTrue(plan([row, ringing], allowed: false).ring.isEmpty)
        // Nothing read yet (no signal): every alert stays.
        XCTAssertTrue(plan([], answered: false).remove.isEmpty)
        // The phone saw it finished, but its row still stands (only an admin's save takes it back).
        let known = plan([row], outdated: [DeadlineLocalNotifications.rowMark(row)], answered: false)
        XCTAssertEqual(known.remove, [DeadlineLocalNotifications.dueIdentifier(deadlineId: open)])
        XCTAssertTrue(known.ring.isEmpty)
        // Written again for another day under the same id: it is another row and rings.
        let again = deadlineRow(open, .deadlineDue, at: now.addingTimeInterval(172_800), id: row.id)
        XCTAssertEqual(plan([again], outdated: [DeadlineLocalNotifications.rowMark(row)]).ring, [again])
    }

    func testARowFitsItsDeadlineOnlyWhileOpenMineAndForThatDay() throws {
        let due = OrganizationRulebookContext.calendar.startOfDay(for: Date().addingTimeInterval(10 * 86_400))
        var item = DLDeadline(title: "TEST", due: due)
        item.assigneeUserIds = ["SAM"]
        let fireAt = try XCTUnwrap(DeadlineLocalNotifications.dueFireDate(for: item))
        let row = deadlineRow(item.id, .deadlineDue, at: fireAt)
        XCTAssertTrue(DeadlineLocalNotifications.fits(row, item, personIds: ["sam"]))
        XCTAssertFalse(DeadlineLocalNotifications.fits(row, item, personIds: ["pat"]))
        var moved = item
        moved.due = due.addingTimeInterval(3 * 86_400)
        XCTAssertFalse(DeadlineLocalNotifications.fits(row, moved, personIds: ["sam"]))
        var finished = item
        finished.status = .complete
        XCTAssertFalse(DeadlineLocalNotifications.fits(row, finished, personIds: ["sam"]))
    }

    /// Opening one job's Deadlines used to take away the alerts of every other job.
    func testOneJobsDeadlinesLeaveTheAlertsOfOtherJobs() throws {
        let sync = try part(from: "static func sync(items: [DLDeadline]", to: "\n    }\n", in: source("Core/WorkAccess.swift"))
        XCTAssertTrue(sync.contains("await cancelAll(for: items)"))
        XCTAssertFalse(sync.contains("pendingNotificationRequests"))
        XCTAssertTrue(sync.contains("guard allowed,"))
        let settings = try source("Views/SettingsHubSupportViews.swift")
        XCTAssertTrue(settings.contains("await notificationService.refreshDeadlineAlerts()"))
    }

    // MARK: 10. Switches changed elsewhere reach the phone's own alerts

    func testAlertsAreSetAgainOnlyWhenTheStoredSwitchesAreOtherOnes() async {
        let settings = AppSettingsStore()
        var stored = settings.settings.notifications
        stored.preferenceValues = ["qualificationExpiry": true]
        var told = 0
        let observer = NotificationCenter.default.addObserver(forName: .ownNotificationSwitchesDidChange, object: nil, queue: nil) { _ in told += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }

        await settings.takeStoredNotificationSettings(stored)
        XCTAssertEqual(told, 0, "this phone had no switches yet")
        await settings.takeStoredNotificationSettings(stored)
        XCTAssertEqual(told, 0, "the same switches")
        stored.setCanonicalPreference("qualificationExpiry", enabled: false)
        await settings.takeStoredNotificationSettings(stored)
        XCTAssertEqual(told, 1, "switched off on the website")
        XCTAssertFalse(settings.settings.notifications.canonicalPreferenceIsOn("qualificationExpiry"))
    }

    func testTheLiveDocumentBringsTheSwitchesUnlessThisPhonesOwnStillWait() throws {
        let backend = try source("FirebaseBackend.swift")
        let live = try part(from: "func observeCurrentUserDocument(", to: "\n    }\n", in: backend)
        XCTAssertTrue(live.contains("if !fromCache { self?.takeLiveNotificationSwitches("))
        let take = try part(from: "private func takeLiveNotificationSwitches(", to: "\n    }\n", in: backend)
        XCTAssertTrue(take.contains("!OfflineOutboxStore.shared.hasPendingSync(entityId: \"notifications_\\(userId)\")"))
        XCTAssertTrue(take.contains("post(name: .ownNotificationSwitchesRead"))
        let service = try source("Core/NotificationService.swift")
        let again = try part(from: "private func refreshOwnAlerts() async {", to: "\n    }\n", in: service)
        for call in ["refreshDeadlineAlerts()", "refreshDailyMaterialCutOffReminder()", "refreshQualificationExpiryReminders()"] {
            XCTAssertTrue(again.contains(call), call)
        }
        // The page keeps what the person is changing: it reads the settings once, when it opens.
        let page = try source("Views/SettingsHubSupportViews.swift")
        XCTAssertTrue(page.contains("guard !didLoad else { return }\n        draft = appSettings.settings.notifications"))
    }

    // MARK: A second booking of the same day and job is told too

    /// RULEBOOK §13 `bookingCreatedNotices` `bookingIds`: the afternoon after the morning, or booked again after a cancel.
    func testASecondBookingOfTheSameDayAndJobIsANoticeOfItsOwn() {
        func row(_ ids: [String]) -> UUID? {
            CanonicalBusinessEngine.bookingCreatedNotices(
                booked: [RulebookBookedDays(personId: "U-SAM", dayKeys: ["2026-12-28"], bookingIds: ids)],
                booker: ["id": "U-ANN"] as [String: Any],
                roster: ["U-SAM", "U-ANN"].map { ["id": $0, "email": "\($0)@site.test", "isActive": true, "passwordSet": true] as [String: Any] },
                operatives: [], bookedBy: "Ann Test", job: ["id": "TEST-job", "siteName": "TEST"], place: nil
            ).first?.id
        }
        XCTAssertNotNil(row(["B-1"]))
        XCTAssertNotEqual(row(["B-1"]), row(["B-2"]))
        XCTAssertEqual(row(["B-1", "B-2"]), row(["B-2", "B-1"]), "the same save tried again, or sent later")
    }

    /// Each way of booking names the booking it saved, not another one.
    func testEveryBookingScreenPassesTheIdItSavedUnder() throws {
        let labour = try source("Views/BookLabourFlowView.swift")
        XCTAssertEqual(labour.components(separatedBy: "id: bookingId,\n").count - 1, 4, "Replace and a new booking, one person and several")
        XCTAssertEqual(labour.components(separatedBy: "bookingIds: [bookingId]").count - 1, 2)
        let quickAdd = try part(from: "private func commitQuickAdd(", to: "case .managerSiteBookings(let userId, let locationType):\n            let booking", in: source("Views/ProjectDetailView.swift"))
        XCTAssertEqual(quickAdd.components(separatedBy: "id: bookingId,\n").count - 1, 2)
        XCTAssertTrue(quickAdd.contains("bookingIds: [bookingId]"))
        let wizard = try source("Views/ScheduleOperativeView.swift")
        XCTAssertEqual(wizard.components(separatedBy: "createdIdsByOperative[").count - 1, 4, "the three saves, and the notice")
        XCTAssertTrue(try source("Core/NotificationService.swift").contains("bookingIds: [$0.id.uuidString]"), "a manager's booking")
    }

    // MARK: 9. The timesheet reminder carries the server's time

    /// A phone with a wrong clock hid the reminder until that time came round, or put it below older rows. A deadline's
    /// row keeps its own time (RULEBOOK §13 `notificationCreatedAtIsServerTime`).
    func testAReminderDueNowIsWrittenWithTheServerTime() throws {
        func created(at due: Date?) throws -> Any? {
            try XCTUnwrap(CanonicalBusinessEngine.notificationCreateFields(
                organizationId: "TEST-org", type: "timesheet_submission_reminder", title: "t", message: "m", userId: "U",
                actorUserId: nil, relatedId: "2026-12-31", requiresPermission: nil, deepLinkUserId: nil,
                deepLinkWeekStart: nil, dayKey: "2026-12-31", catalogue: nil, createdAt: due,
                serverTimestamp: "SERVER-TIME", storedExists: false
            ))["createdAt"]
        }
        XCTAssertEqual(try created(at: nil) as? String, "SERVER-TIME")
        let due = Date(timeIntervalSince1970: 1_790_000_000)
        XCTAssertEqual(try created(at: due) as? Date, due)
        let service = try source("Core/NotificationService.swift")
        let refresh = try part(from: "private func performTimesheetSubmissionReminderRefresh()", to: "func refreshQualificationExpiryReminders()", in: service)
        XCTAssertTrue(refresh.contains("dueNow: true"))
        XCTAssertEqual(service.components(separatedBy: "dueNow: true").count - 1, 1, "every other scheduled row keeps its own time")
    }

    // MARK: 5. Leave decided on the Tasks page tells the same people

    func testLeaveDecidedOnTheTasksPageTellsTheOtherLineManagersToo() throws {
        let tasks = try source("Views/TasksDetailView.swift")
        let approve = try part(from: "private func approveHolidayRequest(", to: "private func declineHolidayRequest(", in: tasks)
        let decline = try part(from: "private func declineHolidayRequest(", to: "private func notifyDecision(", in: tasks)
        // The request itself and a request to cancel, each way.
        XCTAssertEqual(approve.components(separatedBy: "await tellOtherLineManagers(of: request, actorUserId: uid, actorName: name, actionVerb: \"approved\")").count - 1, 2)
        XCTAssertEqual(decline.components(separatedBy: "await tellOtherLineManagers(of: request, actorUserId: uid, actorName: name, actionVerb: \"declined\")").count - 1, 2)
        XCTAssertFalse(tasks.contains("email.lowercased() =="), "the person is the one the record names, never an email match")
    }

    /// The person's account, by whichever id the leave is filed under; with nobody found, the id on the record.
    func testWhoHearsAboutALeaveDecision() {
        func leave(_ userId: String?, operativeId: UUID? = nil) -> HolidayBooking {
            HolidayBooking(organizationId: "TEST-org", userId: userId, operativeId: operativeId, startDate: Date(), endDate: Date(), status: .approved)
        }
        func told(_ booking: HolidayBooking) -> String? {
            AnnualLeaveApproval.noticeUserId(for: booking, users: [], operatives: [])
        }
        XCTAssertEqual(told(leave(" U-SAM ")), "U-SAM")
        XCTAssertNil(told(leave(" ")))
        XCTAssertNil(told(leave(nil, operativeId: UUID())))
    }

    // MARK: 6. The answer to "cancel my leave" says the same on every app

    func testTheAnswerToARequestToCancelIsTheRulebooks() throws {
        func answer(_ kind: String, askedAt: Double? = 1_767_000_000_000) throws -> LeaveChangedNoticeRow {
            try XCTUnwrap(CanonicalBusinessEngine.leaveChangedNotice("holidayDecisionNotice", input: [
                "holidayId": "TEST-LEAVE", "recipientUserId": "TEST-SAM", "startDayKey": "2026-12-08", "endDayKey": "2026-12-08",
                "timeSlot": "FULL DAY", "person": ["ghost": false], "kind": kind, "decidedByName": "Pat Lee",
                "cancellationRequestedAtMs": askedAt ?? NSNull(),
            ]))
        }
        let accepted = try answer("cancellationApproved")
        XCTAssertEqual(accepted.type, AppNotification.NotificationType.holidayRequestApproved.rawValue)
        XCTAssertEqual(accepted.title, "Annual Leave Cancelled")
        XCTAssertEqual(accepted.message, "Pat Lee accepted your request to cancel annual leave for 8 Dec 2026 (FULL DAY).")
        let refused = try answer("cancellationDeclined")
        XCTAssertEqual(refused.type, AppNotification.NotificationType.holidayRequestDeclined.rawValue)
        XCTAssertEqual(refused.title, "Leave Cancellation Declined")
        XCTAssertEqual(refused.message, "Pat Lee declined your request to cancel annual leave for 8 Dec 2026 (FULL DAY). Your leave still stands.")
        XCTAssertNotEqual(refused.id, try answer("cancellationDeclined", askedAt: 1_767_100_000_000).id, "asked again: told again")
    }

    /// Each page that answers one; leave a manager takes away unasked keeps its own notice.
    func testEveryPageAnswersARequestToCancelInTheSameWords() throws {
        for (page, removals) in [("TasksDetailView", 0), ("HolidayView", 0), ("OperativeAnnualLeaveViews", 2)] {
            let text = try source("Views/\(page).swift")
            for accepted in ["true", "false"] {
                XCTAssertEqual(text.components(separatedBy: "booking: request, accepted: \(accepted), decidedByName:").count - 1, 1, page)
            }
            XCTAssertEqual(text.components(separatedBy: "notifyAnnualLeaveCancelledByManager(").count - 1, removals, page)
        }
        XCTAssertFalse(try source("Core/NotificationService.swift").contains("Annual Leave Kept"))
    }

    // MARK: 12. A notice about a person opens that person

    func testNoticesAboutAPersonNameThem() throws {
        for type in ["operative_created", "operative_deleted", "job_manager_removed"] {
            XCTAssertEqual(CanonicalBusinessEngine.notificationRelatedId(type: type, ids: ["userId": "TEST-U"]), "TEST-U", type)
        }
        let service = try source("Core/NotificationService.swift")
        for (start, end, id) in [
            ("func notifyOperativeDeleted(", "func notifyJobManagerRemoved(", "relatedKey: userId,"),
            ("func notifyJobManagerRemoved(", "func notifyOperativeInvited(", "relatedKey: personId,"),
            ("func notifyOperativeInvited(", "func notifyManagerCreated(", "relatedKey: userId,"),
        ] {
            XCTAssertTrue(try part(from: start, to: end, in: service).contains(id), start)
        }
        // Add user: the new person's own id, not their email, so somebody added again under the same email is told too.
        let add = try source("Views/AddUserView.swift")
        XCTAssertTrue(add.contains("savedPersonId = newUserId"))
        XCTAssertTrue(add.contains("notifyOperativeInvited(\n                        userId: savedPersonId,"))
    }
}
