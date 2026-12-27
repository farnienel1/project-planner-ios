//
//  ContentView.swift
//  Project Planner
//
//  Created by Assistant on 29/09/2025.
//

import SwiftUI
import Combine
import FirebaseAuth

// Preference key to track if we're in a detail view (should hide bottom menu)
struct HideBottomMenuKey: PreferenceKey {
    static var defaultValue: Bool = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = nextValue() || value
    }
}

// Environment key to track navigation depth
struct NavigationDepthKey: EnvironmentKey {
    static let defaultValue: Int = 0
}

extension EnvironmentValues {
    var navigationDepth: Int {
        get { self[NavigationDepthKey.self] }
        set { self[NavigationDepthKey.self] = newValue }
    }
}


private enum TabAccessibility {
    static func identifier(for title: String) -> String {
        switch title.replacingOccurrences(of: "\n", with: " ") {
        case "Home": return "tab.home"
        case "Projects": return "tab.projects"
        // RULEBOOK 1.133.0 (row 4): the tab words come from `NAVIGATION_PAGE_LABELS`; the ids stay as they were.
        case "Small Works", "Small works": return "tab.smallWorks"
        case "Manage Operatives", "Operatives": return "tab.operatives"
        case "Annual Leave": return "tab.leave"
        case "Settings": return "tab.settings"
        case "Managers": return "tab.managers"
        case "Wholesalers": return "tab.wholesalers"
        case "Sub Contractors", "Sub contractors": return "tab.subcontractors"
        case "Help", "Help & support": return "tab.help"
        default: return "tab.\(AccessibilityID.token(title))"
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    @EnvironmentObject var projectStore: ProjectStore
    @EnvironmentObject var operativeStore: OperativeStore
    @EnvironmentObject var bookingStore: BookingStore
    @EnvironmentObject var managerScheduleStore: ManagerScheduleStore
    @EnvironmentObject var userStore: UserStore
    /// Review of #274: a roster publish rescans warnings only when a field the scan reads changed.
    @State private var warningsRosterRescanGate = WarningsRosterRescanGate()
    @EnvironmentObject var taskStore: ProjectTaskStore
    @EnvironmentObject var holidayStore: HolidayStore
    @EnvironmentObject var subcontractorStore: SubcontractorStore
    @EnvironmentObject var appSettings: AppSettingsStore
    @EnvironmentObject var notificationService: NotificationService
    @Environment(\.scenePhase) private var scenePhase

    @State private var selectedTab = 0
    /// Bumped when a tab is chosen again while it is open and its screen does not pop itself (`resetNavigationForTab`
    /// is handled only by Projects, Small works, Operatives and Managers): part of `mainTabContent`'s `.id`, so the
    /// tab's NavigationStack is rebuilt at its root. Owner bug 23 Nov: More → Settings while on Payment runs &
    /// timesheets stayed on Payment runs.
    @State private var tabRootGeneration = 0
    /// The tab to rebuild at its root once the person agrees to discard an open settings screen's unsaved draft.
    @State private var tabAwaitingDiscard: Int?
    @State private var showMoreMenuSheet = false
    @State private var showingMenuSignOutConfirmation = false
    @State private var previousTab: Int? = nil
    @State private var hideBottomMenu = false
    @State private var showingHolidaySheet = false
    @State private var holidaySheetShowRequests = false
    @State private var showingBookingToast = false
    @State private var bookingToastText: String?
    @State private var relayingMainMenuSurface = false
    @State private var isReorderingTabs = false
    @State private var orderedMovableTabTags: [Int] = []
    @State private var jiggleTabs = false
    @State private var jiggleTask: Task<Void, Never>?
    @State private var tabButtonFrames: [Int: CGRect] = [:]
    @State private var isInitialDataLoading = false
    @State private var lastLoadedOrganizationId: String?
    
    /// Drives TabView `.id` so the page controller is recreated when role preview adds/removes tabs (avoids UIPageViewController deadlock on invalid selection).
    private var tabViewIdentity: String {
        var keys: [String] = ["0", "5"]
        if userStore.isAnnualLeaveFeatureEnabled() { keys.append("8") }
        if userStore.canViewHelp() { keys.append("6") }
        if userStore.canViewProjects() { keys.append(contentsOf: ["1", "2"]) }
        if userStore.canViewOperatives() { keys.append("3") }
        if userStore.canViewManagers() { keys.append("4") }
        if userStore.canAccessWholesalers() { keys.append("7") }
        if userStore.canManageSubcontractors() { keys.append("9") }
        let preset = userStore.roleTestingPreset.map(\.rawValue) ?? "none"
        let al = userStore.isAnnualLeaveFeatureEnabled() ? "1" : "0"
        return preset + "|" + keys.sorted().joined(separator: ",") + "|al" + al
    }

    var body: some View {
        contentShellWithSheets
            // A tapped push opens as soon as this screen, the person's own profile and their company are there.
            .onAppear { openWaitingNotificationTap() }
            .onReceive(NotificationCenter.default.publisher(for: .notificationTapWaiting)) { _ in openWaitingNotificationTap() }
            .onChange(of: userStore.currentUser?.isProvisional) { _, _ in openWaitingNotificationTap() }
            .onChange(of: firebaseBackend.currentOrganization?.firestoreDocumentId) { _, _ in openWaitingNotificationTap() }
    }

    @ViewBuilder
    private var contentShellWithSheets: some View {
        contentShellWithRouting
            .sheet(isPresented: $showingHolidaySheet) {
                HolidayView(showRequests: holidaySheetShowRequests, presentedAsSheet: true)
                    .environmentObject(holidayStore)
                    .environmentObject(userStore)
                    .environmentObject(operativeStore)
                    .environmentObject(firebaseBackend)
                    .environmentObject(notificationService)
                    .environmentObject(appSettings)
            }
            .sheet(isPresented: $showMoreMenuSheet) {
                MainMenuMoreSheet()
                    .environmentObject(userStore)
                    .environmentObject(projectStore)
                    .environmentObject(operativeStore)
            }
            .overlay(alignment: .top) {
                if showingBookingToast, let bookingToastText {
                    HStack(spacing: 10) {
                        Image(systemName: "calendar.badge.plus")
                            .foregroundStyle(.white)
                        Text(bookingToastText)
                            .font(.subheadline)
                            .foregroundStyle(.white)
                            .lineLimit(2)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .background(Color.green.opacity(0.95))
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .shadow(color: .black.opacity(0.2), radius: 6, x: 0, y: 3)
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
    }

    @ViewBuilder
    private var contentShellWithRouting: some View {
        contentShellCore
            .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("goBackToPreviousTab"))) { _ in
                selectTab(0)
            }
            .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("selectTab"))) { notification in
                DispatchQueue.main.async {
                    showMoreMenuSheet = false
                    if let userInfo = notification.userInfo,
                       let tab = userInfo["tab"] as? Int {
                        selectTab(tab)
                    }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .mainMenuEditTabBar)) { _ in
                showMoreMenuSheet = false
                DispatchQueue.main.async {
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                        isReorderingTabs = true
                    }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .mainMenuOpenSurface)) { notification in
                if relayingMainMenuSurface {
                    relayingMainMenuSurface = false
                    return
                }
                guard selectedTab != 0 else { return }
                let payload = notification.userInfo
                showMoreMenuSheet = false
                selectTab(0)
                relayingMainMenuSurface = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    NotificationCenter.default.post(name: .mainMenuOpenSurface, object: nil, userInfo: payload)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .timesheetSubmissionNoticeFired)) { _ in
                Task { await notificationService.refreshTimesheetSubmissionReminders() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .openNotificationDeepLink)) { notification in
                let info = NotificationDeepLink.userInfo(from: notification.userInfo ?? [:])
                openNotificationTap(info)
            }
            .onReceive(NotificationCenter.default.publisher(for: .organizationDidLoad)) { _ in
                routePendingNotificationTapIfReady()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("navigateToTimesheetReview"))) { notification in
                let payload = notification.userInfo
                selectTab(0)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    NotificationCenter.default.post(
                        name: .mainMenuOpenSurface,
                        object: nil,
                        userInfo: [
                            "route": MainMenuSurfaceRoute.invoicing.rawValue,
                            "targetUserId": payload?["targetUserId"] as? String ?? "",
                            "weekStart": payload?["weekStart"] as? Date ?? Date()
                        ]
                    )
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("openHoliday"))) { notification in
                DispatchQueue.main.async {
                    guard userStore.isAnnualLeaveFeatureEnabled() else { return }
                    holidaySheetShowRequests = (notification.userInfo?["showRequests"] as? Bool) ?? false
                    showingHolidaySheet = false
                    if selectedTab != 8 {
                        previousTab = selectedTab
                        selectedTab = 8
                    }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .mainMenuSignOut)) { _ in
                showMoreMenuSheet = false
                // Ask first (and warn about changes still waiting to sync), as Settings does. The menu sheet closes
                // first, so the alert is shown once it has gone.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    showingMenuSignOutConfirmation = true
                }
            }
            .alert(
                "Discard unsaved changes?",
                isPresented: Binding(
                    get: { tabAwaitingDiscard != nil },
                    set: { if !$0 { tabAwaitingDiscard = nil } }
                )
            ) {
                Button("Keep editing", role: .cancel) { tabAwaitingDiscard = nil }
                    .accessibilityIdentifier("mainTab.discard.keep")
                Button("Discard", role: .destructive) {
                    tabAwaitingDiscard = nil
                    rebuildOpenTabAtRoot()
                }
                .accessibilityIdentifier("mainTab.discard.confirm")
            } message: {
                Text("You have changes that have not been saved. Leave this page and discard them?")
            }
            .signOutConfirmation(
                isPresented: $showingMenuSignOutConfirmation,
                firebaseBackend: firebaseBackend,
                userStore: userStore,
                idPrefix: "mainMenu.signOut"
            )
            .onReceive(NotificationCenter.default.publisher(for: .openWorkCatalogueDetail)) { notification in
                guard let projectId = notification.userInfo?["projectId"] as? UUID else { return }
                // RULEBOOK 1.82.0 §13 (owner 24 Nov, item 4): an older toolbox notice carries the talk's issue id. When
                // no loaded job has that id, find the job whose health & safety documents hold the issue and open it.
                if notification.userInfo?["section"] as? String == "healthSafety",
                   let relatedId = notification.userInfo?["relatedId"] as? String,
                   notification.userInfo?["resolvedFromIssue"] == nil,
                   !(projectStore.projects + projectStore.smallWorks).contains(where: { $0.id == projectId || $0.documentId.lowercased() == relatedId.lowercased() }) {
                    let jobs = projectStore.projects + projectStore.smallWorks
                    Task {
                        if let job = await firebaseBackend.toolboxNoticeJob(issueId: relatedId, jobs: jobs) {
                            NotificationCenter.default.post(name: .openWorkCatalogueDetail, object: nil, userInfo: [
                                "projectId": job.id, "isSmallWorks": job.isSmallWorksDocument, "section": "healthSafety",
                                "relatedId": job.documentId, "resolvedFromIssue": true,
                            ])
                        } else {
                            NotificationCenter.default.post(name: NSNotification.Name("selectTab"), object: nil, userInfo: ["tab": 1])
                        }
                    }
                    return
                }
                // A variation notice may not say which collection its job is in: the loaded jobs answer it.
                let isSmallWorks = notification.userInfo?["isSmallWorks"] as? Bool
                    ?? projectStore.smallWorks.contains(where: { $0.id == projectId })
                let tab = isSmallWorks ? 2 : 1
                showMoreMenuSheet = false
                showingHolidaySheet = false
                WorkCatalogueDeepLink.set(
                    projectId: projectId,
                    isSmallWorks: isSmallWorks,
                    dayKey: notification.userInfo?["dayKey"] as? String,
                    section: notification.userInfo?["section"] as? String
                )
                if selectedTab != tab {
                    previousTab = selectedTab
                    selectedTab = tab
                }
                let payload: [String: Any] = ["projectId": projectId, "isSmallWorks": isSmallWorks]
                NotificationCenter.default.post(name: .pushWorkCatalogueDetail, object: nil, userInfo: payload)
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: .pushWorkCatalogueDetail, object: nil, userInfo: payload)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .qualificationExpiryScheduleRefresh)) { _ in
                Task { await notificationService.refreshQualificationExpiryReminders() }
            }
            // Launch checklist 1.128: a line manager change (or anyone joining / leaving) reaches the roster live; the
            // expiry reminders this phone schedules for its reports follow it, a moment after the roster settles.
            // Only fields the rules read (`WarningsRosterFingerprint`: line managers, level, active, membership),
            // never a `lastSeenAt` heartbeat or a push-token write (review of #338).
            .onReceive(
                userStore.$organizationUsers
                    .map { WarningsRosterFingerprint.value($0) }
                    .removeDuplicates()
                    .dropFirst()
                    .debounce(for: .seconds(2), scheduler: DispatchQueue.main)
            ) { _ in
                Task { await notificationService.refreshQualificationExpiryReminders() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .bookingStoreDidChange)) { _ in
                scheduleWarningsForBookingChange()
            }
            .onReceive(NotificationCenter.default.publisher(for: Notification.Name("managerScheduleDidChange"))) { _ in
                scheduleWarningsForBookingChange()
            }
            // RULEBOOK §5: leave, people and dismissed warnings changed on another device (live listeners).
            .onReceive(NotificationCenter.default.publisher(for: .liveWarningInputsDidChange)) { _ in
                scheduleWarningsForBookingChange()
            }
            // Owner report 23 Nov / review of #274: the first scan no longer waits out the 30 s launch quiet, so it can
            // run on the roster saved on this phone. When the roster then arrives from the server, or changes in a field
            // the scan reads (`WarningsRosterFingerprint`; never a `lastSeenAt` heartbeat or a push-token write), scan
            // again, as leave and bookings already do; the scheduler collapses a burst into one scan.
            .onReceive(userStore.$organizationUsers) { users in
                if warningsRosterRescanGate.shouldRescan(for: users) {
                    scheduleWarningsForBookingChange()
                }
            }
    }

    /// Debounced warning scan for booking changes on every tab. Home only updates its badge.
    private func scheduleWarningsForBookingChange() {
        WarningsRefreshHelper.scheduleBookingDrivenRefresh(
            operativeStore: operativeStore,
            bookingStore: bookingStore,
            projectStore: projectStore,
            userStore: userStore,
            managerScheduleStore: managerScheduleStore,
            holidayStore: holidayStore,
            firebaseBackend: firebaseBackend,
            appSettings: appSettings
        )
    }

    private var organizationDayWatch: OrganizationDayWatchModifier {
        OrganizationDayWatchModifier(
            cutOffMinutes: {
                let organization = firebaseBackend.currentOrganization
                return OrgMaterialCutOff.clockMinutes(
                    stored: organization?.settings.materialCutOff, organizationLoaded: organization != nil
                )
            },
            onNewDay: { redrawPagesForNewDay() },
            onWarningsDue: { scheduleWarningsForBookingChange() }
        )
    }

    /// Every open page works out "today" when it is drawn, from one of these stores: midnight draws them again.
    private func redrawPagesForNewDay() {
        firebaseBackend.objectWillChange.send()
        userStore.objectWillChange.send()
        projectStore.objectWillChange.send()
        operativeStore.objectWillChange.send()
        bookingStore.objectWillChange.send()
        managerScheduleStore.objectWillChange.send()
        holidayStore.objectWillChange.send()
        taskStore.objectWillChange.send()
    }

    @ViewBuilder
    private var contentShellCore: some View {
        VStack(spacing: 0) {
            if userStore.roleTestingPreset != nil, let preset = userStore.roleTestingPreset {
                roleTestingBanner(preset: preset)
            }
            mainTabContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .preference(key: HideBottomMenuKey.self, value: false)
                .modifier(organizationDayWatch)
            if !hideBottomMenu {
                bottomBar
            }
        }
        .background(ProjectWorksRevampColors.canvas)
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .tint(Color.theme.primary(for: appSettings.settings.colorScheme))
        .onPreferenceChange(HideBottomMenuKey.self) { value in
            withAnimation(.easeInOut(duration: 0.3)) {
                hideBottomMenu = value
            }
        }
        .onChange(of: selectedTab) { oldValue, newValue in
            if newValue == 0 {
                previousTab = nil
            }
        }
        .onChange(of: tabViewIdentity) { _, _ in
            showMoreMenuSheet = false
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                if !isValidTabTag(selectedTab) {
                    selectedTab = 0
                }
            }
            syncMovableTabOrderWithCurrentPermissions()
        }
        .onChange(of: firebaseBackend.currentUser?.uid) { _, _ in
            syncMovableTabOrderWithCurrentPermissions()
        }
        .onAppear {
            syncMovableTabOrderWithCurrentPermissions()
            // A notification tap that switched company may finish while this view was rebuilt.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                routePendingNotificationTapIfReady()
            }
            print("🔥🔥🔥 DEBUG: Connecting Firebase backend to stores in ContentView...")
            projectStore.setFirebaseBackend(firebaseBackend)
            operativeStore.setFirebaseBackend(firebaseBackend)
            bookingStore.setFirebaseBackend(firebaseBackend)
            userStore.setFirebaseBackend(firebaseBackend)
            print("🔥🔥🔥 DEBUG: Firebase backend connection complete in ContentView")

            if firebaseBackend.isAuthenticated
                && firebaseBackend.currentOrganization == nil
                && !firebaseBackend.isBootstrappingOrgDataLoad
                && !firebaseBackend.hasBootstrappedOrgDataLoad {
                print("🔥🔥🔥 DEBUG: ⚠️ Organization is nil on app appear, waiting for normal load...")
                Task {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    if firebaseBackend.currentOrganization == nil
                        && !firebaseBackend.isBootstrappingOrgDataLoad
                        && !firebaseBackend.hasBootstrappedOrgDataLoad {
                        print("🔥🔥🔥 DEBUG: ⚠️ Organization still nil after normal load, attempting recovery...")
                        if let userId = firebaseBackend.currentUser?.uid {
                            await firebaseBackend.loadUserOrganizationWithRecovery(userId: userId)
                        }
                    }
                }
            }
            
            Task {
                await userStore.loadCurrentUser()
            }
            Task { await refreshNotificationDelivery() }
        }
        .onChange(of: notificationService.bookingToastMessage) { _, newValue in
            guard let text = newValue, !text.isEmpty else { return }
            bookingToastText = text
            withAnimation(.easeInOut(duration: 0.2)) { showingBookingToast = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                withAnimation(.easeInOut(duration: 0.2)) { showingBookingToast = false }
                notificationService.bookingToastMessage = nil
            }
        }
        .onChange(of: firebaseBackend.currentOrganization) { oldValue, newValue in
            let oldOrgId = oldValue?.firestoreDocumentId
            let newOrgId = newValue?.firestoreDocumentId
            if let newOrgId, newOrgId != oldOrgId {
                if oldOrgId != nil {
                    // Real org switch — reset and reload once.
                    print("🔥🔥🔥 DEBUG: Organization switched to \(newOrgId) - reloading all data once")
                    lastLoadedOrganizationId = nil
                    firebaseBackend.hasBootstrappedOrgDataLoad = false
                    firebaseBackend.isBootstrappingOrgDataLoad = false
                    Task {
                        await performInitialDataLoadIfNeeded(force: true)
                    }
                } else {
                    // First org assignment: RootView owns store bootstrap. Do not call bootstrap
                    // here — racing the RootView wait-loop caused a second full load storm / freeze.
                    print("🔥🔥🔥 DEBUG: Organization assigned \(newOrgId) - ContentView side work only (RootView owns bootstrap)")
                    Task {
                        await completeFirstOrgAssignmentSideWork(organizationId: newOrgId)
                    }
                }
            } else if oldValue != nil && newValue == nil {
                print("🔥🔥🔥 DEBUG: ⚠️ Organization was lost, attempting recovery...")
                lastLoadedOrganizationId = nil
                Task {
                    if let userId = firebaseBackend.currentUser?.uid {
                        await firebaseBackend.loadUserOrganizationWithRecovery(userId: userId)
                    }
                }
            }
        }
        .onChange(of: userStore.currentUser?.id) { _, _ in
            // Reminder scheduling hits UNUserNotificationCenter + org users — keep off first paint.
            Task {
                try? await Task.sleep(nanoseconds: 35_000_000_000)
                await notificationService.refreshDailyMaterialCutOffReminder()
                await notificationService.refreshQualificationExpiryReminders()
            }
        }
        // Owner report 24 Nov: "Last active" also moves while the app stays open, not only on returning to it.
        // Every `LastSeenHeartbeat.intervalSeconds` in the foreground; the 2-minute throttle still applies.
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: LastSeenHeartbeat.intervalNanoseconds)
                guard !Task.isCancelled, scenePhase == .active else { return }
                await userStore.recordCurrentUserLastSeenIfDue()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                notificationService.clearAppIconBadgeIfNeeded()
                Task { await refreshNotificationDelivery() }
                Task {
                    await userStore.recordCurrentUserLastSeenIfDue()
                    await reloadOpenOrganizationData()
                    notificationService.promoteScheduledDeadlineNotifications()
                    // Do not reload the full notifications inbox on every foreground —
                    // that alone can jetsam Simulator orgs with 100+ notification docs.
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .authClaimsDidRefresh)) { _ in
            // RULEBOOK 1.32.4 §16: the ID token now carries new claims (role, toggle, membership or active state
            // changed). Screens may have been refused or may show access that changed: reload as on returning to the app.
            Task { await reloadOpenOrganizationData(claimsRefreshed: true) }
        }
        .onChange(of: appSettings.settings.notifications.materialOrderCutOff) { _, _ in
            Task { await notificationService.refreshDailyMaterialCutOffReminder() }
        }
        .onChange(of: firebaseBackend.currentOrganization?.settings.materialCutOff) { _, _ in
            Task { await notificationService.refreshDailyMaterialCutOffReminder() }
        }
        .onChange(of: isReorderingTabs) { _, newValue in
            if newValue {
                jiggleTask?.cancel()
                jiggleTask = Task {
                    while !Task.isCancelled {
                        await MainActor.run {
                            withAnimation(.easeInOut(duration: 0.1)) {
                                jiggleTabs.toggle()
                            }
                        }
                        try? await Task.sleep(nanoseconds: 120_000_000)
                    }
                }
            } else {
                jiggleTask?.cancel()
                jiggleTask = nil
                jiggleTabs = false
            }
        }
    }
    
    /// Prompts for notification permission if it was never requested, and keeps the inbox listener attached.
    /// Reloads the open organisation's data and re-attaches any organisation listener that dropped (attached ones are
    /// kept). Returning to the app and a refreshed auth-claims token (`.authClaimsDidRefresh`) both run it.
    @MainActor
    private func reloadOpenOrganizationData(claimsRefreshed: Bool = false) async {
        // Refresh the signed-in account so permission toggles (e.g. Annual Leave Management) applied by an admin
        // take effect without requiring sign-out.
        let levelBefore = userStore.currentUser?.rosterListKind
        await userStore.loadCurrentUser()
        guard firebaseBackend.hasBootstrappedOrgDataLoad else { return }
        bookingStore.loadData()
        managerScheduleStore.loadData(force: true)
        PlannerStoreWiring.startOrgLiveListeners(
            firebaseBackend: firebaseBackend,
            projectStore: projectStore,
            operativeStore: operativeStore,
            subcontractorStore: subcontractorStore,
            taskStore: taskStore,
            holidayStore: holidayStore,
            userStore: userStore
        )
        // A level change (or new claims) reads the roster and the Operatives list again from the server, never the
        // copy loaded under the previous level (`UserStore.rosterNeedsFreshLoad`). On its own task, after the booking
        // reloads and listeners above, so they never wait for it.
        if UserStore.rosterNeedsFreshLoad(
            levelBefore: levelBefore,
            levelAfter: userStore.currentUser?.rosterListKind,
            claimsRefreshed: claimsRefreshed
        ) {
            operativeStore.loadData()
            Task { await userStore.loadOrganizationUsers(forceRefresh: true) }
        }
    }

    private func refreshNotificationDelivery() async {
        guard firebaseBackend.isAuthenticated, userStore.currentUser != nil else { return }
        await notificationService.ensureSystemNotificationAuthorizationIfNeeded()
        notificationService.startInboxListenerIfNeeded()
        await notificationService.refreshTimesheetSubmissionReminders()
    }

    private func completeFirstOrgAssignmentSideWork(organizationId: String) async {
        guard firebaseBackend.isAuthenticated else { return }
        if organizationId == lastLoadedOrganizationId { return }

        await userStore.loadCurrentUser()
        appSettings.loadSettings()
        lastLoadedOrganizationId = organizationId

        // Defer non-UI sync / local reminder work well past quiet + Home warnings warm.
        // At ~35s this used to rewrite every operative via updateOperative→saveDataInternal
        // while Home was also warming warnings — that jetsamed Simulator on Home.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 55_000_000_000)
            while WarningsRefreshHelper.isHomeWarningsWarmInFlight {
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            print("🔥🔥🔥 DEBUG: Post-quiet side work starting (operative sync + reminders)…")
            // Roster rows are synced only from staff devices; pay is mirrored only where
            // `canChangePersonPay` allows, other fields as changed-only partial updates (§8, §11).
            if !userStore.isOperativeMode() {
                await userStore.syncActiveOperativesWithUserAccounts(operativeStore: operativeStore)
            }
            await notificationService.refreshDailyMaterialCutOffReminder()
            await notificationService.refreshQualificationExpiryReminders()
            print("🔥🔥🔥 DEBUG: Post-quiet side work finished")
        }
    }

    private func performInitialDataLoadIfNeeded(force: Bool = false) async {
        guard firebaseBackend.isAuthenticated else { return }
        guard !isInitialDataLoading else { return }

        let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId
        if !force, let organizationId, organizationId == lastLoadedOrganizationId {
            return
        }

        isInitialDataLoading = true
        defer { isInitialDataLoading = false }

        // Never start a second bootstrap while one is already in flight (including org wait).
        if force || (!firebaseBackend.hasBootstrappedOrgDataLoad && !firebaseBackend.isBootstrappingOrgDataLoad) {
            await PlannerStoreWiring.bootstrapOrgDataIfNeeded(
                firebaseBackend: firebaseBackend,
                userStore: userStore,
                projectStore: projectStore,
                operativeStore: operativeStore,
                bookingStore: bookingStore,
                managerScheduleStore: managerScheduleStore,
                subcontractorStore: subcontractorStore,
                taskStore: taskStore,
                holidayStore: holidayStore,
                notificationService: notificationService
            )
        }

        await userStore.loadCurrentUser()
        appSettings.loadSettings()

        // Defer non-UI sync / local reminder work well past quiet + Home warnings warm.
        // At ~35s this used to rewrite every operative via updateOperative→saveDataInternal
        // while Home was also warming warnings — that jetsamed Simulator on Home.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 55_000_000_000)
            while WarningsRefreshHelper.isHomeWarningsWarmInFlight {
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            print("🔥🔥🔥 DEBUG: Post-quiet side work starting (operative sync + reminders)…")
            // Roster rows are synced only from staff devices; pay is mirrored only where
            // `canChangePersonPay` allows, other fields as changed-only partial updates (§8, §11).
            if !userStore.isOperativeMode() {
                await userStore.syncActiveOperativesWithUserAccounts(operativeStore: operativeStore)
            }
            await notificationService.refreshDailyMaterialCutOffReminder()
            await notificationService.refreshQualificationExpiryReminders()
            print("🔥🔥🔥 DEBUG: Post-quiet side work finished")
        }

        if let organizationId {
            lastLoadedOrganizationId = organizationId
        }
    }
    
    /// Single visible root (no `TabView`). Hiding the system tab bar + `TabView` left the main area blank on recent iOS SDKs; we already use a custom bottom bar.
    @ViewBuilder
    private var mainTabContent: some View {
        Group {
            switch selectedTab {
            case 0:
                // Home is not the root of a navigation stack. That stack stayed a blank
                // white screen on iOS 27 and covered the tab bar.
                HomeView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case 1:
                // Same as Small Works: the screen owns its one NavigationStack. Wrapping it again crashes on open.
                if userStore.canViewProjects() {
                    ProjectsView()
                } else {
                    NavigationStack { HomeView() }
                }
            case 2:
                if userStore.canViewProjects() {
                    SmallWorksView()
                } else {
                    NavigationStack { HomeView() }
                }
            case 3:
                if userStore.canViewOperatives() {
                    NavigationStack { OperativesView() }
                } else {
                    NavigationStack { HomeView() }
                }
            case 4:
                if userStore.canViewManagers() {
                    NavigationStack {
                        ManagersView()
                            .toolbar(.hidden, for: .navigationBar)
                    }
                } else {
                    NavigationStack { HomeView() }
                }
            case 5:
                NavigationStack { SettingsView() }
            case 6:
                if userStore.canViewHelp() {
                    NavigationStack { HelpView(showsTabBackButton: true) }
                } else {
                    NavigationStack { HomeView() }
                }
            case 7:
                if userStore.canAccessWholesalers() {
                    WholesalersView()
                        .environmentObject(userStore)
                        .environmentObject(firebaseBackend)
                } else {
                    NavigationStack { HomeView() }
                }
            case 8:
                HolidayView(showRequests: holidaySheetShowRequests, presentedAsSheet: false)
                    .environmentObject(holidayStore)
                    .environmentObject(userStore)
                    .environmentObject(operativeStore)
                    .environmentObject(firebaseBackend)
                    .environmentObject(notificationService)
                    .environmentObject(appSettings)
            case 9:
                if userStore.canManageSubcontractors() {
                    NavigationStack {
                        SubcontractorsView()
                            .environmentObject(subcontractorStore)
                            .environmentObject(userStore)
                    }
                } else {
                    NavigationStack { HomeView() }
                }
            default:
                NavigationStack { HomeView() }
            }
        }
        .id("main-tab-\(selectedTab)-\(tabRootGeneration)")
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ProjectWorksRevampColors.canvas)
        // Avoid `.id(tabViewIdentity)` here: when the profile loads, permissions change and rebuilding the entire
        // `NavigationStack` for every tab can freeze the home shell on iOS 18+ (we no longer use `TabView`).
    }
    
    @ViewBuilder
    private var bottomBar: some View {
        let topSecondary = Array(secondaryTabItems.prefix(2))
        let bottomSecondary = Array(secondaryTabItems.dropFirst(2))
        
        VStack(spacing: 8) {
            if isReorderingTabs {
                HStack {
                    Spacer()
                    Text("Drag icons to reorder")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(PPColor.brand.opacity(0.15))
                        .foregroundColor(PPColor.brand)
                        .clipShape(Capsule())
                }
                .padding(.horizontal, 12)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
            
            if isReorderingTabs, !secondaryTabItems.isEmpty {
                if !topSecondary.isEmpty {
                    tabRow(for: topSecondary, isSecondary: false, showsMoreToggle: false)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                if !bottomSecondary.isEmpty {
                    tabRow(for: bottomSecondary, isSecondary: true)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            
            tabRow(for: primaryTabItems, isSecondary: false, showsMoreToggle: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 8)
        .coordinateSpace(name: "tabReorderArea")
        .onPreferenceChange(TabFramePreferenceKey.self) { frames in
            tabButtonFrames = frames
        }
        .background(
            Color(.systemBackground).opacity(0.9)
                .shadow(color: Color.black.opacity(0.1), radius: 4, x: 0, y: -2)
                .shadow(color: Color.black.opacity(0.05), radius: 10, x: 0, y: -2)
        )
    }
    
    private func roleTestingBanner(preset: RoleTestingPreset) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "theatermasks.fill")
                .foregroundStyle(.white)
            VStack(alignment: .leading, spacing: 2) {
                Text("Role preview: \(preset.title)")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                Text("Navigation matches this role. Firebase still uses your real account — some actions may fail if your real permissions differ.")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.95))
            }
            Spacer(minLength: 0)
            Button {
                userStore.roleTestingPreset = nil
            } label: {
                Text("Reset")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.white.opacity(0.22))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .accessibilityIdentifier("shell.stopRolePreview")
            .accessibilityLabel("Stop role preview")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.orange.gradient)
    }
}

extension ContentView {
    private struct TabFramePreferenceKey: PreferenceKey {
        static var defaultValue: [Int: CGRect] = [:]
        static func reduce(value: inout [Int: CGRect], nextValue: () -> [Int: CGRect]) {
            value.merge(nextValue(), uniquingKeysWith: { _, new in new })
        }
    }

    private struct TabButtonConfig: Identifiable {
        let tag: Int
        let title: String
        let icon: String
        let multilineTitle: Bool
        let requiresPermission: Bool
        
        var id: Int { tag }
    }
    
    private var primaryTabItems: [TabButtonConfig] {
        let defaultPrimaryMovableCount = defaultPrimaryTabItems.count - 1
        let movable = orderedMovableTabItems
        let primaryMovable = Array(movable.prefix(max(defaultPrimaryMovableCount, 0)))
        
        var items: [TabButtonConfig] = [
            TabButtonConfig(tag: 0, title: "Home", icon: "house.fill", multilineTitle: false, requiresPermission: true)
        ]
        items.append(contentsOf: primaryMovable)
        return items
    }
    
    private var secondaryTabItems: [TabButtonConfig] {
        let defaultPrimaryMovableCount = defaultPrimaryTabItems.count - 1
        let movable = orderedMovableTabItems
        return Array(movable.dropFirst(max(defaultPrimaryMovableCount, 0)))
    }
    
    // TODO(UI): Tab bar is a custom row, not a TabView, so .ppTabBarStyle() is not applied. Colours only.
    @ViewBuilder
    private func tabRow(for items: [TabButtonConfig], isSecondary: Bool, showsMoreToggle: Bool = true) -> some View {
        HStack(spacing: 12) {
            ForEach(items) { item in
                tabButton(for: item)
            }
            
            if isSecondary {
                Button {
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                        isReorderingTabs.toggle()
                    }
                } label: {
                    VStack(spacing: 2) {
                        Image(systemName: isReorderingTabs ? "checkmark.circle.fill" : "pencil.circle")
                            .font(.system(size: 20, weight: .medium))
                        Text(isReorderingTabs ? "Done" : "Edit")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .foregroundColor(isReorderingTabs ? PPColor.brand : .primary)
                }
                    .accessibilityIdentifier("tab.edit")
            } else {
                if !showsMoreToggle || secondaryTabItems.isEmpty {
                    Spacer(minLength: 0)
                } else {
                    Button {
                        if isReorderingTabs {
                            return
                        }
                        showMoreMenuSheet = true
                    } label: {
                        VStack(spacing: 2) {
                            Image(systemName: showMoreMenuSheet ? "ellipsis.circle.fill" : "ellipsis.circle")
                                .font(.system(size: 20, weight: .medium))
                            Text("More")
                                .font(.system(size: 10, weight: .medium))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .foregroundColor(
                            showMoreMenuSheet
                                ? PPColor.brand
                                : Color.primary.opacity(0.85)
                        )
                    }
                        .accessibilityIdentifier("tab.more")
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            Capsule()
                .fill(.ultraThinMaterial)
        )
    }
    
    private func tabButton(for config: TabButtonConfig) -> some View {
        let isMovable = config.tag != 0
        return Button {
            if isReorderingTabs && isMovable {
                return
            }
            selectTab(config.tag)
        } label: {
            VStack(spacing: 2) {
                Image(systemName: config.icon)
                    .font(.system(size: 20, weight: .medium))
                Text(config.title)
                    .font(.system(size: 10, weight: .medium))
                    .multilineTextAlignment(.center)
                    .lineLimit(config.multilineTitle ? 2 : 1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
                    .foregroundColor(selectedTab == config.tag ? PPColor.brand : Color.primary.opacity(0.85))
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(selectedTab == config.tag ? PPColor.brand.opacity(0.18) : Color.clear)
                    .blur(radius: selectedTab == config.tag ? 0 : 0)
            )
            .rotationEffect(isReorderingTabs && isMovable ? .degrees(jiggleTabs ? 1.4 : -1.4) : .degrees(0))
            .background(
                GeometryReader { geo in
                    Color.clear.preference(
                        key: TabFramePreferenceKey.self,
                        value: [config.tag: geo.frame(in: .named("tabReorderArea"))]
                    )
                }
            )
        }
        .accessibilityIdentifier(TabAccessibility.identifier(for: config.title))
        .simultaneousGesture(
            DragGesture(minimumDistance: 6, coordinateSpace: .named("tabReorderArea"))
                .onChanged { value in
                    guard isReorderingTabs, isMovable else { return }
                    guard let destinationTag = tabButtonFrames.first(where: { _, frame in
                        frame.contains(value.location)
                    })?.key else { return }
                    swapMovableTabs(config.tag, destinationTag)
                }
                .onEnded { _ in
                    // no-op
                }
        )
    }

    private func swapMovableTabs(_ sourceTag: Int, _ destinationTag: Int) {
        if orderedMovableTabTags.isEmpty {
            orderedMovableTabTags = defaultMovableTabItems.map(\.tag)
        }
        guard sourceTag != destinationTag,
              let sourceIndex = orderedMovableTabTags.firstIndex(of: sourceTag),
              let destinationIndex = orderedMovableTabTags.firstIndex(of: destinationTag) else {
            return
        }
        
        var updated = orderedMovableTabTags
        updated.swapAt(sourceIndex, destinationIndex)
        if updated != orderedMovableTabTags {
            orderedMovableTabTags = updated
            persistMovableTabOrder(updated)
        }
    }
    
    /// Whether `tag` exists on `mainTabContent`'s `TabView` (keep in sync with conditional tabs there).
    private func isValidTabTag(_ tag: Int) -> Bool {
        switch tag {
        case 0, 5: return true
        case 8: return userStore.isAnnualLeaveFeatureEnabled()
        case 1, 2: return userStore.canViewProjects()
        case 3: return userStore.canViewOperatives()
        case 4: return userStore.canViewManagers()
        case 6: return userStore.canViewHelp()
        case 7: return userStore.canAccessWholesalers()
        case 9: return userStore.canManageSubcontractors()
        default: return false
        }
    }
    
    /// A push tapped with the app closed, once it can be opened (`NotificationDeepLink.takeWaitingTap`); one tapped with
    /// the app open, at once.
    private func openWaitingNotificationTap() {
        guard let tap = NotificationDeepLink.waitingTap else { return }
        // Nobody was signed in at the tap: it is let go, whoever is now.
        let signedInUserId = tap.userId == nil ? nil : Auth.auth().currentUser?.uid
        guard let info = NotificationDeepLink.takeWaitingTap(
            signedInUserId: signedInUserId,
            profileIsProvisional: userStore.currentUser?.isProvisional,
            openOrganizationId: firebaseBackend.currentOrganization?.firestoreDocumentId
        ) else { return }
        openNotificationTap(info)
    }

    /// A tapped push or a tapped row in the notifications list.
    private func openNotificationTap(_ info: [String: Any]) {
        Task { @MainActor in
            // RULEBOOK 1.16.0 §13 `notificationOrganizationSwitch`: a row from another company the person
            // belongs to (`sessionMembershipIds`) opens that company first (`chooseSessionOrganization` runs
            // inside the switch), then routes once it has loaded.
            let openId = firebaseBackend.currentOrganization?.firestoreDocumentId
            var target: String?
            if let rowOrg = NotificationDeepLink.payloadFields(from: info)?["organizationId"],
               !organizationIdsMatch(rowOrg, openId) {
                let memberships = await firebaseBackend.fetchOrganizationsForCurrentUser().map(\.id)
                target = NotificationDeepLink.organizationToOpen(
                    for: info,
                    openOrganizationId: openId,
                    membershipIds: memberships
                )
            }
            if let target {
                NotificationDeepLink.pendingAfterOrganizationSwitch = (target, info)
                firebaseBackend.queueOrganizationSwitch(to: target)
                return
            }
            routeNotificationTap(info)
        }
    }

    /// Opens the screen a tapped notification names (`NotificationDeepLink.route`).
    private func routeNotificationTap(_ info: [String: Any]) {
        showMoreMenuSheet = false
        showingHolidaySheet = false
        selectTab(0)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            NotificationDeepLink.route(
                userInfo: info,
                user: userStore.currentUser
            )
        }
    }

    /// A tap that switched company routes once that company is open (RULEBOOK 1.16.0 `notificationOrganizationSwitch`).
    private func routePendingNotificationTapIfReady() {
        guard let pending = NotificationDeepLink.pendingAfterOrganizationSwitch,
              organizationIdsMatch(pending.organizationId, firebaseBackend.currentOrganization?.firestoreDocumentId) else {
            return
        }
        NotificationDeepLink.pendingAfterOrganizationSwitch = nil
        routeNotificationTap(pending.userInfo)
    }

    private func selectTab(_ tag: Int) {
        let tag = isValidTabTag(tag) ? tag : 0
        // Prevent infinite loops - don't process if already on this tab (unless it's home)
        if selectedTab == tag && tag != 0 {
            // Already on this tab: show its main page. A tab whose screen does not pop itself is rebuilt at its root.
            if Self.tabRebuildsAtRootWhenReselected(tag) {
                if SettingsUnsavedDrafts.any {
                    // Never throw an unsaved settings draft away silently: ask first (the screen's own guard).
                    tabAwaitingDiscard = tag
                } else {
                    rebuildOpenTabAtRoot()
                }
            }
            if showMoreMenuSheet {
                showMoreMenuSheet = false
            }
            DispatchQueue.main.async {
                NotificationCenter.default.post(
                    name: NSNotification.Name("resetNavigationForTab"),
                    object: nil,
                    userInfo: ["tab": tag]
                )
            }
            return
        }
        
        // If selecting Home (tab 0), always ensure we go to Home, not Projects
        let targetTab = tag
        
        // Animated swaps between navigation stacks crash on open (Projects was the one that died).
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            if selectedTab != targetTab {
                previousTab = selectedTab
            }
            if targetTab == 0 {
                previousTab = nil
            }
            selectedTab = targetTab
            DispatchQueue.main.async {
                NotificationCenter.default.post(
                    name: NSNotification.Name("resetNavigationForTab"),
                    object: nil,
                    userInfo: ["tab": targetTab]
                )
            }
            if showMoreMenuSheet {
                showMoreMenuSheet = false
            }
        }
    }
    
    private func rebuildOpenTabAtRoot() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            tabRootGeneration &+= 1
        }
    }

    /// Tabs whose screen does not handle `resetNavigationForTab` itself: choosing them again rebuilds them at their
    /// root (Settings, Help, Wholesalers, Annual leave, Subcontractors). Home (0) is not a navigation stack; Projects,
    /// Small works, Operatives and Managers pop themselves.
    static func tabRebuildsAtRootWhenReselected(_ tag: Int) -> Bool {
        [5, 6, 7, 8, 9].contains(tag)
    }

    func goBack() {
        if let previousTab = previousTab {
            selectTab(previousTab)
            self.previousTab = nil
        } else {
            // Default to home if no previous tab
            selectTab(0)
        }
    }
    
    private var defaultPrimaryTabItems: [TabButtonConfig] {
        var items: [TabButtonConfig] = [
            TabButtonConfig(tag: 0, title: "Home", icon: "house.fill", multilineTitle: false, requiresPermission: true)
        ]
        
        if userStore.canViewProjects() {
            items.append(TabButtonConfig(tag: 1, title: "Projects", icon: "folder.fill", multilineTitle: false, requiresPermission: true))
            items.append(TabButtonConfig(tag: 2, title: CanonicalBusinessEngine.navigationPageLabel(.smallWorks, fallback: "Small works"), icon: "hammer.fill", multilineTitle: true, requiresPermission: true))
        }
        
        if userStore.canViewOperatives() {
            items.append(TabButtonConfig(tag: 3, title: CanonicalBusinessEngine.navigationPageLabel(.operatives, fallback: "Operatives"), icon: "person.3.fill", multilineTitle: true, requiresPermission: true))
        }
        
        return items
    }
    
    private var defaultSecondaryTabItems: [TabButtonConfig] {
        var items: [TabButtonConfig] = []
        if userStore.isAnnualLeaveFeatureEnabled() {
            items.append(TabButtonConfig(tag: 8, title: "Annual Leave", icon: "sun.max.fill", multilineTitle: true, requiresPermission: true))
        }
        
        // RULEBOOK §35 `navigationPages`: each tab asks its own page (owner Q4: Sub Contractors is not nested under
        // Wholesalers). Operatives get Annual Leave and Settings only, because the rule gives them nothing else.
        if userStore.canViewManagers() {
            items.append(TabButtonConfig(tag: 4, title: "Managers", icon: "person.badge.key.fill", multilineTitle: false, requiresPermission: true))
        }
        
        if userStore.canAccessWholesalers() {
            items.append(TabButtonConfig(tag: 7, title: "Wholesalers", icon: "building.2.fill", multilineTitle: false, requiresPermission: true))
        }
        
        if userStore.canManageSubcontractors() {
            items.append(TabButtonConfig(tag: 9, title: CanonicalBusinessEngine.navigationPageLabel(.subContractors, fallback: "Sub contractors"), icon: "person.2.badge.gearshape.fill", multilineTitle: true, requiresPermission: true))
        }
        
        items.append(TabButtonConfig(tag: 5, title: "Settings", icon: "gearshape.fill", multilineTitle: false, requiresPermission: true))
        if userStore.canViewHelp() {
            items.append(TabButtonConfig(tag: 6, title: CanonicalBusinessEngine.navigationPageLabel(.help, fallback: "Help & support"), icon: "questionmark.circle.fill", multilineTitle: true, requiresPermission: false))
        }
        return items
    }
    
    private var defaultMovableTabItems: [TabButtonConfig] {
        let combined = defaultPrimaryTabItems.dropFirst() + defaultSecondaryTabItems
        var seen: Set<Int> = []
        var items: [TabButtonConfig] = []
        for item in combined where !seen.contains(item.tag) {
            seen.insert(item.tag)
            items.append(item)
        }
        return items
    }
    
    private var orderedMovableTabItems: [TabButtonConfig] {
        let defaults = defaultMovableTabItems
        guard !orderedMovableTabTags.isEmpty else { return defaults }
        
        let map = Dictionary(uniqueKeysWithValues: defaults.map { ($0.tag, $0) })
        return orderedMovableTabTags.compactMap { map[$0] }
    }
    
    private func loadPersistedMovableTabOrder() -> [Int] {
        guard let uid = LocalLayoutPreferences.signedInUserId ?? firebaseBackend.currentUser?.uid else {
            return []
        }
        return LocalLayoutPreferences.loadTabOrder(userId: uid)
    }
    
    private func persistMovableTabOrder(_ tags: [Int]) {
        guard let uid = LocalLayoutPreferences.signedInUserId ?? firebaseBackend.currentUser?.uid else { return }
        LocalLayoutPreferences.saveTabOrder(tags, userId: uid)
    }
    
    private func syncMovableTabOrderWithCurrentPermissions() {
        let defaults = defaultMovableTabItems.map(\.tag)
        // Permissions can be empty for a moment at launch. Never wipe stored order in that window.
        guard !defaults.isEmpty else { return }
        guard (LocalLayoutPreferences.signedInUserId ?? firebaseBackend.currentUser?.uid) != nil else { return }

        let stored = loadPersistedMovableTabOrder()
        var merged: [Int] = []
        var seen = Set<Int>()
        // Keep the user's order, including tabs that are temporarily hidden by permissions.
        for tag in stored where seen.insert(tag).inserted {
            merged.append(tag)
        }
        for tag in defaults where seen.insert(tag).inserted {
            merged.append(tag)
        }

        orderedMovableTabTags = merged
        persistMovableTabOrder(merged)
    }
    
}

#Preview {
    ContentView()
        .environmentObject(FirebaseBackend())
        .environmentObject(ProjectStore())
        .environmentObject(OperativeStore())
        .environmentObject(BookingStore())
        .environmentObject(UserStore())
        .environmentObject(ProjectTaskStore())
        .environmentObject(HolidayStore())
        .environmentObject(SubcontractorStore())
        .environmentObject(AppSettingsStore())
        .environmentObject(NotificationService())
}
/// How often an open app records `users/{uid}.lastSeenAt` while it stays in the foreground.
enum LastSeenHeartbeat {
    /// RULEBOOK 1.157.0 `LAST_SEEN_TIMINGS`: every 15 minutes, never twice within 2 minutes.
    private static let timings: [String: Double] =
        CanonicalBusinessEngine.constant("LAST_SEEN_TIMINGS", as: [String: Double].self) ?? [:]
    static let intervalSeconds: TimeInterval = timings["intervalSeconds"] ?? 15 * 60
    static let minGapSeconds: TimeInterval = timings["minGapSeconds"] ?? 120
    static var intervalNanoseconds: UInt64 { UInt64(intervalSeconds * 1_000_000_000) }
}
