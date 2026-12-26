//
//  NotificationService.swift
//  Project Planner
//
//  Created by Assistant on 26/11/2025.
//

import Foundation
import Combine
import UserNotifications
import FirebaseFirestore
import FirebaseAuth
import CryptoKit
#if canImport(UIKit)
import UIKit
#endif

@MainActor
class NotificationService: ObservableObject {
    @Published var notifications: [AppNotification] = []
    @Published var unreadCount: Int = 0
    @Published var bookingToastMessage: String?
    
    private(set) var firebaseBackend: FirebaseBackend?
    private var userStore: UserStore?
    /// The signed-in person's profile (RULEBOOK 1.134.0 row 14: other stores name them in notices with `noticeName`).
    var signedInProfile: AppUser? { userStore?.currentUser }
    private var operativeStore: OperativeStore?
    private var projectStore: ProjectStore?
    private var appSettingsStore: AppSettingsStore?
    private var holidayStore: HolidayStore?
    private var seenBookingNotificationIds: Set<UUID> = []
    private var seenHolidayRequestNotificationKeys: Set<String> = []
    private var seenHolidayDecisionNotificationKeys: Set<String> = []
    private var seenLocalAlertNotificationKeys: Set<String> = []
    private var notificationsListener: ListenerRegistration?
    private var listenerScopeKey: String?
    private var didPrimeNotificationStream = false
    /// Consecutive inbox listener errors. A failed listener is re-attached after a growing delay
    /// so one error does not leave only on-device rows for the rest of the session.
    private var notificationsListenerFailures = 0
    private var hasRequestedLocalNotificationPermission = false
    private var didLoadPersistedLocalAlertDedupKeys = false
    /// FIFO order for dedupe keys — must not use `Set`→`Array` truncation (order is undefined and evicts random keys).
    private var localAlertDedupOrderedKeys: [String] = []
    private var lastProcessedNotificationAt: Date?
    private static let persistedLocalAlertDedupKey = "NotificationService.localAlertDedupKeysV2"
    private static let persistedLastProcessedAtKey = "NotificationService.lastProcessedNotificationAtV1"
    private static let maxPersistedDedupKeys = 400
    private var materialCutoffRefreshTask: Task<Void, Never>?
    /// Deadline reminder/due docs whose `createdAt` is still in the future (inbox hides them until fire time).
    private var pendingScheduledDeadlineNotifications: [AppNotification] = []
    /// Rows still to come of a deadline this phone has seen finished, moved or given to somebody else. Only an admin's
    /// save takes such a row back (`deadlineReminderRowsToDelete`), so until then the phone remembers not to ring for it.
    private var outdatedDeadlineRows: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: Self.outdatedDeadlineRowsKey) ?? []) }
        set { UserDefaults.standard.set(newValue.sorted(), forKey: Self.outdatedDeadlineRowsKey) }
    }
    private static let outdatedDeadlineRowsKey = "NotificationService.outdatedDeadlineRowsV1"
    /// True once the inbox has loaded this session; the app-icon number follows the unread count only then (RULEBOOK 1.79.0).
    private(set) var hasLoadedNotificationsThisSession = false

    /// Test hook only (unit tests): marks the inbox as loaded this session.
    func markInboxLoadedForTesting() { hasLoadedNotificationsThisSession = true }
    private var notificationAuthorizationTask: Task<Bool, Never>?
    private var didLogNotificationAuthorization = false
    /// Sets the app-icon badge to the unread inbox count when the app leaves the foreground (§13).
    private var appBackgroundObserver: NSObjectProtocol?
    /// Drops the inbox listener and rows when the account signs out (`.appDidSignOut`), as web `reset()` does.
    private var signOutObserver: NSObjectProtocol?
    /// Every sign-out, also one Firebase made itself (`.userDidSignOut`): the person's own alerts leave this phone.
    private var ownAlertsSignOutObserver: NSObjectProtocol?
    /// The person's switches were changed on the website or on another phone (`.ownNotificationSwitchesDidChange`).
    private var ownSwitchesObserver: NSObjectProtocol?
    /// True once the ordered inbox query failed with `failed-precondition` (its index is missing): listen to the
    /// unordered query (`userId ==` only) and sort on the device, rather than show an empty inbox (web 1.16.0).
    private var inboxUsesUnorderedQuery = false
    /// The pending listener retry, cancelled on reset so a signed-out or switched session never re-attaches.
    private var notificationsListenerRetryTask: Task<Void, Never>?

    init() {
        #if canImport(UIKit)
        appBackgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.syncAppIconBadgeToUnreadCount()
            }
        }
        #endif
        // Leave requests made offline notify their approvers once the outbox confirms them (§2).
        DeferredLeaveNoticeQueue.shared.attach(self)
        signOutObserver = NotificationCenter.default.addObserver(
            forName: .appDidSignOut,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                // Signed out: nobody's unread count belongs on the icon any more.
                self?.resetInbox(clearIconBadge: true)
            }
        }
        ownAlertsSignOutObserver = NotificationCenter.default.addObserver(
            forName: .userDidSignOut,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.removeOwnAlerts()
            }
        }
        ownSwitchesObserver = NotificationCenter.default.addObserver(
            forName: .ownNotificationSwitchesDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.refreshOwnAlerts()
            }
        }
    }

    func setFirebaseBackend(_ backend: FirebaseBackend) {
        self.firebaseBackend = backend
        loadPersistedLocalAlertDedupKeysIfNeeded()
        loadLastProcessedNotificationDateIfNeeded()
        requestLocalNotificationPermissionIfNeeded()
    }
    
    func setUserStore(_ store: UserStore) {
        self.userStore = store
        store.notificationService = self
        // RULEBOOK 1.33.0: booking edits on this phone send the overtime reopen notice through this service.
        OvertimeReopenNotice.service = self
        BookingCancelledNotice.service = self
    }
    
    func setOperativeStore(_ store: OperativeStore) {
        self.operativeStore = store
    }

    func setProjectStore(_ store: ProjectStore) {
        self.projectStore = store
    }

    func setAppSettingsStore(_ store: AppSettingsStore) {
        self.appSettingsStore = store
    }

    func setHolidayStore(_ store: HolidayStore) {
        self.holidayStore = store
    }

    // MARK: - Recipients (RULEBOOK §13, `notificationRecipients`)

    /// The signed-in account as the recipient rules read it: the actor of every row this app writes
    /// (`actorUserId`). Its sign-in uid counts as one of its ids.
    private var actorPerson: Any {
        let uid = Auth.auth().currentUser?.uid ?? ""
        guard let me = userStore?.currentUser else { return uid }
        var person = RulebookPeople.person(me)
        if !uid.isEmpty, uid != me.id, !me.sameEmailUserIds.contains(uid), !me.formerUserIds.contains(uid) {
            person["sameEmailUserIds"] = me.sameEmailUserIds + [uid]
        }
        return person
    }

    /// The organisation roster for the recipient rules (`RulebookPeople.roster`).
    private var recipientRoster: [[String: Any]] {
        RulebookPeople.roster(userStore?.organizationUsers ?? [])
    }

    /// The operatives catalogue for the recipient rules (`NotificationCataloguePayload`): a booked or assigned
    /// operatives row id resolves to the person's account by its link or email (RULEBOOK 1.16.0 §13).
    private var recipientCatalogue: [[String: Any]] {
        NotificationCataloguePayload.rows(operativeStore?.allOperatives ?? [])
    }

    /// `excludeActor(ids, signed-in user, roster, catalogue)`. RULEBOOK 1.16.0: every id is resolved to the person's
    /// signed-in account (`notificationRecipientAccountId`) inside the rule; an id the roster cannot resolve is dropped.
    /// Empty when the script did not answer: nothing is written.
    private func idsWithoutActor(_ ids: [String]) -> [String] {
        CanonicalBusinessEngine.excludeActor(
            ids: ids,
            actor: actorPerson,
            roster: recipientRoster,
            catalogue: recipientCatalogue
        ) ?? []
    }

    /// Every id of the signed-in person (`personIdSet`), lower case, for "is this row / line manager me" checks.
    private var myIdKeys: Set<String> {
        guard let me = userStore?.currentUser else { return [] }
        var ids = RulebookPeople.ownerIds(for: me, users: userStore?.organizationUsers ?? [])
        if let uid = Auth.auth().currentUser?.uid, !uid.isEmpty { ids.append(uid) }
        return Set(ids.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
    }

    /// True when the row's `userId` is one of the signed-in person's ids (the same test as
    /// `inboxNotificationVisibleToUser`, without the clock).
    private func isAddressedToMe(_ rowUserId: String) -> Bool {
        myIdKeys.contains(rowUserId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    func refreshDailyMaterialCutOffReminder() async {
        materialCutoffRefreshTask?.cancel()
        let task = Task { @MainActor in
            // Coalesce rapid launch/settings churn — only the last call within ~1s should schedule.
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            await performDailyMaterialCutOffReminderRefresh()
            guard !Task.isCancelled else { return }
            await performTimesheetSubmissionReminderRefresh()
        }
        materialCutoffRefreshTask = task
        await task.value
    }

    /// RULEBOOK §13 (`materialCutOffReminderPlan`): everybody whose level is not operative. The level is the
    /// rulebook's (`rosterListKind`), so a person with no level flag reads as a manager and is reminded too.
    static func receivesMaterialCutOffReminder(_ user: AppUser) -> Bool {
        !user.appearsOnOperativesList
    }

    /// RULEBOOK §13 (`qualificationExpiryReminders`): an operative is reminded of their own qualifications, everybody
    /// else of those of the people they line-manage. By the same level.
    static func remindedOfOwnQualifications(_ user: AppUser) -> Bool {
        user.appearsOnOperativesList
    }

    private func performDailyMaterialCutOffReminderRefresh() async {
        guard let userStore, let currentUser = userStore.currentUser else {
            await LocalNotificationService.shared.removeAllMaterialCutOffReminders()
            return
        }
        guard Self.receivesMaterialCutOffReminder(currentUser) else {
            await LocalNotificationService.shared.removeAllMaterialCutOffReminders()
            return
        }

        guard firebaseBackend?.currentOrganization != nil else { return }
        guard let clock = OrgMaterialCutOff.resolve(
            stored: firebaseBackend?.currentOrganization?.settings.materialCutOff,
            organizationLoaded: true
        ) else { return }

        let notificationsEnabled = deliveryAllowed(type: AppNotification.NotificationType.materialOrderCutOff.rawValue)
            && clock.materialOrderCutOff
        guard notificationsEnabled else {
            await LocalNotificationService.shared.removeAllMaterialCutOffReminders()
            return
        }

        await LocalNotificationService.shared.scheduleDailyMaterialCutOffReminder(
            hour: clock.materialCutOffHour,
            minute: clock.materialCutOffMinute,
            includeSaturday: clock.materialCutOffOnSaturday,
            includeSunday: clock.materialCutOffOnSunday
        )
    }

    func refreshTimesheetSubmissionReminders() async {
        await performTimesheetSubmissionReminderRefresh()
    }

    /// Inbox row once the notice is due. The device alert is the FCM send for that id, not a local banner.
    /// Only the signed-in person who already participates in timesheets. The toggle neither adds recipients nor
    /// removes the row; it only stops the push.
    private func performTimesheetSubmissionReminderRefresh() async {
        let noticeType = CanonicalBusinessEngine.timesheetSubmissionNoticeType
            ?? AppNotification.NotificationType.timesheetSubmissionReminder.rawValue
        // RULEBOOK §8: while `privatePay` is on, who takes part depends on the person's own pay profile (the stripped
        // users document reads as self-employed). Nothing is decided — no row written, none removed — before
        // `platformConfig/app` has answered, or while the own record is not confirmed by a finished read (still loading,
        // only the launch cache copy, or a failed read with no good record kept). `UserStore` refreshes this when either
        // changes; the record is the one laid over.
        guard SecuritySwitchContext.hasRead else { return }
        if userStore?.ownPaySettled == false { return }
        guard let user = userStore?.currentUserWithPay, user.isActive, user.participatesInTimesheets() else {
            await LocalNotificationService.shared.removeTimesheetSubmissionReminders()
            return
        }
        // §13: the toggle stops the device push only (`devicePushAllowed`, enforced by the push function for this
        // row); the inbox row is written whatever the toggle says (`notificationShowsInInbox`).
        guard CanonicalBusinessEngine.notificationShowsInInbox(
            prefs: appSettingsStore?.settings.notifications.preferenceValues,
            type: noticeType
        ) else {
            await LocalNotificationService.shared.removeTimesheetSubmissionReminders()
            return
        }
        guard let firebaseBackend,
              let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId else {
            await LocalNotificationService.shared.removeTimesheetSubmissionReminders()
            return
        }
        let invoicing = firebaseBackend.currentOrganization?.settings.invoicing ?? .default
        let calendar = CanonicalBusinessEngine.businessCalendar
        let now = Date()
        var sawAnswer = false
        var notices: [String: CanonicalBusinessEngine.CanonicalTimesheetSubmissionNotice] = [:]
        var dueNow = Set<String>()
        for offset in [0, 14, 28, 42] {
            guard let anchor = calendar.date(byAdding: .day, value: offset, to: now) else { continue }
            guard let rows = CanonicalBusinessEngine.dueTimesheetSubmissionNotices(
                reference: anchor,
                invoicing: invoicing
            ) else { continue }
            sawAnswer = true
            for row in rows {
                notices[row.occurrenceKey] = row
                if offset == 0 { dueNow.insert(row.occurrenceKey) }
            }
        }
        guard sawAnswer else {
            await LocalNotificationService.shared.removeTimesheetSubmissionReminders()
            return
        }
        guard firebaseBackend.currentOrganization?.firestoreDocumentId == organizationId else { return }

        for notice in notices.values {
            guard !notice.title.isEmpty, !notice.message.isEmpty else { continue }
            guard let dedupKey = CanonicalBusinessEngine.timesheetSubmissionNoticeDedupKey(
                organizationId: organizationId,
                paymentDayKey: notice.paymentDayKey,
                runIndex: notice.runIndex,
                userId: user.id
            ) else { continue }
            guard dueNow.contains(notice.occurrenceKey), !notice.message.isEmpty else { continue }
            guard firebaseBackend.currentOrganization?.firestoreDocumentId == organizationId else { return }
            let notification = AppNotification(
                id: syntheticNotificationId(from: dedupKey),
                organizationId: organizationId,
                type: .timesheetSubmissionReminder,
                title: notice.title,
                message: notice.message,
                userId: user.id,
                isRead: false,
                createdAt: Date(),
                deepLinkWeekStart: CanonicalBusinessEngine.date(fromDayKey: notice.paymentDayKey),
                dayKey: notice.paymentDayKey
            )
            await saveNotification(
                notification,
                deliverLocalPush: false,
                preserveExistingReadState: true,
                onlyIfMissing: true,
                stampsActor: false,
                dueNow: true
            )
        }
        await LocalNotificationService.shared.removeTimesheetSubmissionReminders()
    }

    /// Schedules local notifications 3 months, 1 month, 1 week and 1 day before each qualification expiry (09:00).
    /// Operative accounts get reminders for their own linked operative record; each assigned line manager
    /// (`lineManagerUserIds` / legacy `assignedManagerUserId`) gets one set per managed operative.
    func refreshQualificationExpiryReminders() async {
        guard let firebaseBackend,
              firebaseBackend.currentOrganization != nil,
              let userStore,
              let operativeStore,
              let currentUser = userStore.currentUser else {
            await LocalNotificationService.shared.removeQualificationExpiryReminders()
            return
        }

        let session = LocalNotificationService.shared.alertSession
        // Organization users are usually already loaded for Home; avoid a second roster fetch on launch.
        if userStore.organizationUsers.isEmpty {
            await userStore.loadOrganizationUsers()
        }
        let orgUsers = userStore.organizationUsers

        await LocalNotificationService.shared.removeQualificationExpiryReminders()
        let authorized = await LocalNotificationService.shared.requestAuthorization()
        guard authorized else { return }
        guard deliveryAllowed(type: AppNotification.NotificationType.qualificationExpiry.rawValue) else { return }

        let myIds = myIdKeys

        if Self.remindedOfOwnQualifications(currentUser) {
            if let own = qualificationReminderItems(for: currentUser, operatives: operativeStore.allOperatives, roster: orgUsers) {
                await scheduleQualificationExpiryReminders(
                    personKey: own.personKey, personName: currentUser.fullName, items: own.items, audience: .operative, session: session
                )
            }
            return
        }

        var seenPeople: Set<String> = []
        for linked in orgUsers where linked.isActive && linked.hasLineManager {
            // `lineManagerIds(user, roster)`: active line managers with alias ids resolved to the roster row.
            let managers = RulebookRosterSnapshot.lineManagerIds(linked) ?? linked.lineManagerUserIds
            let isMyDirectReport = managers.contains { myIds.contains($0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) }
            guard isMyDirectReport,
                  let report = qualificationReminderItems(for: linked, operatives: operativeStore.allOperatives, roster: orgUsers),
                  seenPeople.insert(report.personKey).inserted else { continue }
            await scheduleQualificationExpiryReminders(
                personKey: report.personKey, personName: linked.fullName.isEmpty ? linked.email : linked.fullName, items: report.items, audience: .lineManager, session: session
            )
        }
    }

    private enum QualificationExpiryReminderAudience {
        case operative
        case lineManager
    }

    /// One qualification reminder: the qualification id, its name and its expiry.
    private struct QualificationReminderItem {
        let qualificationId: String
        let name: String
        let expiry: Date
    }

    /// The person's qualifications with an expiry, once per qualification id (RULEBOOK 1.73.0): their `operatives`
    /// rows (`operativeRowsForPerson`), active rows only, folded by `personQualifications` (active first, then the
    /// fullest). `personKey` names the person by their rows (two users documents of one person share it), so one
    /// qualification is reminded once. Nil when the person has no active row or the script did not answer.
    private func qualificationReminderItems(
        for person: AppUser,
        operatives: [Operative],
        roster: [AppUser]
    ) -> (personKey: String, items: [QualificationReminderItem])? {
        guard let rows = CanonicalBusinessEngine.operativeRowsForPerson(person: person, operatives: operatives, roster: roster) else {
            return nil
        }
        let active = rows.filter(\.isActive)
        guard !active.isEmpty,
              let qualifications = CanonicalBusinessEngine.personQualifications(rows: active, preferredRowId: nil) else {
            return nil
        }
        let personKey = active.map { $0.documentId.lowercased() }.sorted().joined(separator: "+")
        let items = qualifications.compactMap { item -> QualificationReminderItem? in
            guard let expiry = item.expiry else { return nil }
            return QualificationReminderItem(qualificationId: item.id, name: item.name, expiry: expiry)
        }
        return (personKey, items)
    }

    private func scheduleQualificationExpiryReminders(
        personKey: String,
        personName: String,
        items: [QualificationReminderItem],
        audience: QualificationExpiryReminderAudience,
        session: Int
    ) async {
        let now = Date()
        // RULEBOOK §1 (one business time zone) / owner C13 (23 Nov): the reminder days and 09:00 are the
        // organisation's, never the phone's zone.
        let zone = OrganizationRulebookContext.timeZoneIdentifier
        // Same prefix as before: `removeQualificationExpiryReminders` (run first on every refresh) clears every pending
        // reminder with it, so reminders scheduled under the older per-row ids are removed and never doubled.
        let prefix = LocalNotificationService.qualificationExpiryIdentifierPrefix

        for item in items {
            let qualName = item.name.isEmpty ? "Qualification" : item.name
            let expiryFormatted = Self.qualificationExpiryDateText(item.expiry, timeZoneIdentifier: zone)
            for schedule in Self.qualificationReminderSchedule(expiry: item.expiry, now: now, timeZoneIdentifier: zone) {
                let fireAt = schedule.fireAt
                let title = "Qualification expiring in \(schedule.titleWindow)"
                let body: String
                switch audience {
                case .operative:
                    body = "\(qualName) expires on \(expiryFormatted). Please renew before the expiry date."
                case .lineManager:
                    body = "\(personName): \(qualName) expires on \(expiryFormatted)."
                }
                let roleTag = audience == .operative ? "op" : "lm"
                // Keyed by the person and the qualification id (one set per qualification, whichever row holds it).
                let ident = "\(prefix)\(personKey)-\(item.qualificationId.lowercased())-\(schedule.suffix)-\(roleTag)"
                await LocalNotificationService.shared.scheduleQualificationExpiryOneShot(
                    identifier: ident,
                    title: title,
                    body: body,
                    fireAt: fireAt,
                    session: session
                )
            }
        }
    }
    
    /// One qualification expiry reminder: its identifier suffix, the window named in the title and when it fires.
    nonisolated struct QualificationReminderFire: Equatable, Sendable {
        let suffix: String
        let titleWindow: String
        let fireAt: Date
    }

    /// The organisation calendar (Gregorian, `timeZoneIdentifier`, the same shape as `OrganizationRulebookContext.calendar`).
    static func organizationCalendar(timeZoneIdentifier: String) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: timeZoneIdentifier) ?? OrganizationRulebookContext.timeZone
        calendar.locale = Locale(identifier: "en_GB")
        calendar.firstWeekday = 2
        return calendar
    }

    /// Owner C13 (23 Nov), RULEBOOK §1: the reminders for one qualification expiry — 3 months, 1 month, 1 week and
    /// 1 day before the expiry day, each at 09:00 — all in the organisation's time zone, never the phone's. The expiry
    /// day is the organisation-zone day key of the stored expiry (`dayKeyInOrganizationZone`); reminders already past
    /// (`fireAt <= now`) are left out.
    static func qualificationReminderSchedule(
        expiry: Date,
        now: Date,
        timeZoneIdentifier: String
    ) -> [QualificationReminderFire] {
        let cal = organizationCalendar(timeZoneIdentifier: timeZoneIdentifier)
        let key = CanonicalBusinessEngine.dayKeyInOrganizationZone(expiry, timeZone: timeZoneIdentifier)
            ?? CanonicalBusinessEngine.dayKey(for: expiry, calendar: cal)
        let parts = key.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3,
              let expiryDay = cal.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])) else { return [] }
        let windows: [(suffix: String, titleWindow: String, component: Calendar.Component, value: Int)] = [
            ("3m", "3 months", .month, -3),
            ("1m", "1 month", .month, -1),
            ("1w", "1 week", .day, -7),
            ("1d", "1 day", .day, -1),
        ]
        return windows.compactMap { window in
            guard let day = cal.date(byAdding: window.component, value: window.value, to: expiryDay),
                  let fireAt = cal.date(bySettingHour: 9, minute: 0, second: 0, of: day),
                  fireAt > now else { return nil }
            return QualificationReminderFire(suffix: window.suffix, titleWindow: window.titleWindow, fireAt: fireAt)
        }
    }

    /// The expiry date as the reminder text shows it, on the organisation's day (never the phone's): "30 Sept 2026" on
    /// every phone (`englishDayKeyText`, RULEBOOK §1; owner 8 Dec: "Sept").
    static func qualificationExpiryDateText(_ expiry: Date, timeZoneIdentifier: String) -> String {
        if let key = CanonicalBusinessEngine.dayKeyInOrganizationZone(expiry, timeZone: timeZoneIdentifier),
           let text = CanonicalBusinessEngine.callJSON("englishDayKeyText", arguments: [key, "dayShortMonthYear"]) as? String,
           !text.isEmpty {
            return text
        }
        let zone = TimeZone(identifier: timeZoneIdentifier) ?? OrganizationRulebookContext.timeZone
        return expiry.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, timeZone: zone))
    }

    // MARK: - Notification Creation
    
    // RULEBOOK 1.10.0 §13: no ownerless "New Booking Created" row (a row without `userId` is not an inbox row).
    // Booked people are told by `notifyBookedUsers` (`bookingCreatedRecipients`).

    func notifyBookedUsers(
        projectName: String,
        bookedBy: String,
        recipients: [BookedUserRecipient],
        projectId: UUID? = nil,
        catalogue: String? = nil,
        organizationId expectedOrganizationId: String? = nil
    ) async {
        guard let firebaseBackend = firebaseBackend,
              let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId,
              let userStore,
              let operativeStore else { return }
        guard !recipients.isEmpty else { return }
        // 1.33.1: the bookings were saved in `expectedOrganizationId`. If another organisation is open now its roster
        // cannot name these people, so nothing is written there.
        if BookingStore.organizationChanged(captured: expectedOrganizationId, open: organizationId) {
            print("🔥🔥🔥 DEBUG: Booking notices skipped: the organisation changed since the save")
            return
        }
        
        if userStore.organizationUsers.isEmpty {
            await userStore.loadOrganizationUsers()
        }
        
        // RULEBOOK 1.188.0 §13 `bookingCreatedNotices`: one row for each person, never the booker, in the words of the
        // website. Each booked id as stored (operatives row, uid, former or same-email id) resolves to the person's
        // signed-in account inside the rule.
        _ = operativeStore
        var job: [String: Any] = ["siteName": projectName]
        if let projectId {
            let stored = ((projectStore?.projects ?? []) + (projectStore?.smallWorks ?? [])).first { $0.id == projectId }
            job["id"] = stored?.documentId ?? JobKeys.storedJobId(for: projectId)
            if let stored { job["jobNumber"] = stored.jobNumber }
        }
        await writeBookingCreated(
            recipients.map { recipient in
                RulebookBookedDays(
                    personId: Booking.operativeMatchKey(for: recipient.operativeId),
                    dayKeys: recipient.dates.map { CanonicalBusinessEngine.dayKey(for: $0) },
                    bookingIds: recipient.bookingIds.map(\.uuidString)
                )
            },
            bookedBy: bookedBy, job: job, place: nil, catalogue: catalogue, organizationId: organizationId
        )
    }

    /// RULEBOOK 1.188.0 §13 (point 66): the managers of these new manager bookings, all at the same place, are told. Nothing
    /// is sent once another person or company is open.
    func notifyManagersBooked(_ bookings: [ManagerSiteBooking], session: CancelledNoticeSession, organizationId: String) async {
        guard let first = bookings.first else { return }
        if let userStore, userStore.organizationUsers.isEmpty { await userStore.loadOrganizationUsers() }
        guard session.isStill(cancelledNoticeSession),
              organizationIdsMatch(firebaseBackend?.currentOrganization?.firestoreDocumentId, organizationId) else { return }
        let input = CancelledBookingInput(first)
        let known = cancelledBookingJob(input)
        await writeBookingCreated(
            bookings.map {
                RulebookBookedDays(personId: $0.userId, dayKeys: [OrganizationRulebookContext.dayKey($0.date)], bookingIds: [$0.id.uuidString])
            },
            bookedBy: userStore?.currentUser?.noticeName ?? "",
            job: known ?? input.jobId.map { ["id": $0] },
            place: ManagerBookedNotice.place(first).place,
            catalogue: known?["collection"] as? String ?? (input.jobId == nil ? nil : (input.locationType == "small_work" ? "smallWorks" : "projects")),
            organizationId: organizationId
        )
    }

    private func writeBookingCreated(
        _ booked: [RulebookBookedDays],
        bookedBy: String,
        job: [String: Any]?,
        place: [String: Any]?,
        catalogue: String?,
        organizationId: String
    ) async {
        let rows = CanonicalBusinessEngine.bookingCreatedNotices(
            booked: booked, booker: actorPerson, roster: recipientRoster, operatives: recipientCatalogue,
            bookedBy: bookedBy, job: job.map { $0.filter { ["id", "jobNumber", "siteName"].contains($0.key) } }, place: place
        )
        for row in rows {
            await saveNotification(
                AppNotification(
                    id: row.id,
                    organizationId: organizationId,
                    type: .bookingCreated,
                    title: row.title,
                    message: row.message,
                    userId: row.recipientUserId,
                    relatedKey: row.relatedId,
                    dayKey: row.dayKey,
                    catalogue: catalogue
                )
            )
        }
    }
    
    struct BookedUserRecipient {
        let operativeId: UUID
        let dates: [Date]
        /// The bookings of this save for this person, by their own ids.
        let bookingIds: [UUID]
    }
    
    /// Rulebook 1.4.0 §13: a company activity notice (`COMPANY_ACTIVITY_NOTICE_TYPES`) is one row per id from
    /// `companyActivityRecipients(actor, roster)` — the active admins outside operative mode, never the actor —
    /// each with `userId` and `actorUserId` (`saveNotification` stamps it). Never written without `userId`.
    /// `dedupeKey` names the event; each recipient's row id is derived from it.
    private func saveCompanyActivityNotice(
        type: AppNotification.NotificationType,
        title: String,
        message: String,
        detail: String? = nil,
        relatedId: UUID?,
        relatedKey: String? = nil,
        dedupeKey: String
    ) async {
        guard let firebaseBackend = firebaseBackend,
              let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId else { return }
        if let userStore, userStore.organizationUsers.isEmpty {
            await userStore.loadOrganizationUsers()
        }
        // Nil when the script did not answer: nothing is written (never an ownerless row).
        guard let recipientIds = CanonicalBusinessEngine.companyActivityRecipients(
            actor: actorPerson,
            roster: recipientRoster
        ) else { return }
        for recipientId in recipientIds {
            var notification = AppNotification(
                id: syntheticNotificationId(from: "\(dedupeKey)|\(recipientId)"),
                organizationId: organizationId,
                type: type,
                title: title,
                message: message,
                userId: recipientId,
                relatedId: relatedId,
                relatedKey: relatedKey,
                requiresPermission: nil
            )
            notification.detail = detail
            await saveNotification(notification)
        }
    }

    /// RULEBOOK 1.40.0 §4.4, §13: a manual annual-leave adjustment tells every admin (`annual_leave_adjusted`,
    /// `annualLeaveAdjustedRecipients` = `companyActivityRecipients`, never the person who made it). `relatedId` is the
    /// person; tapping opens their annual leave page (`annualLeavePerson`). Copy from `annualLeaveAdjustedNoticeText`.
    func notifyAnnualLeaveAdjusted(personUserId: String, personName: String, actorName: String, days: Double, reason: String, adjustmentId: String) async {
        let text = CanonicalBusinessEngine.annualLeaveAdjustedNoticeText(personName: personName, actorName: actorName, days: days, reason: reason)
        await saveCompanyActivityNotice(
            type: .annualLeaveAdjusted,
            title: text.title,
            message: text.message,
            // Review r306 #10: the reason is the inbox row's detail, never in the pushed message.
            detail: text.detail,
            relatedId: nil,
            relatedKey: personUserId,
            dedupeKey: "annualLeaveAdjusted|\(adjustmentId)"
        )
    }

    func notifyOperativeCreated(operativeId: UUID, operativeName: String, createdBy: String) async {
        await saveCompanyActivityNotice(
            type: .operativeCreated,
            title: "New Operative Created",
            message: "\(createdBy) created a new operative: \(operativeName)",
            relatedId: operativeId,
            dedupeKey: "operativeCreated|\(operativeId.uuidString)"
        )
    }
    
    /// RULEBOOK 1.31.0 §13: an operative was deleted (`operative_deleted`, company activity, never the actor). Copy as
    /// web `lib/stores/userStore.ts` `deleteUser`.
    func notifyOperativeDeleted(userId: String, name: String) async {
        await saveCompanyActivityNotice(
            type: .operativeDeleted,
            title: "Operative deleted",
            message: "\(name) was deleted.",
            relatedId: nil,
            relatedKey: userId,
            // RULEBOOK 1.188.0 §13 (81): every deletion is a new notice, also of somebody who came back under the same login.
            dedupeKey: "operativeDeleted|\(userId)|\(UUID().uuidString)"
        )
    }

    /// RULEBOOK 1.31.0 §11: a person stopped being a manager and was taken off `jobCount` jobs
    /// (`JOB_MANAGER_REMOVED_NOTICE_TYPE`, `jobManagerRemovedNoticeText`).
    func notifyJobManagerRemoved(personId: String, name: String, jobCount: Int) async {
        let text = CanonicalBusinessEngine.jobManagerRemovedNoticeText(name: name, jobCount: jobCount)
        await saveCompanyActivityNotice(
            type: .jobManagerRemoved,
            title: text.title,
            message: text.message,
            relatedId: nil,
            relatedKey: personId,
            dedupeKey: "jobManagerRemoved|\(personId)|\(Int(Date().timeIntervalSince1970))"
        )
    }

    /// RULEBOOK 1.31.0 §13 (owner decision 7): an operative-level person was invited (`operative_created`), by an admin
    /// or a manager with the Operatives permission. Copy and row id as `operativeCreatedNotices`; `userId` is the new
    /// person's own id, which a tap opens.
    func notifyOperativeInvited(userId: String, name: String) async {
        await saveCompanyActivityNotice(
            type: .operativeCreated,
            title: "Operative added",
            message: "\(name) was added as an operative.",
            relatedId: nil,
            relatedKey: userId,
            dedupeKey: "operativeInvited|\(userId)"
        )
    }

    func notifyManagerCreated(managerId: UUID, managerName: String, createdBy: String) async {
        await saveCompanyActivityNotice(
            type: .managerCreated,
            title: "New Manager Created",
            message: "\(createdBy) created a new manager: \(managerName)",
            relatedId: managerId,
            dedupeKey: "managerCreated|\(managerId.uuidString)"
        )
    }
    
    func notifyClientCreated(clientId: UUID, clientName: String, createdBy: String) async {
        await saveCompanyActivityNotice(
            type: .clientCreated,
            title: "New Client Created",
            message: "\(createdBy) added a new client: \(clientName)",
            relatedId: clientId,
            dedupeKey: "clientCreated|\(clientId.uuidString)"
        )
    }
    
    func notifyProjectCreated(projectId: UUID, siteName: String, jobNumber: String, createdBy: String) async {
        let detail = jobNumber.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? siteName
            : "\(jobNumber) · \(siteName)"
        await saveCompanyActivityNotice(
            type: .projectCreated,
            title: "New Project",
            message: "\(createdBy) added a new project: \(detail)",
            relatedId: projectId,
            dedupeKey: "projectCreated|\(projectId.uuidString)"
        )
    }
    
    func notifySmallWorksCreated(smallWorkId: UUID, siteName: String, jobNumber: String, createdBy: String) async {
        let detail = jobNumber.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? siteName
            : "\(jobNumber) · \(siteName)"
        await saveCompanyActivityNotice(
            type: .smallWorksCreated,
            title: "New Small Works",
            message: "\(createdBy) added new small works: \(detail)",
            relatedId: smallWorkId,
            dedupeKey: "smallWorksCreated|\(smallWorkId.uuidString)"
        )
    }

    /// One notification per recipient when a variation is raised on iOS. Web must do the same on its create path — do not also add a Cloud Function or recipients get two.
    /// RULEBOOK §13: `receivesJobNotification` with the job's managers (their accounts, from
    /// `materialOrderRecipients`), then `excludeActor`. `createdByUserId` is the signed-in creator.
    func notifyVariationAdded(
        parentId: UUID,
        parentName: String,
        isSmallWorks: Bool,
        createdByUserId: String,
        jobManagerIds: [UUID] = [],
        variationId: String? = nil
    ) async {
        guard let firebaseBackend = firebaseBackend,
              let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId else { return }
        let users = userStore?.organizationUsers ?? []
        let jobManagerUserIds = MaterialOrderRecipientsRulebook.recipientUserIds(
            jobManagerIds: jobManagerIds.map(\.uuidString),
            managers: operativeStore?.managers ?? [],
            accounts: users,
            adder: nil,
            adderUserId: nil
        ) ?? []
        var candidates: [String] = []
        for user in users {
            guard user.isActive else { continue }
            let notified = CanonicalBusinessEngine.receivesJobNotification(
                userId: user.id,
                role: UserStore.staffAccountRole(for: user),
                assignedManagerUserIds: jobManagerUserIds
            )
            if notified {
                candidates.append(user.id)
            }
        }
        let recipientIds = idsWithoutActor(candidates)
        print("🔥🔥🔥 DEBUG: [VARIATION NOTIFY] creator=\(createdByUserId) recipients=\(recipientIds.count)")
        for userId in recipientIds {
            let notification = AppNotification(
                organizationId: organizationId,
                type: .variationAdded,
                title: "New variation added",
                message: "New variation added to \(parentName)",
                userId: userId,
                // RULEBOOK 1.10.0 §13: `variation_added` carries the variation id (`notificationRelatedIdFor`).
                relatedKey: CanonicalBusinessEngine.callJSON("notificationRelatedIdFor", arguments: ["variation_added", variationId ?? parentId.uuidString]) as? String,
                deepLinkUserId: isSmallWorks ? VariationParentType.smallWork.rawValue : VariationParentType.project.rawValue,
                // RULEBOOK 1.79.0: the job's collection rides along (`notificationDestination` passes it on).
                catalogue: isSmallWorks ? "smallWorks" : "projects"
            )
            await saveNotification(notification)
        }
    }

    /// RULEBOOK §13 `variation_renumbered` (web `applyVariationOrder`): one notice per recipient when the VO tracker's
    /// order changes a number — `receivesJobNotification` with the job's managers, then `excludeActor`; `relatedId` is
    /// the job id (`notificationRelatedIdFor`).
    func notifyVariationRenumbered(
        parentDocumentId: String,
        parentName: String,
        isSmallWorks: Bool,
        actorName: String,
        jobManagerIds: [UUID] = []
    ) async {
        guard let firebaseBackend = firebaseBackend,
              let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId else { return }
        let users = userStore?.organizationUsers ?? []
        let jobManagerUserIds = MaterialOrderRecipientsRulebook.recipientUserIds(
            jobManagerIds: jobManagerIds.map(\.uuidString),
            managers: operativeStore?.managers ?? [],
            accounts: users,
            adder: nil,
            adderUserId: nil
        ) ?? []
        var candidates: [String] = []
        for user in users where user.isActive {
            if CanonicalBusinessEngine.receivesJobNotification(
                userId: user.id,
                role: UserStore.staffAccountRole(for: user),
                assignedManagerUserIds: jobManagerUserIds
            ) {
                candidates.append(user.id)
            }
        }
        let name = parentName.isEmpty ? "this job" : parentName
        for userId in idsWithoutActor(candidates) {
            let notification = AppNotification(
                organizationId: organizationId,
                type: .variationRenumbered,
                title: "Variation numbers updated",
                message: "Variation numbers updated on \(name) by \(actorName)",
                userId: userId,
                relatedKey: CanonicalBusinessEngine.callJSON("notificationRelatedIdFor", arguments: ["variation_renumbered", parentDocumentId]) as? String,
                deepLinkUserId: isSmallWorks ? VariationParentType.smallWork.rawValue : VariationParentType.project.rawValue,
                catalogue: isSmallWorks ? "smallWorks" : "projects"
            )
            await saveNotification(notification)
        }
    }

    func notifyMaterialAdded(
        projectId: UUID,
        siteName: String,
        materialName: String,
        addedByName: String,
        addedByUserId: String?,
        extraRecipientUserIds: [String],
        rulebookRecipientUserIds: [String]? = nil,
        isSmallWorks: Bool? = nil
    ) async {
        guard let firebaseBackend = firebaseBackend,
              let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId else { return }
        // RULEBOOK §13: `materialOrderRecipients` (the job's managers only), then `excludeActor`. There is no
        // "all admins" fallback: a job with no managers, or no answer from the script, notifies nobody.
        guard let rulebookRecipientUserIds else {
            print("🔥🔥🔥 DEBUG: [MATERIAL NOTIFY] materialOrderRecipients did not answer; no notice written (adder=\(addedByUserId ?? "nil"), extra=\(extraRecipientUserIds.count))")
            return
        }
        let recipientIds = idsWithoutActor(rulebookRecipientUserIds)
        guard !recipientIds.isEmpty else { return }
        let trimmedMaterial = materialName.trimmingCharacters(in: .whitespacesAndNewlines)
        let detail = trimmedMaterial.isEmpty ? "a material" : trimmedMaterial
        for userId in recipientIds {
            let notification = AppNotification(
                organizationId: organizationId,
                type: .materialOrderPlaced,
                title: "Material added",
                message: "\(addedByName) added \(detail) on \(siteName).",
                userId: userId,
                // RULEBOOK 1.79.0: the job's stored id and collection — the notice opens that job's Materials.
                relatedKey: JobKeys.storedJobId(for: projectId),
                catalogue: isSmallWorks.map { $0 ? "smallWorks" : "projects" }
            )
            await saveNotification(notification)
        }
    }

    /// Writes one inbox row per recipient when a toolbox talk is issued. The issuer is excluded.
    /// Recipient ids are resolved across same-email accounts so the signed-in phone sees the alert.
    /// `alreadyIssuedUserIds` (RULEBOOK 1.111.0): people added to a talk already issued — only the newly added
    /// people are told (`toolboxTalkAddedRecipients`), never anyone already on the issue.
    func notifyToolboxTalkIssued(
        projectId: UUID,
        siteName: String,
        talkTitle: String,
        issuedByName: String,
        issuedByUserId: String?,
        recipientUserIds: [String],
        issueId: String? = nil,
        jobDocumentId: String? = nil,
        isSmallWorks: Bool? = nil,
        alreadyIssuedUserIds: [String]? = nil
    ) async {
        guard let firebaseBackend = firebaseBackend,
              let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId else { return }
        // `toolboxTalkRecipients`: the chosen people without the issuer (the signed-in user).
        let recipientIds: [String]
        if let alreadyIssuedUserIds {
            recipientIds = CanonicalBusinessEngine.toolboxTalkAddedRecipients(
                currentIds: alreadyIssuedUserIds,
                addedIds: recipientUserIds,
                issuer: actorPerson,
                roster: recipientRoster
            ) ?? []
        } else {
            recipientIds = CanonicalBusinessEngine.toolboxTalkRecipients(
                ids: recipientUserIds,
                issuer: actorPerson,
                roster: recipientRoster
            ) ?? []
        }
        guard !recipientIds.isEmpty else {
            print("🔥🔥🔥 DEBUG: [TOOLBOX NOTIFY] no recipients (issuer=\(issuedByUserId ?? "nil"))")
            return
        }
        let trimmedTitle = talkTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let detail = trimmedTitle.isEmpty ? "a toolbox talk" : trimmedTitle
        let site = siteName.trimmingCharacters(in: .whitespacesAndNewlines)
        let place = site.isEmpty ? "a job" : site
        // RULEBOOK 1.79.0: the row names the job (its stored id), not the talk's issue id.
        let passedJobId = jobDocumentId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let storedJobId = passedJobId.isEmpty ? JobKeys.storedJobId(for: projectId) : passedJobId
        for userId in recipientIds {
            let notification = AppNotification(
                organizationId: organizationId,
                type: .toolboxTalkIssued,
                title: "Toolbox talk issued",
                message: "\(issuedByName) issued \(detail) on \(place).",
                userId: userId,
                // RULEBOOK 1.79.0 §13: `toolbox_talk_issued` names the job the talk is on — its stored id — with the
                // job's collection, so the notice opens that job's Health & safety (`notificationRelatedIdFor`).
                relatedKey: CanonicalBusinessEngine.callJSON("notificationRelatedIdFor", arguments: ["toolbox_talk_issued", storedJobId]) as? String
                    ?? storedJobId,
                catalogue: isSmallWorks.map { $0 ? "smallWorks" : "projects" }
            )
            await saveNotification(notification)
        }
    }
    
    /// The rows `ramsSignatureWrite` gives for a press of "Send for signatures" (RULEBOOK 1.188.0 §39, point 69), written
    /// as they are, each once at its own id. Called only once the save went through.
    func writeToolboxNotices(_ notices: [RulebookToolboxNotice], isSmallWorks: Bool) async {
        guard let organizationId = firebaseBackend?.currentOrganization?.firestoreDocumentId else { return }
        var written = Set<UUID>()
        for notice in notices {
            guard let id = notice.id, written.insert(id).inserted else { continue }
            await saveNotification(
                AppNotification(
                    id: id,
                    organizationId: organizationId,
                    type: .toolboxTalkIssued,
                    title: notice.title,
                    message: notice.message,
                    userId: notice.userId,
                    relatedKey: notice.relatedId,
                    catalogue: isSmallWorks ? "smallWorks" : "projects"
                ),
                onlyIfMissing: true
            )
        }
    }

    /// Notifies the admins (`companyActivityRecipients`, never the person who dismissed it) when a warning is
    /// dismissed. Appears in their notification centre. RULEBOOK 1.149.0 §5 `warningRemovedNotice`: its words, the
    /// warning's own key, and one row per dismissal, so a retry never tells an admin twice.
    /// `request` is the card's `warningDismissRequest` (`Warning.dismissRequest`).
    func notifyWarningRemoved(request: [String: Any], removedBy: String) async {
        guard let notice = CanonicalBusinessEngine.warningRemovedNotice(actorName: removedBy, request: request) else { return }
        await saveCompanyActivityNotice(
            type: .warningRemoved,
            title: notice.title,
            message: notice.message,
            relatedId: nil,
            relatedKey: notice.relatedId,
            dedupeKey: notice.dedupeKey ?? "warningRemoved|\(UUID().uuidString)"
        )
    }
    
    /// RULEBOOK 1.10.0 §13 `task_completed`: `taskCompletedRecipients(task, completer, roster)` — the task's creator
    /// (`createdByUserId`, else the one active person named `createdBy`), never the person who completed it.
    func notifyTaskCompleted(task: ProjectTask, completedBy: String) async {
        guard let firebaseBackend = firebaseBackend,
              let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId else { return }
        let users = userStore?.organizationUsers ?? []
        let completer: Any
        if let me = userStore?.currentUser {
            completer = RulebookPeople.person(me)
        } else {
            completer = firebaseBackend.currentUser?.uid ?? ""
        }
        var roster = RulebookPeople.roster(users)
        for (index, user) in users.enumerated() where index < roster.count {
            roster[index]["firstName"] = user.firstName
            roster[index]["surname"] = user.surname
        }
        // RULEBOOK 1.134.0 §13 (row 14, web `taskNotices.ts`): the stored completer name, else `noticePersonName` of the
        // signed-in person — never "Someone" when there is an email.
        let trimmedCompletedBy = completedBy.trimmingCharacters(in: .whitespacesAndNewlines)
        let completedByName = trimmedCompletedBy.isEmpty
            ? (userStore?.currentUser?.noticeName ?? CanonicalBusinessEngine.noticePersonUnknownName)
            : completedBy
        let rows = CanonicalBusinessEngine.taskCompletedNotices(
            taskId: task.id.uuidString,
            title: task.title,
            createdBy: task.createdBy,
            createdByUserId: task.createdByUserId,
            completedBy: completedByName,
            actor: completer,
            roster: roster
        )
        for row in rows {
            await saveNotification(AppNotification(
                id: row.id,
                organizationId: organizationId,
                type: .taskCompleted,
                title: row.title,
                message: row.message,
                userId: row.recipientUserId,
                relatedId: task.id,
                requiresPermission: nil
            ))
        }
    }
    
    func notifyTaskCreated(taskId: UUID, taskTitle: String, createdBy: String, assignedOperativeIds: [UUID], assignedManagerIds: [UUID]) async {
        guard let firebaseBackend = firebaseBackend,
              let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId else { return }
        
        if let userStore = userStore, let operativeStore = operativeStore {
            await userStore.loadOrganizationUsers()
            // RULEBOOK 1.188.0 §13 (78) `taskCreatedNotices`: who is told and in what words. An active account that is
            // assigned, or has the email of an assigned Operatives or Managers row, whatever its role; never the creator.
            let rows = CanonicalBusinessEngine.taskCreatedNotices(
                taskId: taskId.uuidString,
                title: taskTitle,
                createdBy: createdBy,
                assigned: (operatives: assignedOperativeIds, managers: assignedManagerIds),
                actor: actorPerson,
                roster: recipientRoster,
                operatives: operativeStore.allOperatives.map { ["id": $0.id.uuidString, "email": $0.email] },
                managers: operativeStore.allManagers.map { ["id": $0.id.uuidString, "email": $0.email] }
            )
            for row in rows {
                await saveNotification(AppNotification(
                    id: row.id,
                    organizationId: organizationId,
                    type: .taskCreated,
                    title: row.title,
                    message: row.message,
                    userId: row.recipientUserId,
                    relatedId: taskId,
                    requiresPermission: nil // No permission check needed since it's user-specific
                ))
            }
        }
    }

    func notifyDeadlineAssigned(
        deadlineId: UUID,
        title: String,
        projectName: String,
        assignedUserIds: [String],
        createdBy: String
    ) async {
        guard let firebaseBackend = firebaseBackend,
              let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId else { return }
        // `deadlineAssignedNotices`: one row for each added assignee without the person who assigned them (each id
        // resolved to the person's account inside the rule, RULEBOOK 1.16.0). The deadline id in its stored case
        // (`WorkDocumentKeys.storedId`), so a web-created lower-case deadline gives both apps one row id.
        let rows = CanonicalBusinessEngine.deadlineAssignedNotices(
            deadlineId: WorkDocumentKeys.storedId(for: deadlineId),
            title: title,
            addedAssigneeIds: assignedUserIds,
            projectName: projectName,
            createdBy: createdBy,
            actor: actorPerson,
            roster: recipientRoster
        )
        for row in rows {
            await saveNotification(AppNotification(
                id: row.id,
                organizationId: organizationId,
                type: .deadlineAssigned,
                title: row.title,
                message: row.message,
                userId: row.recipientUserId,
                relatedId: deadlineId,
                requiresPermission: nil
            ))
        }
    }

    /// Writes reminder + due-today inbox rows for every assignee so they appear in Notification Center,
    /// not only as OS banners. Each shows from its own time. When Deadlines is opened: a row that stands is left as it is.
    func syncDeadlineInboxNotifications(items: [DLDeadline], projectName: String) async {
        guard let organizationId = firebaseBackend?.currentOrganization?.firestoreDocumentId else { return }
        for item in items {
            let input = deadlineReminderRowsInput(item, projectName: projectName, organizationId: organizationId)
            for row in CanonicalBusinessEngine.deadlineReminderRowPlan(input) {
                await writeDeadlineReminderRow(row, organizationId: organizationId)
            }
        }
    }

    /// RULEBOOK 1.188.0 §13 (67): the rows of a deadline that was just saved. An admin's save first takes back the rows that
    /// are for another day now and have not shown yet (nobody else may); after anybody else's save the row for the new day
    /// goes under `ifTaken` when one stands. `previous`: as the person opened it, nil for a new one.
    func saveDeadlineReminderRows(previous: DLDeadline?, deadline: DLDeadline, projectName: String, organizationId: String) async {
        guard let firebaseBackend else { return }
        let input = deadlineReminderRowsInput(deadline, projectName: projectName, organizationId: organizationId)
        // No answer from the server: as somebody who is not an admin.
        var stored: [StoredDeadlineReminderRow]?
        if userStore?.currentUser?.permissionLevel == .admin {
            stored = try? await firebaseBackend.inboxRowsAbout(relatedId: deadline.id.uuidString, organizationId: organizationId)
        }
        if let standing = stored {
            var gone = Set<String>()
            for id in CanonicalBusinessEngine.deadlineReminderRowsToDelete(input, stored: standing) {
                let deleted = try? await firebaseBackend.deleteInboxRowToCome(id: id, organizationId: organizationId)
                if deleted == true { gone.insert(id) }
            }
            stored = standing.filter { !gone.contains($0.id) }
        }
        let rows = CanonicalBusinessEngine.deadlineReminderRowPlan(input, previous: previous?.saveDocument, stored: stored)
        for row in rows {
            await writeDeadlineReminderRow(row, organizationId: organizationId)
        }
    }

    private func deadlineReminderRowsInput(
        _ item: DLDeadline, projectName: String, organizationId: String
    ) -> DeadlineReminderRowsInput {
        DeadlineReminderRowsInput(
            organizationId: organizationId, deadline: item.saveDocument, jobName: projectName,
            timeZone: OrganizationRulebookContext.timeZoneIdentifier, roster: recipientRoster, catalogue: recipientCatalogue,
            now: Date()
        )
    }

    /// Creates the row at its id, or at `ifTaken` when one stands there. Never a banner on this phone, and nobody caused it.
    private func writeDeadlineReminderRow(_ row: RulebookDeadlineReminderRow, organizationId: String) async {
        guard let firebaseBackend else { return }
        func notification(_ id: UUID) -> AppNotification {
            AppNotification(
                id: id, organizationId: organizationId, type: row.isDue ? .deadlineDue : .deadlineReminder,
                title: row.title, message: row.message, userId: row.userId, relatedKey: row.relatedId, createdAt: row.showsAt
            )
        }
        do {
            let created = try await firebaseBackend.saveNotification(notification(row.id), organizationId: organizationId)
            if created { return }
        } catch {
            guard FirebaseBackend.isPermissionDenied(error) else {
                print("🔥🔥🔥 DEBUG: [DEADLINE ROW] not written: \(error)")
                return
            }
        }
        // It stands already: another person's row cannot be read, so the write was refused.
        guard let takenId = row.ifTakenId else { return }
        _ = try? await firebaseBackend.saveNotification(notification(takenId), organizationId: organizationId)
    }

    /// `excludeUserIdMatchingRequester` should be the Firebase Auth uid (or app user id) of the person who submitted the request.
    /// They must not receive the "someone requested leave" admin notification or OS banner.
    func notifyHolidayRequestSubmitted(
        bookingId: UUID,
        operativeName: String,
        startDate: Date,
        endDate: Date,
        assignedManagerUserId: String?,
        requesterUserId: String? = nil,
        excludeUserIdMatchingRequester: String? = nil,
        cancellation: Bool = false,
        cancellationRequestedAt: Date? = nil,
        organizationId requestedOrganizationId: String? = nil
    ) async {
        guard let firebaseBackend = firebaseBackend else { return }
        // The request's own organisation when given (a deferred notice released after a switch), else the open one.
        let openOrganizationId = firebaseBackend.currentOrganization?.firestoreDocumentId
        let requested = requestedOrganizationId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let organizationId = requested.isEmpty ? openOrganizationId : Optional(requested) else { return }
        let isOpenOrganization = organizationIdsMatch(openOrganizationId, organizationId)
        // Another organisation's recipients come from that organisation's own roster (read from the server),
        // never from the open company's list or a cache (rule 2).
        var otherRoster: [AppUser]? = nil
        if !isOpenOrganization {
            guard let roster = try? await firebaseBackend.getOrganizationUsers(organizationId: organizationId),
                  !roster.users.isEmpty else {
                print("🔥🔥🔥 DEBUG: [HOLIDAY NOTIFY SUBMIT] roster for \(organizationId) did not load; no request notice written")
                return
            }
            otherRoster = roster.users
        }
        let recipients = await holidayRequestTargets(
            requesterUserId: requesterUserId ?? excludeUserIdMatchingRequester,
            assignedManagerUserId: assignedManagerUserId,
            users: otherRoster
        )
        print("🔥🔥🔥 DEBUG: [HOLIDAY NOTIFY SUBMIT] bookingId=\(bookingId.uuidString) operative=\(operativeName) assignedManager=\(assignedManagerUserId ?? "nil") recipients=\(recipients)")
        for targetId in recipients {
            // RULEBOOK 1.188.0 §13 (80) `holidayRequestNotice`: its words and its id, which has the time of a request to
            // cancel, so a second request about the same leave is told as well.
            guard let row = CanonicalBusinessEngine.holidayRequestNotice(
                approverUserId: targetId, holidayId: bookingId.uuidString, requesterName: operativeName,
                startDate: startDate, endDate: endDate,
                cancellation: cancellation, cancellationRequestedAt: cancellationRequestedAt
            ) else {
                print("🔥🔥🔥 DEBUG: [HOLIDAY NOTIFY SUBMIT] holidayRequestNotice did not answer; no notice written")
                continue
            }
            let toManager = AppNotification(
                id: row.id,
                organizationId: organizationId,
                type: .holidayRequestSubmitted,
                title: row.title,
                message: row.message,
                userId: targetId,
                relatedId: bookingId,
                requiresPermission: nil
            )
            await saveNotification(
                toManager,
                deliverLocalPush: isOpenOrganization,
                organizationId: isOpenOrganization ? nil : organizationId
            )
        }
    }

    func notifyHolidayRequestDecisionToUser(userId: String, bookingId: UUID, approved: Bool, decidedByName: String, reason: String = "") async {
        guard let firebaseBackend = firebaseBackend,
              let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId else { return }
        // `holidayDecisionRecipients`: the requester's account, unless they decided.
        guard let targetId = holidayDecisionTarget(userId) else { return }
        print("🔥🔥🔥 DEBUG: [HOLIDAY NOTIFY DECISION] bookingId=\(bookingId.uuidString) approved=\(approved) decidedBy=\(decidedByName) target=\(targetId) original=\(userId)")
        let dedupeId = syntheticNotificationId(from: "holidayDecision|\(bookingId.uuidString)|\(targetId)|\(approved)")
        let trimmedReason = CanonicalBusinessEngine.parseHolidayDecisionNote(reason) ?? ""
        let storedNote = CanonicalBusinessEngine.parseHolidayDecisionNote(
            holidayStore?.bookings.first(where: { $0.id == bookingId })?.decisionNote
        ) ?? ""
        let note = trimmedReason.isEmpty ? storedNote : trimmedReason
        let dateText = annualLeaveDateText(bookingId: bookingId)
        let when = dateText.isEmpty ? "" : " for \(dateText)"
        let decisionMessage: String
        if approved {
            decisionMessage = note.isEmpty
                ? "\(decidedByName) approved your annual leave request\(when)."
                : "\(decidedByName) approved your annual leave request\(when). \(note)"
        } else if note.isEmpty {
            decisionMessage = "\(decidedByName) declined your annual leave request\(when)."
        } else {
            decisionMessage = "\(decidedByName) declined your annual leave request\(when). \(note)"
        }
        let notification = AppNotification(
            id: dedupeId,
            organizationId: organizationId,
            type: approved ? .holidayRequestApproved : .holidayRequestDeclined,
            title: approved ? "Annual Leave Approved" : "Annual Leave Declined",
            message: decisionMessage,
            userId: targetId,
            relatedId: bookingId,
            requiresPermission: nil
        )
        await saveNotification(notification)
    }

    /// In-app notice and email when a line manager deletes or cancels someone's annual leave. `sendsEmail` false: the
    /// notice alone (as the website).
    func notifyAnnualLeaveCancelledByManager(
        userId: String,
        booking: HolidayBooking,
        managerName: String,
        sendsEmail: Bool = true
    ) async {
        guard let targetId = holidayDecisionTarget(userId) else { return }
        // RULEBOOK 1.152.0 §13 `holidayCancelledByManagerNotice`: a blank name reads "Manager" (owner 21 Dec, P410).
        var input = leaveNoticeInput(booking, recipientUserId: targetId)
        input["managerName"] = managerName
        await saveLeaveNotice(CanonicalBusinessEngine.leaveChangedNotice("holidayCancelledByManagerNotice", input: input))
        if sendsEmail { await sendLeaveCancelledEmail(to: [targetId, userId], booking: booking) }
    }

    /// The answer to somebody's request to cancel their leave: the rulebook's words, type and row id, as on the website
    /// (RULEBOOK §13 `holidayDecisionNotice`, `cancellationApproved` / `cancellationDeclined`). `requesterUserId`:
    /// `AnnualLeaveApproval.noticeUserId`. Nobody when they answered it themselves. An accepted one sends the email too.
    func notifyAnnualLeaveCancellationAnswered(
        requesterUserId: String?,
        booking: HolidayBooking,
        accepted: Bool,
        decidedByName: String
    ) async {
        guard let requesterUserId, let targetId = holidayDecisionTarget(requesterUserId) else { return }
        var input = leaveNoticeInput(booking, recipientUserId: targetId)
        input["kind"] = accepted ? "cancellationApproved" : "cancellationDeclined"
        input["decidedByName"] = decidedByName
        input["cancellationRequestedAtMs"] = booking.cancellationRequestedAt.map { $0.timeIntervalSince1970 * 1000 } ?? NSNull()
        await saveLeaveNotice(CanonicalBusinessEngine.leaveChangedNotice("holidayDecisionNotice", input: input))
        if accepted { await sendLeaveCancelledEmail(to: [targetId, requesterUserId], booking: booking) }
    }

    /// `userIds`: the person's account ids, the first one with an email is used.
    private func sendLeaveCancelledEmail(to userIds: [String], booking: HolidayBooking) async {
        guard let organizationId = firebaseBackend?.currentOrganization?.firestoreDocumentId else { return }
        let dateText = annualLeaveDateText(for: booking)
        let email = userIds.lazy.compactMap { id in self.userStore?.organizationUsers.first(where: { $0.id == id })?.email }.first
        let trimmedEmail = email?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmedEmail.isEmpty else { return }
        // The authenticated `sendEmail` function, template `leave_cancelled` (web docs/EMAIL_FUNCTION.md): it renders
        // "<caller> has cancelled your annual leave request for <dateText>." and sends only to an active member.
        let sent: Bool
        do {
            let result = try await AppEmailClient.send(
                template: .leaveCancelled,
                organizationId: organizationId,
                to: [trimmedEmail],
                data: AppEmailPayload.leaveCancelledData(dateText: dateText)
            )
            sent = result.sentCount > 0
        } catch {
            print("🔥🔥🔥 DEBUG: [HOLIDAY CANCEL EMAIL] not sent: \(AppEmailClient.message(for: error))")
            sent = false
        }
        print("🔥🔥🔥 DEBUG: [HOLIDAY CANCEL EMAIL] to=\(trimmedEmail) sent=\(sent)")
    }

    private func annualLeaveDateText(bookingId: UUID) -> String {
        guard let booking = holidayStore?.bookings.first(where: { $0.id == bookingId }) else { return "" }
        return annualLeaveDateText(for: booking)
    }

    /// Web `annualLeaveDecisionDateText` (same copy on both apps).
    private func annualLeaveDateText(for booking: HolidayBooking) -> String {
        AnnualLeaveNoticeText.decisionDateText(booking)
    }

    /// Sent when a manager/admin books approved annual leave on behalf of a team member, or changes its slot.
    /// RULEBOOK 1.152.0 §13 `holidayBookedForYouNotice`: the words, the company's days, and the row's id. The signed-in
    /// person's name, else their email, else "Your manager" (owner 21 Dec, P410).
    /// `changedAt`: when leave that stands already was changed. That notice is a row of its own (`changedAtMs`): under
    /// the id of the booking's own notice, which is there, it is dropped.
    /// `organizationId`: the leave's own company, when the notice waited for the server and another company may be open.
    func notifyAnnualLeaveBookingConfirmation(
        userId: String, booking: HolidayBooking, changedAt: Date? = nil, organizationId: String? = nil
    ) async {
        // `holidayDecisionRecipients`: the person whose leave was booked, unless they booked it themselves.
        guard let targetId = holidayDecisionTarget(userId) else { return }
        var input = leaveNoticeInput(booking, recipientUserId: targetId)
        input["bookedBy"] = userStore?.currentUser.map { Self.noticeActor($0) } ?? NSNull()
        if let changedAt { input["changedAtMs"] = (changedAt.timeIntervalSince1970 * 1000).rounded() }
        await saveLeaveNotice(
            CanonicalBusinessEngine.leaveChangedNotice("holidayBookedForYouNotice", input: input), organizationId: organizationId
        )
    }

    /// What `holidayBookedForYouNotice` and `holidayCancelledByManagerNotice` read about the leave and its person.
    private func leaveNoticeInput(_ booking: HolidayBooking, recipientUserId: String) -> [String: Any] {
        [
            "holidayId": booking.documentId,
            "recipientUserId": recipientUserId,
            "startDayKey": booking.startDayKey,
            "endDayKey": booking.endDayKey,
            "timeSlot": booking.timeSlot.rawValue,
            "person": ["ghost": userStore?.organizationUsers.first(where: { $0.id == recipientUserId })?.isGhost ?? false],
        ]
    }

    private static func noticeActor(_ user: AppUser) -> [String: Any] {
        ["firstName": user.firstName, "surname": user.surname, "email": user.email]
    }

    private func saveLeaveNotice(_ notice: LeaveChangedNoticeRow?, organizationId ownOrganizationId: String? = nil) async {
        guard let notice, let type = AppNotification.NotificationType(rawValue: notice.type),
              let organizationId = ownOrganizationId ?? firebaseBackend?.currentOrganization?.firestoreDocumentId else { return }
        await saveNotification(AppNotification(
            id: UUID(uuidString: notice.id) ?? UUID(),
            organizationId: organizationId,
            type: type,
            title: notice.title,
            message: notice.message,
            userId: notice.userId,
            relatedKey: notice.relatedId
        ))
    }

    /// Sent when a user signs their timesheet (RULEBOOK §13): one row per `timesheetSubmittedRecipients(subject,
    /// roster)` — the subject's active line managers, else the active admins; never the subject; nobody when the
    /// sheet is self-signed. Document ids come from `timesheetNotificationDedupeKey` (organisation-zone period start).
    /// RULEBOOK 1.55.0: `revision` is the signed version's REV number (nil / 0 the original), so signing REV N
    /// writes its own row instead of hitting the original's de-dupe key.
    /// RULEBOOK 1.60.1: `signature` (`TimesheetSignatureNotices.ownerSigned(draft)`) carries the person's signature
    /// instant, so each signature of the same pay run writes its own row and push (a re-sign used to reach nobody).
    func notifyTimesheetSubmitted(
        signedByUser: AppUser,
        weekStart: Date,
        signature: TimesheetSignatureNotices.Signature
    ) async {
        guard let organizationId = firebaseBackend?.currentOrganization?.firestoreDocumentId else { return }
        if let userStore, userStore.organizationUsers.isEmpty {
            await userStore.loadOrganizationUsers()
        }
        let users = userStore?.organizationUsers ?? []
        guard let recipients = CanonicalBusinessEngine.timesheetSubmittedRecipients(
            subject: RulebookPeople.person(signedByUser),
            roster: RulebookPeople.roster(users)
        ) else {
            print("🔥🔥🔥 DEBUG: [TIMESHEET NOTIFY] timesheetSubmittedRecipients did not answer; no notice written")
            return
        }
        let weekDay = OrganizationRulebookContext.calendar.startOfDay(for: weekStart)
        for managerId in recipients {
            // RULEBOOK 1.60.1: one row per signature (`TimesheetSignatureNotices.pendingNoticeId`).
            guard let noticeId = TimesheetSignatureNotices.pendingNoticeId(
                subjectId: signedByUser.id, managerId: managerId, weekStart: weekStart, signature: signature
            ), let text = CanonicalBusinessEngine.timesheetSubmittedNoticeText(
                subject: signedByUser.noticePerson,
                recipientId: managerId,
                periodStartDayKey: OrganizationRulebookContext.dayKey(weekStart)
            ) else { continue }
            let notification = AppNotification(
                id: noticeId,
                organizationId: organizationId,
                type: .timesheetPendingManagerSignoff,
                title: text.title,
                message: text.message,
                userId: managerId,
                relatedId: nil,
                isRead: false,
                createdAt: Date(),
                requiresPermission: nil,
                deepLinkUserId: signedByUser.id,
                deepLinkWeekStart: weekDay
            )
            await saveNotification(notification)
        }
    }

    /// Notifies other line managers when one manager has already actioned a shared request.
    /// `lineManagerPeerRecipients(subject, actor, roster)`: the subject's other active line managers, never the
    /// signed-in actor or the subject (RULEBOOK §13, inbox only).
    func notifyLineManagerPeerAction(
        actorName: String,
        actionSummary: String,
        subject: AppUser,
        actionVerb: String = "approved",
        message: String? = nil,
        relatedId: UUID? = nil,
        leave: LeavePeerDecision? = nil
    ) async {
        guard let organizationId = firebaseBackend?.currentOrganization?.firestoreDocumentId else { return }
        let peers = CanonicalBusinessEngine.lineManagerPeerRecipients(
            subject: RulebookPeople.person(subject),
            actor: actorPerson,
            roster: recipientRoster
        ) ?? []
        let body = message ?? "\(actorName) \(actionVerb): \(actionSummary)"
        for targetId in peers {
            // `lineManagerPeerNoticeKey`; 1.178.0: the decision and the holiday with a leave decision, so two people
            // approved for the same dates are two rows.
            guard let peerKey = CanonicalBusinessEngine.lineManagerPeerNoticeKey(
                actorName: actorName, actionSummary: actionSummary, peerId: targetId, actionVerb: actionVerb, leave: leave
            ) else {
                print("🔥🔥🔥 DEBUG: [PEER NOTIFY] lineManagerPeerNoticeKey did not answer; no notice written")
                continue
            }
            let dedupeId = syntheticNotificationId(from: peerKey)
            let notification = AppNotification(
                id: dedupeId,
                organizationId: organizationId,
                type: .lineManagerPeerUpdate,
                title: "Line manager update",
                message: body,
                userId: targetId,
                relatedId: relatedId,
                requiresPermission: nil
            )
            await saveNotification(notification)
        }
    }

    /// RULEBOOK 1.181.0 §13 (P671) `timesheetSignedNotices`: a line manager's counter-signature. One row to the person, then
    /// one to each of their other line managers; every row names the sheet, so a tap opens it. The ids follow the
    /// counter-signature (`signature`, from `TimesheetSignatureNotices.counterSigned(draft)`), so a counter-sign again
    /// after a reopen is its own rows. Nothing is written when the script did not answer.
    func notifyTimesheetCounterSigned(
        operative: AppUser,
        signedByName: String,
        weekStart: Date,
        weekEnd: Date,
        signature: TimesheetSignatureNotices.Signature,
        changedByReviewer: Bool = false,
        /// RULEBOOK 1.98.0: the sheet came back to the line manager because pay changed after sign-off.
        payChanged: Bool = false
    ) async {
        guard let organizationId = firebaseBackend?.currentOrganization?.firestoreDocumentId else { return }
        let notices = TimesheetSignatureNotices.signedNotices(
            subject: operative,
            signer: actorPerson,
            signedByName: signedByName,
            weekStart: weekStart,
            weekEnd: weekEnd,
            signature: signature,
            changedByReviewer: changedByReviewer,
            payChanged: payChanged,
            roster: recipientRoster
        )
        await saveTimesheetNotices(notices, organizationId: organizationId)
    }

    /// RULEBOOK 1.190.0 §13 `timesheetDeclinedEntryNotices`, once the person's own change is saved. The id is the same
    /// however often a sheet is saved, so nobody is told twice.
    func notifyDeclinedEntries(person: AppUser, before: TimesheetDraft, after: TimesheetDraft, weekStart: Date, organizationId: String) async {
        // Another company opened meanwhile: its people are not this timesheet's.
        guard let organization = firebaseBackend?.currentOrganization,
              organizationIdsMatch(organization.firestoreDocumentId, organizationId) else { return }
        await saveTimesheetNotices(
            TimesheetSignatureNotices.declinedEntryNotices(
                subject: person, before: before, after: after, weekStart: weekStart,
                currency: OrganizationRulebookContext.currencyCode, roster: recipientRoster
            ),
            organizationId: organizationId
        )
    }

    private func saveTimesheetNotices(_ notices: [RulebookTimesheetSignedNotice], organizationId: String) async {
        for notice in notices {
            guard let id = UUID(uuidString: notice.id),
                  let type = AppNotification.NotificationType(rawValue: notice.type) else { continue }
            await saveNotification(AppNotification(
                id: id,
                organizationId: organizationId,
                type: type,
                title: notice.title,
                message: notice.message,
                userId: notice.userId,
                relatedId: nil,
                isRead: false,
                createdAt: Date(),
                requiresPermission: nil,
                deepLinkUserId: notice.deepLinkUserId,
                deepLinkWeekStart: notice.deepLinkWeekStart
            ))
        }
    }

    /// RULEBOOK 1.55.0 §8 / §13 (web `notifyTimesheetRevisionToSign`): `timesheet_revision_to_sign` when an admin or
    /// line manager creates a revision of the person's exported timesheet ("Your timesheet has a revision to sign").
    /// One row per revision (`timesheetRevisionNoticeKey(revision) + "|" + recipient`), to
    /// `timesheetRevisionToSignRecipients(subject, actor, roster)` — never the person who created it. A revision the
    /// person creates themself notifies nobody (the server already told them when it became due).
    func notifyTimesheetRevisionToSign(subject: AppUser, revisionDocumentId: String, weekStart: Date) async {
        guard let organizationId = firebaseBackend?.currentOrganization?.firestoreDocumentId,
              let key = CanonicalBusinessEngine.timesheetRevisionNoticeKey(revisionDocumentId),
              let recipients = CanonicalBusinessEngine.timesheetRevisionToSignRecipients(
                subject: RulebookPeople.person(subject),
                actor: actorPerson,
                roster: recipientRoster
              ) else { return }
        let weekDay = OrganizationRulebookContext.calendar.startOfDay(for: weekStart)
        for recipientId in recipients {
            let notification = AppNotification(
                id: syntheticNotificationId(from: "\(key)|\(recipientId)"),
                organizationId: organizationId,
                type: .timesheetRevisionToSign,
                title: CanonicalBusinessEngine.timesheetRevisionNoticeTitle,
                message: CanonicalBusinessEngine.timesheetRevisionNoticeMessage,
                userId: recipientId,
                relatedId: nil,
                isRead: false,
                createdAt: Date(),
                requiresPermission: nil,
                deepLinkUserId: subject.id,
                deepLinkWeekStart: weekDay,
                // Web `timesheetRevisionToSignLinkFields`: deepLinkUserId, deepLinkWeekStart and the period start
                // as an organisation-zone day key.
                dayKey: OrganizationRulebookContext.dayKey(weekStart)
            )
            await saveNotification(notification)
        }
    }

    // MARK: - PAYE overtime (RULEBOOK 1.29.0 §13, §25)

    /// `overtime_request_submitted` to `overtimeRequestRecipients(requester, roster)` — the requester's active line
    /// managers and every active admin, never the requester. 1.33.0: the text is `overtimeRequestSubmittedMessage`;
    /// `deepLinkUserId` is the requester (opens Users' → that person → Overtime), `relatedId` the request and `dayKey`
    /// the range start (the payrun it opens, `overtimeNotificationRange`).
    func notifyOvertimeRequestSubmitted(requester: AppUser, requestId: String, rangeStart: String, rangeEnd: String) async {
        guard let organizationId = firebaseBackend?.currentOrganization?.firestoreDocumentId else { return }
        guard let recipients = CanonicalBusinessEngine.overtimeRequestRecipients(
            requester: RulebookPeople.person(requester),
            roster: recipientRoster
        ) else { return }
        guard let notice = CanonicalBusinessEngine.overtimeRequestSubmittedMessage(
            // RULEBOOK 1.134.0 §13 (row 14): `noticePersonName` — the email when no name is saved, never "Someone".
            requesterName: requester.noticeName,
            rangeStart: rangeStart,
            rangeEnd: rangeEnd
        ) else { return }
        for userId in recipients {
            let notification = AppNotification(
                organizationId: organizationId,
                type: .overtimeRequestSubmitted,
                title: notice.title,
                message: notice.message,
                userId: userId,
                relatedKey: requestId,
                deepLinkUserId: requester.id,
                dayKey: rangeStart
            )
            await saveNotification(notification)
        }
    }

    /// 1.33.0 `overtime_request_reviewed` after Return to `overtimeReturnedRecipients(requester, decider, roster)`:
    /// "Your line manager {name} has returned your overtime request" (`overtimeReturnedMessage`; an admin who is not the
    /// line manager: "{name} has returned …"). `dayKey` is the request's range start.
    func notifyOvertimeReturned(requesterId: String, requestId: String, rangeStart: String) async {
        guard let organizationId = firebaseBackend?.currentOrganization?.firestoreDocumentId else { return }
        guard let recipients = CanonicalBusinessEngine.overtimeReturnedRecipients(
            requester: requesterId,
            decider: actorPerson,
            roster: recipientRoster
        ) else { return }
        let users = userStore?.organizationUsers ?? []
        let requester = users.first { $0.id == requesterId }
        let deciderIsLineManager = requester.map {
            CanonicalBusinessEngine.overtimeDeciderIsLineManager(decider: actorPerson, requester: RulebookPeople.person($0), roster: recipientRoster)
        } ?? false
        // RULEBOOK 1.134.0 §13 (row 14): `noticePersonName`.
        let deciderName = userStore?.currentUser?.noticeName
        guard let notice = CanonicalBusinessEngine.overtimeReturnedMessage(
            deciderName: deciderName,
            deciderIsLineManager: deciderIsLineManager
        ) else { return }
        for userId in recipients {
            let notification = AppNotification(
                organizationId: organizationId,
                type: .overtimeRequestReviewed,
                title: notice.title,
                message: notice.message,
                userId: userId,
                relatedKey: requestId,
                dayKey: rangeStart.isEmpty ? nil : rangeStart
            )
            await saveNotification(notification)
        }
    }

    /// 1.33.0 reopen (web `lib/overtime/overtimeReopenNotice.ts`): a manager or admin changed or deleted a PAYE person's
    /// booking (`after` nil when deleted). When `overtimeLineReopened` says the overtime line reopened, the person — and
    /// their line managers when the line had been returned (`overtimeReopenedRecipients`) — hear
    /// `overtimeReopenedMessage`. The person's row opens their Overtime (`overtime_request_reviewed`); a line manager's
    /// opens Users' → that person (`overtime_request_submitted`), as web. Best effort: never blocks the booking edit.
    /// `organizationId` is the company the booking write went to (nil: the open one). A write to another company is
    /// skipped (`OvertimeReopenNotice.noticeMayBeSent`): every input below is the open company's.
    /// `changeId`: the outbox entry's id for a queued change; nil gives this change an id of its own.
    func notifyOvertimeLineReopened(
        before rawBefore: OvertimeBookingInput,
        after rawAfter: OvertimeBookingInput?,
        organizationId writtenOrganizationId: String? = nil,
        changeId: String? = nil
    ) async {
        guard let backend = firebaseBackend,
              let organizationId = backend.currentOrganization?.firestoreDocumentId,
              OvertimeReopenNotice.noticeMayBeSent(
                writtenOrganizationId: writtenOrganizationId,
                openOrganizationId: organizationId
              ) else { return }
        // Job number and name from the loaded jobs (the notice names the job).
        let jobs = (projectStore?.projects ?? []) + (projectStore?.smallWorks ?? [])
        let before = OvertimeBookingInputs.withJobs([rawBefore], jobs: jobs).first ?? rawBefore
        let after = rawAfter.map { OvertimeBookingInputs.withJobs([$0], jobs: jobs).first ?? $0 }
        let users = userStore?.organizationUsers ?? []
        guard let accountId = CanonicalBusinessEngine.notificationRecipientAccountId(
            before.personId,
            roster: recipientRoster,
            catalogue: recipientCatalogue
        ), let person = users.first(where: { $0.id == accountId }), person.isPayeEmployment else { return }
        // The editor may not read another person's overtime (only admins, the person and their line manager may).
        let records = await backend.readOvertimeRecords(userId: accountId)
        let organization = OvertimeOrganizationDocument.document(backend.currentOrganization)
        // RULEBOOK 1.146.0, 1.159.0 §25 `overtimeReopenedNotifications`: who is told, the words, where each row opens, and
        // the row's id from this change, so the same queued change replayed twice tells them once.
        let rows = CanonicalBusinessEngine.overtimeReopenedNotifications(
            organizationId: organizationId,
            before: before,
            after: after,
            organization: organization,
            roster: recipientRoster,
            operatives: (operativeStore?.allOperatives ?? []).map { ["id": $0.documentId, "email": $0.email] as [String: Any] },
            actorUserId: userStore?.currentUser?.id ?? Auth.auth().currentUser?.uid ?? "",
            // RULEBOOK 1.134.0 §13 (row 14): `noticePersonName`.
            personName: person.noticeName,
            reviews: records?.reviews,
            requests: records?.requests,
            changeId: changeId ?? UUID().uuidString
        )
        for row in rows {
            guard let type = AppNotification.NotificationType(rawValue: row.type) else { continue }
            await saveNotification(AppNotification(
                id: row.id.flatMap { UUID(uuidString: $0) } ?? UUID(),
                organizationId: organizationId,
                type: type,
                title: row.title,
                message: row.message,
                userId: row.userId,
                relatedKey: row.relatedId,
                deepLinkUserId: row.deepLinkUserId,
                dayKey: row.dayKey
            ))
        }
    }

    /// `booking_hours_changed_by_owner` (inbox only) to `bookingHoursChangedRecipients(owner, jobManagerIds, roster)`:
    /// the job's managers and the person's line managers, never the person.
    /// 1.33.0: `removed` when a red X deleted an all-overtime booking (web wording "removed their booking … (overtime not
    /// worked)").
    /// Returns the users ids told (RULEBOOK 1.138.1 `alreadyNotifiedUserIds`).
    @discardableResult
    func notifyBookingHoursChangedByOwner(owner: AppUser, booking: OvertimeBookingInput, jobManagerIds: [String], removed: Bool = false) async -> [String] {
        guard let organizationId = firebaseBackend?.currentOrganization?.firestoreDocumentId else { return [] }
        guard let recipients = CanonicalBusinessEngine.bookingHoursChangedRecipients(
            owner: RulebookPeople.person(owner),
            jobManagerIds: jobManagerIds,
            roster: recipientRoster
        ) else { return [] }
        // RULEBOOK 1.139.0 §25 `bookingHoursChangedNotice`: one text for every recipient.
        guard let text = CanonicalBusinessEngine.bookingHoursChangedNoticeText(
            owner: owner.noticePerson,
            bookingId: booking.id,
            dayKey: booking.dayKey,
            jobNumber: booking.jobNumber,
            removed: removed
        ) else { return [] }
        for userId in recipients {
            let notification = AppNotification(
                organizationId: organizationId,
                type: .bookingHoursChangedByOwner,
                title: text.title,
                message: text.message,
                userId: userId,
                relatedKey: booking.id,
                dayKey: booking.dayKey
            )
            await saveNotification(notification)
        }
        return recipients
    }

    /// The job of a deleted booking as `bookingCancelledNotices` reads it, from the loaded jobs. Nil when it is not on a
    /// job or the job is not loaded on this phone.
    func cancelledBookingJob(_ booking: CancelledBookingInput) -> [String: Any]? {
        guard let jobId = booking.jobId?.lowercased() else { return nil }
        let projects = projectStore?.projects ?? []
        let smallWorks = projectStore?.smallWorks ?? []
        let jobs = booking.locationType == "small_work" ? smallWorks + projects : projects + smallWorks
        guard let job = jobs.first(where: { $0.documentId.lowercased() == jobId || $0.id.uuidString.lowercased() == jobId }) else {
            return nil
        }
        var fields = job.jobAccessFields
        fields["id"] = job.documentId
        fields["jobNumber"] = job.jobNumber
        fields["siteName"] = job.siteName
        fields["collection"] = job.jobKind.rawValue
        return fields
    }

    /// Who is signed in and which company is open now (`CancelledNoticeSession`).
    var cancelledNoticeSession: CancelledNoticeSession {
        CancelledNoticeSession(
            userId: Auth.auth().currentUser?.uid ?? "",
            organizationId: firebaseBackend?.currentOrganization?.firestoreDocumentId
        )
    }

    /// RULEBOOK 1.138.1 §13 `booking_cancelled`: after a booking has really been deleted, one row per recipient of
    /// `bookingCancelledNotices`, written once at the rule's id. `job` as captured at the delete. Nothing is sent when the
    /// script does not answer, or once another company is open (its roster is not the booking's).
    func notifyBookingCancelled(
        _ booking: CancelledBookingInput,
        job capturedJob: [String: Any]?,
        session: CancelledNoticeSession,
        organizationId writtenOrganizationId: String?,
        alreadyNotified: [String]
    ) async {
        // RULEBOOK 1.138.1: the people, Operatives and Managers lists are loaded before the rule is asked. They load when
        // the company opens, so this waits only for a replay at launch; a list still missing after 5 seconds is asked for
        // once. Bounded, and the booking is already deleted: a list that fails leaves the notice to the people known.
        var job = capturedJob
        for second in 0..<20 {
            if job == nil { job = cancelledBookingJob(booking) }
            let peopleLoaded = userStore?.rosterDocumentsLoadedForOpenOrganization ?? true
            let rowsLoaded = operativeStore?.rosterLoaded ?? true
            if peopleLoaded, rowsLoaded, job != nil || booking.jobId == nil { break }
            if second == 5 {
                if !peopleLoaded, let userStore { Task { await userStore.loadOrganizationUsers(forceRefresh: true) } }
                if !rowsLoaded { operativeStore?.loadData() }
            }
            guard session.isStill(cancelledNoticeSession) else { break }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        // The same person and company as when the delete was confirmed (the actor below is read from them).
        guard session.isStill(cancelledNoticeSession),
              let openOrganizationId = firebaseBackend?.currentOrganization?.firestoreDocumentId,
              OvertimeReopenNotice.noticeMayBeSent(
                writtenOrganizationId: writtenOrganizationId, openOrganizationId: openOrganizationId
              ) else {
            print("🔥🔥🔥 DEBUG: BOOKING_CANCELLED_NOTICE_SKIPPED — another person or company is open (booking \(booking.id))")
            return
        }
        if job == nil, let jobId = booking.jobId {
            // Not loaded: named by its id and collection only (as web when it cannot read the job).
            var fields: [String: Any] = ["id": jobId]
            if let collection = BookingJobCollectionContext.jobCollection(forJobId: jobId) { fields["collection"] = collection }
            job = fields
        }
        let named: (AppUser, [String: Any]) -> [String: Any] = { user, row in
            var row = row
            row["firstName"] = user.firstName
            row["surname"] = user.surname
            return row
        }
        let actor: [String: Any]?
        if let person = actorPerson as? [String: Any] {
            actor = userStore?.currentUser.map { named($0, person) } ?? person
        } else if let uid = actorPerson as? String, !uid.isEmpty {
            actor = ["id": uid]
        } else {
            actor = nil
        }
        let operatives = (operativeStore?.allOperatives ?? []).map { row -> [String: Any] in
            var fields: [String: Any] = [
                "id": row.documentId, "email": row.email, "firstName": row.firstName,
                "lastName": row.lastName, "isActive": row.isActive,
            ]
            if let linked = row.linkedUserId { fields["linkedUserId"] = linked }
            return fields
        }
        guard let rows = CanonicalBusinessEngine.bookingCancelledNotices(
            booking: booking,
            job: job,
            actor: actor,
            // Every users document, never the list folded to one per email (1.138.1).
            roster: userStore?.unfoldedRosterRows ?? [],
            operatives: operatives,
            managers: JobAccessContext.managers,
            todayDayKey: OrganizationRulebookContext.dayKey(Date()),
            alreadyNotifiedUserIds: alreadyNotified
        ) else {
            print("🔥🔥🔥 DEBUG: BOOKING_CANCELLED_NOTICE_SKIPPED — bookingCancelledNotices did not answer (booking \(booking.id))")
            return
        }
        for row in rows {
            guard let id = UUID(uuidString: row.id) else {
                print("🔥🔥🔥 DEBUG: BOOKING_CANCELLED_NOTICE_SKIPPED — unusable row id \(row.id)")
                continue
            }
            await saveNotification(
                AppNotification(
                    id: id,
                    organizationId: openOrganizationId,
                    type: .bookingCancelled,
                    title: row.title,
                    message: row.message,
                    userId: row.recipientUserId,
                    relatedKey: row.relatedId,
                    dayKey: row.dayKey,
                    catalogue: row.catalogue
                ),
                onlyIfMissing: true,
                organizationId: openOrganizationId
            )
        }
    }

    /// Settings → My notifications → Notifications check → "Send test notification" (rulebook 1.4.0 §13 `push_test`):
    /// one row to `pushTestRecipients(actor)` — the signed-in user — written through `notificationCreateFields`
    /// (`FirebaseBackend.saveNotification`) with `actorUserId` = the signed-in uid. The push function delivers it to its
    /// sender (`notificationPushesToActor`), so this checks the whole chain: token saved → row written → Cloud Function →
    /// APNs. Returns plain words for the screen; a failed write says why instead of claiming success.
    func sendTemporaryPushDiagnosticToCurrentUser() async -> String {
        guard let firebaseBackend = firebaseBackend,
              let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId else {
            return "Not sent: no organisation is open."
        }
        guard let profileId = userStore?.currentUser?.id,
              let authUid = Auth.auth().currentUser?.uid, !authUid.isEmpty else {
            return "Not sent: you are not signed in."
        }
        // The row goes to the signed-in Auth account: that is the users document this phone saves its token on
        // (`writePushTokens`) and the one the push function reads. A loaded profile under another id (an old invite id
        // or a same-email copy) would put the row where no token is, so say so instead of claiming it was sent.
        if profileId != authUid {
            return "Account mismatch: you are signed in as \(authUid) but the app loaded profile \(profileId). The phone's token is saved on \(authUid). Send this screen to your administrator."
        }
        guard let targetId = CanonicalBusinessEngine.pushTestRecipients(actor: authUid)?.first, targetId == authUid else {
            return "Not sent: the app's rules could not load. Try again."
        }

        // Make sure this phone's token is on the account before the push function looks for it.
        await firebaseBackend.reregisterPushTokenIfAvailable()
        let notification = AppNotification(
            organizationId: organizationId,
            type: .pushTest,
            title: CanonicalBusinessEngine.constant("PUSH_TEST_NOTICE_TITLE", as: String.self) ?? "Test notification",
            message: CanonicalBusinessEngine.constant("PUSH_TEST_NOTICE_MESSAGE", as: String.self)
                ?? "If you can read this on your phone, notifications are working.",
            userId: targetId,
            // `push_test` carries no relatedId (`NOTIFICATION_RELATED_ID`); never a random id.
            relatedId: nil,
            requiresPermission: nil
        )
        do {
            try await firebaseBackend.saveNotification(
                notification,
                organizationId: organizationId,
                actorUserId: Auth.auth().currentUser?.uid
            )
            print("🔥🔥🔥 DEBUG: [PUSH DIAGNOSTIC] push_test row \(notification.id.uuidString) written for \(targetId)")
            return "Sent — check your phone in a minute."
        } catch {
            print("🔥🔥🔥 DEBUG: [PUSH DIAGNOSTIC] push_test write failed: \(error.localizedDescription)")
            return "Not sent: \(error.localizedDescription)"
        }
    }

    // MARK: - Notification Management

    func discardForOrganizationSwitch() {
        resetInbox()
        // The company just opened sets its own alerts, as after a sign-in, once its people have loaded.
        let session = LocalNotificationService.shared.alertSession
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 35_000_000_000)
            guard session == LocalNotificationService.shared.alertSession else { return }
            await self?.refreshDailyMaterialCutOffReminder()
            await self?.refreshQualificationExpiryReminders()
        }
    }

    /// The alerts this phone rings by itself, set again for the switches as they are now. No company open yet: they are
    /// set once one is.
    private func refreshOwnAlerts() async {
        guard firebaseBackend?.currentOrganization != nil else { return }
        await refreshDeadlineAlerts()
        await refreshDailyMaterialCutOffReminder()
        await refreshQualificationExpiryReminders()
    }

    /// The alerts this phone rings by itself (deadlines, qualification expiry, material cut-off) are of the person and
    /// the company that were open: they go, and one still being set does not come after.
    private func removeOwnAlerts() {
        materialCutoffRefreshTask?.cancel()
        materialCutoffRefreshTask = nil
        pendingScheduledDeadlineNotifications = []
        LocalNotificationService.shared.removeAllPendingAlerts()
    }

    /// The inbox for no session (sign-out, organisation switch): listener removed, pending retry cancelled, rows and
    /// count cleared, the next listen starts from the ordered query again. Another company or account never shows
    /// the previous inbox's rows (web `notificationStore.reset`).
    /// `clearIconBadge` only on sign-out (review of #285); an organisation switch leaves the icon until the next inbox
    /// loads.
    func resetInbox(clearIconBadge: Bool = false) {
        notificationsListenerRetryTask?.cancel()
        notificationsListenerRetryTask = nil
        notificationsListener?.remove()
        notificationsListener = nil
        listenerScopeKey = nil
        notificationsListenerFailures = 0
        inboxUsesUnorderedQuery = false
        didPrimeNotificationStream = false
        hasLoadedNotificationsThisSession = false
        notifications = []
        unreadCount = 0
        removeOwnAlerts()
        if clearIconBadge { setAppIconBadge(0) }
    }

    /// Attaches the inbox listener so the bell badge and list follow notification documents.
    /// Does not reload projects, people, or other company data.
    func startInboxListenerIfNeeded() {
        guard let organizationId = firebaseBackend?.currentOrganization?.firestoreDocumentId,
              let userId = userStore?.currentUser?.id,
              !userId.isEmpty else { return }
        startNotificationsListenerIfNeeded(organizationId: organizationId, userId: userId)
    }

    /// Asks for alert permission once the signed-in shell is on screen, if the system has never been asked.
    /// A Settings toggle is not the same as this authorization status.
    @discardableResult
    func ensureSystemNotificationAuthorizationIfNeeded() async -> Bool {
        if let notificationAuthorizationTask {
            return await notificationAuthorizationTask.value
        }
        let task = Task { @MainActor () -> Bool in
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            if !self.didLogNotificationAuthorization {
                self.didLogNotificationAuthorization = true
                print("🔥🔥🔥 DEBUG: Notification authorization status=\(settings.authorizationStatus)")
            }
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                self.registerForRemoteNotificationsIfPossible()
                return true
            case .denied:
                print("🔥🔥🔥 DEBUG: Notification authorization denied. Local banners and remote pushes stay off until Project Planner is allowed in Settings.")
                return false
            case .notDetermined:
                let granted = await LocalNotificationService.shared.requestAuthorization()
                print("🔥🔥🔥 DEBUG: Signed-in notification authorization granted=\(granted)")
                if granted {
                    self.registerForRemoteNotificationsIfPossible()
                }
                return granted
            @unknown default:
                return false
            }
        }
        notificationAuthorizationTask = task
        let granted = await task.value
        notificationAuthorizationTask = nil
        return granted
    }

    private func registerForRemoteNotificationsIfPossible() {
        #if canImport(UIKit)
        UIApplication.shared.registerForRemoteNotifications()
        #endif
    }

    /// Lightweight inbox attach. The listener is the badge update; this does not fetch company data.
    func warmUnreadBadgeIfNeeded() async {
        startInboxListenerIfNeeded()
    }

    func loadNotifications() async {
        guard let firebaseBackend = firebaseBackend,
              let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId,
              let currentUser = userStore?.currentUser else { return }

        removeLegacyLocalInboxState(userId: currentUser.id)
        let fetched = try? await firebaseBackend.loadNotifications(
            organizationId: organizationId,
            userId: currentUser.id,
            limit: 150
        )
        let allNotifications = fetched ?? notifications
        print("🔥🔥🔥 DEBUG: [NOTIFY LOAD] currentUser=\(currentUser.id) totalLoaded=\(allNotifications.count)")
        // A read that failed says nothing about the rows still to come.
        if let fetched { capturePendingDeadlineNotifications(from: fetched, currentUser: currentUser) }

        // RULEBOOK §13: the inbox is only the Firestore rows addressed to the person, with their stored read state
        // (`inboxNotificationVisibleToUser`, `unreadNotificationBadgeCount`). No derived rows, no device read state.
        let listed = listedInbox(allNotifications, userId: currentUser.id)
        print("🔥🔥🔥 DEBUG: [NOTIFY LOAD] listed=\(listed.count)")
        
        await MainActor.run {
            self.notifications = listed
            // Only a fetch that answered counts as loaded (review of #285): a failed fetch never sets the icon to 0.
            if fetched != nil { self.hasLoadedNotificationsThisSession = true }
            self.setUnreadCount(from: self.notifications)
            // Catch-up path: if app was closed/backgrounded and new notifications arrived,
            // alert once for notifications newer than the last processed timestamp.
            if let cutoff = self.lastProcessedNotificationAt {
                let catchUp = self.notifications.filter { $0.createdAt > cutoff }
                self.processBookingToasts(from: catchUp)
                self.processHolidayRequestAlerts(from: catchUp)
                self.processHolidayDecisionAlerts(from: catchUp)
                self.processGeneralLocalAlerts(from: catchUp)
            }
            self.advanceLastProcessedNotificationDate(using: self.notifications)
        }
        startNotificationsListenerIfNeeded(organizationId: organizationId, userId: currentUser.id)
        await scheduleOsAlertsForPendingDeadlines(answered: fetched != nil)
    }

    /// Moves due/reminder rows into the visible inbox once their fire time has passed. In-memory only.
    func promoteScheduledDeadlineNotifications() {
        let now = Date()
        let newlyVisible = pendingScheduledDeadlineNotifications.filter { $0.createdAt <= now }
        guard !newlyVisible.isEmpty else { return }
        pendingScheduledDeadlineNotifications.removeAll { $0.createdAt <= now }
        let known = Set(notifications.map(\.id))
        let merged = notifications + newlyVisible.filter { !known.contains($0.id) }
        let userId = userStore?.currentUser?.id ?? ""
        notifications = listedInbox(merged, userId: userId)
        setUnreadCount(from: notifications)
    }
    
    func markAsRead(_ notification: AppNotification) async {
        var updatedNotification = notification
        updatedNotification.isRead = true

        // Show the row as read straight away (also offline); the live listener then reflects the stored row.
        if let index = notifications.firstIndex(where: { $0.id == notification.id }) {
            notifications[index] = updatedNotification
            setUnreadCount(from: notifications)
        }

        guard !notification.isRead,
              let firebaseBackend = firebaseBackend,
              let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId else { return }

        do {
            // RULEBOOK 1.8.0 §13: `notificationReadWriteFields` — `{ isRead: true }` only, never a rewrite of the row.
            try await firebaseBackend.markNotificationRead(updatedNotification, wasRead: notification.isRead, organizationId: organizationId)
        } catch {
            print("🔥🔥🔥 DEBUG: Error marking notification as read: \(error)")
        }
    }

    /// Marks every listed row read and writes that state. Opening the centre does not call this.
    func markAllAsRead() async {
        let unread = notifications.filter { !$0.isRead }
        guard !unread.isEmpty else { return }
        // Show every row as read straight away (also offline); the live listener then reflects the stored rows.
        notifications = notifications.map { row in
            var copy = row
            copy.isRead = true
            return copy
        }
        setUnreadCount(from: notifications)

        guard let firebaseBackend = firebaseBackend,
              let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId else {
            return
        }
        // All at once, as the website: with no signal a write is answered only when the phone is online again, and one after
        // the other every row after the first would never be sent.
        for notification in unread {
            Task {
                do {
                    // `notificationReadWriteFields`: `{ isRead: true }` only.
                    try await firebaseBackend.markNotificationRead(notification, wasRead: false, organizationId: organizationId)
                } catch {
                    print("🔥🔥🔥 DEBUG: Error marking notification as read: \(error)")
                }
            }
        }
    }
    
    private func shouldShowNotification(_ notification: AppNotification, for user: AppUser) -> Bool {
        if isFutureScheduledDeadline(notification) {
            return false
        }
        // If notification is targeted to a specific user, only show if it's for them
        if let userId = notification.userId {
            guard isAddressedToMe(userId) || userId == user.id else { return false }
        } else if let requiredPermission = notification.requiresPermission {
            switch requiredPermission {
            case "hasAdminAccess":
                guard userStore?.hasAdminAccess() ?? false else { return false }
            case "canBookWork":
                guard userStore?.canBookWork() ?? false else { return false }
            case "canViewOperatives":
                guard userStore?.canViewOperatives() ?? false else { return false }
            case "canViewManagers":
                guard userStore?.canViewManagers() ?? false else { return false }
            case "canViewProjects":
                guard userStore?.canViewProjects() ?? false else { return false }
            case "superAdminOrAdmin":
                guard user.isSuperAdmin || user.permissions.adminAccess || user.role == .admin else { return false }
            case "operativeMode":
                guard user.permissions.operativeMode else { return false }
            default:
                break
            }
        }

        return deliveryAllowed(type: notification.typeText)
    }

    /// The signed-in user's toggles for a device push or local banner (`notificationPreferenceAllowsDelivery`).
    /// Never used to hide an inbox row. A type with no key stays allowed. A nil script result does not block.
    private func deliveryAllowed(type: String) -> Bool {
        guard let prefs = appSettingsStore?.settings.notifications.preferenceValues else { return true }
        return CanonicalBusinessEngine.notificationPreferenceAllowsDelivery(prefs: prefs, type: type) ?? true
    }

    /// `stampsActor`: the row carries `actorUserId` = the signed-in uid (RULEBOOK §13), the person who caused it.
    /// Scheduled rows nobody caused (the timesheet submission reminder to the signed-in person, deadline
    /// reminders) pass false, or the push function's actor guard would drop their device push.
    private func saveNotification(
        _ notification: AppNotification,
        deliverLocalPush: Bool = true,
        preserveExistingReadState: Bool = false,
        onlyIfMissing: Bool = false,
        stampsActor: Bool = true,
        dueNow: Bool = false,
        organizationId explicitOrganizationId: String? = nil
    ) async {
        // `explicitOrganizationId`: write to that organisation (a notice that belongs to it) instead of the open one.
        guard let firebaseBackend = firebaseBackend,
              let organizationId = explicitOrganizationId ?? firebaseBackend.currentOrganization?.firestoreDocumentId else { return }
        // A toggle stops the push only; the inbox row is always written (§13, `notificationShowsInInbox`).
        // The local banner below still checks the toggle (`shouldShowNotification` → `notificationPreferenceAllowsDelivery`).
        
        do {
            try await firebaseBackend.saveNotification(
                notification,
                organizationId: organizationId,
                preserveExistingReadState: preserveExistingReadState,
                onlyIfMissing: onlyIfMissing,
                actorUserId: stampsActor ? Auth.auth().currentUser?.uid : nil,
                dueNow: dueNow
            )
            print("🔥🔥🔥 DEBUG: [NOTIFY SAVE OK] id=\(notification.id.uuidString) type=\(notification.type.rawValue) target=\(notification.userId ?? "broadcast") related=\(notification.relatedId?.uuidString ?? "none")")
            if deliverLocalPush, !isFutureScheduledDeadline(notification), !isDevicePush(notification.typeText) {
                deliverLocalPushIfNeeded(for: notification)
            }
        } catch {
            print("🔥🔥🔥 DEBUG: Error saving notification: \(error)")
            print("🔥🔥🔥 DEBUG: Notification target userId: \(notification.userId ?? "broadcast"), type: \(notification.type.rawValue), relatedId: \(notification.relatedId?.uuidString ?? "none")")
        }
    }

    /// Schedules an immediate local banner when this device is the intended recipient (mirrors material cut-off delivery).
    private func deliverLocalPushIfNeeded(for notification: AppNotification) {
        guard let currentUser = userStore?.currentUser else { return }
        guard shouldShowNotification(notification, for: currentUser) else { return }
        if let userId = notification.userId {
            guard isAddressedToMe(userId) || userId == currentUser.id else { return }
        }
        if notification.createdAt > Date(),
           notification.type == .deadlineReminder || notification.type == .deadlineDue {
            return
        }
        triggerLocalAlertIfNeeded(for: notification)
    }

    /// A Firestore listener stops for good after an error. Drop it and load again after 5, 10 … 60 seconds,
    /// unless the signed-in scope changed in the meantime. `loadNotifications` re-attaches the listener.
    /// RULEBOOK 1.16.0 (web `notificationStore`): an error is never final. `failed-precondition` on the ordered query
    /// (missing index) switches to the unordered query at once; any other error keeps the rows already shown and
    /// listens again after 5, 10 … 60 seconds. A reset (sign-out, organisation switch) cancels the retry.
    private func retryNotificationsListener(scopeKey: String, error: Error) {
        guard listenerScopeKey == scopeKey else { return }
        notificationsListener?.remove()
        notificationsListener = nil
        listenerScopeKey = nil
        let nsError = error as NSError
        if !inboxUsesUnorderedQuery,
           nsError.domain == "FIRFirestoreErrorDomain",
           nsError.code == 9 /* failed-precondition: the (userId, createdAt) index is missing */ {
            inboxUsesUnorderedQuery = true
            let parts = scopeKey.split(separator: "|", maxSplits: 1).map(String.init)
            if parts.count == 2 {
                startNotificationsListenerIfNeeded(organizationId: parts[0], userId: parts[1])
            }
            return
        }
        notificationsListenerFailures += 1
        let delaySeconds = UInt64(min(60, 5 * notificationsListenerFailures))
        notificationsListenerRetryTask?.cancel()
        notificationsListenerRetryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delaySeconds * 1_000_000_000)
            guard !Task.isCancelled, let self, self.listenerScopeKey == nil else { return }
            self.notificationsListenerRetryTask = nil
            // Each retry starts from the ordered query again (web: `listen(ordered, unordered)`).
            self.inboxUsesUnorderedQuery = false
            await self.loadNotifications()
        }
    }

    private func startNotificationsListenerIfNeeded(organizationId: String, userId: String) {
        let key = "\(organizationId)|\(userId)"
        if listenerScopeKey == key, notificationsListener != nil {
            return
        }
        notificationsListener?.remove()
        listenerScopeKey = key
        didPrimeNotificationStream = false

        let scoped = Firestore.firestore()
            .collection("organizations")
            .document(organizationId)
            .collection("notifications")
            .whereField("userId", isEqualTo: userId)
        // Newest 150 (composite index userId ASC, createdAt DESC is deployed from web). Without the index the ordered
        // query fails with failed-precondition and the unordered one is used (rows sorted by `listedInbox`).
        let inboxQuery: Query = inboxUsesUnorderedQuery
            ? scoped
            : scoped.order(by: "createdAt", descending: true).limit(to: 150)
        notificationsListener = inboxQuery
            .addSnapshotListener { [weak self] snapshot, error in
                if let error {
                    print("🔥🔥🔥 DEBUG: Notifications listener error: \(error.localizedDescription)")
                    Task { @MainActor in
                        self?.retryNotificationsListener(scopeKey: key, error: error)
                    }
                    return
                }
                guard let snapshot else { return }
                // An empty list from this phone's own copy is not an answer: nothing has been read yet.
                let answered = !snapshot.metadata.isFromCache || !snapshot.documents.isEmpty
                Task { @MainActor in
                    guard let self else { return }
                    guard let currentUser = self.userStore?.currentUser else { return }
                    self.notificationsListenerFailures = 0

                    let parsed = snapshot.documents.compactMap { self.parseNotificationDocument($0) }
                    self.capturePendingDeadlineNotifications(from: parsed, currentUser: currentUser)
                    let changedParsed = snapshot.documentChanges.compactMap { change -> AppNotification? in
                        guard change.type == .added else { return nil }
                        return self.parseNotificationDocument(change.document)
                    }
                    .filter { self.shouldShowNotification($0, for: currentUser) }

                    // RULEBOOK §13: only the Firestore rows addressed to the person, read state as stored.
                    let merged = parsed
                    let listed = self.listedInbox(merged, userId: currentUser.id)
                    self.notifications = listed
                    // Set first: the icon follows the unread count only once the inbox has loaded (RULEBOOK 1.79.0).
                    self.hasLoadedNotificationsThisSession = true
                    self.setUnreadCount(from: listed)
                    if !self.didPrimeNotificationStream {
                        if let cutoff = self.lastProcessedNotificationAt {
                            let catchUp = merged.filter { $0.createdAt > cutoff }
                            self.processBookingToasts(from: catchUp)
                            self.processHolidayRequestAlerts(from: catchUp)
                            self.processHolidayDecisionAlerts(from: catchUp)
                            self.processGeneralLocalAlerts(from: catchUp)
                        }
                        self.primeLocalAlertDedup(with: merged)
                        self.didPrimeNotificationStream = true
                        self.advanceLastProcessedNotificationDate(using: merged)
                        await self.scheduleOsAlertsForPendingDeadlines(answered: answered)
                        return
                    }
                    self.processBookingToasts(from: changedParsed)
                    self.processHolidayRequestAlerts(from: changedParsed)
                    self.processHolidayDecisionAlerts(from: changedParsed)
                    self.processGeneralLocalAlerts(from: changedParsed)
                    self.advanceLastProcessedNotificationDate(using: merged)
                    await self.scheduleOsAlertsForPendingDeadlines(answered: answered)
                }
            }
    }

    /// RULEBOOK 1.8.0 §13: inbox rows through the rulebook's `parseNotificationDocument` (an unknown type, a
    /// non-UUID document or related id, a missing title / read flag / `createdAt` keep the row).
    private func parseNotificationDocument(_ doc: QueryDocumentSnapshot) -> AppNotification? {
        FirebaseBackend.appNotification(
            documentId: doc.documentID,
            // RULEBOOK 1.16.0: a row written with the server time reads its local estimate until the server confirms.
            data: doc.data(with: .estimate),
            organizationId: firebaseBackend?.currentOrganization?.firestoreDocumentId
        )
    }

    private func processBookingToasts(from notifications: [AppNotification]) {
        guard userStore?.isOperativeMode() == true else { return }
        let unseen = notifications.filter {
            $0.type == .bookingCreated && !$0.isRead && !seenBookingNotificationIds.contains($0.id)
        }
        guard let newest = unseen.max(by: { $0.createdAt < $1.createdAt }) else { return }
        for notification in unseen {
            seenBookingNotificationIds.insert(notification.id)
        }
        bookingToastMessage = newest.message
    }

    private func processHolidayRequestAlerts(from notifications: [AppNotification]) {
        let requests = notifications
            .filter { $0.type == .holidayRequestSubmitted }
            .sorted { $0.createdAt > $1.createdAt }
        for n in requests {
            let key = notificationDedupKey(for: n)
            guard !seenHolidayRequestNotificationKeys.contains(key) else { continue }
            seenHolidayRequestNotificationKeys.insert(key)
            triggerLocalAlertIfNeeded(for: n)
        }
    }

    private func processHolidayDecisionAlerts(from notifications: [AppNotification]) {
        let decisions = notifications
            .filter { [.holidayRequestApproved, .holidayRequestDeclined, .holidayCancelledByManager, .holidayBookedForYou].contains($0.type) }
            .sorted { $0.createdAt > $1.createdAt }
        for n in decisions {
            let key = notificationDedupKey(for: n)
            guard !seenHolidayDecisionNotificationKeys.contains(key) else { continue }
            seenHolidayDecisionNotificationKeys.insert(key)
            triggerLocalAlertIfNeeded(for: n)
        }
    }

    private func processGeneralLocalAlerts(from notifications: [AppNotification]) {
        // Holiday types are handled only by processHolidayRequestAlerts / processHolidayDecisionAlerts
        // so we do not double-schedule the same OS banner.
        let sorted = notifications.sorted { $0.createdAt > $1.createdAt }
        for notification in sorted {
            switch notification.type {
            case .holidayRequestSubmitted, .holidayRequestApproved, .holidayRequestDeclined, .holidayCancelledByManager, .holidayBookedForYou:
                continue
            case .deadlineReminder, .deadlineDue, .materialOrderCutOff, .qualificationExpiry, .timesheetSubmissionReminder:
                // Clocks and the timesheet FCM alert. Do not mirror them as an immediate local banner.
                continue
            default:
                triggerLocalAlertIfNeeded(for: notification)
            }
        }
    }

    private func scheduleLocalInAppMirrorAlert(title: String, message: String, dedupeIdentifier: String, userInfo: [AnyHashable: Any] = [:]) {
        Task {
            let granted = await ensureSystemNotificationAuthorizationIfNeeded()
            guard granted else {
                print("🔥🔥🔥 DEBUG: Local notification permission not granted; skipping banner")
                return
            }
            let sanitizedId = String(dedupeIdentifier
                .replacingOccurrences(of: "/", with: "-")
                .prefix(200))
            let identifier = "inapp-local-\(sanitizedId)"
            let center = UNUserNotificationCenter.current()
            let pending = await center.pendingNotificationRequests()
            if pending.contains(where: { $0.identifier == identifier }) {
                return
            }
            center.removePendingNotificationRequests(withIdentifiers: [identifier])
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = message
            content.sound = .default
            content.interruptionLevel = .active
            content.userInfo = userInfo
            // OS banners are scheduled 1 second out so they appear while the app is in the
            // foreground (immediate triggers are delivered silently). Firestore itself is
            // realtime; any extra delay is network / APNs, not a polling interval.
            let request = UNNotificationRequest(
                identifier: identifier,
                content: content,
                trigger: UNTimeIntervalNotificationTrigger(timeInterval: 1, repeats: false)
            )
            do {
                try await center.add(request)
                print("🔥🔥🔥 DEBUG: Scheduled local notification: \(title)")
            } catch {
                print("🔥🔥🔥 DEBUG: Local in-app notification error: \(error.localizedDescription)")
            }
        }
    }

    /// `holidayRequestRecipients(requester, roster)` (§9, §13): `leaveApproverIds` without the requester under
    /// any of their ids; nobody when the leave is self-booked. A requester with no account found in the roster is
    /// sent with the stored manager id, so the script still routes it.
    /// `users` is another organisation's roster when the notice belongs there; nil means the open organisation's.
    private func holidayRequestTargets(
        requesterUserId: String?,
        assignedManagerUserId: String?,
        users otherRoster: [AppUser]? = nil
    ) async -> [String] {
        let users: [AppUser]
        if let otherRoster {
            users = otherRoster
        } else {
            guard let userStore else { return [] }
            if userStore.organizationUsers.isEmpty {
                await userStore.loadOrganizationUsers()
            }
            users = userStore.organizationUsers
        }
        let trimmedRequester = requesterUserId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let requester = trimmedRequester.isEmpty ? nil : users.first(where: {
            $0.id == trimmedRequester || $0.sameEmailUserIds.contains(trimmedRequester) || $0.formerUserIds.contains(trimmedRequester)
        })
        var requesterPayload = AnnualLeaveApproval.requesterPayload(requester, fallbackUserId: trimmedRequester)
        if requester == nil,
           let legacy = assignedManagerUserId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !legacy.isEmpty {
            requesterPayload["assignedManagerUserId"] = legacy
        }
        guard let recipients = CanonicalBusinessEngine.holidayRequestRecipients(
            requester: requesterPayload,
            roster: RulebookPeople.roster(users)
        ) else {
            print("🔥🔥🔥 DEBUG: [HOLIDAY NOTIFY] holidayRequestRecipients did not answer; no request notice written")
            return []
        }
        return recipients
    }

    /// `holidayDecisionRecipients(requester, signed-in decider, roster)`: the requester's id, or nil when they
    /// are the decider (or the script did not answer).
    private func holidayDecisionTarget(_ requesterUserId: String) -> String? {
        CanonicalBusinessEngine.holidayDecisionRecipients(
            requester: requesterUserId,
            decider: actorPerson,
            roster: recipientRoster
        )?.first
    }

    private func scheduleLocalBookingAlert(message: String, dedupeIdentifier: String) {
        requestLocalNotificationPermissionIfNeeded()
        let content = UNMutableNotificationContent()
        content.title = "You've Been Booked"
        content.body = message
        content.sound = .default
        let sanitizedId = String(dedupeIdentifier
            .replacingOccurrences(of: "/", with: "-")
            .prefix(200))
        let request = UNNotificationRequest(
            identifier: "booking-local-\(sanitizedId)",
            content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: 1, repeats: false)
        )
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                print("🔥🔥🔥 DEBUG: Local booking notification error: \(error.localizedDescription)")
            }
        }
    }

    private func requestLocalNotificationPermissionIfNeeded() {
        guard firebaseBackend?.isAuthenticated == true else { return }
        guard !hasRequestedLocalNotificationPermission else { return }
        hasRequestedLocalNotificationPermission = true
        Task {
            _ = await ensureSystemNotificationAuthorizationIfNeeded()
        }
    }

    private func localBannerEvent(for notification: AppNotification) -> LocalNotificationBannerPolicy.Event {
        LocalNotificationBannerPolicy.Event(
            id: notification.id.uuidString,
            type: notification.type,
            relatedId: notification.relatedKey,
            // The banner policy compares against the signed-in id: a row addressed to any of the person's ids counts.
            targetUserId: notification.userId.map { isAddressedToMe($0) ? (userStore?.currentUser?.id ?? $0) : $0 },
            isRead: notification.isRead,
            isSynthetic: false,
            isFutureScheduledDeadline: isFutureScheduledDeadline(notification)
        )
    }

    private func notificationDedupKey(for notification: AppNotification) -> String {
        LocalNotificationBannerPolicy.dedupeKey(for: localBannerEvent(for: notification))
    }

    private func triggerLocalAlertIfNeeded(for notification: AppNotification) {
        guard !isDevicePush(notification.typeText) else { return }
        guard let currentUser = userStore?.currentUser else { return }
        guard shouldShowNotification(notification, for: currentUser) else { return }
        loadPersistedLocalAlertDedupKeysIfNeeded()
        let event = localBannerEvent(for: notification)
        let me = currentUser.id
        guard LocalNotificationBannerPolicy.shouldScheduleBanner(
            for: event,
            currentUserId: me,
            seenKeys: seenLocalAlertNotificationKeys
        ) else { return }
        let key = LocalNotificationBannerPolicy.dedupeKey(for: event)
        recordLocalAlertDedupKey(key)
        scheduleLocalInAppMirrorAlert(
            title: notification.title,
            message: notification.message,
            dedupeIdentifier: key,
            userInfo: NotificationDeepLink.userInfo(for: notification)
        )
    }

    private func loadPersistedLocalAlertDedupKeysIfNeeded() {
        guard !didLoadPersistedLocalAlertDedupKeys else { return }
        didLoadPersistedLocalAlertDedupKeys = true
        if let stored = UserDefaults.standard.stringArray(forKey: Self.persistedLocalAlertDedupKey) {
            localAlertDedupOrderedKeys = stored
            seenLocalAlertNotificationKeys = Set(stored)
        }
    }

    private func loadLastProcessedNotificationDateIfNeeded() {
        guard lastProcessedNotificationAt == nil else { return }
        if let ts = UserDefaults.standard.object(forKey: Self.persistedLastProcessedAtKey) as? TimeInterval {
            lastProcessedNotificationAt = Date(timeIntervalSince1970: ts)
        }
    }

    private func recordLocalAlertDedupKey(_ key: String) {
        if seenLocalAlertNotificationKeys.contains(key) { return }
        seenLocalAlertNotificationKeys.insert(key)
        localAlertDedupOrderedKeys.append(key)
        while localAlertDedupOrderedKeys.count > Self.maxPersistedDedupKeys {
            let removed = localAlertDedupOrderedKeys.removeFirst()
            seenLocalAlertNotificationKeys.remove(removed)
        }
        UserDefaults.standard.set(localAlertDedupOrderedKeys, forKey: Self.persistedLocalAlertDedupKey)
    }

    private func advanceLastProcessedNotificationDate(using notifications: [AppNotification]) {
        guard let latest = notifications.map(\.createdAt).max() else { return }
        if let current = lastProcessedNotificationAt, latest <= current { return }
        lastProcessedNotificationAt = latest
        UserDefaults.standard.set(latest.timeIntervalSince1970, forKey: Self.persistedLastProcessedAtKey)
    }

    private func primeLocalAlertDedup(with notifications: [AppNotification]) {
        // Treat current visible unread notifications as already known at stream start.
        // This prevents banner storms when opening the app with a backlog.
        for notification in notifications where !notification.isRead {
            let key = notificationDedupKey(for: notification)
            recordLocalAlertDedupKey(key)
            if notification.type == .holidayRequestSubmitted {
                seenHolidayRequestNotificationKeys.insert(key)
            }
            if [.holidayRequestApproved, .holidayRequestDeclined, .holidayCancelledByManager, .holidayBookedForYou].contains(notification.type) {
                seenHolidayDecisionNotificationKeys.insert(key)
            }
            if notification.type == .bookingCreated {
                seenBookingNotificationIds.insert(notification.id)
            }
        }
    }

    private func syntheticNotificationId(from key: String) -> UUID {
        Self.syntheticNotificationId(fromKey: key)
    }

    /// The synthetic UUID of a de-dupe key (web `syntheticUuidFromKey`).
    nonisolated static func syntheticNotificationId(fromKey key: String) -> UUID {
        let digest = SHA256.hash(data: Data(key.utf8))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x40
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        let uuidString = String(
            format: "%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x",
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        )
        return UUID(uuidString: uuidString) ?? UUID()
    }

    /// Server-push types must not also schedule a local banner for the same inbox id.
    private func isDevicePush(_ type: String) -> Bool {
        CanonicalBusinessEngine.notificationDeliversDevicePush(type) == true
    }

    /// `devicePushAllowed(prefs, type)`: the type sends a device push and the signed-in user's toggle is on.
    private func devicePushAllowed(type: String) -> Bool {
        let prefs = appSettingsStore?.settings.notifications.preferenceValues ?? [:]
        return CanonicalBusinessEngine.devicePushAllowed(prefs: prefs, type: type)
            ?? (isDevicePush(type) && deliveryAllowed(type: type))
    }

    func foregroundPresentationOptions(isRemote: Bool, type: String?) -> UNNotificationPresentationOptions {
        if isRemote {
            guard let type, devicePushAllowed(type: type) else { return [] }
            clearAppIconBadgeIfNeeded()
            return [.banner, .sound, .list]
        }
        return [.banner, .sound, .list]
    }

    /// Home-screen icon on foreground. RULEBOOK 1.79.0 §13 (owner decision 24 Nov): the script's
    /// `NOTIFICATION_ICON_BADGE_CLEARS_ON_FOREGROUND` is false — the icon is the unread inbox count, always, and goes
    /// down only when rows are read. Before the inbox has loaded this session the icon is left as it is (the count the
    /// push function set), so a cold launch never shows 0 and then the count again. If the script ever says it clears,
    /// it is set to 0 while the app is open.
    func clearAppIconBadgeIfNeeded() {
        if CanonicalBusinessEngine.notificationIconBadgeClearsOnForeground == true {
            setAppIconBadge(0)
        } else if hasLoadedNotificationsThisSession {
            setAppIconBadge(unreadCount)
        }
    }

    /// The app-icon badge counts the same unread inbox rows (§13): set whenever the unread count changes (a row read,
    /// a new row) and when the app leaves the foreground, once the inbox has loaded this session.
    func syncAppIconBadgeToUnreadCount() {
        #if canImport(UIKit)
        let isActive = UIApplication.shared.applicationState == .active
        #else
        let isActive = false
        #endif
        if isActive, CanonicalBusinessEngine.notificationIconBadgeClearsOnForeground == true { return }
        guard hasLoadedNotificationsThisSession else { return }
        setAppIconBadge(unreadCount)
    }

    private func setAppIconBadge(_ count: Int) {
        let value = max(0, count)
        if #available(iOS 16.0, *) {
            UNUserNotificationCenter.current().setBadgeCount(value) { _ in }
        } else {
            #if canImport(UIKit)
            UIApplication.shared.applicationIconBadgeNumber = value
            #endif
        }
    }

    /// Rows the centre shows. Visibility and newest-first order come from the script. A toggle never hides
    /// a row (`notificationShowsInInbox`).
    func listedInbox(_ allItems: [AppNotification], userId: String) -> [AppNotification] {
        let prefs = appSettingsStore?.settings.notifications.preferenceValues
        var inboxTypeShown: [String: Bool] = [:]
        let items = allItems.filter { item in
            let type = item.typeText
            if let known = inboxTypeShown[type] { return known }
            let shown = CanonicalBusinessEngine.notificationShowsInInbox(prefs: prefs, type: type)
            inboxTypeShown[type] = shown
            return shown
        }
        // `inboxNotificationVisibleToUser(row, ids)`: the row's `userId` is one of the person's ids (`personIdSet`).
        // Ownerless rows are not inbox rows. Asked once per distinct owner.
        // RULEBOOK 1.10.0 §13: with `now` — a row counts from its `createdAt` (asked per row).
        let ownerIds = inboxOwnerIds(for: userId)
        let now = Date()
        var visibleItems: [AppNotification] = []
        for item in items {
            // RULEBOOK 1.16.0: with the row type, only a scheduled type waits for its `createdAt`; other rows allow
            // `INBOX_CREATED_AT_SKEW_MS` of writer clock skew.
            guard let shown = CanonicalBusinessEngine.inboxNotificationVisibleToUser(
                rowUserId: item.userId,
                userIds: ownerIds,
                createdAtMs: item.createdAt.timeIntervalSince1970 * 1000,
                now: now,
                type: item.typeText
            ) else { return items }
            if shown { visibleItems.append(item) }
        }
        // Order only: `compareInboxNotificationsByCreatedAt` through the existing wrapper. Every row here already
        // passed visibility, so each is sent under the signed-in id for that call.
        let rows = visibleItems.map { item in
            CanonicalBusinessEngine.CanonicalInboxNotificationRow(
                id: item.id.uuidString,
                userId: userId,
                isRead: item.isRead,
                createdAt: item.createdAt.timeIntervalSince1970 * 1000
            )
        }
        guard let visible = CanonicalBusinessEngine.visibleSortedInboxNotifications(rows, userId: userId) else {
            return visibleItems
        }
        // A repeated id keeps the first row. uniqueKeysWithValues would crash on it.
        let byId = Dictionary(items.map { ($0.id.uuidString, $0) }, uniquingKeysWith: { first, _ in first })
        return visible.compactMap { byId[$0.id] }
    }

    private func setUnreadCount(_ count: Int) {
        unreadCount = max(0, count)
        syncAppIconBadgeToUnreadCount()
    }

    /// `unreadNotificationBadgeCount(rows, ids)`: unread rows addressed to one of the person's ids (RULEBOOK §13).
    func setUnreadCount(from items: [AppNotification]) {
        let userId = userStore?.currentUser?.id ?? ""
        let rows = items.map {
            CanonicalBusinessEngine.CanonicalUnreadNotificationRow(userId: $0.userId, isRead: $0.isRead)
        }
        guard let count = CanonicalBusinessEngine.unreadNotificationBadgeCount(
            rows: rows,
            userIds: inboxOwnerIds(for: userId),
            createdAtMs: items.map { $0.createdAt.timeIntervalSince1970 * 1000 },
            now: Date(),
            types: items.map(\.typeText)
        ) else { return }
        setUnreadCount(count)
    }

    /// Every id of the person (`personIdSet`): the inbox owner ids for visibility and the badge.
    private func inboxOwnerIds(for userId: String) -> [String] {
        let trimmed = userId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let users = userStore?.organizationUsers ?? []
        if let me = userStore?.currentUser, me.id == trimmed {
            return RulebookPeople.ownerIds(for: me, users: users)
        }
        if let row = users.first(where: { $0.id == trimmed }) {
            return RulebookPeople.ownerIds(for: row, users: users)
        }
        return [trimmed]
    }

    private func isDeadlineLifecycle(_ type: AppNotification.NotificationType) -> Bool {
        switch type {
        case .deadlineReminder, .deadlineDue:
            return true
        default:
            return false
        }
    }

    private func isFutureScheduledDeadline(_ notification: AppNotification) -> Bool {
        isDeadlineLifecycle(notification.type) && notification.createdAt > Date().addingTimeInterval(15)
    }

    private func capturePendingDeadlineNotifications(from items: [AppNotification], currentUser: AppUser) {
        // From a minute ago: an alert about to ring, or ringing now, keeps its row.
        let from = Date().addingTimeInterval(-60)
        pendingScheduledDeadlineNotifications = items.filter { notification in
            isDeadlineLifecycle(notification.type) && notification.createdAt > from
                && shouldShowIgnoringSchedule(notification, for: currentUser)
        }
    }

    private func shouldShowIgnoringSchedule(_ notification: AppNotification, for user: AppUser) -> Bool {
        if let userId = notification.userId {
            return isAddressedToMe(userId) || userId == user.id
        }
        return true
    }

    /// This phone's deadline alerts are the rows still to come (`DeadlineLocalNotifications.plan`): the alert of a
    /// deadline finished or moved elsewhere goes with its row, and none rings while the person has the switch off.
    private func scheduleOsAlertsForPendingDeadlines(answered: Bool) async {
        guard let currentUser = userStore?.currentUser else { return }
        let alerts = LocalNotificationService.shared
        let session = alerts.alertSession
        let center = UNUserNotificationCenter.current()
        let pending = await center.pendingNotificationRequests().map(\.identifier)
        guard session == alerts.alertSession else { return }
        let rows = pendingScheduledDeadlineNotifications.filter { shouldShowIgnoringSchedule($0, for: currentUser) }
        let outdated = outdatedDeadlineRows
        let marks = rows.map(DeadlineLocalNotifications.rowMark)
        if answered, !outdated.isSubset(of: marks) { outdatedDeadlineRows = outdated.intersection(marks) }
        let plan = DeadlineLocalNotifications.plan(
            rows: rows, outdated: outdated, allowed: deadlineAlertsAllowed, answered: answered, pending: pending, now: Date()
        )
        center.removePendingNotificationRequests(withIdentifiers: plan.remove)
        for notification in plan.ring {
            guard let identifier = DeadlineLocalNotifications.identifier(for: notification) else { continue }
            await alerts.scheduleQualificationExpiryOneShot(
                identifier: identifier,
                title: notification.title,
                body: notification.message,
                fireAt: notification.createdAt,
                session: session,
                userInfo: NotificationDeepLink.userInfo(for: notification)
            )
        }
    }

    /// The person's own switch for deadline notices (`notificationPreferenceAllowsDelivery`).
    private var deadlineAlertsAllowed: Bool {
        deliveryAllowed(type: AppNotification.NotificationType.deadlineDue.rawValue)
    }

    /// After a switch was changed: the deadline alerts are set again, or taken away.
    func refreshDeadlineAlerts() async {
        await scheduleOsAlertsForPendingDeadlines(answered: hasLoadedNotificationsThisSession)
    }

    /// The alerts of one job's deadlines, as its page has them now. A row still to come that no longer fits its deadline
    /// is remembered, so the inbox does not set its alert again.
    func syncDeadlineAlerts(items: [DLDeadline], projectName: String) async {
        let userId = userStore?.currentUser?.id
        if let userId, !userId.isEmpty {
            let personIds = [userId] + RulebookRosterSnapshot.personIds(forUserId: userId)
            let byId = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            var outdated = outdatedDeadlineRows
            for row in pendingScheduledDeadlineNotifications {
                guard let item = row.relatedId.flatMap({ byId[$0] }) else { continue }
                if DeadlineLocalNotifications.fits(row, item, personIds: personIds) {
                    outdated.remove(DeadlineLocalNotifications.rowMark(row))
                } else {
                    outdated.insert(DeadlineLocalNotifications.rowMark(row))
                }
            }
            outdatedDeadlineRows = outdated
        }
        await DeadlineLocalNotifications.sync(
            items: items, currentUserId: userId, projectName: projectName, allowed: deadlineAlertsAllowed
        )
    }

    /// Pre-1.9 builds kept device-local read state for derived inbox rows; drop those keys once per user.
    private func removeLegacyLocalInboxState(userId: String) {
        guard !userId.isEmpty else { return }
        UserDefaults.standard.removeObject(forKey: "NotificationService.dismissedSynthetic." + userId)
        UserDefaults.standard.removeObject(forKey: "NotificationService.dismissedSyntheticKey." + userId)
    }
}

extension Notification.Name {
    static let qualificationExpiryScheduleRefresh = Notification.Name("qualificationExpiryScheduleRefresh")
}
