//
//  WarningsRefreshHelper.swift
//  Project Planner
//

import Foundation

enum WarningsRefreshHelper {
    private enum InFlightReason {
        case automatic
        case manual
        case bookingData
    }

    private struct BookingScanInputs {
        let operativeStore: OperativeStore
        let bookingStore: BookingStore
        let projectStore: ProjectStore
        let userStore: UserStore
        let managerScheduleStore: ManagerScheduleStore
        let holidayStore: HolidayStore
        let firebaseBackend: FirebaseBackend
        let appSettings: AppSettingsStore
    }

    @MainActor private static var lastRefreshAt: Date?
    @MainActor private static var inFlightTask: Task<Bool, Never>?
    @MainActor private static var inFlightReason: InFlightReason?
    @MainActor private static var bookingInputs: BookingScanInputs?
    @MainActor private static var bookingRefreshDeferred = false
    @MainActor private static var replayBookingScanAfterHeavySheet = false
    @MainActor private static var suppressBookingReplay = false
    private static let minRefreshInterval: TimeInterval = 45

    @MainActor private static let bookingScheduler: WarningsBookingScanScheduler = makeBookingScheduler()
    /// Re-scans when the signed-in viewer changes (their profile loads, a role change): the scan waits for it
    /// (`WarningInputsReadiness.viewerLoaded`) and its scope decides every row (review of #242).
    @MainActor private static var viewerObserver: NSObjectProtocol?

    @MainActor
    private static func observeViewerChanges() {
        guard viewerObserver == nil else { return }
        viewerObserver = NotificationCenter.default.addObserver(forName: .jobAccessViewerDidChange, object: nil, queue: .main) { _ in
            Task { @MainActor in
                guard bookingInputs != nil else { return }
                bookingScheduler.noteBookingChange()
            }
        }
    }

    /// Home must not start a live scan while Weekly Report is open.
    @MainActor static var isWeeklyReportVisible = false
    /// Blocks automatic scans while Warnings is open. A booking-listener change still scans.
    @MainActor static var isWarningsSheetVisible = false
    /// True while Home is running its post-quiet lite warm — blocks roster full-sync writes.
    @MainActor static var isHomeWarningsWarmInFlight = false

    /// Booking or manager-booking listener (and local booking edits) schedule one scan.
    /// Rapid deliveries collapse to that scan. This does not run the scan on the caller’s turn.
    @MainActor
    static func scheduleBookingDrivenRefresh(
        operativeStore: OperativeStore,
        bookingStore: BookingStore,
        projectStore: ProjectStore,
        userStore: UserStore,
        managerScheduleStore: ManagerScheduleStore,
        holidayStore: HolidayStore,
        firebaseBackend: FirebaseBackend,
        appSettings: AppSettingsStore
    ) {
        observeViewerChanges()
        bookingInputs = BookingScanInputs(
            operativeStore: operativeStore,
            bookingStore: bookingStore,
            projectStore: projectStore,
            userStore: userStore,
            managerScheduleStore: managerScheduleStore,
            holidayStore: holidayStore,
            firebaseBackend: firebaseBackend,
            appSettings: appSettings
        )
        bookingScheduler.noteBookingChange()
    }

    @MainActor
    static func setWeeklyReportVisible(_ visible: Bool) {
        isWeeklyReportVisible = visible
        guard !visible, replayBookingScanAfterHeavySheet else { return }
        replayBookingScanAfterHeavySheet = false
        bookingScheduler.noteBookingChange()
    }

    /// Opening Warnings must not cancel a scan that bookings already started.
    @MainActor
    static func warningsSheetDidOpen() {
        isWarningsSheetVisible = true
        bookingScheduler.sheetOpened()
        if inFlightReason == .bookingData || bookingScheduler.isDataScanInFlight {
            print("🔥🔥🔥 DEBUG: Warnings sheet left the booking-driven scan running")
            return
        }
        cancelInFlightRefresh()
    }

    @MainActor
    @discardableResult
    static func refreshSharedWarnings(
        operativeStore: OperativeStore,
        bookingStore: BookingStore,
        projectStore: ProjectStore,
        userStore: UserStore,
        managerScheduleStore: ManagerScheduleStore,
        holidayStore: HolidayStore,
        firebaseBackend: FirebaseBackend,
        appSettings: AppSettingsStore,
        force: Bool = false,
        manualUserInitiated: Bool = false,
        allowWhileSheetVisible: Bool = false,
        bypassLaunchQuiet: Bool = false,
        bookingDataChanged: Bool = false
    ) async -> Bool {
        guard userStore.canViewStaffWarnings() else { return false }
        // Approve, dismiss and un-approve write only for the person `canViewStaffWarnings` allows.
        WarningResolutionStore.shared.setActor(userStore.displayUser)

        if isWarningsSheetVisible && !manualUserInitiated && !allowWhileSheetVisible && !bookingDataChanged {
            print("🔥🔥🔥 DEBUG: Warnings refresh skipped (Warnings sheet visible)")
            return false
        }
        if isWeeklyReportVisible && !manualUserInitiated && !bookingDataChanged {
            print("🔥🔥🔥 DEBUG: Warnings refresh skipped (Weekly Report visible)")
            return false
        }

        // Launch quiet blocks automatic scans. A booking change waits and retries instead of being dropped.
        // Explicit user Refresh and an organisation switch may proceed.
        if let quietUntil = firebaseBackend.launchQuietUntil, Date() < quietUntil, !manualUserInitiated, !bypassLaunchQuiet, !bookingDataChanged {
            print("🔥🔥🔥 DEBUG: Warnings refresh skipped (launch quiet period)")
            return false
        }

        // Avoid scanning while stores/bootstrap are mid-load (publishes false empty results).
        // Manual Refresh (and settings Save) retries briefly — Firestore saves often race a short reload.
        if manualUserInitiated {
            for attempt in 0..<8 {
                let bootstrapping = firebaseBackend.isBootstrappingOrgDataLoad
                let readiness = inputsReadiness(
                    operativeStore: operativeStore,
                    bookingStore: bookingStore,
                    projectStore: projectStore,
                    userStore: userStore,
                    managerScheduleStore: managerScheduleStore,
                    holidayStore: holidayStore,
                    firebaseBackend: firebaseBackend
                )
                if !bootstrapping && firebaseBackend.hasBootstrappedOrgDataLoad && readiness.storeInputsReady {
                    break
                }
                print("🔥🔥🔥 DEBUG: Warnings refresh waiting (attempt \(attempt + 1)/8 bootstrapping=\(bootstrapping) missing=\(readiness.missingStoreInputs.map(\.rawValue)))")
                try? await Task.sleep(nanoseconds: 450_000_000)
            }
        }

        if firebaseBackend.isBootstrappingOrgDataLoad {
            print("🔥🔥🔥 DEBUG: Warnings refresh skipped (org bootstrap in progress)")
            if bookingDataChanged { bookingRefreshDeferred = true }
            return false
        }
        if !firebaseBackend.hasBootstrappedOrgDataLoad {
            print("🔥🔥🔥 DEBUG: Warnings refresh skipped (org bootstrap not finished)")
            if bookingDataChanged { bookingRefreshDeferred = true }
            return false
        }
        // Every input the warning functions read must have loaded for this organisation. A scan of
        // not-yet-loaded inputs published "0 active" (or a default window) on the first open.
        let readiness = inputsReadiness(
            operativeStore: operativeStore,
            bookingStore: bookingStore,
            projectStore: projectStore,
            userStore: userStore,
            managerScheduleStore: managerScheduleStore,
            holidayStore: holidayStore,
            firebaseBackend: firebaseBackend
        )
        if !readiness.storeInputsReady {
            print("🔥🔥🔥 DEBUG: Warnings refresh skipped (inputs still loading: \(readiness.missingStoreInputs.map(\.rawValue)))")
            if bookingDataChanged { bookingRefreshDeferred = true }
            // Run on its own once they have (a listener may not deliver again).
            armScanWhenInputsReady(
                operativeStore: operativeStore,
                bookingStore: bookingStore,
                projectStore: projectStore,
                userStore: userStore,
                managerScheduleStore: managerScheduleStore,
                holidayStore: holidayStore,
                firebaseBackend: firebaseBackend,
                appSettings: appSettings
            )
            return false
        }

        if !force {
            let now = Date()
            if let lastRefreshAt, now.timeIntervalSince(lastRefreshAt) < minRefreshInterval {
                return false
            }
        } else if !manualUserInitiated && !bookingDataChanged {
            let now = Date()
            if let lastRefreshAt, now.timeIntervalSince(lastRefreshAt) < 8 {
                // Soft coalesce — avoid stacked force scans from dismiss + notification.
                // Booking-listener changes do not use this. Their debounce schedules one follow-up.
                print("🔥🔥🔥 DEBUG: Warnings force coalesced (<8s)")
                return WarningsService.shared.hasCompletedLiveDetection
            }
        }

        if let inFlightTask {
            if bookingDataChanged && inFlightReason != .bookingData {
                if WarningsService.shared.isLivePublishQueued {
                    print("🔥🔥🔥 DEBUG: Warnings booking change queued behind the publish already running")
                    bookingScheduler.scanWasNotReady()
                    return false
                }
                print("🔥🔥🔥 DEBUG: Warnings booking change replacing in-flight scan")
                cancelInFlightRefresh()
            } else if !bookingDataChanged && inFlightReason == .bookingData {
                print("🔥🔥🔥 DEBUG: Warnings refresh is a duplicate of the booking-driven scan")
                bookingScheduler.armRedundantDuplicate()
                return await inFlightTask.value
            } else {
                print("🔥🔥🔥 DEBUG: Warnings refresh awaiting in-flight pass (no second snapshot)")
                return await inFlightTask.value
            }
        }

        if bookingDataChanged, WarningsService.shared.isLivePublishQueued {
            print("🔥🔥🔥 DEBUG: Warnings booking change queued until the current publish finishes")
            bookingScheduler.scanWasNotReady()
            return false
        }

        let reason: InFlightReason = bookingDataChanged ? .bookingData : (manualUserInitiated ? .manual : .automatic)
        inFlightReason = reason
        let task = Task { @MainActor in
            await performRefresh(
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
        inFlightTask = task
        lastRefreshAt = Date()
        let published = await task.value
        if inFlightTask == task {
            inFlightTask = nil
            inFlightReason = nil
        }
        if !published {
            // Waited for an input (payment runs, a wider booking download): the next scan may run at once.
            lastRefreshAt = nil
        }
        return published
    }

    /// Load state of every input the shared warning functions read, for the open organisation.
    /// `paymentRunsLoaded` is the server read of the payment runs made at the start of a scan.
    @MainActor
    static func inputsReadiness(
        operativeStore: OperativeStore,
        bookingStore: BookingStore,
        projectStore: ProjectStore,
        userStore: UserStore,
        managerScheduleStore: ManagerScheduleStore,
        holidayStore: HolidayStore,
        firebaseBackend: FirebaseBackend,
        paymentRunsLoaded: Bool = true
    ) -> WarningInputsReadiness {
        let organization = firebaseBackend.currentOrganization
        let orgId = organization?.firestoreDocumentId
        func loaded(_ finished: String?) -> Bool { organizationIdsMatch(finished, orgId) }
        return WarningInputsReadiness(
            organisationSettingsLoaded: loaded(firebaseBackend.warningSettingsLoadedOrganizationId),
            paymentRunsLoaded: paymentRunsLoaded,
            usesInvoicingPeriod: organization?.settings.warningDetection.clashLookaheadMode == .endOfInvoicingPeriod,
            bookingsLoaded: !bookingStore.isLoading && loaded(bookingStore.finishedLoadOrganizationId),
            managerBookingsLoaded: !managerScheduleStore.isLoading && loaded(managerScheduleStore.finishedLoadOrganizationId),
            operativesLoaded: !operativeStore.isLoading && loaded(operativeStore.finishedLoadOrganizationId),
            rosterLoaded: loaded(userStore.organizationUsersFinishedLoadOrganizationId),
            annualLeaveLoaded: !holidayStore.isLoading && loaded(holidayStore.finishedLoadOrganizationId),
            jobsLoaded: !projectStore.isLoading && loaded(projectStore.finishedLoadOrganizationId),
            viewerLoaded: !JobAccessContext.viewerPending
        )
    }

    /// Home: no scan has published yet. Queues one readiness-gated scan without cancelling one that is
    /// already running (a booking change would restart it).
    @MainActor
    static func requestFirstScanWhenInputsReady(
        operativeStore: OperativeStore,
        bookingStore: BookingStore,
        projectStore: ProjectStore,
        userStore: UserStore,
        managerScheduleStore: ManagerScheduleStore,
        holidayStore: HolidayStore,
        firebaseBackend: FirebaseBackend,
        appSettings: AppSettingsStore
    ) {
        guard !WarningsService.shared.hasCompletedLiveDetection,
              inFlightTask == nil,
              !bookingScheduler.isDataScanInFlight else { return }
        armScanWhenInputsReady(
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

    /// Queues one scan for when every input has loaded (the booking scheduler retries until it is ready).
    @MainActor
    private static func armScanWhenInputsReady(
        operativeStore: OperativeStore,
        bookingStore: BookingStore,
        projectStore: ProjectStore,
        userStore: UserStore,
        managerScheduleStore: ManagerScheduleStore,
        holidayStore: HolidayStore,
        firebaseBackend: FirebaseBackend,
        appSettings: AppSettingsStore
    ) {
        observeViewerChanges()
        bookingInputs = BookingScanInputs(
            operativeStore: operativeStore,
            bookingStore: bookingStore,
            projectStore: projectStore,
            userStore: userStore,
            managerScheduleStore: managerScheduleStore,
            holidayStore: holidayStore,
            firebaseBackend: firebaseBackend,
            appSettings: appSettings
        )
        bookingScheduler.scanWasNotReady()
    }

    /// Organisation switch must not reuse the previous scan's cooldown or in-flight task.
    @MainActor
    static func prepareForOrganizationSwitch() {
        suppressBookingReplay = true
        lastRefreshAt = nil
        replayBookingScanAfterHeavySheet = false
        bookingScheduler.cancelPending()
        cancelInFlightRefresh()
        suppressBookingReplay = false
    }

    /// Cancel any in-flight Home warnings scan before opening heavy sheets (Weekly Report).
    /// A booking-driven replacement cancels without this flag. Weekly Report asks for a replay
    /// so the cancelled scan still runs after the report closes.
    @MainActor
    static func cancelInFlightRefresh(replayIfBookingData: Bool = false) {
        if replayIfBookingData, inFlightReason == .bookingData, !suppressBookingReplay {
            replayBookingScanAfterHeavySheet = true
        }
        inFlightTask?.cancel()
        inFlightTask = nil
        inFlightReason = nil
        WarningsService.shared.cancelInFlightUpdate()
        print("🔥🔥🔥 DEBUG: Warnings refresh in-flight cancelled for sheet open")
    }

    /// Cancel scans and wait briefly so detached snapshot memory can drain before heavy UI.
    @MainActor
    static func prepareForHeavySheet() async {
        isWeeklyReportVisible = true
        cancelInFlightRefresh(replayIfBookingData: true)
        await Task.yield()
        try? await Task.sleep(nanoseconds: 500_000_000)
        await Task.yield()
        cancelInFlightRefresh(replayIfBookingData: true)
        try? await Task.sleep(nanoseconds: 700_000_000)
        await Task.yield()
    }

    @MainActor
    private static func makeBookingScheduler() -> WarningsBookingScanScheduler {
        let scheduler = WarningsBookingScanScheduler()
        scheduler.isReadyToScan = { bookingScanIsReady() }
        scheduler.isPublishingNow = { WarningsService.shared.isLivePublishQueued }
        scheduler.onScan = { await runScheduledBookingScan() }
        scheduler.onCancelInFlightCompute = {
            if WarningsService.shared.isLivePublishQueued { return }
            cancelInFlightRefresh()
        }
        WarningsService.shared.onLivePublishFinished = {
            scheduler.publishDidFinish()
        }
        return scheduler
    }

    @MainActor
    private static func bookingScanIsReady() -> Bool {
        guard let inputs = bookingInputs else { return false }
        if isWeeklyReportVisible { return false }
        if inputs.firebaseBackend.isBootstrappingOrgDataLoad { return false }
        if !inputs.firebaseBackend.hasBootstrappedOrgDataLoad { return false }
        if inputs.userStore.isLoading { return false }
        let readiness = inputsReadiness(
            operativeStore: inputs.operativeStore,
            bookingStore: inputs.bookingStore,
            projectStore: inputs.projectStore,
            userStore: inputs.userStore,
            managerScheduleStore: inputs.managerScheduleStore,
            holidayStore: inputs.holidayStore,
            firebaseBackend: inputs.firebaseBackend
        )
        if !readiness.storeInputsReady { return false }
        // Owner report 23 Nov: the launch quiet (30 s) held every scan, so Home said "Checking…" for about
        // 30 seconds even once every input had loaded. Inside it, a scan now waits only for the clash approvals.
        if WarningsFirstOpenPolicy.launchQuietHoldsScan(
            quietUntil: inputs.firebaseBackend.launchQuietUntil,
            now: Date(),
            clashApprovalsLoaded: WarningResolutionStore.shared.clashApprovalsLoaded
        ) {
            return false
        }
        return true
    }

    @MainActor
    private static func runScheduledBookingScan() async {
        guard let inputs = bookingInputs else { return }
        bookingRefreshDeferred = false
        let didRun = await refreshSharedWarnings(
            operativeStore: inputs.operativeStore,
            bookingStore: inputs.bookingStore,
            projectStore: inputs.projectStore,
            userStore: inputs.userStore,
            managerScheduleStore: inputs.managerScheduleStore,
            holidayStore: inputs.holidayStore,
            firebaseBackend: inputs.firebaseBackend,
            appSettings: inputs.appSettings,
            force: true,
            bookingDataChanged: true
        )
        if !didRun, bookingRefreshDeferred {
            bookingRefreshDeferred = false
            bookingScheduler.scanWasNotReady()
        }
    }

    @MainActor
    private static func performRefresh(
        operativeStore: OperativeStore,
        bookingStore: BookingStore,
        projectStore: ProjectStore,
        userStore: UserStore,
        managerScheduleStore: ManagerScheduleStore,
        holidayStore: HolidayStore,
        firebaseBackend: FirebaseBackend,
        appSettings: AppSettingsStore
    ) async -> Bool {
        let cal = CanonicalBusinessEngine.businessCalendar
        let today = cal.startOfDay(for: Date())
        // The phone can still be on the default horizon until settings is opened.
        // Re-read the organisation document so exclusion and the scan window match Firestore.
        // Owner report 23 Nov: the dismissed-qualification read no longer waits for the organisation read and the
        // material reads (it was the last of four server reads made one after the other). Same document, same keys.
        // `async let`: cancelled with the scan.
        let dismissedKeysOrganizationId = firebaseBackend.currentOrganization?.firestoreDocumentId ?? ""
        async let dismissedKeysRead = firebaseBackend.loadDismissedQualificationKeys(organizationId: dismissedKeysOrganizationId)
        let livePaymentRuns = await firebaseBackend.refreshWarningDetectionFromServer()
        if Task.isCancelled { return false }
        // Returns false whenever nothing was published, so no caller reports "Updated · 0 active" for a
        // scan that waited (this was the first-open race: the early returns below still reported success).
        let readiness = inputsReadiness(
            operativeStore: operativeStore,
            bookingStore: bookingStore,
            projectStore: projectStore,
            userStore: userStore,
            managerScheduleStore: managerScheduleStore,
            holidayStore: holidayStore,
            firebaseBackend: firebaseBackend,
            paymentRunsLoaded: livePaymentRuns
        )
        if !readiness.isReady {
            // Only the server read of the payment runs can be missing here (the other inputs were checked
            // before this scan started). It is not retried in a loop: the organisation listener's next
            // snapshot, a booking change or the open Warnings screen runs the scan again.
            print("🔥🔥🔥 DEBUG: Warnings refresh waiting for \(readiness.missing.map(\.rawValue))")
            return false
        }
        let policy = firebaseBackend.currentOrganization?.settings.payrollTimePolicy ?? .default
        let warningDetection = firebaseBackend.currentOrganization?.settings.warningDetection ?? .default
        let invoicingSettings = firebaseBackend.currentOrganization?.settings.invoicing ?? .default
        // Missing bookings must never become unbooked warnings: skip the scan and say why.
        if let reason = WarningsDataCompleteness.blockingReason(
            bookingsLoadFailed: bookingStore.lastLoadFailed,
            managerBookingsLoadFailed: managerScheduleStore.lastLoadFailed,
            bookingDecode: firebaseBackend.lastBookingDecodeReport
        ) {
            NSLog("WARNINGS_SCAN_SKIPPED reason=%@", reason)
            WarningsService.shared.setIncompleteDataMessage(reason)
            return false
        }
        WarningsService.shared.setIncompleteDataMessage(nil)
        // RULEBOOK 1.53.0 (A5): every operative; the rules skip inactive people themselves (`isActive` passed).
        let activeOperatives = operativeStore.allOperatives

        // Honor Organisation Warnings detection horizon (days / working week / invoicing period):
        // `coverageWindow`, the unbooked end and `clashScanDays` with every weekend day of the week
        // counted as booked, so the bookings read below reach a booked Saturday or Sunday in Full week.
        let scanWindow = CanonicalBusinessEngine.warningScanWindow(
            detection: warningDetection,
            invoicing: invoicingSettings,
            reference: today
        )
        let canonical = scanWindow.map { (start: $0.start, end: $0.end) } ?? CanonicalBusinessEngine.warningBounds(
            detection: warningDetection,
            invoicing: invoicingSettings,
            reference: today
        )
        let coverageStart = canonical.start
        let coverageEnd = canonical.end
        // Bookings were downloaded from a start date fixed at launch, often before the organisation's
        // warning settings arrived (so this week's Monday). An invoicing-period window can start earlier;
        // its first days would then look empty and everyone would show as unbooked. Move the download
        // back to the window start and reload. The booking-change notifications rerun this scan on full data.
        if firebaseBackend.noteScheduleNeedsDate(coverageStart) {
            NSLog("WARNINGS_SCAN_WAITING reason=bookings start after window start %@", CanonicalBusinessEngine.isoString(from: coverageStart))
            bookingStore.loadData()
            managerScheduleStore.loadData(force: true)
            // Scan again once the wider download has landed (`loadData` does not post a booking change itself).
            armScanWhenInputsReady(
                operativeStore: operativeStore,
                bookingStore: bookingStore,
                projectStore: projectStore,
                userStore: userStore,
                managerScheduleStore: managerScheduleStore,
                holidayStore: holidayStore,
                firebaseBackend: firebaseBackend,
                appSettings: appSettings
            )
            return false
        }
        let unbookedEnd = scanWindow?.unbookedEnd ?? coverageEnd
        let dataEnd = scanWindow?.dataEnd ?? max(coverageEnd, unbookedEnd)
        let dayCount = max(1, (cal.dateComponents([.day], from: coverageStart, to: coverageEnd).day ?? 0) + 1)
        print("🔥🔥🔥 DEBUG: Warnings coverage mode=\(warningDetection.clashLookaheadMode.displayName) days=\(dayCount) \(coverageStart)…\(coverageEnd)")
        // Review of #353: the material reads start only once the checks above have passed (a pass that publishes
        // nothing sends no material reads), and the job list is taken here, after the organisation read, as before.
        let tomorrow = cal.startOfDay(for: cal.date(byAdding: .day, value: 1, to: today) ?? today)
        let tomorrowIds = Set(
            bookingStore.bookings
                .filter {
                    cal.isDate($0.date, inSameDayAs: tomorrow) &&
                        ($0.status.occupiesDay)
                }
                .map(\.projectId)
        )
        let projects = projectStore.projects
        let projectsTomorrow = projects.filter { tomorrowIds.contains($0.id) }
        // `materialCutOffWarningRows` decides which of these bookings are on tomorrow and active; this only
        // reads the bookings, lines and order records it needs (today through the day after tomorrow).
        let dayAfterTomorrow = cal.startOfDay(for: cal.date(byAdding: .day, value: 2, to: today) ?? today)
        let materialCutOffBookings = bookingStore.bookings.filter {
            let day = cal.startOfDay(for: $0.date)
            return day >= today && day <= dayAfterTomorrow
        }
        let materialLoad = await loadMaterialCutOffInputs(
            projectIds: Array(tomorrowIds),
            firebaseBackend: firebaseBackend
        )
        if Task.isCancelled { return false }
        // Jobs tomorrow and the cut-off on: an order saved from now on, by anybody, runs the scan again.
        if !tomorrowIds.isEmpty, let organization = firebaseBackend.currentOrganization,
           OrgMaterialCutOff.resolve(stored: organization.settings.materialCutOff, organizationLoaded: true)?.materialOrderCutOff == true {
            firebaseBackend.startSentOrdersListener(organizationId: organization.firestoreDocumentId)
        }

        // Pre-window to the detection horizon before WarningsService snapshot work.
        // RULEBOOK 1.53.0 §5: with the day before the window, so an overnight booking ending on its first morning is seen.
        let bookingsStart = cal.date(byAdding: .day, value: -1, to: coverageStart) ?? coverageStart
        let liveBookings = bookingStore.bookings.filter {
            let day = cal.startOfDay(for: $0.date)
            return day >= bookingsStart && day <= dataEnd
        }
        let liveManager = managerScheduleStore.managerSiteBookings.filter {
            let day = cal.startOfDay(for: $0.date)
            return day >= bookingsStart && day <= dataEnd
        }
        // The reader's organisation-zone day keys (`parseHolidayDocument`), compared as `YYYY-MM-DD` text.
        let holidayWindowStartKey = OrganizationRulebookContext.dayKey(coverageStart)
        let holidayWindowEndKey = OrganizationRulebookContext.dayKey(dataEnd)
        let liveHolidays = holidayStore.bookings.filter { holiday in
            holiday.endDayKey >= holidayWindowStartKey && holiday.startDayKey <= holidayWindowEndKey
        }
        let dismissedQualificationKeys = await dismissedKeysRead
        print("🔥🔥🔥 DEBUG: Warnings helper pre-window \(coverageStart)…\(coverageEnd) bookings=\(liveBookings.count)/\(bookingStore.bookings.count) mgr=\(liveManager.count)/\(managerScheduleStore.managerSiteBookings.count) dismissedQualifications=\(dismissedQualificationKeys.count)")

        await Task.yield()
        try? await Task.sleep(nanoseconds: 250_000_000)
        await Task.yield()
        if Task.isCancelled { return false }

        let materialCutOffClock = OrgMaterialCutOff.resolve(
            stored: firebaseBackend.currentOrganization?.settings.materialCutOff,
            organizationLoaded: firebaseBackend.currentOrganization != nil
        )
        let materialCutOffMinutes = materialCutOffClock.flatMap {
            CanonicalBusinessEngine.materialCutOffClockMinutes($0)
        } ?? 0
        let materialCutOffLabel = materialCutOffClock.flatMap {
            CanonicalBusinessEngine.formatMaterialCutOffClock($0)
        } ?? ""

        await WarningsService.shared.updateWarningsAsync(
            operatives: activeOperatives,
            bookings: liveBookings,
            projects: projects,
            users: userStore.organizationUsers,
            managerSiteBookings: liveManager,
            holidayBookings: liveHolidays,
            payrollTimePolicy: policy,
            warningDetection: warningDetection,
            invoicingSettings: invoicingSettings,
            labourCoverageStart: coverageStart,
            labourCoverageEnd: coverageEnd,
            unbookedCoverageEnd: unbookedEnd,
            materialOrderCutOffEnabled: materialCutOffClock?.materialOrderCutOff ?? false,
            materialCutOffOnSaturday: materialCutOffClock?.materialCutOffOnSaturday ?? false,
            materialCutOffOnSunday: materialCutOffClock?.materialCutOffOnSunday ?? false,
            materialCutOffMinutes: materialCutOffMinutes,
            materialCutOffLabel: materialCutOffLabel,
            projectsWithTomorrowBookings: projectsTomorrow,
            materialItemsForTomorrow: materialLoad.materials,
            dismissedQualificationKeys: dismissedQualificationKeys,
            materialCutOff: firebaseBackend.currentOrganization?.settings.materialCutOff,
            // A job whose lines could not be read is left out, so a failed read is never "nothing ordered".
            materialCutOffBookings: materialCutOffBookings.filter { materialLoad.loadedProjectIds.contains($0.projectId) },
            materialSendRecords: materialLoad.sendRecords,
            publishToLiveCache: true
        )
        postWarningsCountDidChange()
        return !Task.isCancelled && WarningsService.shared.hasCompletedLiveDetection
    }

    /// Material lines and send records for the jobs booked tomorrow. `loadedProjectIds` holds the jobs whose
    /// lines were read; the others get no cut-off row this scan.
    @MainActor
    private static func loadMaterialCutOffInputs(
        projectIds: [UUID],
        firebaseBackend: FirebaseBackend
    ) async -> (materials: [MaterialItem], sendRecords: [MaterialSendRecord], loadedProjectIds: Set<UUID>) {
        guard let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId, !organizationId.isEmpty else {
            return ([], [], [])
        }
        guard !projectIds.isEmpty else { return ([], [], []) }
        // Owner, 8 Dec (Warnings load speed): the organisation is resolved once for the scan. Each job's lines and
        // records each re-read the organisation document from the server first (two extra round trips per job, up to
        // 8 s each on a weak signal). When it cannot be resolved, no job's lines are read, exactly as when each job's
        // own resolve failed: no job is loaded and no cut-off row is made this scan.
        guard let readableOrganizationId = try? await firebaseBackend.resolveOrganizationIdForMaterials(
            preferredOrganizationId: organizationId
        ) else {
            return ([], [], [])
        }
        if Task.isCancelled { return ([], [], []) }
        // Every job at once (they were read one after the other); same reads, same result (`WarningsMaterialCutOffLoad`).
        let result = await WarningsMaterialCutOffLoad.load(
            projectIds: projectIds,
            lines: { projectId in
                try? await firebaseBackend.loadMaterialItems(readableOrganizationId: readableOrganizationId, projectId: projectId)
            },
            records: { projectId in
                try? await firebaseBackend.loadMaterialSendRecords(readableOrganizationId: readableOrganizationId, projectId: projectId)
            }
        )
        return (result.lines, result.records, result.loadedProjectIds)
    }

    @MainActor
    static func postWarningsCountDidChange() {
        NotificationCenter.default.post(
            name: .warningsDidRecompute,
            object: nil,
            userInfo: ["count": WarningsService.shared.warningCount]
        )
    }
}
