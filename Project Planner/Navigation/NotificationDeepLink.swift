import Foundation

extension Notification.Name {
    /// iOS / in-app notification tap. `userInfo` uses `NotificationDeepLink` keys.
    static let openNotificationDeepLink = Notification.Name("openNotificationDeepLink")
    /// A tapped push waits in `NotificationDeepLink.waitingTap`.
    static let notificationTapWaiting = Notification.Name("notificationTapWaiting")
    /// A scheduled timesheet reminder reached notify-at while this app could run.
    static let timesheetSubmissionNoticeFired = Notification.Name("timesheetSubmissionNoticeFired")
}

enum NotificationDeepLink {
    nonisolated static let typeKey = "pp_type"
    static let relatedIdKey = "pp_relatedId"
    static let userIdKey = "pp_userId"
    static let weekStartKey = "pp_weekStart"
    static let dateKey = "pp_date"
    static let dayKeyKey = "pp_dayKey"
    static let catalogueKey = "pp_catalogue"
    static let organizationIdKey = "pp_organizationId"
    static let notificationIdKey = "pp_notificationId"

    /// RULEBOOK 1.16.0 §13: a tap on a push or row from another company waits here while the app switches to that
    /// company (`notificationOrganizationSwitch`), then routes once that organisation has loaded.
    static var pendingAfterOrganizationSwitch: (organizationId: String, userInfo: [String: Any])?

    /// A tapped push, kept until it can be opened. With the app closed the tap comes before the main screen is there, and
    /// the person on screen is first a stand-in with an admin's rights (`AppUser.isProvisional`): the page opened then
    /// was another one, or none. `userId`: who was signed in at the tap.
    static var waitingTap: (userId: String?, userInfo: [String: Any])?

    enum WaitingTapStep: Equatable { case wait, open, drop }

    /// `profileIsProvisional`: nil while no profile is loaded.
    static func waitingTapStep(
        tappedBy: String?,
        signedInUserId: String?,
        profileIsProvisional: Bool?,
        openOrganizationId: String?
    ) -> WaitingTapStep {
        // Nobody was signed in, or somebody else is by now: nothing opens, as before.
        guard let tappedBy, tappedBy == signedInUserId else { return .drop }
        // Which company is open decides whether another one has to be opened first, so that has to be known too.
        guard profileIsProvisional == false, openOrganizationId?.isEmpty == false else { return .wait }
        return .open
    }

    /// The waiting tap once it can be opened, given out once.
    static func takeWaitingTap(
        signedInUserId: String?,
        profileIsProvisional: Bool?,
        openOrganizationId: String?
    ) -> [String: Any]? {
        guard let tap = waitingTap else { return nil }
        let step = waitingTapStep(
            tappedBy: tap.userId,
            signedInUserId: signedInUserId,
            profileIsProvisional: profileIsProvisional,
            openOrganizationId: openOrganizationId
        )
        if step != .wait { waitingTap = nil }
        return step == .open ? tap.userInfo : nil
    }

    static func userInfo(for notification: AppNotification) -> [String: Any] {
        let paymentDay = notification.type == .timesheetSubmissionReminder ? notification.dayKey : nil
        return userInfo(
            type: notification.type,
            relatedId: notification.relatedId,
            relatedIdText: paymentDay ?? notification.relatedKey,
            // RULEBOOK 1.182.0 §13 (P830): the person the row names, never `userId`, who gets the notice.
            userId: notification.deepLinkUserId,
            weekStart: notification.deepLinkWeekStart,
            dayKey: notification.dayKey,
            catalogue: notification.catalogue,
            organizationId: notification.organizationId,
            notificationId: notification.id.uuidString
        )
    }

    static func userInfo(
        type: AppNotification.NotificationType,
        relatedId: UUID? = nil,
        relatedIdText: String? = nil,
        userId: String? = nil,
        weekStart: Date? = nil,
        dayKey: String? = nil,
        catalogue: String? = nil,
        organizationId: String? = nil,
        notificationId: String? = nil
    ) -> [String: Any] {
        var info: [String: Any] = [
            typeKey: type.rawValue
        ]
        if let relatedIdText, !relatedIdText.isEmpty {
            info[relatedIdKey] = relatedIdText
        } else if let relatedId {
            info[relatedIdKey] = relatedId.uuidString
        }
        if let userId, !userId.isEmpty {
            info[userIdKey] = userId
        }
        if let weekStart {
            info[weekStartKey] = weekStart.timeIntervalSince1970
        }
        if let dayKey, !dayKey.isEmpty {
            info[dayKeyKey] = dayKey
        }
        if let catalogue, !catalogue.isEmpty {
            info[catalogueKey] = catalogue
        }
        if let organizationId, !organizationId.isEmpty {
            info[organizationIdKey] = organizationId
        }
        if let notificationId, !notificationId.isEmpty {
            info[notificationIdKey] = notificationId
        }
        return info
    }

    /// The tap's fields through `pushPayloadFields` (RULEBOOK 1.16.0 §13: one payload shape for every platform —
    /// `notificationId`, `type`, `relatedId`, `dayKey`, `catalogue`, `userId`, `organizationId`). A push carries those
    /// keys; an in-app row tap carries the `pp_` keys, read as the same fields. Nil when the script did not answer.
    static func payloadFields(from userInfo: [String: Any]) -> [String: String]? {
        func value(_ keys: String...) -> Any {
            for key in keys {
                if let text = string(from: userInfo[key]) { return text }
            }
            return NSNull()
        }
        let row: [String: Any] = [
            "notificationId": value(notificationIdKey, "notificationId"),
            "type": value(typeKey, "type"),
            "relatedId": value(relatedIdKey, "relatedId"),
            "dayKey": value(dayKeyKey, "dayKey"),
            "catalogue": value(catalogueKey, "catalogue"),
            "userId": value(userIdKey, "userId", "targetUserId"),
            "organizationId": value(organizationIdKey, "organizationId"),
            // RULEBOOK 1.70.0 `PUSH_PAYLOAD_KEYS`: the person the notice is about (the week is read by `weekStart(from:)`
            // from `deepLinkWeekStartMs`).
            "deepLinkUserId": value("deepLinkUserId"),
        ]
        return CanonicalBusinessEngine.pushPayloadFields(row)
    }

    /// `notificationOrganizationSwitch`: the company to open before routing this tap, or nil to route in the open one.
    static func organizationToOpen(
        for userInfo: [String: Any],
        openOrganizationId: String?,
        membershipIds: [String]
    ) -> String? {
        guard let rowOrganizationId = payloadFields(from: userInfo)?["organizationId"] else { return nil }
        return CanonicalBusinessEngine.notificationOrganizationSwitch(
            rowOrganizationId: rowOrganizationId,
            openOrganizationId: openOrganizationId,
            membershipIds: membershipIds
        )
    }

    static func userInfo(from raw: [AnyHashable: Any]) -> [String: Any] {
        var info: [String: Any] = [:]
        for (key, value) in raw {
            info[String(describing: key)] = value
        }
        return info
    }

    /// Asks the script for a destination, then opens the existing screen for that kind.
    /// A nil script result does not invent a route.
    static func route(userInfo: [String: Any], user: AppUser?) {
        // RULEBOOK 1.16.0: the push payload fields (`pushPayloadFields`) route the same way as tapping the row.
        let fields = payloadFields(from: userInfo)
        let typeRaw = fields?["type"] ?? (userInfo[typeKey] as? String) ?? (userInfo["type"] as? String) ?? ""
        guard !typeRaw.isEmpty, let user else { return }
        guard let role = CanonicalBusinessEngine.accountKindFromFlags(
            isSuperAdmin: user.isSuperAdmin,
            role: user.role.rawValue,
            adminAccess: user.permissions.adminAccess,
            manager: user.permissions.manager,
            operativeMode: user.permissions.operativeMode
        ) else { return }

        let related = fields.map { $0["relatedId"] } ?? string(from: userInfo[relatedIdKey] ?? userInfo["relatedId"])
        let dayKey = fields.map { $0["dayKey"] } ?? string(from: userInfo[dayKeyKey] ?? userInfo["dayKey"])
        let catalogue = fields.map { $0["catalogue"] } ?? string(from: userInfo[catalogueKey] ?? userInfo["catalogue"])
        // The person the notice is about. An in-app row tap carries the row's own `deepLinkUserId` as `pp_userId`
        // (`userInfo(for:)`; RULEBOOK 1.182.0 §13, P830: never the row's `userId`), and nothing when the row names nobody.
        // A push carries `deepLinkUserId` from rulebook 1.70.0; its `userId` is the RECIPIENT, so a push without
        // `deepLinkUserId` (older server) never opens a person-specific screen on the recipient's own id.
        let isPush = userInfo[typeKey] == nil
        let explicitTarget = fields?["deepLinkUserId"] ?? string(from: userInfo["deepLinkUserId"])
        let rowTarget = isPush ? nil : string(from: userInfo[userIdKey])
        let pushRecipient = isPush ? (fields.map { $0["userId"] } ?? string(from: userInfo["userId"] ?? userInfo["targetUserId"])) : nil
        func resolve(_ target: String?) -> CanonicalBusinessEngine.CanonicalNotificationDestination? {
            CanonicalBusinessEngine.notificationDestination(
                type: typeRaw,
                relatedId: related,
                dayKey: dayKey,
                catalogue: catalogue,
                role: role,
                deepLinkUserId: target
            )
        }
        let destination: CanonicalBusinessEngine.CanonicalNotificationDestination
        if let target = explicitTarget ?? rowTarget {
            guard let found = resolve(target) else { return }
            destination = found
        } else {
            guard let withRecipient = resolve(pushRecipient) else { return }
            if personSpecificKinds.contains(withRecipient.kind) {
                // A push from an older server: the recipient is not the person the screen is about (a line manager's
                // "needs your signature" opened their own timesheet). A row that names no person has no recipient here.
                // Open the list instead of a person.
                guard let withoutPerson = resolve(nil) else { return }
                destination = withoutPerson
            } else {
                destination = withRecipient
            }
        }

        // The payload's `catalogue` names the job's collection when present. `userId` is the recipient, never the job.
        let jobCatalogue = (catalogue == "projects" || catalogue == "smallWorks") ? catalogue : nil
        open(destination, weekStart: weekStart(from: userInfo), jobCatalogue: jobCatalogue)
    }

    /// Destinations that open ANOTHER person (a report's timesheet, their overtime, their annual leave). A push names
    /// that person only through `deepLinkUserId`, never through `userId` (the recipient).
    private static let personSpecificKinds: Set<String> = [
        "timesheetTeamAwaiting", "timesheetTeamSigned", "overtimeUser", "annualLeavePerson",
    ]

    private static func open(
        _ destination: CanonicalBusinessEngine.CanonicalNotificationDestination,
        weekStart: Date?,
        jobCatalogue: String? = nil
    ) {
        switch destination.kind {
        // RULEBOOK 1.10.0 §13 (`notificationDestination`): a variation notice opens Variations, as web
        // (`hrefForNotificationDestination`). `variations` names the job; `variationDetail` names the variation, whose
        // job is read from the variation itself. iOS keeps variations under each job, so both open that job's
        // Variations; with no job they open the Projects tab (web's company list has no iOS screen).
        case "variations":
            openVariations(jobId: destination.relatedId, isSmallWorks: jobCatalogue.map { $0 == "smallWorks" })
        case "variationDetail":
            guard let variationId = destination.relatedId?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !variationId.isEmpty,
                  let orgId = OrganizationRulebookContext.organizationId else {
                openVariations(jobId: nil, isSmallWorks: jobCatalogue.map { $0 == "smallWorks" })
                return
            }
            Task { @MainActor in
                let parent = await FirebaseBackend.variationParent(organizationId: orgId, variationId: variationId)
                openVariations(
                    jobId: parent?.parentId,
                    isSmallWorks: parent.map { $0.parentType == .smallWork } ?? jobCatalogue.map { $0 == "smallWorks" }
                )
            }
        case "dailyOverviewDay":
            var payload: [String: Any] = ["route": MainMenuSurfaceRoute.dailyOverview.rawValue]
            if let dayKey = destination.dayKey { payload["dayKey"] = dayKey }
            postSurface(payload)
        case "projectScheduling":
            openJob(destination, section: "scheduling")
        case "smallWorksScheduling":
            openJob(destination, section: "scheduling")
        case "mySchedule":
            var payload: [String: Any] = ["route": MainMenuSurfaceRoute.mySchedule.rawValue]
            if let dayKey = destination.dayKey { payload["dayKey"] = dayKey }
            postSurface(payload)
        case "annualLeave":
            NotificationCenter.default.post(
                name: NSNotification.Name("openHoliday"),
                object: nil,
                userInfo: ["showRequests": false]
            )
        case "annualLeavePending":
            NotificationCenter.default.post(
                name: NSNotification.Name("openHoliday"),
                object: nil,
                userInfo: ["showRequests": true]
            )
        // RULEBOOK 1.40.0 §4.4: `annual_leave_adjusted` opens that person's annual leave page (Team → the person).
        case "annualLeavePerson":
            AnnualLeaveDeepLinkContext.pendingPersonUserId = destination.userId ?? destination.relatedId
            NotificationCenter.default.post(
                name: NSNotification.Name("openHoliday"),
                object: nil,
                userInfo: ["showRequests": true]
            )
        case "projectDetail":
            openJob(destination, isSmallWorks: false, section: nil)
        case "projectsList":
            NotificationCenter.default.post(
                name: NSNotification.Name("selectTab"),
                object: nil,
                userInfo: ["tab": 1]
            )
        case "smallWorksDetail":
            openJob(destination, isSmallWorks: true, section: nil)
        case "smallWorksList":
            NotificationCenter.default.post(
                name: NSNotification.Name("selectTab"),
                object: nil,
                userInfo: ["tab": 2]
            )
        case "warnings":
            postSurface(["route": MainMenuSurfaceRoute.warnings.rawValue])
            NotificationCenter.default.post(name: NSNotification.Name("navigateToWarnings"), object: nil)
        case "materialOrders":
            postSurface(["route": MainMenuSurfaceRoute.wholesalers.rawValue])
        // RULEBOOK 1.79.0 §13: a material line notice opens that job's Materials (relatedId the job id).
        case "jobMaterials":
            openJob(destination, isSmallWorks: jobCatalogue.map { $0 == "smallWorks" }, section: "materials")
        case "clients":
            postSurface(["route": MainMenuSurfaceRoute.clients.rawValue])
        case "manageUsers":
            postSurface(["route": MainMenuSurfaceRoute.manageUsers.rawValue])
        case "userEdit":
            var payload: [String: Any] = ["route": MainMenuSurfaceRoute.manageUsers.rawValue]
            if let relatedId = destination.relatedId, !relatedId.isEmpty {
                payload["editUserId"] = relatedId
            }
            postSurface(payload)
        case "tasks":
            NotificationCenter.default.post(name: NSNotification.Name("openTasksDetail"), object: nil)
        // RULEBOOK 1.79.0 §13: a toolbox talk notice names the job (relatedId) and its collection: that job's Health &
        // safety. An older row carries the talk's issue id; the receiver finds the job from the health & safety documents
        // (RULEBOOK 1.82.0 `healthSafetyIssueJob`), else opens the job list.
        case "healthSafety":
            openJob(destination, isSmallWorks: jobCatalogue.map { $0 == "smallWorks" }, section: "healthSafety")
        case "timesheetMine":
            var payload: [String: Any] = [
                "route": MainMenuSurfaceRoute.invoicing.rawValue,
                "timesheetSurface": "mine",
            ]
            if let dayKey = destination.dayKey { payload["dayKey"] = dayKey }
            if let weekStart { payload["weekStart"] = weekStart }
            postSurface(payload)
        case "timesheetTeamAwaiting":
            postTimesheetTeam(destination, surface: "teamAwaiting", weekStart: weekStart)
        case "timesheetTeamSigned":
            postTimesheetTeam(destination, surface: "teamSigned", weekStart: weekStart)
        // RULEBOOK 1.29.0 §25: the person's own Overtime page; Users' → that person → Overtime
        // (kinds from CanonicalBusinessEngine.notificationDestination).
        // 1.33.0: the request id (`relatedId`) and `dayKey` open the payrun the notice names (`overtimeNotificationRange`,
        // worked out on landing in `OvertimeDeepLinkView`).
        case "overtimeMine":
            OvertimeDeepLinkContext.pending = (destination.relatedId, destination.dayKey)
            postSurface([
                "route": MainMenuSurfaceRoute.invoicing.rawValue,
                "timesheetSurface": "overtimeMine",
            ])
        case "overtimeUser":
            OvertimeDeepLinkContext.pending = (destination.relatedId, destination.dayKey)
            var payload: [String: Any] = [
                "route": MainMenuSurfaceRoute.invoicing.rawValue,
                "timesheetSurface": "overtimeUser",
            ]
            if let userId = destination.userId, !userId.isEmpty { payload["targetUserId"] = userId }
            postSurface(payload)
        case "qualifications":
            postSurface(["route": MainMenuSurfaceRoute.qualifications.rawValue])
        case "home":
            NotificationCenter.default.post(
                name: NSNotification.Name("selectTab"),
                object: nil,
                userInfo: ["tab": 0]
            )
        case "notifications":
            postSurface(["route": MainMenuSurfaceRoute.notifications.rawValue])
        default:
            postSurface(["route": MainMenuSurfaceRoute.notifications.rawValue])
        }
    }

    /// The job's Variations tile (`WorkCatalogueDeepLink` section `variations`), or the job list when no job is known.
    /// `isSmallWorks` is the job's collection when the variation or the payload's `catalogue` names it; nil leaves it to
    /// the receiver, which looks the job up in the loaded jobs (`ContentView`, `openWorkCatalogueDetail`).
    private static func openVariations(jobId: String?, isSmallWorks: Bool?) {
        guard let raw = jobId?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            NotificationCenter.default.post(
                name: NSNotification.Name("selectTab"),
                object: nil,
                userInfo: ["tab": isSmallWorks == true ? 2 : 1]
            )
            return
        }
        var info: [String: Any] = [
            "projectId": JobKeys.inAppId(raw),
            "section": "variations",
        ]
        if let isSmallWorks { info["isSmallWorks"] = isSmallWorks }
        NotificationCenter.default.post(name: .openWorkCatalogueDetail, object: nil, userInfo: info)
    }

    private static func postTimesheetTeam(
        _ destination: CanonicalBusinessEngine.CanonicalNotificationDestination,
        surface: String,
        weekStart: Date?
    ) {
        var payload: [String: Any] = [
            "route": MainMenuSurfaceRoute.invoicing.rawValue,
            "timesheetSurface": surface,
        ]
        if let userId = destination.userId, !userId.isEmpty {
            payload["targetUserId"] = userId
        }
        if let weekStart {
            payload["weekStart"] = weekStart
        } else if let dayKey = destination.dayKey,
                  let date = CanonicalBusinessEngine.date(fromDayKey: dayKey) {
            payload["weekStart"] = date
        }
        postSurface(payload)
    }

    private static func openJob(
        _ destination: CanonicalBusinessEngine.CanonicalNotificationDestination,
        isSmallWorks: Bool? = nil,
        section: String?
    ) {
        let smallWorks = isSmallWorks ?? (destination.kind == "smallWorksScheduling" || destination.kind == "smallWorksDetail")
        // RULEBOOK 1.8.0: a job's related id is its stored document id (any case, UUID or not); `JobKeys` maps it to
        // the job's in-app id.
        guard let relatedId = destination.relatedId?.trimmingCharacters(in: .whitespacesAndNewlines), !relatedId.isEmpty else {
            NotificationCenter.default.post(
                name: NSNotification.Name("selectTab"),
                object: nil,
                userInfo: ["tab": smallWorks ? 2 : 1]
            )
            return
        }
        let projectId = JobKeys.inAppId(relatedId)
        var info: [String: Any] = [
            "projectId": projectId,
            "isSmallWorks": smallWorks,
        ]
        if let dayKey = destination.dayKey { info["dayKey"] = dayKey }
        if let section { info["section"] = section }
        // RULEBOOK 1.82.0 §13: the stored id, so the receiver can find an older toolbox notice's job by its issue id.
        info["relatedId"] = relatedId
        NotificationCenter.default.post(name: .openWorkCatalogueDetail, object: nil, userInfo: info)
    }

    private static func postSurface(_ payload: [String: Any]) {
        NotificationCenter.default.post(name: .mainMenuOpenSurface, object: nil, userInfo: payload)
    }

    private static func string(from value: Any?) -> String? {
        if let text = value as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let id = value as? UUID { return id.uuidString }
        return nil
    }

    private static func weekStart(from userInfo: [String: Any]) -> Date? {
        if let date = userInfo[weekStartKey] as? Date ?? userInfo["weekStart"] as? Date {
            return date
        }
        // Rulebook 1.70.0 push payload (`PUSH_PAYLOAD_KEYS`): `deepLinkWeekStartMs`, epoch milliseconds as text (FCM
        // data values are strings).
        if let raw = userInfo["deepLinkWeekStartMs"] {
            if let number = raw as? NSNumber { return Date(timeIntervalSince1970: number.doubleValue / 1000) }
            if let text = string(from: raw), let ms = Double(text) { return Date(timeIntervalSince1970: ms / 1000) }
        }
        // Fallback: `deepLinkWeekStart` — epoch seconds or milliseconds, an ISO instant, or an organisation day key.
        if let raw = userInfo["deepLinkWeekStart"] {
            if let number = raw as? NSNumber { return epochDate(number.doubleValue) }
            if let text = string(from: raw) {
                if let value = Double(text) { return epochDate(value) }
                if let date = ISO8601DateFormatter().date(from: text) { return date }
                let fractional = ISO8601DateFormatter()
                fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                if let date = fractional.date(from: text) { return date }
                if let date = CanonicalBusinessEngine.date(fromDayKey: text) { return date }
            }
        }
        if let interval = userInfo[weekStartKey] as? TimeInterval ?? userInfo["weekStart"] as? TimeInterval {
            return Date(timeIntervalSince1970: interval)
        }
        if let number = userInfo[weekStartKey] as? NSNumber ?? userInfo["weekStart"] as? NSNumber {
            return Date(timeIntervalSince1970: number.doubleValue)
        }
        return nil
    }

    /// Epoch seconds, or milliseconds when the number is too large to be seconds.
    private static func epochDate(_ value: Double) -> Date {
        Date(timeIntervalSince1970: value > 100_000_000_000 ? value / 1000 : value)
    }
}
