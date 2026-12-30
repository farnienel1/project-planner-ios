//
//  InvoicingView.swift
//  Project Planner
//

import Combine
import SwiftUI
import UIKit
import PencilKit
import FirebaseFirestore
import FirebaseAuth
import PhotosUI

struct InvoicingView: View {
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    @EnvironmentObject var userStore: UserStore
    @EnvironmentObject var bookingStore: BookingStore
    @EnvironmentObject var operativeStore: OperativeStore
    @EnvironmentObject var projectStore: ProjectStore
    @EnvironmentObject var managerScheduleStore: ManagerScheduleStore
    @EnvironmentObject var notificationService: NotificationService
    @Environment(\.dismiss) private var dismiss
    @State private var landingVersion = 0
    /// RULEBOOK §2: the counts follow other people's sign-offs and exports while this page is on the screen.
    @State private var landingQueries = TimesheetListQueries.none
    /// RULEBOOK 1.66.0 §8 (web User Timesheets load error): the every-age sheet load failed; the counts are from this
    /// device's cache until a reload works.
    @State private var landingQueueLoadError: String?
    /// Issue 20: true once the every-age sheet load (`UserTimesheetQueueRulebook.refreshFromCloud`) has answered. Until
    /// then the landing shows "–", never 0 / 0 / 0.
    @State private var landingQueueLoaded = false
    /// Issue 20: the Exported figure — the number of rows User Timesheets → Exported lists
    /// (`ExportedTimesheetHistoryLoader`, every run, an admin's "Unknown person" sheets included). Nil while loading.
    @State private var landingExportedCount: Int?
    /// Review of #268 (M2): the latest landing Exported load; an older one's answer is dropped.
    @State private var landingExportedGeneration = 0
    @State private var pendingReviewUserId: String?
    @State private var pendingReviewWeek: WeekRange?
    @State private var didConsumeDeepLink = false
    @State private var pushMyTimesheets = false
    @State private var pushTeamTimesheets = false
    @State private var teamListSurface = "awaiting"
    /// RULEBOOK 1.29.0 §25: a notification tap into the Overtime screens (`overtimeMine` / `overtimeUser`).
    @State private var overtimeDeepLink: OvertimeDeepLink?
    /// Scope the landing sync last ran for. Nil until the first sync.
    @State private var landingScopeIds: [String]?

    @Binding var initialReviewUserId: String?
    @Binding var initialReviewWeekStart: Date?
    @Binding var initialSurface: String?

    private var settings: OrganizationInvoicingSettings {
        firebaseBackend.currentOrganization?.settings.invoicing ?? .default
    }

    private var canShowMyTimesheets: Bool { userStore.canAccessMyTimesheets() }

    /// Shown while the person's own pay is not known yet (`UserStore.ownPayReady`): loading, or the read failed.
    @ViewBuilder
    private var ownPayWaitingCard: some View {
        if userStore.ownPayLoadFailed {
            ContentUnavailableView(
                "Pay details unavailable",
                systemImage: "wifi.exclamationmark",
                description: Text(PrivatePayOverlayReadiness.ownFailedMessage)
            )
        } else if userStore.isOffline {
            ContentUnavailableView(
                "Pay details unavailable",
                systemImage: "wifi.slash",
                description: Text(PrivatePayOverlayReadiness.ownOfflineMessage)
            )
        } else {
            HStack(spacing: 10) {
                ProgressView()
                Text(PrivatePayOverlayReadiness.loadingMessage)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 24)
            .accessibilityIdentifier("timesheets.ownPayLoading")
        }
    }
    private var canShowOperativeTimesheets: Bool { userStore.canAccessOperativeTimesheets() }
    private var showTimesheetsDisabledMessage: Bool { userStore.shouldShowTimesheetsDisabledMessage() }
    private var isAdminViewer: Bool {
        guard let u = userStore.displayUser else { return false }
        return u.isSuperAdmin || u.permissions.adminAccess || u.role == .admin
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    hubNavyHeader

                    VStack(alignment: .leading, spacing: 14) {
                        if !userStore.ownPayReady && canShowOperativeTimesheets {
                            // A line manager whose own pay is still loading: their My Timesheets card is not decided yet.
                            ownPayWaitingCard
                        }
                        if !userStore.ownPayReady && !canShowOperativeTimesheets {
                            // RULEBOOK §8 (review of #240): whether this person has My Timesheets is decided from their
                            // own pay, which is not known yet — a loading state, never "Timesheets unavailable".
                            ownPayWaitingCard
                        } else if showTimesheetsDisabledMessage && !canShowMyTimesheets && !canShowOperativeTimesheets {
                            timesheetsDisabledMessageCard
                            overtimeHubCard
                        } else if !userStore.canAccessTimesheetsSurface() {
                            if overtimeAccess.showButton {
                                overtimeHubCard
                            } else {
                            ContentUnavailableView(
                                "Timesheets unavailable",
                                systemImage: "lock.fill",
                                description: Text("No timesheet section is available for this account.")
                            )
                            }
                        } else {
                            if canShowOperativeTimesheets {
                                managerLandingCards
                            } else if canShowMyTimesheets {
                                operativeLandingCard
                                overtimeHubCard
                            } else if showTimesheetsDisabledMessage {
                                timesheetsDisabledMessageCard
                                overtimeHubCard
                            } else {
                                overtimeHubCard
                            }
                        }
                    }
                    .padding(.top, 20)
                    .padding(.bottom, 28)
                    .ppContentSheet()
                }
            }
            .background(PPColor.page.ignoresSafeArea())
            .navigationTitle("Timesheets")
            .navigationBarTitleDisplayMode(.inline)
            .ppNavyNavigationBar()
            // RULEBOOK 1.47.0 §8: the My Timesheets entry and the counts read each signed sheet's booking change.
            .attachesSignedTimesheetChanges()
            .onAppear {
                if let user = userStore.displayUser {
                    SignedTimesheetChangeContext.shared.ensureHubBookings(user: user, settings: settings)
                }
            }
            .toolbar {
                // Home presents Timesheets full screen; Done closes it.
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                        .accessibilityIdentifier("invoicing.done")
                }
            }
            .navigationDestination(isPresented: $pushMyTimesheets) {
                MyTimesheetsHubView(settings: settings)
                    .environmentObject(firebaseBackend)
                    .environmentObject(userStore)
                    .environmentObject(bookingStore)
                    .environmentObject(operativeStore)
                    .environmentObject(projectStore)
                    .environmentObject(managerScheduleStore)
                    .environmentObject(notificationService)
            }
            .navigationDestination(item: $overtimeDeepLink) { link in
                OvertimeDeepLinkView(link: link)
                    .environmentObject(firebaseBackend)
                    .environmentObject(userStore)
                    .environmentObject(bookingStore)
                    .environmentObject(operativeStore)
                    .environmentObject(projectStore)
                    .environmentObject(managerScheduleStore)
                    .environmentObject(notificationService)
            }
            .navigationDestination(isPresented: $pushTeamTimesheets) {
                OperativeTimesheetsView(
                    settings: settings,
                    week: pendingReviewWeek,
                    initialReviewUserId: pendingReviewUserId,
                    reviewFirstDayOnly: true,
                    initialList: teamListSurface
                )
                    .environmentObject(firebaseBackend)
                    .environmentObject(userStore)
                    .environmentObject(bookingStore)
                    .environmentObject(operativeStore)
                    .environmentObject(projectStore)
                    .environmentObject(managerScheduleStore)
                    .environmentObject(notificationService)
            }
            .task {
                captureTimesheetDeepLink()
                if firebaseBackend.noteScheduleNeedsFullHistory() {
                    bookingStore.loadData()
                    managerScheduleStore.loadData(force: true)
                }
                await syncLandingDraftsFromCloud()
            }
            .listensToTimesheetLists(keyPrefix: "timesheets.landing", firebaseBackend: firebaseBackend, queries: landingQueries) {
                guard let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId else { return }
                await loadLandingLists(orgId: orgId, changed: true)
            }
            // Web `rosterLoaded`: an admin's "Unknown person" exported sheets count only once the roster has loaded.
            .onChange(of: userStore.organizationUsersFinishedLoadOrganizationId) { _, _ in
                Task { await refreshLandingExportedCount() }
            }
            .onChange(of: firebaseBackend.currentOrganization?.firestoreDocumentId) { _, _ in
                resetLandingCounts()
                Task { await syncLandingDraftsFromCloud() }
            }
            // The first sync can run on an empty or cached roster. Fetch again for the people who arrive later.
            .task(id: usersForManagerTimesheetScope.map(\.id)) {
                let ids = usersForManagerTimesheetScope.map(\.id)
                guard let previous = landingScopeIds else {
                    landingScopeIds = ids
                    return
                }
                guard ids != previous else { return }
                landingScopeIds = ids
                guard canShowOperativeTimesheets, !ids.isEmpty else { return }
                await syncLandingDraftsFromCloud()
            }
        }
    }

    init(
        initialReviewUserId: Binding<String?> = .constant(nil),
        initialReviewWeekStart: Binding<Date?> = .constant(nil),
        initialSurface: Binding<String?> = .constant(nil)
    ) {
        _initialReviewUserId = initialReviewUserId
        _initialReviewWeekStart = initialReviewWeekStart
        _initialSurface = initialSurface
    }

    /// Home-style navy header. Shows the current payment run when the timesheet surface is available,
    /// following the same branches as the sheet below it.
    private var hubNavyHeader: some View {
        VStack(alignment: .leading, spacing: 0) {
            if showTimesheetsDisabledMessage && !canShowMyTimesheets && !canShowOperativeTimesheets {
                PPNavyPageTitle(title: "Timesheets")
            } else if !userStore.canAccessTimesheetsSurface() {
                PPNavyPageTitle(title: "Timesheets")
            } else {
                paymentSummaryCard
            }
        }
        .padding(.horizontal, PPMetrics.screenGutter)
        .padding(.top, 16)
        .padding(.bottom, PPMetrics.headerBottomPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .ppNavyHeader()
    }

    private var paymentRunTitle: String {
        if settings.paymentRunMode == .dateRanges, let first = settings.normalizedRanges.first {
            return "Day \(first.startDay) - Day \(first.endDay)"
        }
        return settings.recurringRunDisplaySummary
    }

    private var paymentDateLine: String {
        if settings.paymentDateMode == .specificDates {
            return "Paid on day \(settings.normalizedPaymentDates.map(String.init).joined(separator: " & "))"
        }
        return "Paid every \(settings.recurringPaymentDay.title)"
    }

    private var paymentSummaryCard: some View {
        let note = settings.normalizedUserNote
        return VStack(alignment: .leading, spacing: 0) {
            Text("CURRENT PAYMENT RUN")
                .font(.caption2.weight(.semibold))
                .tracking(1.1)
                .foregroundStyle(PPColor.onNavySecondary)

            Text(paymentRunTitle)
                .font(.system(.title, design: .rounded))
                .fontWeight(.bold)
                .foregroundStyle(.white)
                .lineLimit(2)
                .minimumScaleFactor(0.7)
                .padding(.top, 2)

            PPOnNavyPill(text: paymentDateLine, symbol: "banknote")
                .padding(.top, 12)

            if !note.isEmpty {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "text.quote")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(PPColor.onNavySecondary)
                    Text(note)
                        .font(.footnote)
                        .foregroundStyle(Color.white.opacity(0.9))
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(12)
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(PPColor.onNavyFill)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(PPColor.onNavyStroke, lineWidth: 0.5)
                )
                .padding(.top, 16)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func timesheetEntryCard(title: String, detail: String, symbol: String) -> some View {
        PPGroupedCard {
            PPMenuRowLabel(title: title, symbol: symbol, family: .plan, subtitle: detail)
                .padding(.vertical, 4)
        }
    }

    private var timesheetsDisabledMessageCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                PPIconTile(symbol: "clock.badge.xmark", family: .trade, size: 38)
                Text("Timesheets follow employment type")
                    .font(.headline)
                    .foregroundStyle(.primary)
            }
            Text("My Timesheets is for self-employed pay. PAYE accounts keep the current pay run until it is paid, then schedule hours no longer fill the next timesheet. Switch the person back to self-employed if they need timesheets again.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(PPColor.card, in: RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
    }

    /// RULEBOOK 1.29.0 §25: `overtimeHubAccess` — My… for a PAYE person, Users'… for admins and line managers.
    private var overtimeAccess: OvertimeHubAccess {
        userStore.overtimeHubAccess()
    }

    private var overtimeHubSubtitle: String {
        let access = overtimeAccess
        if access.mine && access.users { return "Your PAYE overtime, and your team's" }
        if access.mine { return "Your PAYE overtime" }
        return "Your team's overtime, expenses and price work"
    }

    private var overtimeHubDestination: some View {
        OvertimeHubView()
            .environmentObject(firebaseBackend)
            .environmentObject(userStore)
            .environmentObject(bookingStore)
            .environmentObject(operativeStore)
            .environmentObject(projectStore)
            .environmentObject(managerScheduleStore)
            .environmentObject(notificationService)
    }

    /// The hub card on the landings that have no manager tiles (PAYE operative, self-employed operative).
    @ViewBuilder
    private var overtimeHubCard: some View {
        if overtimeAccess.showButton {
            NavigationLink {
                overtimeHubDestination
            } label: {
                timesheetEntryCard(
                    title: CanonicalBusinessEngine.overtimeText("OVERTIME_HUB_LABEL", fallback: "Overtime, Expenses & Price Work"),
                    detail: overtimeHubSubtitle,
                    symbol: "clock.badge.checkmark"
                )
            }
            .accessibilityIdentifier("invoicing.overtimeCard")
            .buttonStyle(PPPressableButtonStyle())
        }
    }

    @ViewBuilder
    private var operativeLandingCard: some View {
        NavigationLink {
            MyTimesheetsHubView(settings: settings)
                .environmentObject(firebaseBackend)
                .environmentObject(userStore)
                .environmentObject(bookingStore)
                .environmentObject(operativeStore)
                .environmentObject(projectStore)
                .environmentObject(managerScheduleStore)
                .environmentObject(notificationService)
        } label: {
            timesheetEntryCard(
                title: "My Timesheets",
                detail: "Current pay run, pending sign-off, and past timesheets.",
                symbol: "clock.fill"
            )
        }
        .accessibilityIdentifier("invoicing.myTimesheets")
        .buttonStyle(PPPressableButtonStyle())
        // RULEBOOK 1.47.0 §8: a yellow triangle when one of the person's signed sheets must be signed again.
        .overlay(alignment: .topTrailing) {
            if let message = ownSheetTriangleMessage {
                SignedTimesheetChangedTriangle(message: message)
                    .padding(8)
            }
        }
    }

    /// RULEBOOK 1.47.0 / 1.55.0 §8: the triangle's popup on the My Timesheets entry (signed sheet changed, or a revision
    /// due on an exported one), or nil when there is no triangle.
    private var ownSheetTriangleMessage: String? {
        let _ = landingVersion
        let _ = bookingStore.revision
        let _ = managerScheduleStore.revision
        guard let user = userStore.displayUser else { return nil }
        return SignedTimesheetChangeContext.shared.ownSheetTriangleMessage(user: user, settings: settings)
    }

    @ViewBuilder
    private var managerLandingCards: some View {
        let _ = landingVersion
        let reviewUsers = managerReviewUsersIncludingPending()
        let openWeek = pendingReviewWeek ?? WeekRange.current(settings: settings)
        let queueCounts = landingQueueCounts(users: reviewUsers)
        let awaiting = queueCounts.awaiting
        // RULEBOOK 1.66.0 §8: Signed off counts every signed, unexported sheet however old (`userTimesheetQueue`, the
        // count web's hub shows). The script did not answer: the current pay run only, as before.
        let signed = queueCounts.signed ?? reviewUsers.filter {
            let draft = TimesheetDraftStore.load(userId: $0.id, weekStart: openWeek.start)
            // RULEBOOK 1.47.0 §8: a sheet reopened by a booking change is not signed off (`timesheetListBucket` with it).
            return TimesheetApprovalPolicy.listBucket(draft: draft, user: $0, period: openWeek) == "signed"
        }.count
        // Issue 20: the figures say "–" until they have loaded (the landing read 0 / 0 / 0 while the sheets loaded), and
        // Exported is the Exported list's own row count, every run (before, only the current pay run's sheets).
        let awaitingText = landingQueueLoaded ? "\(awaiting)" : "–"
        let signedText = landingQueueLoaded ? "\(signed)" : "–"
        let exportedText = landingExportedCount.map { "\($0)" } ?? "–"

        VStack(alignment: .leading, spacing: 14) {
            if let landingQueueLoadError {
                Label(landingQueueLoadError, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("timesheets.landing.loadError")
            }
            PPGroupedCard {
                if canShowMyTimesheets {
                    NavigationLink {
                        MyTimesheetsHubView(settings: settings)
                            .environmentObject(firebaseBackend)
                            .environmentObject(userStore)
                            .environmentObject(bookingStore)
                            .environmentObject(operativeStore)
                            .environmentObject(projectStore)
                            .environmentObject(managerScheduleStore)
                            .environmentObject(notificationService)
                    } label: {
                        managerTile(title: "My Timesheets", subtitle: "Your own hours, expenses and price work", symbol: "clock.fill", badge: nil)
                    }
                    .accessibilityIdentifier("invoicing.myTimesheets2")
                    .buttonStyle(PPMenuRowButtonStyle())
                    // RULEBOOK 1.47.0 §8: the yellow triangle next to My Timesheets.
                    .overlay(alignment: .trailing) {
                        if let message = ownSheetTriangleMessage {
                            SignedTimesheetChangedTriangle(message: message)
                                .padding(.trailing, 30)
                        }
                    }
                    PPRowDivider()
                }
                // RULEBOOK 1.29.0 §25 `overtimeHubAccess`: below My Timesheets, above User Timesheets.
                if overtimeAccess.showButton {
                    NavigationLink {
                        overtimeHubDestination
                    } label: {
                        managerTile(
                            title: CanonicalBusinessEngine.overtimeText("OVERTIME_HUB_LABEL", fallback: "Overtime, Expenses & Price Work"),
                            subtitle: overtimeHubSubtitle,
                            symbol: "clock.badge.checkmark",
                            badge: nil
                        )
                    }
                    .accessibilityIdentifier("invoicing.overtime")
                    .buttonStyle(PPMenuRowButtonStyle())
                    PPRowDivider()
                }
                NavigationLink {
                    OperativeTimesheetsView(
                        settings: settings,
                        week: pendingReviewWeek,
                        initialReviewUserId: pendingReviewUserId,
                        reviewFirstDayOnly: true
                    )
                        .environmentObject(firebaseBackend)
                        .environmentObject(userStore)
                        .environmentObject(bookingStore)
                        .environmentObject(operativeStore)
                        .environmentObject(projectStore)
                        .environmentObject(managerScheduleStore)
                        .environmentObject(notificationService)
                } label: {
                    managerTile(
                        title: isAdminViewer ? "User Timesheets" : "Operative Timesheets",
                        subtitle: isAdminViewer
                            ? "Review, sign off and export company timesheets"
                            : "Review, sign off and export your team's sheets",
                        symbol: "person.3.fill",
                        badge: awaiting > 0 ? "\(awaiting) new" : nil,
                        family: .people
                    )
                }
                .accessibilityIdentifier("invoicing.userTimesheets")
                .buttonStyle(PPMenuRowButtonStyle())
            }
            .clipShape(RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))

            HStack(alignment: .top, spacing: 0) {
                statMiniCard(value: awaitingText, label: "Awaiting sign-off", color: PPFamily.trade.bottom)
                Rectangle()
                    .fill(Color(.separator))
                    .frame(width: 0.5)
                    .padding(.vertical, 12)
                    .accessibilityHidden(true)
                statMiniCard(value: signedText, label: "Signed off", color: PPFamily.sites.bottom)
                Rectangle()
                    .fill(Color(.separator))
                    .frame(width: 0.5)
                    .padding(.vertical, 12)
                    .accessibilityHidden(true)
                statMiniCard(value: exportedText, label: "Exported", color: .secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            .background(PPColor.card, in: RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
        }
    }

    @ViewBuilder
    private func managerTile(title: String, subtitle: String, symbol: String, badge: String?, family: PPFamily = .plan) -> some View {
        HStack(spacing: 13) {
            PPIconTile(symbol: symbol, family: family, size: PPMetrics.menuIcon)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(subtitle)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if let badge {
                Text(badge)
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(PPColor.brand, in: Capsule())
                    .foregroundStyle(.white)
            }
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(minHeight: 64)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func statMiniCard(value: String, label: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(value)
                .font(.system(.title, design: .rounded))
                .fontWeight(.bold)
                .monospacedDigit()
                .foregroundStyle(color)
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private var usersForManagerTimesheetScope: [AppUser] {
        userStore.userTimesheetSubjectUsers()
    }

    private func managerReviewUsersIncludingPending() -> [AppUser] {
        var users = usersForManagerTimesheetScope
        if let extraId = pendingReviewUserId,
           let extra = userStore.organizationUsers.first(where: { $0.id == extraId }),
           !users.contains(where: { $0.id == extra.id }) {
            users.append(extra)
        }
        return users
    }

    /// RULEBOOK 1.66.0 §8 (owner decision 17 Nov): every stored sheet awaiting sign-off or signed off, however old — one
    /// per person per pay run, PAYE runs left out (`userTimesheetQueue`, the rule web's hub tile counts with). `signed` is
    /// nil when the script did not answer (the caller then counts the current pay run, as before).
    private func landingQueueCounts(users: [AppUser]) -> (awaiting: Int, signed: Int?) {
        if let viewer = userStore.displayUser,
           let rows = UserTimesheetQueueRulebook.rows(
               viewer: viewer, roster: userStore.organizationUsers, subjects: users, settings: settings
           ) {
            return (rows.filter { $0.bucket == "awaiting" }.count, rows.filter { $0.bucket == "signed" }.count)
        }
        return (landingAwaitingTimesheetCount(users: users), nil)
    }

    private func landingAwaitingTimesheetCount(users: [AppUser]) -> Int {
        // The script did not answer: the count this device used before 1.66.0.
        var seen = Set<String>()
        for user in users {
            let documentStarts = TimesheetDraftStore.discoverStoredWeekStarts(userId: user.id)
            for periodStart in TimesheetApprovalPolicy.awaitingPayPeriodStarts(
                user: user,
                documentStarts: documentStarts,
                settings: settings
            ) {
                seen.insert("\(user.id)|\(Int(periodStart.timeIntervalSince1970))")
            }
        }
        return seen.count
    }

    private func syncLandingDraftsFromCloud() async {
        guard let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId else {
            // Review of #268 (L-a): with no organisation open there is nothing to load — show 0, never "–" for ever.
            landingQueueLoaded = true
            landingExportedCount = 0
            return
        }
        var ids = Set(usersForManagerTimesheetScope.map(\.id) + (userStore.displayUser.map { [$0.id] } ?? []))
        if let pendingReviewUserId, !pendingReviewUserId.isEmpty {
            ids.insert(pendingReviewUserId)
        }
        let weekStarts = TimesheetDraftStore.weeksToPrefetchForManagerReview(
            settings: settings,
            extraWeekStart: pendingReviewWeek?.start
        )
        for userId in ids {
            for weekStart in weekStarts {
                // Sheets under an older document id come with the list read below.
                _ = await TimesheetDraftStore.refreshFromCloud(
                    userId: userId,
                    weekStart: weekStart,
                    firebaseBackend: firebaseBackend,
                    organizationId: orgId,
                    findsOlder: false
                )
            }
        }
        await loadLandingLists(orgId: orgId)
    }

    /// `changed`: a sheet changed while the page was on the screen.
    private func loadLandingLists(orgId: String, changed: Bool = false) async {
        // RULEBOOK 1.66.0 §8: every stored sheet of the people listed, under every id they go by, however old — one
        // `userId in` query per 10 ids (before 1.66.0 one query per person, skipped for an admin with over 25 people).
        let listUsers = await MainActor.run { () -> [AppUser] in
            var users = managerReviewUsersIncludingPending()
            if let me = userStore.displayUser, !users.contains(where: { $0.id == me.id }) { users.append(me) }
            return users
        }
        let landingRoster = await MainActor.run { userStore.organizationUsers }
        var loadError: String?
        do {
            try await UserTimesheetQueueRulebook.refreshFromCloud(
                users: listUsers, roster: landingRoster, firebaseBackend: firebaseBackend, organizationId: orgId,
                recentRunSettings: isAdminViewer ? settings : nil
            )
        } catch {
            loadError = UserTimesheetQueueRulebook.loadFailedMessage
        }
        // Review of #268 (L-b): an answer for a company that is no longer open is dropped.
        guard orgId == firebaseBackend.currentOrganization?.firestoreDocumentId else { return }
        landingQueueLoadError = loadError
        landingQueueLoaded = true
        landingVersion += 1
        await refreshLandingExportedCount(changed: changed)
        guard canShowOperativeTimesheets, let viewer = userStore.displayUser,
              orgId == firebaseBackend.currentOrganization?.firestoreDocumentId else { return }
        landingQueries = UserTimesheetQueueRulebook.listQueries(
            users: listUsers, roster: landingRoster, recentRunSettings: isAdminViewer ? settings : nil,
            exportedUsers: userStore.exportedTimesheetHistoryUsers(viewer: viewer)
        )
    }

    /// Issue 20: the landing's Exported figure is the row count of User Timesheets → Exported, read the same way
    /// (`ExportedTimesheetHistoryLoader`; web's hub tile counts `loadExportedTimesheetHistory` rows).
    private func refreshLandingExportedCount(changed: Bool = false) async {
        guard canShowOperativeTimesheets, let viewer = userStore.displayUser else { return }
        // Review of #268 (M2): only the latest load's answer is shown, and never one from another organisation.
        landingExportedGeneration += 1
        let generation = landingExportedGeneration
        let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId
        let rows = await ExportedTimesheetHistoryLoader.load(
            users: userStore.exportedTimesheetHistoryUsers(viewer: viewer),
            viewer: viewer,
            firebaseBackend: firebaseBackend,
            userStore: userStore,
            settings: settings,
            // The same key as User Timesheets (its open period), so the two share one cached answer (review of #268, M1).
            extraWeekStart: (pendingReviewWeek ?? WeekRange.current(settings: settings)).start,
            forceRefresh: changed
        )
        guard generation == landingExportedGeneration,
              orgId == firebaseBackend.currentOrganization?.firestoreDocumentId else { return }
        landingExportedCount = rows.count
    }

    /// Review of #268 (L-b): a switch of organisation clears the figures, so the old company's counts never show.
    private func resetLandingCounts() {
        landingQueueLoaded = false
        landingExportedCount = nil
        landingQueueLoadError = nil
        landingExportedGeneration += 1
        landingQueries = .none
    }

    private func captureTimesheetDeepLink() {
        guard !didConsumeDeepLink else { return }
        didConsumeDeepLink = true
        let rawId = initialReviewUserId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let weekStart = initialReviewWeekStart
        let surface = initialSurface
        initialReviewUserId = nil
        initialReviewWeekStart = nil
        initialSurface = nil
        if !rawId.isEmpty {
            pendingReviewUserId = rawId
        }
        if let weekStart {
            let storedEnd = pendingReviewUserId.flatMap {
                TimesheetDraftStore.storedPeriodEnd(userId: $0, weekStart: weekStart)
            }
            // Until the stored sheet is read (`LinkedTimesheetReviewView`): this phone's own copy, else the listed run with
            // that first day.
            let listed = TimesheetPayrollPolicy.payRunOfFirstDay(weekStart, stored: nil, settings: settings)
            let own = TimesheetPayrollPolicy.periodMatchingStoredStart(weekStart, storedEnd: storedEnd, settings: settings)
            pendingReviewWeek = storedEnd == nil && listed.start == own.start ? listed : own
        }
        switch surface {
        case "mine":
            pushMyTimesheets = true
        case "teamAwaiting":
            teamListSurface = "awaiting"
            pushTeamTimesheets = true
        case "teamSigned":
            teamListSurface = "signed"
            pushTeamTimesheets = true
        case "overtimeMine":
            let notice = OvertimeDeepLinkContext.take()
            overtimeDeepLink = .mine(requestId: notice.requestId, dayKey: notice.dayKey)
        case "overtimeUser":
            let notice = OvertimeDeepLinkContext.take()
            overtimeDeepLink = rawId.isEmpty ? nil : .user(rawId, requestId: notice.requestId, dayKey: notice.dayKey)
        default:
            break
        }
    }
}

enum TimesheetApprovalPolicy {
    static func lineManagerUserIds(for user: AppUser) -> [String] {
        user.lineManagerUserIds
    }

    /// RULEBOOK §8: the sheet waits for a line manager (or, with none, an admin) unless it is self-signed —
    /// `timesheetSelfSigned(user, roster)` (RULEBOOK 1.28.0): an admin with Timesheet self-sign on, or the
    /// organisation's Super Admin, line manager or not. Every operative and manager needs a counter-signature. When
    /// the script did not answer the sheet is not self-signed (it waits for a counter-signature): having no line
    /// manager has not self-signed anyone since 1.28.0, and no Swift copy of the rule decides it.
    static func requiresLineManagerCounterSign(for user: AppUser) -> Bool {
        guard let selfSigned = RulebookRosterSnapshot.timesheetSelfSigned(user) else { return true }
        return !selfSigned
    }

    /// `timesheetWriterIsReviewer`: whether this save is the reviewer's (line manager or admin), the
    /// same test as firestore.rules `isTimesheetReviewer`. RULEBOOK 1.30.2: never the subject under any of
    /// their ids (`writerAliasIds`, and `personIdSet` over the live roster) — an admin's own sheet is the
    /// owner's, and a self-signed owner signs through the owner path. Without the subject's profile (or when
    /// the script did not answer) a write by anyone other than the subject counts as the reviewer's, as
    /// web's `saveTimesheetDraft` does, since only a reviewer may write someone else's sheet.
    static func writerIsReviewer(writerId: String, writer: AppUser?, subjectUserId: String, subject: AppUser?) -> Bool {
        // Every id the writer goes by, from the shared same-person rule (`personIdSet` over the live roster:
        // `RulebookPeople.ownerIds`), never only the stored `sameEmailUserIds` — a second users document on the same
        // email that the stored list does not name is still the writer.
        let writerPersonIds = writer.map { RulebookPeople.ownerIds(for: $0, roster: RulebookRosterSnapshot.roster) } ?? []
        let writerIds = Set(([writerId] + writerPersonIds)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty })
        let fallback = !writerId.isEmpty
            && !writerIds.contains(subjectUserId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        let answer = CanonicalBusinessEngine.timesheetWriterIsReviewer(
            writerUserId: writerId,
            subjectUserId: subjectUserId,
            writerIsAdmin: writer?.isRosterAdmin ?? false,
            writerFormerIds: writer?.formerUserIds ?? [],
            writerAliasIds: writerPersonIds,
            subjectLineManagerIds: subject?.lineManagerUserIds ?? [],
            roster: RulebookRosterSnapshot.roster
        )
        if answer == true { return true }
        if subject == nil || answer == nil { return fallback }
        return false
    }

    /// A stored instant the script still treats as a signature. Nil when the script did not answer.
    static func recordedSignatureDate(_ date: Date?) -> Date? {
        guard let date else { return nil }
        var probe = TimesheetDraft()
        probe.managerSignedAt = date
        probe.managerSignedByName = "Manager"
        guard let fields = TimesheetDraftStore.statusFields(for: probe),
              let ms = fields.managerSignedAtMs else { return nil }
        return Date(timeIntervalSince1970: ms / 1000)
    }

    static func operativeHasSigned(_ draft: TimesheetDraft) -> Bool {
        guard let fields = TimesheetDraftStore.statusFields(for: draft) else { return false }
        let signedWithoutManager = CanonicalBusinessEngine.isTimesheetFullySigned(fields, hasLineManager: false) == true
        let waitingForManager = CanonicalBusinessEngine.isTimesheetAwaitingSignOff(fields, hasLineManager: true) == true
        return signedWithoutManager || waitingForManager
    }

    static func isExported(_ draft: TimesheetDraft) -> Bool {
        guard let fields = TimesheetDraftStore.statusFields(for: draft) else { return false }
        return CanonicalBusinessEngine.isTimesheetExported(fields) == true
    }

    /// RULEBOOK 1.71.0 §8 (issue 22A) `timesheetLineReviewActionsAllowed(sheet)`: no ✓ ✕ ⚙ on a line of an exported
    /// sheet (the stored `exportedAt` and `invoiceGeneratedAt`, `resolveTimesheetExportedAtMs`).
    static func lineReviewActionsAllowed(_ draft: TimesheetDraft) -> Bool {
        CanonicalBusinessEngine.timesheetLineReviewActionsAllowed(TimesheetDraftStore.statusPayload(for: draft))
    }

    static func isTimesheetFullyApproved(draft: TimesheetDraft, user: AppUser) -> Bool {
        guard let fields = TimesheetDraftStore.statusFields(for: draft) else { return false }
        return CanonicalBusinessEngine.isTimesheetFullySigned(fields, hasLineManager: requiresLineManagerCounterSign(for: user)) == true
    }

    static func awaitingManagerSignOff(draft: TimesheetDraft, user: AppUser, change: RulebookSignedTimesheetChange? = nil) -> Bool {
        TimesheetDraftStore.listBucket(for: draft, hasLineManager: requiresLineManagerCounterSign(for: user), change: change) == "awaiting"
    }

    /// RULEBOOK 1.47.0 §8: the sheet's list bucket with its booking change (`timesheetListBucket(fields, hasLineManager,
    /// change)`), the change read from `SignedTimesheetChangeContext` for the stored period.
    static func listBucket(draft: TimesheetDraft, user: AppUser, period: WeekRange) -> String? {
        let change = SignedTimesheetChangeContext.shared.change(draft: draft, user: user, period: period)
        return TimesheetDraftStore.listBucket(for: draft, hasLineManager: requiresLineManagerCounterSign(for: user), change: change)
    }

    /// One row per pay period. An exported copy of that period never waits for sign-off.
    /// A signature on a spare week key cannot promote the period when the period-start sheet is unsigned.
    static func awaitingPayPeriodStarts(
        user: AppUser,
        documentStarts: [Date],
        settings: OrganizationInvoicingSettings
    ) -> [Date] {
        struct Candidate {
            var weekStart: Date
            var startKey: String
            var endKey: String
            var hasActivity: Bool
            var periodStart: Date
            var period: WeekRange
        }
        var candidates: [Candidate] = []
        for start in documentStarts {
            let draft = TimesheetDraftStore.load(userId: user.id, weekStart: start)
            let storedEnd = TimesheetDraftStore.storedPeriodEnd(userId: user.id, weekStart: start)
            let period = TimesheetPayrollPolicy.periodMatchingStoredStart(start, storedEnd: storedEnd, settings: settings)
            guard let startKey = CanonicalBusinessEngine.dayKeyInOrganizationZone(period.start),
                  let endKey = CanonicalBusinessEngine.dayKeyInOrganizationZone(period.end) else { continue }
            let hasActivity = draft.operativeSignedAt != nil
                || !draft.expenseEntries.isEmpty
                || !draft.priceWorkEntries.isEmpty
                || !draft.managerNote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            candidates.append(Candidate(
                weekStart: start,
                startKey: startKey,
                endKey: endKey,
                hasActivity: hasActivity,
                periodStart: period.start,
                period: period
            ))
        }
        var awaiting: [Date] = []
        var seen = Set<String>()
        for candidate in candidates {
            let key = "\(candidate.startKey)|\(candidate.endKey)"
            guard seen.insert(key).inserted else { continue }
            let period = CanonicalBusinessEngine.CanonicalTimesheetPeriod(
                startDayKey: candidate.startKey,
                endDayKey: candidate.endKey
            )
            let rows = candidates.map {
                CanonicalBusinessEngine.CanonicalTimesheetPeriodCandidate(
                    startDayKey: $0.startKey,
                    endDayKey: $0.endKey,
                    hasActivity: $0.hasActivity
                )
            }
            guard let index = CanonicalBusinessEngine.pickTimesheetRowForPeriod(rows: rows, period: period),
                  candidates.indices.contains(index) else { continue }
            let chosen = TimesheetDraftStore.load(userId: user.id, weekStart: candidates[index].weekStart)
            // RULEBOOK 1.47.0 §8: reopened + person → not awaiting; reopened + line manager → awaiting.
            let change = SignedTimesheetChangeContext.shared.change(draft: chosen, user: user, period: candidates[index].period)
            if awaitingManagerSignOff(draft: chosen, user: user, change: change) {
                awaiting.append(candidates[index].periodStart)
            }
        }
        return awaiting.sorted(by: >)
    }

    static func applySelfApprovalIfNoLineManager(draft: inout TimesheetDraft, user: AppUser) {
        // No line manager: operative signature alone completes approval.
        guard !requiresLineManagerCounterSign(for: user) else { return }
        guard operativeHasSigned(draft) else { return }
        // Clear any stale manager signature fields so UI doesn't imply a counter-sign is pending.
        if draft.managerSignedAt != nil
            || draft.managerSignedByName != nil
            || draft.managerSignedByUserId != nil
            || draft.managerSignatureImageBase64 != nil {
            draft.managerSignedAt = nil
            draft.managerSignedByName = nil
            draft.managerSignedByUserId = nil
            draft.managerSignatureImageBase64 = nil
        }
    }

    static func wasFullyApprovedBeforeExtrasChange(draft: TimesheetDraft, user: AppUser) -> Bool {
        operativeHasSigned(draft) && isTimesheetFullyApproved(draft: draft, user: user)
    }
}

enum TimesheetDraftStore {
    private static let defaults = UserDefaults.standard
    /// RULEBOOK 1.43.0 (review r318): the period's sheet could not be read, so it is not opened as a new one.
    static let periodReadFailedMessage = "Couldn't check older timesheets — try again."
    /// RULEBOOK 1.43.0 (review r318, 3rd round): the bookings gate closed during a bulk export (web `EXPORT_STOPPED_MESSAGE`).
    static let exportStoppedMessage = "Export stopped: the bookings are reloading. Try again in a moment."

    static func load(userId: String, weekStart: Date, organizationId: String? = nil) -> TimesheetDraft {
        guard let storageKey = key(userId: userId, weekStart: weekStart, organizationId: organizationId),
              let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode(TimesheetDraft.self, from: data) else {
            return TimesheetDraft()
        }
        return decoded
    }

    static func save(_ draft: TimesheetDraft, userId: String, weekStart: Date, weekEnd: Date? = nil, organizationId: String? = nil) {
        guard let storageKey = key(userId: userId, weekStart: weekStart, organizationId: organizationId),
              let encoded = try? JSONEncoder().encode(draft) else { return }
        defaults.set(encoded, forKey: storageKey)
        if let weekEnd,
           let startKey = CanonicalBusinessEngine.dayKeyInOrganizationZone(weekStart),
           let endKey = CanonicalBusinessEngine.dayKeyInOrganizationZone(weekEnd),
           let boundsKey = periodBoundsKey(userId: userId, weekStart: weekStart, organizationId: organizationId) {
            defaults.set("\(startKey)|\(endKey)", forKey: boundsKey)
        }
    }

    /// Removes the local copy of one organisation's sheet for this person and period (draft, loaded copy and bounds).
    /// Used when the server reports no sheet: the device cache never outlives the server copy (§1).
    static func clear(userId: String, weekStart: Date, organizationId: String? = nil) {
        if let storageKey = key(userId: userId, weekStart: weekStart, organizationId: organizationId) {
            defaults.removeObject(forKey: storageKey)
            defaults.removeObject(forKey: storageKey + ".loaded")
        }
        if let boundsKey = periodBoundsKey(userId: userId, weekStart: weekStart, organizationId: organizationId) {
            defaults.removeObject(forKey: boundsKey)
        }
    }

    /// RULEBOOK 1.9.0 §8: the sheet as this device last loaded (or wrote) it — the `base` of `timesheetChangedFields`,
    /// so a save sends only what this editor changed and never resends fields another device wrote since.
    static func loadedCopy(userId: String, weekStart: Date, organizationId: String? = nil) -> TimesheetDraft? {
        guard let storageKey = key(userId: userId, weekStart: weekStart, organizationId: organizationId),
              let data = defaults.data(forKey: storageKey + ".loaded") else { return nil }
        return try? JSONDecoder().decode(TimesheetDraft.self, from: data)
    }

    static func rememberLoadedCopy(_ draft: TimesheetDraft, userId: String, weekStart: Date, organizationId: String? = nil) {
        guard let storageKey = key(userId: userId, weekStart: weekStart, organizationId: organizationId),
              let encoded = try? JSONEncoder().encode(draft) else { return }
        defaults.set(encoded, forKey: storageKey + ".loaded")
    }

    static func storedPeriodEnd(userId: String, weekStart: Date, organizationId: String? = nil) -> Date? {
        guard let boundsKey = periodBoundsKey(userId: userId, weekStart: weekStart, organizationId: organizationId),
              let stored = defaults.string(forKey: boundsKey) else { return nil }
        let parts = stored.split(separator: "|").map(String.init)
        guard parts.count == 2 else { return nil }
        return CanonicalBusinessEngine.date(fromDayKey: parts[1])
    }

    static func rememberPeriodBounds(
        startDayKey: String,
        endDayKey: String,
        userId: String,
        weekStart: Date,
        organizationId: String? = nil
    ) {
        guard startDayKey.count == 10, endDayKey.count == 10,
              let boundsKey = periodBoundsKey(userId: userId, weekStart: weekStart, organizationId: organizationId) else { return }
        defaults.set("\(startDayKey)|\(endDayKey)", forKey: boundsKey)
    }

    static func statusPayload(for draft: TimesheetDraft) -> [String: Any] {
        var row: [String: Any] = [:]
        func put(_ key: String, _ date: Date?) {
            if let date { row[key] = date.timeIntervalSince1970 * 1000 }
        }
        put("operativeSignedAt", draft.operativeSignedAt)
        row["operativeSignedByName"] = draft.operativeSignedByName ?? ""
        row["operativeSignatureImageBase64"] = draft.operativeSignatureImageBase64 ?? ""
        put("managerSignedAt", draft.managerSignedAt)
        row["managerSignedByName"] = draft.managerSignedByName ?? ""
        row["managerSignedByUserId"] = draft.managerSignedByUserId ?? ""
        row["managerSignatureImageBase64"] = draft.managerSignatureImageBase64 ?? ""
        if let managerSignedAt = draft.managerSignedAt {
            row["approvedAt"] = managerSignedAt.timeIntervalSince1970 * 1000
            row["approvedByName"] = draft.managerSignedByName ?? ""
        }
        put("exportedAt", draft.exportedAt)
        // `resolveTimesheetExportedAtMs` (inside `parseTimesheetStatusFields`) reads it beside `exportedAt`.
        put("invoiceGeneratedAt", draft.invoiceGeneratedAt)
        // RULEBOOK 1.90.0: a draft revision is with the reviewer (`timesheetNextStep`, `timesheetRevisionIsDraft`).
        if let revision = draft.revision, revision > 0 { row["revision"] = revision }
        if draft.revisionDraft == true { row["revisionDraft"] = true }
        return row
    }

    static func statusFields(for draft: TimesheetDraft) -> CanonicalBusinessEngine.CanonicalTimesheetStatusFields? {
        parseTimesheetStatusFields(statusPayload(for: draft))
    }

    static func listBucket(for draft: TimesheetDraft, hasLineManager: Bool, change: RulebookSignedTimesheetChange? = nil) -> String? {
        guard let fields = statusFields(for: draft) else { return nil }
        return CanonicalBusinessEngine.timesheetListBucket(fields, hasLineManager: hasLineManager, change: change)
    }

    // MARK: RULEBOOK 1.55.0 §8 — timesheet revisions

    /// The version the draft was read from, as the script reads it (`timesheetVersionsForPeriod` of its document id and
    /// its stored sign-off fields) — the latest version of its pay run as this device holds it. A draft read before
    /// 1.55.0 (no `versionDocumentId`) is the original (`timesheetDocumentId`). [] when neither id is known.
    static func latestVersionChain(for draft: TimesheetDraft, userId: String, weekStart: Date) -> [TimesheetVersionInfo] {
        var documentId = draft.versionDocumentId ?? ""
        if documentId.isEmpty,
           let startKey = CanonicalBusinessEngine.dayKeyInOrganizationZone(weekStart),
           let canonical = CanonicalBusinessEngine.timesheetDocumentId(userId: userId, startDayKey: startKey) {
            documentId = canonical
        }
        guard !documentId.isEmpty else { return [] }
        var data = statusPayload(for: draft)
        // The stored `exportedAt` as the rules test it decides "exported" (a copy read before 1.54.0 keeps its date).
        if draft.exportedAtStored == false { data.removeValue(forKey: "exportedAt") }
        if let snapshot = draft.weeklyReportOverride { data["weeklyReportOverride"] = ["approvedAt": snapshot.approvedAt.timeIntervalSince1970 * 1000] }
        return CanonicalBusinessEngine.timesheetVersionsForPeriod([(documentId, data)])?.first ?? []
    }

    /// RULEBOOK 1.55.0 §8 `timesheetRevisionDue({ chain, change })`: the draft is its pay run's latest version, exported,
    /// and `change` (`signedTimesheetBookingChanges` of it) reads `exported` and `changed`. `.notDue` otherwise.
    static func revisionDue(for draft: TimesheetDraft, userId: String, weekStart: Date, change: RulebookSignedTimesheetChange?) -> RulebookTimesheetRevisionDue {
        guard change?.exported == true, change?.changed == true else { return .notDue }
        let chain = latestVersionChain(for: draft, userId: userId, weekStart: weekStart)
        return CanonicalBusinessEngine.timesheetRevisionDue(chain: chain, change: change) ?? .notDue
    }

    /// "REV 1" for a revision, "" for the original (`timesheetRevisionLabel`).
    static func revisionLabel(for draft: TimesheetDraft) -> String {
        CanonicalBusinessEngine.timesheetRevisionLabel(draft.revision)
    }

    /// RULEBOOK 1.55.0 §8: the invoice number and revision note a document of this draft carries (`TimesheetRevisionCopy`).
    /// The invoice number comes from the ORIGINAL's stored id and stored `userId` (review of #344): the version's own
    /// id read back to its original.
    /// Review of #243 (L4): the original's id is never recomputed — a copy read without its document id gets no
    /// number (callers refresh from the cloud first, `ensureVersionRead`).
    static func revisionCopy(for draft: TimesheetDraft, subjectId _: String, weekStart _: Date, total: Double, currency: String) -> TimesheetRevisionCopy {
        let original = CanonicalBusinessEngine.parseTimesheetRevisionDocId(draft.versionDocumentId)?.baseDocumentId ?? ""
        return TimesheetRevisionCopy.make(
            originalDocumentId: original,
            storedUserId: draft.originalStoredUserId,
            revision: draft.revision,
            total: total,
            previousExportedTotal: draft.previousVersionExportedTotal,
            previousKnown: draft.previousVersionKnown == true,
            currency: currency
        )
    }

    /// Review of #243 (L4): a local copy read before 1.55.0 has no `versionDocumentId`, so its invoice number cannot be
    /// built without recomputing an id — read the sheet from the cloud first (which records the version it came from).
    /// The local copy is returned unchanged when the read fails.
    static func ensureVersionRead(
        _ draft: TimesheetDraft,
        userId: String,
        weekStart: Date,
        firebaseBackend: FirebaseBackend
    ) async -> TimesheetDraft {
        guard draft.versionDocumentId == nil,
              let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId else { return draft }
        return await refreshFromCloud(userId: userId, weekStart: weekStart, firebaseBackend: firebaseBackend, organizationId: orgId) ?? draft
    }

    /// The writer's alias ids for `canCreateTimesheetRevision` / `timesheetWriterIsReviewer` (`writerAliasIds`): every
    /// id the writer goes by, from the shared same-person rule (`personIdSet` over the live roster:
    /// `RulebookPeople.ownerIds` — own id, `formerUserIds`, `sameEmailUserIds`, every users document of the organisation
    /// on their email), never a screen's own email lookup. Falls back to the stored ids when the script did not answer.
    static func revisionWriterAliasIds(_ writer: AppUser, users: [AppUser]? = nil) -> [String] {
        // The live roster is built once per revision (`RulebookRosterSnapshot.roster`); a passed list is built here.
        let roster = users.map { RulebookPeople.roster($0) } ?? RulebookRosterSnapshot.roster
        var out: [String] = []
        for id in RulebookPeople.ownerIds(for: writer, roster: roster) {
            let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !out.contains(trimmed) else { continue }
            out.append(trimmed)
        }
        return out
    }

    /// RULEBOOK 1.55.0 §8: creates the next revision of the pay run whose latest version this device read
    /// (`firebaseBackend.createTimesheetRevision`), after `canCreateTimesheetRevision` allows it for this writer (the
    /// person when `writerIsSubject`, else a reviewer). The chain is read fresh first. Returns the new revision's id, or a
    /// message saying why nothing was created.
    static func createRevision(
        subject: AppUser,
        weekStart: Date,
        writer: AppUser,
        writerIsSubject: Bool,
        liveLines: [TimesheetPayrollLineItem],
        firebaseBackend: FirebaseBackend,
        organizationId: String,
        /// The id the sheet is filed under when it is not the subject's own (`TimesheetSheetTarget`).
        sheetUserId: String? = nil
    ) async -> (documentId: String?, message: String?, revisionOpen: Bool) {
        let chain: [TimesheetVersionInfo]
        let chainUserId = TimesheetSheetTarget.userId(sheetUserId: sheetUserId, personId: subject.id)
        do {
            chain = try await firebaseBackend.loadTimesheetVersionChain(organizationId: organizationId, userId: chainUserId, weekStart: weekStart)
        } catch {
            return (nil, "Couldn't create the revision: \(error.localizedDescription)", false)
        }
        // The `timesheetWriterIsReviewer` input; the subject's line managers are the rulebook's (`lineManagerIds`).
        let reviewerInput: [String: Any] = [
            "writerUserId": Auth.auth().currentUser?.uid ?? writer.id,
            "subjectUserId": subject.id,
            "writerIsAdmin": writer.isRosterAdmin,
            "writerFormerIds": writer.formerUserIds,
            "writerAliasIds": revisionWriterAliasIds(writer),
            "subjectLineManagerIds": RulebookRosterSnapshot.lineManagerIds(subject) ?? [],
            "roster": RulebookRosterSnapshot.roster,
        ]
        guard let check = CanonicalBusinessEngine.canCreateTimesheetRevision(reviewer: reviewerInput, chain: chain, writerIsSubject: writerIsSubject) else {
            return (nil, "Couldn't create the revision: the timesheet rules did not load. Try again.", false)
        }
        guard check.allowed, let latest = CanonicalBusinessEngine.timesheetLatestVersion(chain) else {
            // `revision-open`: a revision is already open (created elsewhere) — the screen opens it.
            return (nil, check.message.isEmpty ? CanonicalBusinessEngine.timesheetRevisionNotExportedMessage : check.message, check.reason == "revision-open")
        }
        do {
            let result = try await firebaseBackend.createTimesheetRevision(
                organizationId: organizationId,
                previousDocumentId: latest.documentId,
                writerIsSubject: writerIsSubject,
                liveLines: liveLines.map(\.rulebookTotalsJSON),
                // RULEBOOK 1.90.0 (owner 24 Nov, point 4): a reviewer's revision starts as a draft held with them.
                draft: !writerIsSubject
            )
            switch result.status {
            case "created": return (result.documentId, nil, false)
            case "exists": return (nil, CanonicalBusinessEngine.timesheetRevisionOpenMessage, true)
            default: return (nil, CanonicalBusinessEngine.timesheetRevisionNotExportedMessage, false)
            }
        } catch {
            return (nil, "Couldn't create the revision: \(error.localizedDescription)", false)
        }
    }

    static func parseTimesheetStatusFields(_ data: [String: Any]) -> CanonicalBusinessEngine.CanonicalTimesheetStatusFields? {
        CanonicalBusinessEngine.parseTimesheetStatusFields(data)
    }

    @discardableResult
    static func applySignOff(
        to draft: inout TimesheetDraft,
        role: String,
        signedAt: Date,
        signedByName: String,
        signedByUserId: String? = nil,
        signatureImageBase64: String? = nil
    ) -> Bool {
        guard let fields = CanonicalBusinessEngine.timesheetSignOffWriteFields(
            role: role,
            signedAtMs: signedAt.timeIntervalSince1970 * 1000,
            signedByName: signedByName,
            signedByUserId: signedByUserId,
            signatureImageBase64: signatureImageBase64
        ) else { return false }
        if role == "operative" {
            guard let ms = fields.operativeSignedAtMs else { return false }
            draft.operativeSignedAt = Date(timeIntervalSince1970: ms / 1000)
            draft.operativeSignedByName = fields.operativeSignedByName
            draft.operativeSignatureImageBase64 = fields.operativeSignatureImageBase64
            return true
        }
        guard let ms = fields.managerSignedAtMs else { return false }
        draft.managerSignedAt = Date(timeIntervalSince1970: ms / 1000)
        draft.managerSignedByName = fields.managerSignedByName
        draft.managerSignedByUserId = fields.managerSignedByUserId
        draft.managerSignatureImageBase64 = fields.managerSignatureImageBase64
        return true
    }

    /// `draft` without the line manager's signature in `signed`, whose save failed (fault 32, owner 24 Dec): the sign-off and
    /// the agreed copy made with it go back to what `before` had. Everything else on it stays, also what was changed since.
    /// A sheet that no longer carries that signature (it was read again) is left alone.
    static func withoutFailedSignOff(_ draft: TimesheetDraft, signed: TimesheetDraft, before: TimesheetDraft) -> TimesheetDraft {
        guard let failed = signed.managerSignedAt, draft.managerSignedAt == failed else { return draft }
        var out = draft
        out.managerSignedAt = before.managerSignedAt
        out.managerSignedByName = before.managerSignedByName
        out.managerSignedByUserId = before.managerSignedByUserId
        out.managerSignatureImageBase64 = before.managerSignatureImageBase64
        out.weeklyReportOverride = before.weeklyReportOverride
        return out
    }

    @discardableResult
    static func applyExport(to draft: inout TimesheetDraft, at: Date) -> Bool {
        guard let fields = CanonicalBusinessEngine.timesheetExportWriteFields(exportedAtMs: at.timeIntervalSince1970 * 1000),
              let ms = fields.exportedAtMs else { return false }
        draft.exportedAt = Date(timeIntervalSince1970: ms / 1000)
        return true
    }

    static func refreshFromCloud(
        userId: String,
        weekStart: Date,
        firebaseBackend: FirebaseBackend,
        organizationId: String,
        findsOlder: Bool = true
    ) async -> TimesheetDraft? {
        // RULEBOOK 1.171.0 §8: a press on its way is on this phone's copy and not on the stored sheet yet: no list reads over it.
        guard !TimesheetSaveOrder.shared.isBusy(for: key(userId: userId, weekStart: weekStart, organizationId: organizationId)) else {
            return load(userId: userId, weekStart: weekStart, organizationId: organizationId)
        }
        return await refreshFromCloudReporting(
            userId: userId,
            weekStart: weekStart,
            firebaseBackend: firebaseBackend,
            organizationId: organizationId,
            findsOlder: findsOlder
        ).draft
    }

    /// RULEBOOK 1.43.0 (review r318): the period's sheet read at its expected document id, else the one an older build stored
    /// under another id (`loadTimesheetVersionChain`). `failed` is true when that
    /// read did not answer — the screen then shows an error instead of opening the period as a new sheet. Only a read
    /// that answered "missing" opens it as new, and a new sheet is saved at that same expected id
    /// (`timesheetStateDocumentRef`), never over another document. `takes` is asked once the read has ended: when it says no,
    /// nothing it answered is kept on this phone and `leftAlone` is true. RULEBOOK 1.171.0 §8: while a save of the sheet waits
    /// here the stored sheet is older than what the person sees, so it is read once Firestore has the save, and again when they
    /// pressed something while it was read.
    static func refreshFromCloudReporting(
        userId: String,
        weekStart: Date,
        firebaseBackend: FirebaseBackend,
        organizationId: String,
        findsOlder: Bool = true,
        takes: () -> Bool = { true }
    ) async -> (draft: TimesheetDraft?, failed: Bool, leftAlone: Bool) {
        let saves = TimesheetSaveOrder.shared
        let sheetKey = key(userId: userId, weekStart: weekStart, organizationId: organizationId)
        var raw: [String: Any]?
        var began: TimesheetSaveOrder.Moment
        repeat {
            await saves.sent(for: sheetKey)
            began = saves.now
            do {
                raw = try await firebaseBackend.loadTimesheetState(
                    organizationId: organizationId,
                    userId: userId,
                    weekStart: weekStart,
                    findsOlder: findsOlder
                )
            } catch {
                NSLog("TIMESHEET_PERIOD_READ_FAILED org=%@ %@", organizationId, error.localizedDescription)
                return (nil, true, !takes())
            }
            guard takes() else { return (nil, false, true) }
        } while !saves.takesRead(for: sheetKey, begunAt: began)
        guard let raw else {
            // The server has no sheet for this organisation, person and period: the local copy is stale
            // (or another company's) and is never shown or saved back.
            clear(userId: userId, weekStart: weekStart, organizationId: organizationId)
            return (nil, false, false)
        }
        // RULEBOOK 1.190.0 §1: a sheet with a day no calendar has is not opened, signed, approved or exported.
        // RULEBOOK 1.171.0 §8: the sheet as read goes with the draft; its saves are compared with it.
        guard let decoded = fromFirestoreMap(raw).map(TimesheetLoadedSheet.attached) else { return (nil, false, false) }
        guard decoded.datesUnread != true else { return (decoded, true, false) }
        let endKey = (raw["weekEndKey"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let startKey = (raw["weekStartKey"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let startKey, let endKey, !startKey.isEmpty, !endKey.isEmpty {
            rememberPeriodBounds(startDayKey: startKey, endDayKey: endKey, userId: userId, weekStart: weekStart, organizationId: organizationId)
        } else if let weekEnd = firestoreDate(raw["weekEnd"]),
                  let derivedStart = CanonicalBusinessEngine.dayKeyInOrganizationZone(weekStart),
                  let derivedEnd = CanonicalBusinessEngine.dayKeyInOrganizationZone(weekEnd) {
            rememberPeriodBounds(startDayKey: derivedStart, endDayKey: derivedEnd, userId: userId, weekStart: weekStart, organizationId: organizationId)
        }
        save(decoded, userId: userId, weekStart: weekStart, organizationId: organizationId)
        rememberLoadedCopy(decoded, userId: userId, weekStart: weekStart, organizationId: organizationId)
        return (decoded, false, false)
    }

    /// Manager counter-sign and export fields. The owner never sends them (firestore.rules
    /// `timesheetManagerFieldsUnchanged`); only the reviewer's save writes them.
    private static let managerSignOffKeys: [String] = [
        "managerSignedAt",
        "managerSignedByName",
        "managerSignedByUserId",
        "managerSignatureImageBase64",
        "approvedAt",
        "approvedByName",
        "exportedAt"
    ]

    /// Saves a timesheet (rulebook §6). Reloads the server copy first, decides owner or reviewer with
    /// `timesheetWriterIsReviewer`, passes an owner save through `timesheetOwnerWriteFields`, writes
    /// only the fields that changed (`updateData`), and for a reviewer also writes the changed entry
    /// decisions from `timesheetEntryReviewWriteFields` (inline values stay for older builds).
    /// `signing` (1.167.0): the person is signing the sheet, with what they were shown; refused when it changed since.
    /// `onSignatureRemoved`: the saved change took a signature off; called with what to say about it
    /// (`TimesheetOwnerChange.signatureRemovedNotice`), nil when the person had been asked first.
    /// The saves of one sheet go one after the other (`TimesheetSaveOrder`, 1.171.0); `turn`: this one's place, taken when the
    /// person pressed.
    /// Returns a message to show when the save failed; nil on success.
    @discardableResult
    static func saveToCloud(
        _ draft: TimesheetDraft,
        userId: String,
        weekStart: Date,
        weekEnd: Date? = nil,
        firebaseBackend: FirebaseBackend,
        organizationId: String,
        writer: AppUser? = nil,
        subject: AppUser? = nil,
        makingChanges: Bool = false,
        signing: TimesheetSigningSeen? = nil,
        turn: TimesheetSaveOrder.Save? = nil,
        onSignatureRemoved: ((String?) -> Void)? = nil
    ) async -> String? {
        let reviewer = TimesheetApprovalPolicy.writerIsReviewer(
            writerId: Auth.auth().currentUser?.uid ?? writer?.id ?? "",
            writer: writer,
            subjectUserId: userId,
            subject: subject
        )
        // A page opened from the copy on this phone: the sheet as this phone last loaded or saved it, as in `saveInOrder`.
        let before = draft.loadedSheet?.sheet ?? loadedCopy(userId: userId, weekStart: weekStart, organizationId: organizationId)
        return await TimesheetSaveOrder.shared.run(
            draft,
            for: key(userId: userId, weekStart: weekStart, organizationId: organizationId),
            joins: true,
            signs: signing != nil || (reviewer && draft.managerSignedAt != nil && draft.managerSignedAt != before?.managerSignedAt),
            makingChanges: makingChanges,
            turn: turn
        ) { order in
            await saveInOrder(
                draft,
                order: order,
                userId: userId,
                weekStart: weekStart,
                weekEnd: weekEnd,
                firebaseBackend: firebaseBackend,
                organizationId: organizationId,
                writer: writer,
                subject: subject,
                makingChanges: makingChanges,
                signing: signing,
                onSignatureRemoved: onSignatureRemoved
            )
        }
    }

    /// `saveToCloud` when it is this save's turn.
    private static func saveInOrder(
        _ draft: TimesheetDraft,
        order: TimesheetSaveOrder.Save,
        userId: String,
        weekStart: Date,
        weekEnd: Date?,
        firebaseBackend: FirebaseBackend,
        organizationId: String,
        writer: AppUser?,
        subject: AppUser?,
        makingChanges: Bool,
        signing: TimesheetSigningSeen?,
        onSignatureRemoved: ((String?) -> Void)?
    ) async -> String? {
        let end = weekEnd ?? storedPeriodEnd(userId: userId, weekStart: weekStart, organizationId: organizationId) ?? weekStart
        let writerId = Auth.auth().currentUser?.uid ?? writer?.id ?? ""
        var server: [String: Any]?
        do {
            server = try await firebaseBackend.loadTimesheetState(
                organizationId: organizationId,
                userId: userId,
                weekStart: weekStart
            )
        } catch {
            return "Couldn't save your timesheet: \(error.localizedDescription)"
        }
        // RULEBOOK 1.190.0 §1 (`timesheetSavePlan`): nothing is written over a sheet with a day no calendar has.
        if let server, CanonicalBusinessEngine.recordDatesOffCalendar("settings", data: server) {
            return CanonicalBusinessEngine.storedDateUnreadMessage
        }
        guard TimesheetSaveOrder.shared.maySend(order) else { return TimesheetSaveOrder.signedOutMessage }
        // The read took so long that a later save of the sheet has begun: this older one is not written over it, and
        // `TimesheetSaveOrder.run` says what became of it. No `await` from here until the write below, so none begins in between.
        guard !order.isTakenOver else { return nil }
        // Review of #243 (M-1): the fresh read is the latest version; save only when it is the version this draft was
        // read from, so the field diff below is against the draft's own version and nothing lands on a newer one.
        if let refusal = TimesheetVersionSaveGuard.refusal(
            draftVersionId: draft.versionDocumentId,
            serverVersionId: server?["__documentId"] as? String
        ) {
            return refusal
        }
        let reviewer = TimesheetApprovalPolicy.writerIsReviewer(
            writerId: writerId,
            writer: writer,
            subjectUserId: userId,
            subject: subject
        )
        // RULEBOOK 1.171.0 §8: the sheet as this page last read or saved it, else the copy kept on this phone.
        let loadedSheet = order.base ?? loadedCopy(userId: userId, weekStart: weekStart, organizationId: organizationId)
        if let stored = server, let loadedSheet {
            server = TimesheetSavedElsewhere.aligned(stored, to: asFirestoreMap(loadedSheet))
        }
        let storedSheet = server.flatMap { decodeFirestoreMap($0) }
        // RULEBOOK 1.45.0 §8 (review #232): evidence is read only for the sheet's person under every id they go by
        // (`personIdSet`). Until the roster has loaded that set is incomplete, so no sheet is saved; and evidence the
        // stored sheet holds that this editor never saw (read before the roster loaded) is kept on the save.
        let prepared = preparedForSave(
            draft,
            server: server,
            loaded: loadedSheet,
            rosterLoaded: RulebookRosterSnapshot.hasLoaded
        )
        // The sheet as the editor left it, before unseen evidence is added back: that is not their change.
        let edited = draft
        guard let draft = prepared.draft else { return prepared.refusal ?? rosterNotLoadedMessage }
        // RULEBOOK 1.151.0 §8 (owner decisions 23 Dec): changing price work or an expense takes the signature off in the
        // same write, judged on the stored sheet; for a self-signed person an earlier line manager's sign-off goes too. A
        // change the stored sheet cannot take (signed off, exported, a revision) is refused and nothing is written.
        var signatures = RulebookTimesheetSignatureAnswer()
        var signatureRemovedNotice: String?
        if !reviewer {
            guard let answer = TimesheetOwnerChange.signatureAnswer(
                draft: edited,
                server: server,
                loaded: loadedSheet,
                signing: signing,
                writerId: writerId,
                organizationId: organizationId,
                userId: userId,
                // Unknown counts as having one, as below.
                subjectHasLineManager: subject.map { TimesheetApprovalPolicy.requiresLineManagerCounterSign(for: $0) } ?? true,
                weekStart: weekStart,
                weekEnd: end
            ) else {
                return "Couldn't save your timesheet: the timesheet rules did not load. Try again."
            }
            if let refusal = answer.refusal { return refusal }
            signatures = answer
            signatureRemovedNotice = TimesheetOwnerChange.signatureRemovedNotice(answer, loaded: loadedSheet)
        }
        var fields = asFirestoreMap(draft)
        var frozenEntriesChanged = false
        /// RULEBOOK 1.55.0 §8: the person changed entries on a revision (refused, `TIMESHEET_REVISION_EXTRAS_MESSAGE`).
        var revisionEntriesRefused = false
        /// RULEBOOK 1.54.0 §8: why a change to the late extras was not saved (`timesheetOwnerCanAddLateExtras`).
        var lateExtrasRefusal: String?
        if !reviewer {
            // RULEBOOK 1.151.0 §8: a signature the change takes off is blank in the write.
            for (key, blank) in signatures.cleared { fields[key] = blank }
            for key in managerSignOffKeys where signatures.cleared[key] == nil { fields.removeValue(forKey: key) }
            // RULEBOOK 1.9.0 §8: "manager signed" is read from the stored copy, never from this device's draft.
            let storedManagerSigned = server.flatMap { statusFields(fromFirestore: $0)?.managerSignedAtMs } != nil
            // Unknown counts as having one: the snapshot is then left to the line manager (web).
            let subjectHasLineManager = subject.map { TimesheetApprovalPolicy.requiresLineManagerCounterSign(for: $0) } ?? true
            let clearsManagerSignOff = managerSignOffKeys.contains { signatures.cleared[$0] != nil }
            guard let keep = CanonicalBusinessEngine.timesheetOwnerWritableKeys(
                Array(fields.keys),
                subjectHasLineManager: subjectHasLineManager,
                managerSigned: storedManagerSigned,
                clearsManagerSignOff: clearsManagerSignOff,
                blankKeys: Set(signatures.cleared.keys)
            ) else {
                return "Couldn't save your timesheet: the timesheet rules did not load. Try again."
            }
            // Signed-off price work / expenses are frozen for the owner; say so instead of dropping silently. Never for a
            // self-signed person, who may change them (above).
            frozenEntriesChanged = subjectHasLineManager && ["expenseEntries", "priceWorkEntries"].contains { key in
                guard !keep.contains(key), let value = fields[key] else { return false }
                return !firestoreValuesEqual(value, server?[key])
            }
            fields = fields.filter { keep.contains($0.key) }
            // The line manager's decisions stay as stored: an entry they declined is not paid by the person's save. One the
            // person changed since they loaded the sheet takes the rulebook's: declined, it stays at 0 until it is reviewed
            // again (1.167.0).
            let entriesBefore: [String: Any] = loadedSheet.map { asFirestoreMap($0) } ?? server ?? [:]
            guard let changedEntryIds = TimesheetOwnerChange.changedEntryIds(from: entriesBefore, to: asFirestoreMap(edited)) else {
                return "Couldn't save your timesheet: the timesheet rules did not load. Try again."
            }
            fields = TimesheetOwnerChange.keepingStoredDecisions(
                in: fields, stored: server, except: changedEntryIds, planned: signatures.entries
            )
            // RULEBOOK 1.55.0 §8 (review of #344): a revision carries the entries exactly as exported — the person never
            // changes price work, expenses or late extras on it (the rules refuse it); they go on the next timesheet.
            if (CanonicalBusinessEngine.parseTimesheetRevisionDocId(server?["__documentId"] as? String)?.revision ?? 0) > 0 {
                for key in ["expenseEntries", "priceWorkEntries", "lateExtras"] {
                    guard let value = fields[key] else { continue }
                    if !firestoreValuesEqual(value, server?[key]) { revisionEntriesRefused = true }
                    fields.removeValue(forKey: key)
                }
            }
            // RULEBOOK 1.30.1 / 1.45.0 §8 `timesheetOwnerEntriesError({ previous, next, organizationId, ownerUserIds })`:
            // the owner's added or edited entries are checked — price work needs a job number, an expense at least one
            // piece of evidence, and evidence must be in the owner's own claim folder. Entries they did not touch (older
            // ones without a job number or with only a receipt name) never block. Compared with the sheet as this editor
            // loaded it, else as stored. A reviewer's save never asks.
            let previous: (priceWork: [Any], expenses: [Any])?
            if let loaded = loadedSheet {
                let map = asFirestoreMap(loaded)
                previous = (map["priceWorkEntries"] as? [Any] ?? [], map["expenseEntries"] as? [Any] ?? [])
            } else if let server {
                previous = (server["priceWorkEntries"] as? [Any] ?? [], server["expenseEntries"] as? [Any] ?? [])
            } else {
                previous = nil
            }
            let next = asFirestoreMap(draft)
            if let message = CanonicalBusinessEngine.timesheetOwnerEntriesError(
                previous: previous,
                next: (next["priceWorkEntries"] as? [Any] ?? [], next["expenseEntries"] as? [Any] ?? []),
                organizationId: organizationId,
                // The uploader is the signed-in owner; the sheet's own id counts as theirs too.
                ownerUserIds: CanonicalBusinessEngine.timesheetEvidenceOwnerIds(
                    sheetDocumentId: "",
                    userId: userId,
                    extra: [writerId].filter { !$0.isEmpty }
                )
            ) {
                return message
            }
            // RULEBOOK 1.54.0 §8: late extras (`lateExtras`) are written by the owner only once the line manager has
            // signed and until the stored `exportedAt` is set (`timesheetOwnerCanAddLateExtras`, read from the STORED
            // sheet — never this device's copy), and follow the ordinary entry rules by kind (`timesheetOwnerEntriesError`:
            // job number, evidence). The signed entries never change (above). No signature is ever cleared.
            let previousLate: [TimesheetLateExtra]? = loadedSheet != nil ? loadedSheet?.lateExtras : storedSheet?.lateExtras
            let baseLate: Any?
            if let loadedSheet { baseLate = asFirestoreMap(loadedSheet)["lateExtras"] } else { baseLate = server?["lateExtras"] }
            if let nextLate = fields["lateExtras"], !firestoreValuesEqual(nextLate, baseLate) {
                let latePermission = CanonicalBusinessEngine.timesheetOwnerCanAddLateExtras(
                    managerSignedAt: server.flatMap { statusFields(fromFirestore: $0)?.managerSignedAtMs }.map { Date(timeIntervalSince1970: $0 / 1000) },
                    approvedAt: firestoreDate(server?["approvedAt"]),
                    exportedAt: nil,
                    exportedAtStored: CanonicalBusinessEngine.timesheetExportedFieldSet(server?["exportedAt"]),
                    selfSigned: subject.map { !TimesheetApprovalPolicy.requiresLineManagerCounterSign(for: $0) } ?? false,
                    // RULEBOOK 1.55.0 §8: read from the stored version (a revision's entries are frozen for the person).
                    revision: CanonicalBusinessEngine.parseTimesheetRevisionDocId(server?["__documentId"] as? String)?.revision
                )
                if !latePermission.allowed {
                    fields.removeValue(forKey: "lateExtras")
                    lateExtrasRefusal = latePermission.message ?? CanonicalBusinessEngine.timesheetExportedExtrasMessage
                } else if let message = CanonicalBusinessEngine.timesheetOwnerEntriesError(
                    previous: TimesheetLateExtrasSupport.entriesByKind(previousLate),
                    next: TimesheetLateExtrasSupport.entriesByKind(draft.lateExtras),
                    organizationId: organizationId,
                    ownerUserIds: CanonicalBusinessEngine.timesheetEvidenceOwnerIds(
                        sheetDocumentId: "",
                        userId: userId,
                        extra: [writerId].filter { !$0.isEmpty }
                    )
                ) {
                    return message
                }
                // Web #347 (16 Nov scan): a stored late extra the reader skips (blank title, no id, no valid kind, a
                // second row of an id) is not on this device's draft, so writing the draft's list alone would drop it.
                // The list written keeps every such row exactly as stored, in its stored slot (one sharing an id with a
                // late extra the person deleted goes with it). Kept rows are never checked as the person's edit (above).
                if fields["lateExtras"] != nil, let server, let storedLate = server["lateExtras"] as? [Any], !storedLate.isEmpty {
                    guard let storedRead = storedSheet?.lateExtras else {
                        return "Couldn't save your timesheet: the timesheet rules did not load. Try again."
                    }
                    // RULEBOOK 1.171.0 §8: what another device changed in them since this one loaded the sheet stays.
                    let shown = TimesheetSavedElsewhere.keepingLateExtras(
                        draft.lateExtras ?? [], loaded: loadedSheet.map { $0.lateExtras ?? [] }, storedRows: storedLate, read: storedRead
                    )
                    fields["lateExtras"] = TimesheetLateExtrasSupport.lateExtrasForWrite(
                        shown: shown,
                        storedRows: storedLate,
                        returnedIds: storedRead.map(\.id),
                        beforeIds: (previousLate ?? []).map(\.id),
                        nextIds: shown.compactMap { $0["id"] as? String }
                    )
                }
            } else {
                // Unchanged: never resent (a sheet whose late extras this device did not change keeps the stored list).
                fields.removeValue(forKey: "lateExtras")
            }
        }
        // RULEBOOK 1.45.0 §8 / §24: the evidence on the entries before this save (as loaded, else as stored), so the
        // files an edit or delete removed can be tidied up after the save.
        let evidenceBefore: [PayeClaimEvidence] = {
            if let loaded = loadedSheet {
                return loaded.expenseEntries.flatMap(\.evidence) + loaded.priceWorkEntries.flatMap(\.evidence)
            }
            guard let stored = storedSheet else { return [] }
            return stored.expenseEntries.flatMap(\.evidence) + stored.priceWorkEntries.flatMap(\.evidence)
        }()
        // RULEBOOK 1.171.0 §8: the stored sheet as read, its decisions kept the same way as in `fields` and `base` below.
        var storedFields = storedSheet.map { asFirestoreMap($0) }
        if !reviewer { storedFields = storedFields.map { TimesheetOwnerChange.keepingStoredDecisions(in: $0, stored: server) } }
        var changed: [String: Any] = [:]
        if let server, let loaded = loadedSheet {
            // RULEBOOK 1.9.0 §1, §8: `timesheetChangedFields(base, next)` — only what this editor changed since it
            // loaded the sheet. A reviewer never resends the owner's signature, expenses or price work, and the owner
            // never resends the manager's fields.
            var base = asFirestoreMap(loaded).filter { fields[$0.key] != nil }
            // Kept the same way in both, so entries the person did not change are never sent again.
            if !reviewer { base = TimesheetOwnerChange.keepingStoredDecisions(in: base, stored: server) }
            // RULEBOOK 1.171.0 §8 `timesheetEntryRowsForSave`: what another device changed in the entries since stays.
            let kept = TimesheetSavedElsewhere.keepingEntries(in: fields, base: base, edited: edited, stored: server, read: storedFields)
            fields = kept.fields
            base = kept.base ?? base
            // RULEBOOK 1.151.0 §8: the signatures taken off are the stored ones, whatever this device had loaded.
            for key in signatures.cleared.keys where fields[key] != nil {
                if let stored = server[key], !(stored is NSNull) { base[key] = stored }
            }
            guard let write = CanonicalBusinessEngine.timesheetChangedFields(base: base, next: fields) else {
                return "Couldn't save your timesheet: the timesheet rules did not load. Try again."
            }
            changed = write.firestoreFields(from: fields)
        } else {
            // Never loaded on this device (or no stored sheet yet): the fields that differ from the server copy.
            if let server {
                // RULEBOOK 1.171.0 §8 `timesheetEmptyFields`: this page read nothing, so what it has empty is not a change.
                // Only a signature this save takes off is written empty.
                let empty = CanonicalBusinessEngine.timesheetEmptyFields(fields) ?? []
                fields = TimesheetSavedElsewhere.keepingEntries(in: fields, base: nil, edited: edited, stored: server, read: storedFields).fields
                for key in empty where signatures.cleared[key] == nil { fields.removeValue(forKey: key) }
            }
            for (key, value) in fields where server == nil || !firestoreValuesEqual(value, server?[key]) {
                changed[key] = value
            }
        }
        if reviewer {
            // RULEBOOK 1.47.0 §8: the signed-bookings record is the person's own; a reviewer never writes it.
            for key in signedBookingsKeys { changed.removeValue(forKey: key) }
            // RULEBOOK 1.54.0 §8 / §16: late extras are the person's own list; a reviewer never writes it.
            changed.removeValue(forKey: "lateExtras")
        } else if draft.operativeSignedBookingsAtPending == true,
                  changed["operativeSignedBookings"] != nil || changed["operativeSignedAt"] != nil {
            // RULEBOOK 1.47.0 §8: the record's server time, written once with the signature (never the device clock).
            changed["operativeSignedBookingsAt"] = FieldValue.serverTimestamp()
        }
        if reviewer {
            let storedIds = storedEntryIds(server)
            func entryId(_ id: UUID, _ stored: String?) -> String {
                stored ?? storedIds[id.uuidString.lowercased()] ?? WorkDocumentKeys.storedId(for: id)
            }
            // RULEBOOK 1.45.0 §8 (review #322): each entry's stored-row fingerprint, so the review stores it.
            func row(_ id: String, _ amount: Double, _ decision: TimesheetManagerDecision, _ revised: Double?, _ fingerprint: String?) -> [String: Any] {
                var out: [String: Any] = [
                    "id": id,
                    "amount": amount,
                    "managerDecision": decision.rawValue,
                    "managerRevisedAmount": revised.map { $0 as Any } ?? NSNull(),
                ]
                if let fingerprint, !fingerprint.isEmpty { out["reviewFingerprint"] = fingerprint }
                return out
            }
            let signedRows: [[String: Any]] = draft.expenseEntries.map {
                row(entryId($0.id, $0.storedId), $0.amount, $0.managerDecision, $0.managerRevisedAmount, $0.reviewFingerprint)
            } + draft.priceWorkEntries.map {
                row(entryId($0.id, $0.storedId), $0.amount, $0.managerDecision, $0.managerRevisedAmount, $0.reviewFingerprint)
            }
            // RULEBOOK 1.54.0 §8 (third and fourth reviews of #337): the late extras' decisions go in the SAME write as
            // the sheet (`lateExtra: true`, with the entry's fingerprint; never an ignored one), never after an export
            // (`exported`), and never under a signed entry's key (the writer reads the stored sheet's entries itself).
            let storedExported = CanonicalBusinessEngine.timesheetExportedFieldSet(server?["exportedAt"])
            // RULEBOOK 1.171.0 §8: one another reviewer decided since, and this one did not, keeps the review it has.
            var decided = Set<String>()
            if let loadedSheet, let storedSheet {
                decided = TimesheetSavedElsewhere.decided(edited, loaded: loadedSheet, stored: storedSheet)
            }
            if let reviewFields = CanonicalBusinessEngine.timesheetEntryReviewWriteFields(
                storedSheet: server,
                entryRows: (signedRows + TimesheetLateExtrasSupport.reviewEntryRows(draft)).filter {
                    !decided.contains(TimesheetSavedElsewhere.reviewKey($0["id"] as? String ?? "", lateExtra: $0["lateExtra"] as? Bool ?? false))
                },
                reviewedByUserId: writerId,
                reviewedAtMs: Date().timeIntervalSince1970 * 1000,
                exported: storedExported,
                sheetDocId: server?["__documentId"] as? String
            ) {
                for (key, value) in reviewFields { changed[key] = value }
                // RULEBOOK 1.90.0 §8 (Cancel changes): a price work / expense decision changed while making changes records
                // the stored review it replaced, once per session (`timesheetReviewerReviewRecord`), in the same write.
                // Null outside a session and for a late extra's decision.
                if let server {
                    var storedSheet = FirebaseBackend.firestoreJSON(server) as? [String: Any] ?? [:]
                    if storedSheet["revision"] == nil,
                       let revision = CanonicalBusinessEngine.parseTimesheetRevisionDocId(server["__documentId"] as? String)?.revision {
                        storedSheet["revision"] = revision
                    }
                    let storedReviews = storedSheet["extraEntryReviews"] as? [String: Any] ?? [:]
                    let prefix = "extraEntryReviews."
                    for (key, value) in reviewFields where key.hasPrefix(prefix) {
                        let entryId = String(key.dropFirst(prefix.count))
                        guard let record = CanonicalBusinessEngine.timesheetReviewerReviewRecord(
                            sheet: storedSheet,
                            entryId: entryId,
                            before: storedReviews[entryId] as? [String: Any],
                            editedBy: writerId,
                            makingChanges: makingChanges,
                            after: FirebaseBackend.firestoreJSON(value) as? [String: Any],
                            sheetDocId: server["__documentId"] as? String
                        ) else { continue }
                        var recordValue = TimesheetReviewerFirestoreValue.map(record.value)
                        recordValue["editedAt"] = FieldValue.serverTimestamp()
                        changed["\(CanonicalBusinessEngine.timesheetReviewerBookingEditsField).\(record.key)"] = recordValue
                    }
                }
            }
            // RULEBOOK 1.54.0 (final check of #337): a stored `exportedAt` is never written back changed or removed.
            if storedExported { changed.removeValue(forKey: "exportedAt") }
            // RULEBOOK 1.54.0 §8 / §16 (third review of #337): an exported sheet with late extras is frozen — its review
            // map and snapshot are never changed (the security rules refuse those writes).
            if storedExported, let storedLate = server?["lateExtras"] as? [Any], !storedLate.isEmpty {
                for key in Array(changed.keys) where key == "weeklyReportOverride" || key == "extraEntryReviews" || key.hasPrefix("extraEntryReviews.") {
                    changed.removeValue(forKey: key)
                }
            }
        }
        // RULEBOOK 1.171.0 §8: a signature is checked in its own write; any other save that would pay from a signed copy or a
        // sheet another device changed is not sent. It is on its way once Firestore has it (`TimesheetSaveOrder`).
        let signs = TimesheetOwnerChange.putsNewSignature(changed: changed, signing: signing, writerIsReviewer: reviewer)
        if reviewer, !signs, let server, let refusal = TimesheetOwnerChange.reviewRefusal(
            draft: edited,
            server: server,
            loaded: loadedSheet,
            writerId: writerId,
            organizationId: organizationId,
            userId: userId,
            subjectHasLineManager: subject.map { TimesheetApprovalPolicy.requiresLineManagerCounterSign(for: $0) } ?? true,
            weekStart: weekStart,
            weekEnd: end
        ) {
            return refusal
        }
        // What this device wrote is now its loaded copy (the base of the next save). RULEBOOK 1.47.0 §8 (web third review
        // #325): the record's server time was written once with this save, so the flag is cleared — a later save never
        // re-stamps it. The sheet as this editor has it (`edited`): evidence only the save added back is still unseen here, so
        // the next save neither takes it off nor reads it as the person's change.
        var written = TimesheetOwnerChange.clearing(Set(signatures.cleared.keys), in: edited)
        if changed["operativeSignedBookingsAt"] != nil { written.operativeSignedBookingsAtPending = nil }
        order.isSending(written, signs: signs)
        do {
            try await firebaseBackend.saveTimesheetState(
                organizationId: organizationId,
                userId: userId,
                weekStart: weekStart,
                weekEnd: end,
                payload: changed,
                storedDocument: server,
                documentExists: server != nil,
                // Owner decisions 24 Dec (RULEBOOK 1.151.0, 1.167.0 §8): a line manager's signature is not saved when the
                // person changed or signed the timesheet again meanwhile, nor the person's own when what it signs for is
                // not what they were shown.
                newSignature: TimesheetOwnerChange.newSignature(
                    changed: changed,
                    draft: edited,
                    signing: signing,
                    writerId: writerId,
                    writerIsReviewer: reviewer,
                    organizationId: organizationId,
                    userId: userId,
                    // Unknown counts as having one, as above.
                    subjectHasLineManager: subject.map { TimesheetApprovalPolicy.requiresLineManagerCounterSign(for: $0) } ?? true,
                    weekStart: weekStart,
                    weekEnd: end
                )
            )
        } catch let refused as TimesheetSignatureRefused {
            return refused.message
        } catch {
            return "Couldn't save your timesheet: \(error.localizedDescription)"
        }
        // Signed out meanwhile: the copies on this phone were cleared and stay cleared.
        let stillTheirs = TimesheetSaveOrder.shared.maySend(order)
        if order.isSaved(as: written), stillTheirs {
            rememberLoadedCopy(written, userId: userId, weekStart: weekStart, organizationId: organizationId)
        }
        if signatures.signatureRemoved { onSignatureRemoved?(signatureRemovedNotice) }
        if stillTheirs, changed["operativeSignedBookingsAt"] != nil {
            var local = load(userId: userId, weekStart: weekStart, organizationId: organizationId)
            if local.operativeSignedBookingsAtPending == true,
               local.operativeSignedBookingsSignedAt == draft.operativeSignedBookingsSignedAt {
                local.operativeSignedBookingsAtPending = nil
                save(local, userId: userId, weekStart: weekStart, organizationId: organizationId)
            }
        }
        if !reviewer && !frozenEntriesChanged && !revisionEntriesRefused {
            // RULEBOOK 1.45.0 §8 `timesheetEntryEvidenceToDelete`: removed files go only inside the §24 undo window.
            let evidenceAfter = draft.expenseEntries.flatMap(\.evidence) + draft.priceWorkEntries.flatMap(\.evidence)
            await firebaseBackend.discardRemovedTimesheetEvidence(before: evidenceBefore, after: evidenceAfter)
        }
        if frozenEntriesChanged {
            return "Price work and expenses can't be changed after your line manager has signed. Ask them to amend it."
        }
        if let lateExtrasRefusal { return lateExtrasRefusal }
        if revisionEntriesRefused { return CanonicalBusinessEngine.timesheetRevisionExtrasMessage }
        return nil
    }

    /// Shown when a timesheet would be saved before the people list (and so every id of the sheet's person) has loaded.
    static let rosterNotLoadedMessage = "Couldn't save your timesheet: people are still loading. Try again in a moment."

    /// What `saveToCloud` writes, or why it refuses (RULEBOOK 1.45.0 §8, review #232): nothing is saved before the
    /// roster has loaded, and evidence the stored sheet holds that this editor never saw is kept (see
    /// `keepingEvidenceUnseenByEditor`). `server` is the stored sheet as read; `loaded` the copy this editor loaded.
    static func preparedForSave(
        _ draft: TimesheetDraft,
        server: [String: Any]?,
        loaded: TimesheetDraft?,
        rosterLoaded: Bool
    ) -> (draft: TimesheetDraft?, refusal: String?) {
        guard rosterLoaded else { return (nil, rosterNotLoadedMessage) }
        guard let server else { return (draft, nil) }
        return (keepingEvidenceUnseenByEditor(draft, storedEvidence: rawEntryEvidence(server), loaded: loaded), nil)
    }

    /// Every entry's stored `evidence` as the sheet holds it, by entry id (lower case) — read from the raw stored rows,
    /// NOT through `parseTimesheetEntries`' owner filter, so a file under an id the roster does not (yet) list is still
    /// seen. Used only to keep files on save, never to show or open them.
    static func rawEntryEvidence(_ sheet: [String: Any]) -> [String: [PayeClaimEvidence]] {
        var out: [String: [PayeClaimEvidence]] = [:]
        for key in ["expenseEntries", "priceWorkEntries"] {
            for row in (sheet[key] as? [[String: Any]]) ?? [] {
                guard let id = (row["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty,
                      let list = row["evidence"] as? [[String: Any]] else { continue }
                let evidence = list.compactMap { item -> PayeClaimEvidence? in
                    guard let path = (item["path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty else {
                        return nil
                    }
                    let name = (item["name"] as? String) ?? ""
                    let contentType = (item["contentType"] as? String) ?? ""
                    let auditId = (item["auditId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                    return PayeClaimEvidence(
                        path: path,
                        name: name.isEmpty ? (path.split(separator: "/").last.map(String.init) ?? "Evidence") : name,
                        kind: (item["kind"] as? String) ?? "file",
                        contentType: contentType.isEmpty ? nil : contentType,
                        auditId: auditId
                    )
                }
                if !evidence.isEmpty { out[id.lowercased(), default: []] += evidence }
            }
        }
        return out
    }

    /// RULEBOOK 1.45.0 §8 (review #232): the draft with any evidence the stored sheet holds on an entry that this
    /// editor never saw — not in the copy it loaded (`loaded`) and not in the draft — added back, so a sheet decoded
    /// before every id of its person was known never loses files on save. Evidence the editor removed (in `loaded`,
    /// not in the draft) stays removed. Entries are matched by stored id without case. No rule is decided here.
    static func keepingEvidenceUnseenByEditor(
        _ draft: TimesheetDraft,
        storedEvidence: [String: [PayeClaimEvidence]],
        loaded: TimesheetDraft?
    ) -> TimesheetDraft {
        func key(_ storedId: String?, _ id: UUID) -> String {
            (storedId ?? WorkDocumentKeys.storedId(for: id)).lowercased()
        }
        var seenByEditor: [String: [PayeClaimEvidence]] = [:]
        for entry in loaded?.expenseEntries ?? [] { seenByEditor[key(entry.storedId, entry.id), default: []] += entry.evidence }
        for entry in loaded?.priceWorkEntries ?? [] { seenByEditor[key(entry.storedId, entry.id), default: []] += entry.evidence }
        func merged(_ current: [PayeClaimEvidence], key entryKey: String) -> [PayeClaimEvidence] {
            guard let stored = storedEvidence[entryKey], !stored.isEmpty else { return current }
            var known = Set(current.map(\.path)).union((seenByEditor[entryKey] ?? []).map(\.path))
            var out = current
            for item in stored where !known.contains(item.path) {
                known.insert(item.path)
                out.append(item)
            }
            return out
        }
        var out = draft
        for index in out.expenseEntries.indices {
            let entryKey = key(out.expenseEntries[index].storedId, out.expenseEntries[index].id)
            out.expenseEntries[index].evidence = merged(out.expenseEntries[index].evidence, key: entryKey)
        }
        for index in out.priceWorkEntries.indices {
            let entryKey = key(out.priceWorkEntries[index].storedId, out.priceWorkEntries[index].id)
            out.priceWorkEntries[index].evidence = merged(out.priceWorkEntries[index].evidence, key: entryKey)
        }
        return out
    }

    /// Stored entry ids by lowercased id, so a decision is written under the id the sheet stores.
    private static func storedEntryIds(_ server: [String: Any]?) -> [String: String] {
        var ids: [String: String] = [:]
        for key in ["expenseEntries", "priceWorkEntries"] {
            for row in (server?[key] as? [[String: Any]]) ?? [] {
                if let id = row["id"] as? String, !id.isEmpty { ids[id.lowercased()] = id }
            }
        }
        return ids
    }

    /// Whether a value about to be written equals the stored one (missing, null and nil are the same;
    /// instants within a millisecond are the same). A comparison for a partial update, not a rule.
    static func firestoreValuesEqual(_ lhs: Any?, _ rhs: Any?) -> Bool {
        let a = unwrapFirestoreValue(lhs)
        let b = unwrapFirestoreValue(rhs)
        if a == nil && b == nil { return true }
        guard let a, let b else { return false }
        if let x = a as? Timestamp, let y = b as? Timestamp {
            return abs(x.dateValue().timeIntervalSince(y.dateValue())) < 0.001
        }
        if let x = a as? [String: Any], let y = b as? [String: Any] {
            for key in Set(x.keys).union(y.keys) where !firestoreValuesEqual(x[key], y[key]) {
                return false
            }
            return true
        }
        if let x = a as? [Any], let y = b as? [Any] {
            guard x.count == y.count else { return false }
            for index in x.indices where !firestoreValuesEqual(x[index], y[index]) {
                return false
            }
            return true
        }
        if let x = a as? String, let y = b as? String { return x == y }
        if let x = a as? NSNumber, let y = b as? NSNumber { return x == y }
        return false
    }

    private static func unwrapFirestoreValue(_ value: Any?) -> Any? {
        guard let value else { return nil }
        if value is NSNull { return nil }
        let mirror = Mirror(reflecting: value)
        if mirror.displayStyle == .optional {
            guard let child = mirror.children.first else { return nil }
            return unwrapFirestoreValue(child.value)
        }
        return value
    }

    /// RULEBOOK 1.45.0 §8 `timesheetEntryEvidenceWriteFields(evidence)`: the stored evidence list, nil when the entry has
    /// none (then no `evidence` key is written). Without a script answer the entry's own evidence is written as read, so a
    /// save never drops a file.
    static func evidenceWriteFields(_ evidence: [PayeClaimEvidence]) -> [[String: Any]]? {
        guard !evidence.isEmpty else { return nil }
        if let fields = CanonicalBusinessEngine.timesheetEntryEvidenceWriteFields(evidence), fields.count == evidence.count {
            return fields
        }
        return evidence.map { item -> [String: Any] in
            var row: [String: Any] = ["path": item.path, "name": item.name, "kind": item.kind]
            if let contentType = item.contentType, !contentType.isEmpty { row["contentType"] = contentType }
            if let auditId = item.auditId, !auditId.isEmpty { row["auditId"] = auditId }
            return row
        }
    }

    /// RULEBOOK 1.45.0 §8 (review #322) `timesheetEntryFingerprintMap`: each entry's stored-row fingerprint (as
    /// `parseTimesheetEntries` computed it when the sheet was read), keyed for `entryFingerprints` on `timesheetTotals`
    /// / `timesheetInvoiceRows`. The rulebook never reads a fingerprint off a row, and none is ever written to Firestore.
    static func entryFingerprints(_ draft: TimesheetDraft) -> [String: Any] {
        let rows: [[String: Any]] =
            draft.expenseEntries.compactMap { entry in
                entry.reviewFingerprint.map { ["id": entry.storedId ?? WorkDocumentKeys.storedId(for: entry.id), "reviewFingerprint": $0] }
            } + draft.priceWorkEntries.compactMap { entry in
                entry.reviewFingerprint.map { ["id": entry.storedId ?? WorkDocumentKeys.storedId(for: entry.id), "reviewFingerprint": $0] }
            }
        // RULEBOOK 1.54.0 (third review of #337): late extras under their own `late:` keys, never one map of both kinds.
        let late = TimesheetLateExtrasSupport.fingerprints(draft)
        guard !rows.isEmpty else { return late }
        return CanonicalBusinessEngine.timesheetEntryFingerprintMap(rows).merging(late) { first, _ in first }
    }

    static func asFirestoreMap(_ draft: TimesheetDraft) -> [String: Any] {
        var map = baseFirestoreMap(draft)
        // RULEBOOK 1.47.0 §8 (owner fields): what the person signed and the signature it belongs to. Written only when
        // the draft has them (a sheet signed before 1.47.0 keeps its stored shape), and cleared with the signature.
        // `operativeSignedBookingsAt` is server time: read back here; a fresh signature sends
        // `FieldValue.serverTimestamp()` once (`saveToCloud`).
        if let rows = draft.operativeSignedBookings {
            map["operativeSignedBookings"] = rows.map(\.storedMap)
        } else if draft.operativeSignedAt == nil {
            map["operativeSignedBookings"] = NSNull()
        }
        if let signedAt = draft.operativeSignedBookingsSignedAt {
            map["operativeSignedBookingsSignedAt"] = Timestamp(date: signedAt)
        } else if draft.operativeSignedAt == nil {
            map["operativeSignedBookingsSignedAt"] = NSNull()
        }
        if let writtenAt = draft.operativeSignedBookingsAt {
            map["operativeSignedBookingsAt"] = Timestamp(date: writtenAt)
        } else if draft.operativeSignedAt == nil {
            map["operativeSignedBookingsAt"] = NSNull()
        }
        // RULEBOOK 1.54.0 §8: late extras, written only when the draft has the list (a sheet without them keeps its
        // stored shape), each with its own fields and kind — never a decision.
        if let late = draft.lateExtras {
            map["lateExtras"] = late.map(TimesheetLateExtrasSupport.storedRow)
        }
        return map
    }

    /// RULEBOOK 1.47.0 §8: the three owner fields that record what the person signed (never written for someone else).
    static let signedBookingsKeys = ["operativeSignedBookings", "operativeSignedBookingsSignedAt", "operativeSignedBookingsAt"]

    /// A time as whole milliseconds, as the website stores it. `Timestamp(date:)` cuts instead of rounding (….007 is stored
    /// just under it and reads back as .006), so saving an entry again moved its date, its `reviewFingerprint` no longer
    /// matched the review, and the line manager's decision showed as waiting again.
    nonisolated static func entryTimestamp(_ date: Date) -> Timestamp {
        let ms = Int64((date.timeIntervalSince1970 * 1000).rounded())
        let seconds = Int64((Double(ms) / 1000).rounded(.down))
        return Timestamp(seconds: seconds, nanoseconds: Int32((ms - seconds * 1000) * 1_000_000))
    }

    private static func baseFirestoreMap(_ draft: TimesheetDraft) -> [String: Any] {
        [
            "managerNote": draft.managerNote,
            "operativeSignedAt": draft.operativeSignedAt.map(Timestamp.init(date:)) as Any,
            "operativeSignedByName": draft.operativeSignedByName ?? "",
            "operativeSignatureImageBase64": draft.operativeSignatureImageBase64 ?? "",
            "managerSignedAt": draft.managerSignedAt.map(Timestamp.init(date:)) as Any,
            "managerSignedByName": draft.managerSignedByName ?? "",
            "managerSignedByUserId": draft.managerSignedByUserId ?? "",
            "managerSignatureImageBase64": draft.managerSignatureImageBase64 ?? "",
            "approvedAt": draft.managerSignedAt.map(Timestamp.init(date:)) as Any,
            "approvedByName": draft.managerSignedByName ?? "",
            "exportedAt": draft.exportedAt.map(Timestamp.init(date:)) as Any,
            "weeklyReportOverride": draft.weeklyReportOverride.map(weeklyReportOverrideMap) as Any,
            "expenseEntries": draft.expenseEntries.map { e -> [String: Any] in
                var row: [String: Any] = [
                    // RULEBOOK 1.7.0 §8: the id as stored (or `timesheetEntryId`), so a review keyed on it still matches.
                    "id": e.storedId ?? WorkDocumentKeys.storedId(for: e.id),
                    "title": e.title,
                    "details": e.details,
                    "jobNumber": e.jobNumber,
                    "date": entryTimestamp(e.date),
                    "amount": e.amount,
                    "receiptName": e.receiptName ?? "",
                    "managerDecision": e.managerDecision.rawValue,
                    "managerRevisedAmount": e.managerRevisedAmount as Any
                ]
                // RULEBOOK 1.45.0 §8: evidence is written only when the entry has some (web the same), so an older
                // entry keeps its stored shape and no save ever drops a file.
                if let evidence = evidenceWriteFields(e.evidence) { row["evidence"] = evidence }
                return row
            },
            "priceWorkEntries": draft.priceWorkEntries.map { p -> [String: Any] in
                var row: [String: Any] = [
                    "id": p.storedId ?? WorkDocumentKeys.storedId(for: p.id),
                    "title": p.title,
                    "details": p.details,
                    "jobNumber": p.jobNumber,
                    "agreedManagerName": p.agreedManagerName,
                    "startDate": entryTimestamp(p.startDate),
                    "endDate": p.endDate.map(entryTimestamp) as Any,
                    "amount": p.amount,
                    "managerDecision": p.managerDecision.rawValue,
                    "managerRevisedAmount": p.managerRevisedAmount as Any
                ]
                if let evidence = evidenceWriteFields(p.evidence) { row["evidence"] = evidence }
                return row
            },
            // RULEBOOK 1.46.0 §8: an Edit hours review keeps its hours, parts and booking fingerprint
            // (`PayrollLineEditReviewFields`, web `payrollLineEditFieldsOf`), so a save never drops them.
            "payrollLineReviews": draft.payrollLineReviews.mapValues { $0.storedFields }
        ]
    }

    /// RULEBOOK 1.45.0 §8: an entry's `evidence` as `parseTimesheetEntries` returned it (the sheet owner's own claim
    /// files only, `parsePayeClaimEvidence`); empty for an entry stored before 1.45.0.
    static func entryEvidence(_ row: CanonicalDocumentRow) -> [PayeClaimEvidence] {
        RulebookJSON.decode([PayeClaimEvidence].self, from: row.raw["evidence"]) ?? []
    }

    private static func fromFirestoreMap(_ map: [String: Any]) -> TimesheetDraft? {
        var output = TimesheetDraft()
        output.managerNote = map["managerNote"] as? String ?? ""
        output.operativeSignedAt = firestoreDate(map["operativeSignedAt"])
        let operativeSignedBy = (map["operativeSignedByName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        output.operativeSignedByName = operativeSignedBy.isEmpty ? nil : operativeSignedBy
        let operativeSignature = (map["operativeSignatureImageBase64"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        output.operativeSignatureImageBase64 = operativeSignature.isEmpty ? nil : operativeSignature
        output.managerSignedAt = firestoreDate(map["managerSignedAt"])
        let signedBy = (map["managerSignedByName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        output.managerSignedByName = signedBy.isEmpty ? nil : signedBy
        let signedByUserId = (map["managerSignedByUserId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        output.managerSignedByUserId = signedByUserId.isEmpty ? nil : signedByUserId
        let managerSignature = (map["managerSignatureImageBase64"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        output.managerSignatureImageBase64 = managerSignature.isEmpty ? nil : managerSignature
        output.exportedAt = firestoreDate(map["exportedAt"])
        output.invoiceGeneratedAt = firestoreDate(map["invoiceGeneratedAt"])
        output.approvedAt = firestoreDate(map["approvedAt"])
        // RULEBOOK 1.47.0 §8: the person's signed-bookings record (missing on sheets signed before 1.47.0).
        if let rows = map["operativeSignedBookings"] as? [Any] {
            output.operativeSignedBookings = rows.compactMap { TimesheetSignedBookingRow(stored: $0) }
        }
        output.operativeSignedBookingsSignedAt = firestoreDate(map["operativeSignedBookingsSignedAt"])
        output.operativeSignedBookingsAt = firestoreDate(map["operativeSignedBookingsAt"])
        if output.managerSignedAt == nil {
            output.managerSignedAt = firestoreDate(map["approvedAt"])
        }
        if output.managerSignedByName == nil {
            let approvedBy = (map["approvedByName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            output.managerSignedByName = approvedBy.isEmpty ? nil : approvedBy
        }
        if let fields = statusFields(fromFirestore: map) {
            output.operativeSignedAt = fields.operativeSignedAtMs.map { Date(timeIntervalSince1970: $0 / 1000) }
            output.operativeSignedByName = fields.operativeSignedByName.isEmpty ? nil : fields.operativeSignedByName
            output.operativeSignatureImageBase64 = fields.operativeSignatureImageBase64.isEmpty ? nil : fields.operativeSignatureImageBase64
            output.managerSignedAt = fields.managerSignedAtMs.map { Date(timeIntervalSince1970: $0 / 1000) }
            output.managerSignedByName = fields.managerSignedByName.isEmpty ? nil : fields.managerSignedByName
            output.managerSignedByUserId = fields.managerSignedByUserId.isEmpty ? output.managerSignedByUserId : fields.managerSignedByUserId
            output.managerSignatureImageBase64 = fields.managerSignatureImageBase64.isEmpty ? nil : fields.managerSignatureImageBase64
            output.exportedAt = fields.exportedAtMs.map { Date(timeIntervalSince1970: $0 / 1000) }
        }

        // RULEBOOK 1.7.0 §8: entries are read only through `parseTimesheetEntries`. Every entry with a title is kept
        // under its stored id (any case, UUID or not); one stored without an id gets the deterministic
        // `timesheetEntryId`, so `extraEntryReviews[entryId]` matches on every platform and every read. The decision
        // in effect is `timesheetEntryDecision` for that id. Without the script the sheet is not decoded at all
        // (a save from a half-read sheet would drop entries).
        // RULEBOOK 1.45.0 §8 (review #322 F2): every id the sheet's person goes by, so evidence on a sheet filed under
        // an older id is kept.
        let sheetDocumentId = timesheetSheetDocumentId(map)
        let subjectId = (map["userId"] as? String) ?? CanonicalBusinessEngine.timesheetDocumentSubjectId(sheetDocumentId) ?? ""
        guard let entries = CanonicalBusinessEngine.parseTimesheetEntries(
            sheetDocumentId: sheetDocumentId,
            sheet: map,
            ownerUserIds: RulebookRosterSnapshot.personIds(forUserId: subjectId)
        ) else { return nil }
        output.expenseEntries = entries.rows("expenseEntries").map { row in
            TimesheetExpenseEntry(
                id: WorkDocumentKeys.inAppId(for: row.id),
                title: row.text("title"),
                details: row.raw["details"] as? String ?? "",
                jobNumber: row.text("jobNumber"),
                date: row.date("dateMs") ?? Date(),
                amount: row.number("amount") ?? 0,
                receiptName: row.optionalText("receiptName"),
                managerDecision: TimesheetManagerDecision(rawValue: row.text("managerDecision")) ?? .approved,
                managerRevisedAmount: row.number("managerRevisedAmount"),
                storedId: row.id,
                evidence: Self.entryEvidence(row),
                reviewFingerprint: row.optionalText("reviewFingerprint")
            )
        }

        output.priceWorkEntries = entries.rows("priceWorkEntries").map { row in
            TimesheetPriceWorkEntry(
                id: WorkDocumentKeys.inAppId(for: row.id),
                title: row.text("title"),
                details: row.raw["details"] as? String ?? "",
                jobNumber: row.text("jobNumber"),
                agreedManagerName: row.optionalText("agreedManagerName") ?? "Manager",
                startDate: row.date("startMs") ?? Date(),
                endDate: row.date("endMs"),
                amount: row.number("amount") ?? 0,
                managerDecision: TimesheetManagerDecision(rawValue: row.text("managerDecision")) ?? .approved,
                managerRevisedAmount: row.number("managerRevisedAmount"),
                storedId: row.id,
                evidence: Self.entryEvidence(row),
                reviewFingerprint: row.optionalText("reviewFingerprint")
            )
        }

        // RULEBOOK 1.54.0 §8: late extras (added after the line manager signed) through `parseTimesheetLateExtras` —
        // the late decision from the review map, never an inline one. A sheet with a `lateExtras` array the script could
        // not read is not decoded at all (a save from a half-read sheet would drop them).
        if map["lateExtras"] is [Any] {
            guard let late = TimesheetLateExtrasSupport.read(
                sheetDocumentId: sheetDocumentId,
                sheet: map,
                ownerUserIds: RulebookRosterSnapshot.personIds(forUserId: subjectId)
            ) else { return nil }
            output.lateExtras = late
        }
        output.extraEntryReviewsJSON = TimesheetLateExtrasSupport.reviewsJSONText(fromStoredSheet: map)
        // RULEBOOK 1.74.0 §8: the reviewer's booking edits (read only; never part of `asFirestoreMap`, so no save writes it).
        output.reviewerBookingEditsJSON = TimesheetReviewerBookingEdits.jsonText(fromStoredSheet: map)
        // RULEBOOK 1.99.0 §8: the server's pay-change marker (read only; never part of `asFirestoreMap`).
        output.payChangeMarkerJSON = TimesheetPayChangeMarkerSupport.jsonText(fromStoredSheet: map)
        // RULEBOOK 1.54.0 (review of #337): the stored `exportedAt` as the security rules test it.
        output.exportedAtStored = CanonicalBusinessEngine.timesheetExportedFieldSet(map["exportedAt"])
        // RULEBOOK 1.55.0 §8: the version this copy was read from (its document id and REV number), and — on a
        // revision — the previous version's exported total the read attached (`timesheetExportedTotal`).
        if let readId = (map["__documentId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !readId.isEmpty {
            output.versionDocumentId = readId
            output.revision = CanonicalBusinessEngine.parseTimesheetRevisionDocId(readId)?.revision ?? 0
        }
        // RULEBOOK 1.90.0 §8: a reviewer's draft revision (read only).
        output.revisionDraft = (map[CanonicalBusinessEngine.timesheetRevisionDraftField] as? Bool) == true ? true : nil
        output.previousVersionExportedTotal = (map["__previousExportedTotal"] as? NSNumber)?.doubleValue
        output.previousVersionKnown = map["__previousVersionKnown"] as? Bool
        output.datesUnread = CanonicalBusinessEngine.recordDatesOffCalendar("settings", data: map) ? true : nil
        output.originalStoredUserId = (map["__originalUserId"] as? String) ?? (output.revision == 0 ? map["userId"] as? String : nil)

        if let reviewMap = map["payrollLineReviews"] as? [String: [String: Any]] {
            var reviews: [String: TimesheetPayrollLineReview] = [:]
            for (lineId, payload) in reviewMap {
                // RULEBOOK 1.46.0: every stored review field, numbers read as NSNumber.
                reviews[lineId] = TimesheetPayrollLineReview(stored: payload)
            }
            output.payrollLineReviews = reviews
        }

        if let overrideMap = map["weeklyReportOverride"] as? [String: Any] {
            output.weeklyReportOverride = weeklyReportOverride(from: overrideMap)
        }

        return output
    }

    /// The sheet document id entry ids derive from: the id a read attached (`__documentId`), else
    /// `timesheetDocumentId(userId, weekStartKey)` from the stored period fields.
    static func timesheetSheetDocumentId(_ map: [String: Any]) -> String {
        if let id = (map["__documentId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty {
            return id
        }
        let userId = (map["userId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let storedKey = (map["weekStartKey"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let startKey = storedKey.isEmpty
            ? (firestoreDate(map["weekStart"]).flatMap { CanonicalBusinessEngine.dayKeyInOrganizationZone($0) } ?? "")
            : storedKey
        guard !userId.isEmpty, !startKey.isEmpty else { return "" }
        return CanonicalBusinessEngine.timesheetDocumentId(userId: userId, startDayKey: startKey) ?? ""
    }

    static func decodeFirestoreMap(_ map: [String: Any]) -> TimesheetDraft? {
        fromFirestoreMap(map)
    }

    /// The sheet stored at `documentId` as Export's transaction read it. What the pay run's other versions say
    /// (`FirebaseBackend.versionRow`) is taken from the copy the export was prepared with. Nil when it can't be read.
    static func sheet(stored: [String: Any], documentId: String, prepared: TimesheetDraft) -> TimesheetDraft? {
        var map = stored
        map["__documentId"] = documentId
        guard var sheet = fromFirestoreMap(map), sheet.datesUnread != true else { return nil }
        sheet.previousVersionExportedTotal = prepared.previousVersionExportedTotal
        sheet.previousVersionKnown = prepared.previousVersionKnown
        sheet.originalStoredUserId = prepared.originalStoredUserId ?? sheet.originalStoredUserId
        return sheet
    }

    nonisolated private static func weeklyReportOverrideMap(_ override: TimesheetWeeklyReportOverride) -> [String: Any] {
        [
            "approvedAt": Timestamp(date: override.approvedAt),
            "approvedByUserId": override.approvedByUserId,
            "approvedByName": override.approvedByName,
            "selfSigned": override.selfSigned,
            "lines": override.lines.map { line -> [String: Any] in
                var row: [String: Any] = [
                    "id": line.id,
                    "date": Timestamp(date: line.date),
                    "jobNumber": line.jobNumber,
                    "projectName": line.projectName,
                    "locationKind": line.locationKind,
                    "details": line.details,
                    "paidHours": line.paidHours,
                    "days": line.days,
                    "amount": line.amount,
                    "isOvertime": line.isOvertime,
                    "decision": line.decision.rawValue,
                    "bookingId": line.bookingId ?? ""
                ]
                // RULEBOOK 1.44.0 §8 (web `weeklyReportOverride.ts` `payBasis`: 'day' | 'hourly'), only when known: a line
                // signed before it was stored keeps its stored shape.
                if let basis = line.payBasis { row["payBasis"] = basis }
                // RULEBOOK 1.46.0 §8 (web `weeklyReportOverrideToFirestore`): the booking as signed, and an overtime line's
                // multiplier, only when known.
                if let signed = line.bookingFingerprint, !signed.isEmpty { row["bookingFingerprint"] = signed }
                if line.isOvertime, let multiplier = line.otMultiplier { row["otMultiplier"] = multiplier }
                // RULEBOOK 1.61.0 §8 (web `weeklyReportOverrideToFirestore`): the day rate and divisor at signing, when known.
                if line.isOvertime, let rate = line.otBaseDayRate { row["otBaseDayRate"] = rate }
                if line.isOvertime, let hours = line.otDayRateHours { row["otDayRateHours"] = hours }
                if let had = line.bookingHadOvertimeLine { row["bookingHadOvertimeLine"] = had }
                if let key = line.appliedReviewKey { row["appliedReviewKey"] = key }
                if let part = line.reviewPartOf, !part.isEmpty { row["reviewPartOf"] = part }
                // RULEBOOK 1.46.0 §8 (web `weeklyReportOverrideToFirestore`): the signed row's own PAYE / leave flags, on
                // every line written (false when not stored).
                row["isPayeDay"] = line.isPayeDay == true
                row["isLeave"] = line.isLeave == true
                return row
            },
            "priceWork": override.priceWork.map(moneyLineMap),
            "expenses": override.expenses.map(moneyLineMap)
        ]
    }

    nonisolated private static func moneyLineMap(_ line: TimesheetWeeklyReportMoneyLine) -> [String: Any] {
        var row: [String: Any] = [
            "id": line.id,
            "title": line.title,
            "details": line.details,
            "jobNumber": line.jobNumber,
            "date": Timestamp(date: line.date),
            "amount": line.amount,
            "decision": line.decision.rawValue
        ]
        // RULEBOOK 1.54.0 §8 (web `weeklyReportOverrideToFirestore`): an approved late extra's row and its fingerprint,
        // only on such a row (every other row keeps its stored shape).
        if line.lateExtra == true { row["lateExtra"] = true }
        if let fingerprint = line.entryFingerprint, !fingerprint.isEmpty { row["entryFingerprint"] = fingerprint }
        return row
    }

    private static func weeklyReportOverride(from map: [String: Any]) -> TimesheetWeeklyReportOverride? {
        let lines = ((map["lines"] as? [[String: Any]]) ?? []).compactMap { row -> TimesheetWeeklyReportLabourLine? in
            guard let id = row["id"] as? String else { return nil }
            let bookingId = (row["bookingId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return TimesheetWeeklyReportLabourLine(
                id: id,
                date: (row["date"] as? Timestamp)?.dateValue() ?? Date(),
                jobNumber: row["jobNumber"] as? String ?? "",
                projectName: row["projectName"] as? String ?? "",
                locationKind: row["locationKind"] as? String ?? ManagerLocationType.project.rawValue,
                details: row["details"] as? String ?? "",
                paidHours: row["paidHours"] as? Double ?? 0,
                days: row["days"] as? Double ?? 0,
                amount: row["amount"] as? Double ?? 0,
                isOvertime: row["isOvertime"] as? Bool ?? false,
                decision: TimesheetManagerDecision(rawValue: row["decision"] as? String ?? "") ?? .approved,
                bookingId: (bookingId?.isEmpty == false) ? bookingId : nil,
                payBasis: TimesheetSignedLineRate.storedBasis(row["payBasis"]),
                bookingFingerprint: (row["bookingFingerprint"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                otMultiplier: (row["otMultiplier"] as? NSNumber)?.doubleValue,
                otBaseDayRate: ((row["otBaseDayRate"] as? NSNumber)?.doubleValue).flatMap { $0 > 0 ? $0 : nil },
                otDayRateHours: ((row["otDayRateHours"] as? NSNumber)?.doubleValue).flatMap { $0 > 0 ? $0 : nil },
                bookingHadOvertimeLine: row["bookingHadOvertimeLine"] as? Bool,
                appliedReviewKey: row["appliedReviewKey"] as? String,
                reviewPartOf: (row["reviewPartOf"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                isPayeDay: row["isPayeDay"] as? Bool,
                isLeave: row["isLeave"] as? Bool
            )
        }
        func moneyLines(_ key: String) -> [TimesheetWeeklyReportMoneyLine] {
            ((map[key] as? [[String: Any]]) ?? []).compactMap { row in
                guard let id = row["id"] as? String else { return nil }
                return TimesheetWeeklyReportMoneyLine(
                    id: id,
                    title: row["title"] as? String ?? "",
                    details: row["details"] as? String ?? "",
                    jobNumber: row["jobNumber"] as? String ?? "",
                    date: (row["date"] as? Timestamp)?.dateValue() ?? Date(),
                    amount: row["amount"] as? Double ?? 0,
                    decision: TimesheetManagerDecision(rawValue: row["decision"] as? String ?? "") ?? .approved,
                    // RULEBOOK 1.54.0 §8: an approved late extra's row (and its fingerprint when approved).
                    lateExtra: (row["lateExtra"] as? Bool) == true ? true : nil,
                    entryFingerprint: (row["entryFingerprint"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                )
            }
        }
        return TimesheetWeeklyReportOverride(
            approvedAt: (map["approvedAt"] as? Timestamp)?.dateValue() ?? Date(),
            approvedByUserId: map["approvedByUserId"] as? String ?? "",
            approvedByName: map["approvedByName"] as? String ?? "",
            selfSigned: map["selfSigned"] as? Bool ?? false,
            lines: lines,
            priceWork: moneyLines("priceWork"),
            expenses: moneyLines("expenses")
        )
    }

    /// `timesheet-draft.v2-{organisationId}-{userId}-{stamp}`. Nil without an open organisation, so a sheet
    /// is never cached or read outside the company it belongs to. `organizationId` nil means the open one.
    static func key(userId: String, weekStart: Date, organizationId: String? = nil) -> String? {
        guard let prefix = draftKeyPrefix(userId: userId, organizationId: organizationId),
              let stamp = organizationPeriodStamp(for: weekStart) else { return nil }
        return "\(prefix)\(stamp)"
    }

    private static func periodBoundsKey(userId: String, weekStart: Date, organizationId: String? = nil) -> String? {
        guard let org = cacheOrganizationKey(organizationId),
              let stamp = organizationPeriodStamp(for: weekStart) else { return nil }
        return "timesheet-period.v2-\(org)-\(userId)-\(stamp)"
    }

    private static func draftKeyPrefix(userId: String, organizationId: String?) -> String? {
        guard let org = cacheOrganizationKey(organizationId) else { return nil }
        return "timesheet-draft.v2-\(org)-\(userId)-"
    }

    /// The organisation part of a cache key: the given id, else the open organisation; lower case so a
    /// stored id in another letter case is the same company. Nil when neither is known.
    private static func cacheOrganizationKey(_ organizationId: String?) -> String? {
        purgeLegacyKeysOnce()
        let raw = (organizationId ?? OrganizationRulebookContext.organizationId ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? nil : raw.lowercased()
    }

    private static var legacyKeysPurged = false

    /// Drafts cached before keys carried the organisation (`timesheet-draft-{userId}-{stamp}`,
    /// `timesheet-period-{userId}-{stamp}`) cannot be told apart by company, so they are removed.
    private static func purgeLegacyKeysOnce() {
        guard !legacyKeysPurged else { return }
        legacyKeysPurged = true
        for key in defaults.dictionaryRepresentation().keys
        where key.hasPrefix("timesheet-draft-") || key.hasPrefix("timesheet-period-") {
            defaults.removeObject(forKey: key)
        }
    }

    /// Removes every cached sheet (all organisations and people). Called on sign-out.
    static func clearAll() {
        TimesheetSaveOrder.shared.clear()
        for key in defaults.dictionaryRepresentation().keys
        where key.hasPrefix("timesheet-draft") || key.hasPrefix("timesheet-period") {
            defaults.removeObject(forKey: key)
        }
    }

    static func organizationDay(_ date: Date) -> Date? {
        guard let key = CanonicalBusinessEngine.dayKeyInOrganizationZone(date) else { return nil }
        return CanonicalBusinessEngine.date(fromDayKey: key)
    }

    static func rememberBounds(from row: [String: Any], userId: String, weekStart: Date, organizationId: String? = nil) {
        let endKey = (row["weekEndKey"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let startKey = (row["weekStartKey"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let startKey, let endKey, startKey.count == 10, endKey.count == 10 {
            rememberPeriodBounds(startDayKey: startKey, endDayKey: endKey, userId: userId, weekStart: weekStart, organizationId: organizationId)
            return
        }
        if let weekEnd = firestoreDate(row["weekEnd"]),
           let derivedStart = CanonicalBusinessEngine.dayKeyInOrganizationZone(weekStart),
           let derivedEnd = CanonicalBusinessEngine.dayKeyInOrganizationZone(weekEnd) {
            rememberPeriodBounds(startDayKey: derivedStart, endDayKey: derivedEnd, userId: userId, weekStart: weekStart, organizationId: organizationId)
        }
    }

    /// Unix start of the organisation-zone day, taken from `timesheetDocumentId`. Nil when the script did not answer.
    static func organizationPeriodStamp(for weekStart: Date) -> Int? {
        guard let startDayKey = CanonicalBusinessEngine.dayKeyInOrganizationZone(weekStart),
              let documentId = CanonicalBusinessEngine.timesheetDocumentId(userId: "u", startDayKey: startDayKey) else {
            return nil
        }
        guard let stamp = documentId.split(separator: "_").last, let value = Int(stamp), value > 0 else { return nil }
        return value
    }

    static func statusFields(fromFirestore map: [String: Any]) -> CanonicalBusinessEngine.CanonicalTimesheetStatusFields? {
        var row: [String: Any] = [:]
        for key in ["operativeSignedAt", "managerSignedAt", "approvedAt", "exportedAt", "invoiceGeneratedAt"] {
            if let date = firestoreDate(map[key]) {
                row[key] = date.timeIntervalSince1970 * 1000
            }
        }
        for key in [
            "operativeSignedByName",
            "operativeSignatureImageBase64",
            "managerSignedByName",
            "managerSignedByUserId",
            "managerSignatureImageBase64",
            "approvedByName",
        ] {
            if let text = map[key] as? String { row[key] = text }
        }
        return CanonicalBusinessEngine.parseTimesheetStatusFields(row)
    }

    /// Local cache keys — used so past pay runs appear before cloud sync finishes.
    static func discoverStoredWeekStarts(userId: String, organizationId: String? = nil) -> [Date] {
        guard let prefix = draftKeyPrefix(userId: userId, organizationId: organizationId) else { return [] }
        let stamps = UserDefaults.standard.dictionaryRepresentation().keys.compactMap { key -> Date? in
            guard key.hasPrefix(prefix) else { return nil }
            guard let stamp = Int(key.dropFirst(prefix.count)) else { return nil }
            return Date(timeIntervalSince1970: TimeInterval(stamp))
        }
        return stamps.sorted(by: >)
    }

    /// `begunAt`: when the list read these rows (`TimesheetSaveOrder.takesRead`): a press made since stays on this phone's copy.
    static func ingestCloudRow(
        _ row: [String: Any], userId: String, organizationId: String? = nil, begunAt moment: TimesheetSaveOrder.Moment
    ) -> Date? {
        guard let weekStart = firestoreDate(row["weekStart"]) else { return nil }
        guard let storedStart = CanonicalBusinessEngine.date(
            fromDayKey: CanonicalBusinessEngine.dayKeyInOrganizationZone(weekStart) ?? ""
        ) else { return nil }
        guard let draft = decodeFirestoreMap(row) else { return nil }
        let endKey = (row["weekEndKey"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let startKey = (row["weekStartKey"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let startKey, let endKey, !startKey.isEmpty, !endKey.isEmpty {
            rememberPeriodBounds(startDayKey: startKey, endDayKey: endKey, userId: userId, weekStart: storedStart, organizationId: organizationId)
        } else if let weekEnd = firestoreDate(row["weekEnd"]),
                  let derivedStart = CanonicalBusinessEngine.dayKeyInOrganizationZone(storedStart),
                  let derivedEnd = CanonicalBusinessEngine.dayKeyInOrganizationZone(weekEnd) {
            rememberPeriodBounds(startDayKey: derivedStart, endDayKey: derivedEnd, userId: userId, weekStart: storedStart, organizationId: organizationId)
        }
        if TimesheetSaveOrder.shared.takesRead(
            for: key(userId: userId, weekStart: storedStart, organizationId: organizationId), begunAt: moment
        ) {
            save(draft, userId: userId, weekStart: storedStart, organizationId: organizationId)
        }
        return storedStart
    }

    /// Current pay run plus the previous completed run (timesheets are often signed in arrears).
    static func weeksToPrefetchForManagerReview(
        settings: OrganizationInvoicingSettings,
        extraWeekStart: Date? = nil
    ) -> [Date] {
        var starts = Set<Date>()
        starts.insert(WeekRange.current(settings: settings).start)
        starts.insert(TimesheetPayrollPolicy.timesheetWeekRange(for: settings).start)
        if let extraWeekStart, let day = organizationDay(extraWeekStart) {
            starts.insert(day)
        }
        return Array(starts)
    }
}

private struct MyTimesheetsHubView: View {
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    @EnvironmentObject var userStore: UserStore
    @EnvironmentObject var bookingStore: BookingStore
    @EnvironmentObject var operativeStore: OperativeStore
    @EnvironmentObject var projectStore: ProjectStore
    @EnvironmentObject var managerScheduleStore: ManagerScheduleStore
    @EnvironmentObject var notificationService: NotificationService

    let settings: OrganizationInvoicingSettings

    /// Drawn again once a signature is saved: the person may have come back here before it was. Only while this list is on
    /// the screen: drawing it under the open timesheet could take that timesheet's row away, and its page with it.
    @State private var isOnScreen = false
    @State private var signatureSavesSeen = 0
    /// RULEBOOK 1.201.0 §4.5: the pay runs to list, newest first, one for each first day (`selectablePayPeriods`, which has
    /// the person's stored sheets).
    @State private var listedRuns: [WeekRange] = []
    @State private var isLoadingPastWeeks = false
    /// The company the person's stored sheets were read of (`TimesheetPayrollPolicy.currentRunAwaitsSheets`).
    @State private var sheetsReadOf: String?
    /// The current pay run's card never waits longer for them than this: without a connection it opens with what the phone has.
    private static let longestWaitForSheets = 10.0
    /// Guardrail 1: a pay run whose sheet is filed under another id the person goes by (a former invite id, a second
    /// users document on their email) — period identity → that id. The period screen opens and saves that document.
    @State private var aliasSheetIds: [String: String] = [:]
    /// RULEBOOK §2: the statuses follow a sign-off or an export by somebody else while this list is on the screen.
    @State private var liveQueries = TimesheetListQueries.none
    /// The pay run of the timesheet opened from Pending: it keeps its row there until the person is back on this list, whatever
    /// becomes of the sheet meanwhile. Without the row its page would close, with what was typed on it.
    @State private var openPendingRun: WeekRange?
    /// Whether that page itself is on the screen (not one opened from it, or another tab).
    @State private var isPendingPageShown = false

    /// The other id `week`'s sheet is filed under, else nil (the period screen then uses the person's own id).
    private func sheetUserIdIfAlias(for week: WeekRange) -> String? {
        aliasSheetIds[periodIdentity(week)]
    }

    /// The id the person's sheet for `week` is filed under: their own id unless the cloud listed it under another id.
    private func sheetUserId(for week: WeekRange, user: AppUser) -> String {
        aliasSheetIds[periodIdentity(week)] ?? user.id
    }

    private var organizationId: String? {
        firebaseBackend.currentOrganization?.firestoreDocumentId
    }

    private var currentWeek: WeekRange {
        currentRun(in: listedRuns)
    }

    private var currentRunAwaitsSheets: Bool {
        TimesheetPayrollPolicy.currentRunAwaitsSheets(settings: settings, sheetsRead: sheetsReadOf == organizationId)
    }

    private func currentRun(in listed: [WeekRange]) -> WeekRange {
        TimesheetPayrollPolicy.openPayRun(present: TimesheetPayrollPolicy.payPeriodContaining(settings: settings), listed: listed)
    }

    private var pastWeeks: [WeekRange] {
        TimesheetPayrollPolicy.pastRuns(listed: listedRuns, current: currentWeek)
    }

    /// Back on this list: it is on the screen and the page is gone. A swipe back that is let go half-way shows the list for a
    /// moment with the page still there, and changes nothing.
    private func forgetOpenPendingRunWhenBack() {
        if isOnScreen && !isPendingPageShown { openPendingRun = nil }
    }

    private var pendingWeeks: [WeekRange] {
        guard let user = userStore.displayUser else { return [] }
        let weeks: [WeekRange] = [currentWeek] + pastWeeks.prefix(24)
        let countersigned = TimesheetApprovalPolicy.requiresLineManagerCounterSign(for: user)
        return weeks.filter { week in
            if week == openPendingRun { return true }
            let draft = TimesheetDraftStore.load(userId: sheetUserId(for: week, user: user), weekStart: week.start)
            // RULEBOOK 1.47.0 §8: a sheet reopened by a booking change is pending too (the person signs again), and
            // its bucket follows the change (`timesheetListBucket(fields, hasLineManager, change)`).
            let change = SignedTimesheetChangeContext.shared.change(draft: draft, user: user, period: week)
            if change?.waitingForPerson == true { return true }
            // RULEBOOK 1.55.0 §8: an exported sheet with a revision due is pending too (the person signs the update).
            if SignedTimesheetChangeContext.shared.revisionDue(draft: draft, user: user, period: week).due { return true }
            guard countersigned else { return false }
            return TimesheetApprovalPolicy.awaitingManagerSignOff(draft: draft, user: user, change: change)
        }
    }

    /// Point 24 (26 Dec): pay runs before the company was created are not listed (`payRunListStartDayKey`); one with a stored
    /// sheet always is (`selectablePayPeriods`, `observed`).
    private var listStartDayKey: String? {
        TimesheetPayrollPolicy.payRunListStartDayKey(createdAt: firebaseBackend.currentOrganization?.storedCreatedAt)
    }

    private func draftHasPastContent(_ draft: TimesheetDraft) -> Bool {
        draft.operativeSignedAt != nil
            || draft.managerSignedAt != nil
            || !draft.expenseEntries.isEmpty
            || !draft.priceWorkEntries.isEmpty
            || !draft.managerNote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The ids the person's sheets are read under, their own first. `w-timesheet-lookups`: also the person's sheets stored
    /// without `userId` whose document id names them (`timesheet_{uid}_…`, `timesheetDocumentSubjectId`) — the period screen
    /// opens those by that same id.
    /// Guardrail 1 (web My Timesheets): sheets filed under another id the person goes by (`personIdSet` via
    /// `RulebookPeople.ownerIds`: a former invite id, a second users document on their email) are listed too and
    /// the period screen opens and saves that document (`aliasSheetIds`, `PersonTimesheetLookup.ownSheetUserId`).
    /// Review of #259 (N1) and final review: the other ids and the document-id query only when the rules allow
    /// it — never for an operative, and while privatePay is on for admins only (`PersonTimesheetLookup.lookupPlan`).
    private func sheetLookup(userId: String) -> (ids: [String], includeDocumentPrefix: Bool) {
        let viewer = userStore.displayUser
        let personIds: [String] = viewer.map { RulebookPeople.ownerIds(for: $0, users: userStore.organizationUsers) } ?? []
        return PersonTimesheetLookup.lookupPlan(
            ids: [userId] + personIds.filter { $0 != userId },
            viewerIsOperative: viewer?.rosterListKind == .operatives,
            viewerIsAdmin: viewer?.isRosterAdmin == true,
            privatePay: PersonTimesheetLookup.privatePayForLookups(organizationId: organizationId)
        )
    }

    /// The runs to list with the sheets this phone holds of the person, under each of `ids` (their own first), and the other id
    /// of a run they have no sheet for under their own.
    private func runsOnThisPhone(ids: [String]) -> (listed: [WeekRange], otherIds: [String: String]) {
        var sheets: [(run: WeekRange, userId: String)] = []
        for id in ids {
            for weekStart in TimesheetDraftStore.discoverStoredWeekStarts(userId: id) {
                let storedEnd = TimesheetDraftStore.storedPeriodEnd(userId: id, weekStart: weekStart)
                sheets.append((TimesheetPayrollPolicy.periodMatchingStoredStart(weekStart, storedEnd: storedEnd, settings: settings), id))
            }
        }
        let listed = runsToList(stored: sheets.map(\.run))
        var filedUnder: [String: String] = [:]
        for sheet in sheets {
            let run = periodIdentity(TimesheetPayrollPolicy.runOfSheet(sheet.run, listed: listed))
            if filedUnder[run] == nil { filedUnder[run] = sheet.userId }
        }
        return (listed, filedUnder.filter { $0.value != ids.first })
    }

    /// RULEBOOK 1.201.0 §4.5: the runs of the payment run settings and of the person's stored sheets, one for each first day.
    private func runsToList(stored: [WeekRange]) -> [WeekRange] {
        let runs = TimesheetPayrollPolicy.selectablePayPeriods(
            settings: settings, observed: stored.compactMap { TimesheetPayrollPolicy.storedRun($0) }, notBeforeDayKey: listStartDayKey
        )
        // The script did not answer: the stored sheets are still listed.
        return runs.isEmpty ? Set(stored).sorted { $0.start > $1.start } : runs
    }

    private func refreshPastWeeksFromLocalCache(userId: String) {
        let onPhone = runsOnThisPhone(ids: sheetLookup(userId: userId).ids)
        aliasSheetIds.merge(onPhone.otherIds) { read, _ in read }
        if !onPhone.listed.isEmpty { listedRuns = onPhone.listed }
    }

    /// A pay run of the open company: what was read of another one never answers for it.
    private func periodIdentity(_ week: WeekRange) -> String {
        let start = CanonicalBusinessEngine.dayKeyInOrganizationZone(week.start) ?? ""
        let end = CanonicalBusinessEngine.dayKeyInOrganizationZone(week.end) ?? ""
        return "\(organizationId ?? "")|\(start)|\(end)"
    }

    /// `changed`: a sheet changed while the list was on the screen. The list then stays as it is until the sheets are read,
    /// and nothing is drawn once a timesheet was opened (`isOnScreen`).
    private func loadPastWeeks(changed: Bool = false) async {
        guard let userId = userStore.displayUser?.id else { return }

        await MainActor.run {
            if !changed { refreshPastWeeksFromLocalCache(userId: userId) }
            isLoadingPastWeeks = true
        }
        defer { Task { @MainActor in isLoadingPastWeeks = false } }

        if let orgId = organizationId {
            let plan = sheetLookup(userId: userId)
            let began = TimesheetSaveOrder.shared.now
            let rows = await firebaseBackend.listPersonTimesheetStates(
                organizationId: orgId,
                ids: plan.ids,
                limit: 200,
                includeDocumentPrefix: plan.includeDocumentPrefix
            )
            // Another company was opened while they were read: they are neither kept under it nor shown. Its own are read next.
            guard organizationIdsMatch(organizationId, orgId) else { return }
            var ownSheets: [(run: WeekRange, userId: String, weekStart: Date, stored: [String: Any])] = []
            for row in rows {
                guard let weekStart = firestoreDate(row["weekStart"]),
                      let storedStart = TimesheetDraftStore.organizationDay(weekStart) else { continue }
                // Review of #259 (S7): a row is listed only when its document is the one the period screen opens
                // (`timesheet_{id}_{start}` or its revision, for one of the person's ids, or fault 83 the one an older build
                // stored under another document id with one of those ids as its `userId`); any other would open blank and
                // could make a second copy.
                let startKey = CanonicalBusinessEngine.dayKeyInOrganizationZone(storedStart) ?? ""
                let stored = (row["userId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let documentId: String? = stored == userId ? nil : row["__documentId"] as? String
                guard let sheetId = PersonTimesheetLookup.ownSheetUserId(
                    documentId: documentId,
                    ownId: userId,
                    personIds: plan.ids,
                    startDayKey: startKey,
                    storedUserId: stored
                ) else { continue }
                TimesheetDraftStore.rememberBounds(from: row, userId: sheetId, weekStart: storedStart)
                let storedEnd = TimesheetDraftStore.storedPeriodEnd(userId: sheetId, weekStart: storedStart)
                let week = TimesheetPayrollPolicy.periodMatchingStoredStart(storedStart, storedEnd: storedEnd, settings: settings)
                guard let draft = TimesheetDraftStore.decodeFirestoreMap(row) else { continue }
                if TimesheetSaveOrder.shared.takesRead(for: TimesheetDraftStore.key(userId: sheetId, weekStart: storedStart), begunAt: began) {
                    TimesheetDraftStore.save(draft, userId: sheetId, weekStart: storedStart, weekEnd: week.end)
                }
                ownSheets.append((week, sheetId, storedStart, row))
            }
            // This phone holds every sheet that was read, each with the last day it is stored with.
            let onPhone = runsOnThisPhone(ids: plan.ids)
            let runs = onPhone.listed
            // Which one is opened when a pay run has a sheet under their own id and one under another: `otherIdSheets`. Sheets
            // that could not be read are not among the rows: what this phone knew of them stays.
            let sheetIds = PersonTimesheetLookup.otherIdSheets(ownSheets.map { sheet in
                PersonTimesheetLookup.OwnSheet(
                    period: periodIdentity(TimesheetPayrollPolicy.runOfSheet(sheet.run, listed: runs)),
                    sheetUserId: sheet.userId, weekStart: sheet.weekStart, stored: sheet.stored
                )
            }, ownId: userId).merging(onPhone.otherIds) { read, _ in read }
            if changed && !isOnScreen { return }
            await MainActor.run {
                // An open timesheet keeps its row, and the id it was opened under. Back here the list is made again.
                if isOnScreen {
                    aliasSheetIds = sheetIds
                    listedRuns = runs
                }
                sheetsReadOf = orgId
                liveQueries = .mine(ids: plan.ids, includeDocumentPrefix: plan.includeDocumentPrefix)
            }

            // Soft-refresh only the most recent periods from cloud (listing is local/policy; avoid 120 network hits).
            // The sheet that changed came with the read above.
            let recentToRefresh = TimesheetPayrollPolicy.pastRuns(listed: runs, current: currentRun(in: runs)).prefix(changed ? 0 : 24)
            for week in recentToRefresh {
                _ = await TimesheetDraftStore.refreshFromCloud(
                    userId: sheetIds[periodIdentity(week)] ?? userId,
                    weekStart: week.start,
                    firebaseBackend: firebaseBackend,
                    organizationId: orgId
                )
            }
            // The signatures on the sheets read just now.
            if isOnScreen { signatureSavesSeen += 1 }
        }
    }

    var body: some View {
        let _ = signatureSavesSeen
        let pending = pendingWeeks
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                myTimesheetsNavyHeader(pendingCount: pending.count)

                VStack(alignment: .leading, spacing: 0) {
                    hubCard(
                        title: "Current pay run period",
                        subtitle: currentRunAwaitsSheets ? "Loading…" : currentWeek.title,
                        detail: "Review bookings, add extras, and sign your timesheet.",
                        symbol: "calendar",
                        tint: PPColor.brand,
                        family: .plan,
                        bookingsChanged: mustSignAgain(currentWeek) || revisionDue(for: currentWeek).due,
                        triangleMessage: revisionDue(for: currentWeek).message,
                        revisionLabel: revisionLabel(for: currentWeek),
                        isLoading: currentRunAwaitsSheets
                    ) {
                        MyTimesheetView(settings: settings, week: currentWeek, sheetUserId: sheetUserIdIfAlias(for: currentWeek))
                            .environmentObject(firebaseBackend)
                            .environmentObject(userStore)
                            .environmentObject(bookingStore)
                            .environmentObject(operativeStore)
                            .environmentObject(projectStore)
                            .environmentObject(managerScheduleStore)
                            .environmentObject(notificationService)
                    }
                    .padding(.top, 20)

                    if !pending.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            PPGroupLabel(text: "Pending timesheets")
                                .padding(.bottom, -10)
                            ForEach(pending, id: \.self) { week in
                                let changed = mustSignAgain(week)
                                // RULEBOOK 1.55.0 §8: a revision due on an exported sheet.
                                let due = revisionDue(for: week)
                                hubCard(
                                    title: week.title,
                                    subtitle: due.due ? CanonicalBusinessEngine.timesheetRevisionDueStatus
                                        : changed ? CanonicalBusinessEngine.signedTimesheetChangedStatus : "Timesheet pending manager signature",
                                    detail: due.due ? (due.message ?? CanonicalBusinessEngine.timesheetRevisionDueMessage)
                                        : changed
                                        ? CanonicalBusinessEngine.signedTimesheetChangedMessage
                                        : "You signed — waiting for your line manager to counter-sign.",
                                    symbol: "clock.fill",
                                    tint: PPFamily.trade.bottom,
                                    family: .trade,
                                    bookingsChanged: changed || due.due,
                                    triangleMessage: due.due ? (due.message ?? CanonicalBusinessEngine.timesheetRevisionDueMessage) : nil,
                                    revisionLabel: revisionLabel(for: week)
                                ) {
                                    MyTimesheetView(settings: settings, week: week, sheetUserId: sheetUserIdIfAlias(for: week))
                                        .environmentObject(firebaseBackend)
                                        .environmentObject(userStore)
                                        .environmentObject(bookingStore)
                                        .environmentObject(operativeStore)
                                        .environmentObject(projectStore)
                                        .environmentObject(managerScheduleStore)
                                        .environmentObject(notificationService)
                                        .onAppear {
                                            openPendingRun = week
                                            isPendingPageShown = true
                                        }
                                        .onDisappear {
                                            guard week == openPendingRun else { return }
                                            isPendingPageShown = false
                                            forgetOpenPendingRunWhenBack()
                                        }
                                }
                            }
                        }
                    }

                    if isLoadingPastWeeks && pastWeeks.isEmpty {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("Loading past pay runs…")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                    }

                    if !pastWeeks.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            PPGroupLabel(text: "Past timesheets")
                                .padding(.bottom, -10)
                            ForEach(pastWeeks, id: \.self) { week in
                                hubCard(
                                    title: week.title,
                                    subtitle: pastSubtitle(for: week),
                                    detail: "View breakdown, signatures, and generate the timesheet again.",
                                    symbol: "clock.arrow.circlepath",
                                    tint: .secondary,
                                    family: .system,
                                    bookingsChanged: mustSignAgain(week) || revisionDue(for: week).due,
                                    triangleMessage: revisionDue(for: week).message,
                                    revisionLabel: revisionLabel(for: week)
                                ) {
                                    MyTimesheetView(settings: settings, week: week, sheetUserId: sheetUserIdIfAlias(for: week))
                                        .environmentObject(firebaseBackend)
                                        .environmentObject(userStore)
                                        .environmentObject(bookingStore)
                                        .environmentObject(operativeStore)
                                        .environmentObject(projectStore)
                                        .environmentObject(managerScheduleStore)
                                        .environmentObject(notificationService)
                                }
                            }
                        }
                    }
                }
                .padding(.bottom, 28)
                .ppContentSheet()
            }
        }
        .background(PPColor.page.ignoresSafeArea())
        .navigationTitle("My Timesheets")
        .navigationBarTitleDisplayMode(.inline)
        .ppNavyNavigationBar()
        .attachesSignedTimesheetChanges()
        .onReceive(TimesheetSignatureSaves.shared.objectWillChange) { _ in if isOnScreen { signatureSavesSeen += 1 } }
        .onDisappear { isOnScreen = false }
        .onAppear {
            isOnScreen = true
            forgetOpenPendingRunWhenBack()
            signatureSavesSeen += 1
            if let userId = userStore.displayUser?.id {
                refreshPastWeeksFromLocalCache(userId: userId)
            }
            if let user = userStore.displayUser {
                SignedTimesheetChangeContext.shared.ensureHubBookings(user: user, settings: settings)
            }
        }
        .task(id: organizationId) {
            await loadPastWeeks()
        }
        .task(id: organizationId) {
            try? await Task.sleep(for: .seconds(Self.longestWaitForSheets))
            if !Task.isCancelled { sheetsReadOf = organizationId }
        }
        .listensToTimesheetLists(keyPrefix: "timesheets.mine", firebaseBackend: firebaseBackend, queries: liveQueries) {
            guard isOnScreen else { return }
            await loadPastWeeks(changed: true)
        }
    }

    private func pastSubtitle(for week: WeekRange) -> String {
        guard let user = userStore.displayUser else { return "Previous period" }
        let draft = TimesheetDraftStore.load(userId: sheetUserId(for: week, user: user), weekStart: week.start)
        // RULEBOOK 1.55.0 §8: an exported sheet whose bookings changed since has an update to sign.
        if revisionDue(for: week).due { return CanonicalBusinessEngine.timesheetRevisionDueStatus }
        if TimesheetApprovalPolicy.isExported(draft) { return "Exported" }
        // RULEBOOK 1.47.0 §8: a reopened sheet is not signed off.
        if mustSignAgain(week) { return CanonicalBusinessEngine.signedTimesheetChangedStatus }
        if TimesheetApprovalPolicy.isTimesheetFullyApproved(draft: draft, user: user) { return "Signed off" }
        if TimesheetApprovalPolicy.awaitingManagerSignOff(draft: draft, user: user) {
            return "Timesheet pending manager signature"
        }
        if TimesheetApprovalPolicy.operativeHasSigned(draft) { return "Partially signed" }
        return "Saved draft"
    }

    /// Home-style navy header: the current pay run and counts the hub already lists.
    private func myTimesheetsNavyHeader(pendingCount: Int) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            PPNavyPageTitle(eyebrow: "Current pay run period", title: currentWeek.title)

            HStack(alignment: .top, spacing: 12) {
                PPStat(value: "\(pendingCount)", label: "Pending manager signature", highlight: pendingCount > 0)
                PPStatDivider()
                PPStat(value: "\(pastWeeks.count)", label: "Past timesheets")
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 18)
        }
        .padding(.horizontal, PPMetrics.screenGutter)
        .padding(.top, 16)
        .padding(.bottom, PPMetrics.headerBottomPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .ppNavyHeader()
    }

    @ViewBuilder
    private func hubCard<Destination: View>(
        title: String,
        subtitle: String,
        detail: String,
        symbol: String,
        tint: Color,
        family: PPFamily,
        bookingsChanged: Bool = false,
        triangleMessage: String? = nil,
        revisionLabel: String = "",
        isLoading: Bool = false,
        @ViewBuilder destination: () -> Destination
    ) -> some View {
        NavigationLink {
            // From here on, not only once this list is out of sight: nothing is drawn under an open timesheet.
            destination().onAppear { isOnScreen = false }
        } label: {
            HStack(alignment: .center, spacing: 13) {
                PPIconTile(symbol: symbol, family: family, size: 38)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                    HStack(spacing: 6) {
                        Text(subtitle)
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(tint)
                        // RULEBOOK 1.55.0 §8: "REV 1" beside the status of a revision.
                        if !revisionLabel.isEmpty {
                            TimesheetRevisionBadge(label: revisionLabel)
                        }
                    }
                    Text(detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .background(PPColor.card, in: RoundedRectangle(cornerRadius: PPMetrics.rowCardRadius, style: .continuous))
        }
        .accessibilityIdentifier("timesheets.chevronRight")
        .buttonStyle(PPPressableButtonStyle())
        .disabled(isLoading)
        // RULEBOOK 1.47.0 §8: the yellow triangle on a sheet whose bookings changed since the person signed it.
        .overlay(alignment: .topTrailing) {
            if bookingsChanged {
                SignedTimesheetChangedTriangle(message: triangleMessage ?? CanonicalBusinessEngine.signedTimesheetChangedMessage)
                    .padding(6)
            }
        }
    }

    /// RULEBOOK 1.47.0 §8 `signedTimesheetBookingChanges` for the person's own sheet of `week` (nil when unsigned,
    /// exported-and-unchanged, or the pay run's bookings have not loaded).
    private func bookingChange(for week: WeekRange) -> RulebookSignedTimesheetChange? {
        let _ = bookingStore.revision
        let _ = managerScheduleStore.revision
        guard let user = userStore.displayUser else { return nil }
        let draft = TimesheetDraftStore.load(userId: sheetUserId(for: week, user: user), weekStart: week.start)
        return SignedTimesheetChangeContext.shared.change(draft: draft, user: user, period: week)
    }

    private func mustSignAgain(_ week: WeekRange) -> Bool {
        bookingChange(for: week)?.waitingForPerson == true
    }

    /// RULEBOOK 1.55.0 §8 `timesheetRevisionDue` for the person's own sheet of `week` (exported, bookings changed since).
    private func revisionDue(for week: WeekRange) -> RulebookTimesheetRevisionDue {
        let _ = bookingStore.revision
        let _ = managerScheduleStore.revision
        guard let user = userStore.displayUser else { return .notDue }
        let draft = TimesheetDraftStore.load(userId: sheetUserId(for: week, user: user), weekStart: week.start)
        return SignedTimesheetChangeContext.shared.revisionDue(draft: draft, user: user, period: week)
    }

    /// "REV 1" when the sheet stored for `week` is a revision (`timesheetRevisionLabel`), else "".
    private func revisionLabel(for week: WeekRange) -> String {
        guard let user = userStore.displayUser else { return "" }
        return TimesheetDraftStore.revisionLabel(for: TimesheetDraftStore.load(userId: sheetUserId(for: week, user: user), weekStart: week.start))
    }
}

/// RULEBOOK 1.45.0 §8: the owner's price work or expense entry a Delete asks about.
enum TimesheetEntryTarget: Equatable {
    case priceWork(UUID)
    case expense(UUID)
}

/// Internal (not private) so the Payrun Snapshot opens the viewer's own sheet (RULEBOOK 1.116.0 §7, `scope` "mine").
struct MyTimesheetView: View {
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    @EnvironmentObject private var smartCache: SmartCacheService
    /// RULEBOOK 1.43.0 §8 (review r318): the period's bookings are asked for again when the app becomes active.
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject var userStore: UserStore
    @EnvironmentObject var bookingStore: BookingStore
    @EnvironmentObject var operativeStore: OperativeStore
    @EnvironmentObject var projectStore: ProjectStore
    @EnvironmentObject var managerScheduleStore: ManagerScheduleStore
    @EnvironmentObject var notificationService: NotificationService
    @EnvironmentObject var holidayStore: HolidayStore

    let settings: OrganizationInvoicingSettings

    @State private var week: WeekRange
    @State private var draft = TimesheetDraft()
    @State private var showAddExpense = false
    @State private var showAddPriceWork = false
    @State private var showPostSignExtraWarning = false
    @State private var pendingExtraMode: TimesheetExtraMode?
    /// RULEBOOK 1.151.0 §8: the entry to edit once the person has been told that the change takes their signature off.
    @State private var pendingEntryEdit: TimesheetEntryTarget?
    /// Fault 32: a saved change took off a signature given on another device. Shown until they sign this sheet again.
    @State private var signatureRemovedNotice: (sheet: String?, text: String)?
    @State private var showPriceWorkSheet = false
    @State private var showExpenseSheet = false
    /// RULEBOOK 1.45.0 §8: the owner's entry being edited or deleted (`canEditTimesheetEntry`).
    @State private var editingPriceWorkEntry: TimesheetPriceWorkEntry?
    @State private var editingExpenseEntry: TimesheetExpenseEntry?
    @State private var deletingEntry: TimesheetEntryTarget?
    /// RULEBOOK 1.54.0 §8: a late extra (added after the line manager signed) being added, edited or deleted.
    @State private var showLateExtraConfirm = false
    @State private var pendingLateExtraMode: TimesheetExtraMode?
    @State private var showLatePriceWorkSheet = false
    @State private var showLateExpenseSheet = false
    @State private var editingLateExtra: TimesheetLateExtra?
    @State private var deletingLateExtraId: String?
    /// A server copy of this sheet arrived while an edit sheet was open; it loads when that sheet closes.
    @State private var serverTimesheetChangedWhileEditing = false
    /// This page is showing: only then does it listen again after a reload (the listener's key is shared by every such page).
    @State private var isTimesheetOnScreen = false
    /// The "Note to manager" box has the keyboard. Each keystroke saves, and the live listener would
    /// otherwise reload the server copy over the box mid-typing and drop what was just typed.
    @FocusState private var managerNoteFocused: Bool
    @State private var dayRateHistoryCollection = OperativeDayRateHistoryCollection.empty
    /// Pay-rate history read state: a failed read blocks sign-off, the agreed snapshot, invoices and exports.
    @State private var payInputsState: PayInputsLoadState = .loading
    /// Why pay cannot be worked out yet, else nil (`PayInputsLoad.blockMessage`).
    private var payInputsBlockMessage: String? {
        if periodLoadFailed { return TimesheetDraftStore.periodReadFailedMessage }
        return PayInputsLoad.blockMessage(
            state: payInputsState,
            organization: firebaseBackend.currentOrganization,
            bookings: periodBookingsState,
            scope: .forSelf(userStore.displayUser)
        )
    }

    /// RULEBOOK 1.43.0 §8 `timesheetSnapshotReady`: the period's labour and manager site bookings have arrived
    /// (`PayInputsLoad.periodBookings`). Sign-off, the counter-signature, the agreed snapshot and invoices wait for them.
    private var periodBookingsState: (loaded: Bool, failed: Bool) {
        PayInputsLoad.periodBookings(
            firebaseBackend: firebaseBackend,
            bookingStore: bookingStore,
            managerScheduleStore: managerScheduleStore,
            from: week.start
        )
    }

    /// Asks for the period's bookings when the download does not reach it, or when the last read failed (Retry).
    private func ensurePeriodBookings() {
        PayInputsLoad.ensurePeriodBookings(
            firebaseBackend: firebaseBackend,
            bookingStore: bookingStore,
            managerScheduleStore: managerScheduleStore,
            from: week.start,
            retryFailed: true
        )
    }
    @State private var showInvoiceUTRWarning = false
    /// Off each time the screen opens (`SENSITIVE_EXPORT_OPTION_LABEL`).
    @State private var includeTaxIds = false
    @State private var invoiceTaxIds: CanonicalBusinessEngine.CanonicalSensitiveProfile?
    @State private var showInvoiceSuccess = false
    @State private var generatedInvoiceURL: URL?
    @State private var isGeneratingInvoice = false
    @State private var invoiceErrorMessage: String?
    /// Shown when the cloud save failed (it used to fail silently).
    @State private var saveErrorMessage: String?
    /// RULEBOOK 1.167.0 §8: the person's signature while it is being saved. The sheet on the page stays without it until then.
    @ObservedObject private var signatureSaves = TimesheetSignatureSaves.shared
    /// A note typed while the signature was being saved is on its way: the sheet is read again after it.
    @State private var sendingHeldChange = false
    /// RULEBOOK 1.167.0 §8: what the person was shown when they opened the sheet to sign it. Nil: the sign page is not open,
    /// or something it is read from is still loading.
    @State private var signingSeen: TimesheetSigningSeen?
    /// The reads of the stored sheet still running.
    @State private var sheetReads = 0
    /// The saves this page has sent. A signature waits for them.
    @State private var ownSaves: [Task<String?, Never>] = []
    /// RULEBOOK 1.43.0 §8: the empty-snapshot rebuild runs once per visit.
    @State private var snapshotRebuildTried = false
    /// RULEBOOK 1.43.0 (review r318, 2nd round): the period's sheet could not be read. Nothing is saved, signed or
    /// invoiced and no blank sheet is opened until a Retry reads it.
    @State private var periodLoadFailed = false
    /// RULEBOOK 1.55.0 §8: "Review and sign again" is creating the revision.
    @State private var isCreatingRevision = false
    /// RULEBOOK 1.183.0 §8: the person's stored timesheets, read only while this pay run holds a day booked while they were
    /// a manager (`ownSheetsKey`). Nil until they are read.
    @State private var ownStoredSheets: OwnStoredTimesheets?
    /// One more each time they are asked for again after a read that failed.
    @State private var ownSheetsAttempt = 0
    /// RULEBOOK 1.77.0 point 1: "Correct this timesheet" on a counter-signed sheet asks which kind of late extra.
    @State private var showCorrectionExtraChoice = false

    /// RULEBOOK 1.55.0 §8 `timesheetRevisionDue`: this exported sheet's bookings changed since — the person signs an
    /// update (a revision). Before export nothing changes from 1.47.0.
    private var revisionDue: RulebookTimesheetRevisionDue {
        guard TimesheetApprovalPolicy.isExported(draft) else { return .notDue }
        return TimesheetDraftStore.revisionDue(for: draft, userId: currentUserId, weekStart: week.start, change: bookingChange)
    }

    /// RULEBOOK 1.55.0 §8: the versions before the one shown, read only (`timesheetEarlierVersions`).
    private var earlierVersions: [TimesheetVersionInfo] {
        let chain = TimesheetVersionChainCache.chain(for: draft.versionDocumentId)
        guard chain.last?.documentId == draft.versionDocumentId else { return [] }
        return CanonicalBusinessEngine.timesheetEarlierVersions(chain)
    }

    /// RULEBOOK 1.55.0 §8: "Review and sign again" on an exported sheet whose revision is due — the person's own write
    /// creates `…_rev{N}` (`canCreateTimesheetRevision` with `writerIsSubject`), then the revision opens in the normal
    /// sign flow (it is unsigned, priced from the live bookings).
    private func createRevisionAndOpen() {
        guard !isCreatingRevision, let user = userStore.displayUser,
              let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId else { return }
        // The live lines decide which labour decisions the revision keeps: only once bookings and pay inputs loaded.
        if let blocked = payInputsBlockMessage {
            saveErrorMessage = blocked
            return
        }
        isCreatingRevision = true
        let lines = payrollLines
        Task {
            let result = await TimesheetDraftStore.createRevision(
                subject: user,
                weekStart: week.start,
                writer: user,
                writerIsSubject: true,
                liveLines: lines,
                firebaseBackend: firebaseBackend,
                organizationId: orgId,
                sheetUserId: currentUserId
            )
            await MainActor.run {
                isCreatingRevision = false
                // An already-open revision is simply opened (no error).
                saveErrorMessage = result.revisionOpen ? nil : result.message
                if result.message != nil && !result.revisionOpen { Feedback.play(.actionRefused) }
                if result.documentId != nil { Feedback.saved(true) }
            }
            // Created, or already open (review of #243 L1): show the open revision and listen to it.
            if result.documentId != nil || result.revisionOpen {
                await refreshDraftFromCloud()
                await MainActor.run { listenToServerTimesheet() }
            }
        }
    }

    /// RULEBOOK 1.43.0 §8 `timesheetSnapshotNeedsRebuild`: the stored snapshot has no labour lines, the period's live
    /// bookings (loaded) have some, and the sheet was not exported.
    private var snapshotNeedsRebuild: Bool {
        guard payInputsBlockMessage == nil, let stored = draft.weeklyReportOverride, stored.lines.isEmpty else { return false }
        return CanonicalBusinessEngine.timesheetSnapshotNeedsRebuild(
            storedOverrideLineCount: stored.lines.count,
            overrideApprovedAt: stored.approvedAt,
            exportedAt: draft.exportedAt,
            managerSignedAt: draft.managerSignedAt,
            liveLabourLines: TimesheetPayrollCollector.snapshotRebuildLines(payrollLines)
        )
    }

    private enum TimesheetExtraMode {
        case priceWork, expense
    }

    /// Guardrail 1: the id this pay run's sheet is filed under when it is another id the person goes by (a former
    /// invite id, a second users document); nil = their own id (`TimesheetSheetTarget.userId`).
    private let sheetUserIdSeed: String?

    init(settings: OrganizationInvoicingSettings, week: WeekRange? = nil, sheetUserId: String? = nil) {
        self.settings = settings
        self.sheetUserIdSeed = sheetUserId
        _week = State(initialValue: week ?? TimesheetPayrollPolicy.payPeriodContaining(settings: settings))
    }

    /// The id the sheet's document is filed under (reads, the live listener and saves) — never the person's identity.
    private var currentUserId: String {
        TimesheetSheetTarget.userId(sheetUserId: sheetUserIdSeed, personId: userStore.displayUser?.id ?? "unknown")
    }

    private var shiftCount: Int {
        // RULEBOOK 1.74.0: a figure, so it counts every line (the display order hides none from figures).
        payrollLines.count
    }

    private var managerHasSigned: Bool { draft.managerSignedAt != nil }

    /// RULEBOOK 1.55.0 §8: this sheet is a revision (REV N).
    private var isRevision: Bool { (draft.revision ?? 0) > 0 }

    /// RULEBOOK 1.22.0 §8 `CanonicalBusinessEngine.timesheetTotals`: this sheet's totals as the invoice will have them
    /// (web `draftTimesheetTotals`). RULEBOOK 1.151.0: with the words beside them (`timesheetTotalsShown`), which read the
    /// line manager's changes from the signed copy.
    private var ownerTotalsShown: RulebookTimesheetTotalsShown? {
        // RULEBOOK 1.167.0: what the decisions on labour and entries pay, on this page and on the page they sign, so nobody
        // signs for an item that is declined.
        TimesheetTotalsSource.shown(
            lines: payrollLines, draft: draftForFigures, managerHasSigned: managerHasSigned,
            subject: userStore.displayUser, period: week.start...week.end
        )
    }

    /// RULEBOOK 1.201.0 §8 `timesheetEntryStartDayKey`: the days that count on this timesheet; a new line starts on one.
    private var sheetDays: [String]? {
        userStore.displayUser.flatMap { TimesheetTotalsSource.timesheetDays(for: $0, period: week.start...week.end) }
    }

    private var weekInvoicePeriod: InvoicePeriodOption {
        InvoicePeriodOption(
            id: "timesheet-\(Int(week.start.timeIntervalSince1970))",
            title: "Signed timesheet period",
            dateRangeText: week.title,
            startDate: week.start,
            endDate: week.end
        )
    }

    /// RULEBOOK 1.74.0 §8 `timesheetLineDisplayOrder`: booking by booking (A, A overtime, B, B overtime), a booking's
    /// empty 0h / £0 standard line left out when it has an overtime line. Display only: every figure reads `payrollLines`.
    /// 1.74.0 (owner answer 23 Nov, choice 6): a £0 standard line whose booking's overtime line is declined stays, drawn
    /// struck through (`timesheetLineShownDeclined`).
    private var invoiceRows: [TimesheetLineDisplayOrder.Shown<InvoiceLineItem>] {
        TimesheetLineDisplayOrder.payrollLines(payrollLines, draft: draft).map {
            TimesheetLineDisplayOrder.Shown(item: InvoiceLineItem(payrollLine: $0.item), shownDeclined: $0.shownDeclined)
        }
    }

    /// The lines on this sheet: shown, totalled, signed and invoiced. RULEBOOK 1.183.0 §8: for somebody at operative level
    /// with days booked while they were a manager, the ones `ownTimesheetManagerBookings` answers; for everyone else every
    /// booking, as before.
    private var payrollLines: [TimesheetPayrollLineItem] {
        let live = livePayrollLines
        let onSheet = ownSheetManagerBookings(live: live).map { collectedLines(managerBookings: $0) } ?? live
        // RULEBOOK 1.189.0 §8: what was signed stands on somebody whose own company is another one.
        return TimesheetLinesAsSigned.lines(
            onSheet, draft: draft, waitingFor: changeSinceSigned(live: live)?.waitingFor,
            bookings: bookingStore.bookings, managerBookings: managerScheduleStore.managerSiteBookings
        )
    }

    /// Every booking of the pay run: what a signed sheet is compared with (1.47.0).
    private var livePayrollLines: [TimesheetPayrollLineItem] {
        collectedLines(managerBookings: managerScheduleStore.managerSiteBookings)
    }

    /// RULEBOOK 1.183.0 §8 `ownTimesheetManagerBookings`: the manager site bookings on this sheet. Nil = every one of them:
    /// the rule does not decide this sheet (`OwnManagerDays.ruleDecides`), or the script did not answer (Sign then waits,
    /// `ownSheetsReady`). `live`: the lines from every booking.
    private func ownSheetManagerBookings(live: [TimesheetPayrollLineItem]) -> [ManagerSiteBooking]? {
        let all = managerScheduleStore.managerSiteBookings
        guard let person = userStore.displayUser, OwnManagerDays.mayApply(to: all), OwnManagerDays.ruleDecides(lines: live) else { return nil }
        let keys = SignedTimesheetChangeInputs.documentKeys(bookings: bookingStore.bookings, managerBookings: all)
        let read = ownStoredSheets.flatMap { $0.key == ownSheetsReadKey ? $0 : nil }
        return OwnManagerDays.bookings(
            personId: person.id,
            draft: draft,
            waitingFor: changeSinceSigned(live: live)?.waitingFor,
            otherSheets: read?.others(
                than: OwnManagerDays.openSheetId(draft: draft, sheetUserId: currentUserId, weekStart: week.start), keys: keys
            ),
            keys: keys,
            from: all
        )
    }

    /// The manager site bookings on this sheet, for what is saved and printed from it.
    private var sheetManagerBookings: [ManagerSiteBooking] {
        let all = managerScheduleStore.managerSiteBookings
        guard OwnManagerDays.mayApply(to: all) else { return all }
        return ownSheetManagerBookings(live: livePayrollLines) ?? all
    }

    /// Whose stored timesheets this page reads for the rule, in the open company.
    private var ownSheetsReadKey: String? {
        guard let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId, let person = userStore.displayUser else { return nil }
        return OwnManagerDays.readKey(organizationId: orgId, personId: person.id, attempt: ownSheetsAttempt)
    }

    /// `ownSheetsReadKey` while the rule decides this sheet, else nil: nothing is read.
    private var ownSheetsKey: String? {
        guard OwnManagerDays.mayApply(to: managerScheduleStore.managerSiteBookings),
              OwnManagerDays.ruleDecides(lines: livePayrollLines) else { return nil }
        return ownSheetsReadKey
    }

    /// Their other timesheets have been read, or could not be, and the rule answered: Sign waits for it.
    private var ownSheetsReady: Bool {
        guard OwnManagerDays.mayApply(to: managerScheduleStore.managerSiteBookings) else { return true }
        let live = livePayrollLines
        guard OwnManagerDays.ruleDecides(lines: live) else { return true }
        return ownStoredSheets != nil && ownStoredSheets?.key == ownSheetsReadKey && ownSheetManagerBookings(live: live) != nil
    }

    private func readOwnSheets(_ key: String?) async {
        guard let key, ownStoredSheets?.key != key,
              let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId, let person = userStore.displayUser else { return }
        var documents: [StoredReportDocument]?
        do {
            documents = try await firebaseBackend.readStoredTimesheets(organizationId: orgId, userId: person.id)
        } catch {
            NSLog("OWN_TIMESHEETS_READ_FAILED error=%@", error.localizedDescription)
        }
        // Another company or person meanwhile: that page reads its own.
        guard key == ownSheetsReadKey else { return }
        ownStoredSheets = OwnStoredTimesheets(key: key, documents: documents)
    }

    /// Asks once more for timesheets that could not be read. Not while the person is signing: what they see stays.
    private func retryOwnSheets() {
        guard ownStoredSheets?.couldNotBeRead == true, ownStoredSheets?.key == ownSheetsReadKey, !isBeingSigned else { return }
        ownSheetsAttempt += 1
    }

    private func collectedLines(managerBookings: [ManagerSiteBooking]) -> [TimesheetPayrollLineItem] {
        guard let currentUser = userStore.displayUser else { return [] }
        let policy = firebaseBackend.currentOrganization?.settings.payrollTimePolicy ?? .default
        let scheduleOptions = firebaseBackend.currentOrganization?.settings.myScheduleOptions ?? MyScheduleOptions()
        let summary = TimesheetPayrollCollector.collect(
            for: currentUser,
            week: week,
            bookings: bookingStore.bookings,
            managerBookings: managerBookings,
            operatives: operativeStore.allOperatives,
            projects: projectStore.projects,
            smallWorks: projectStore.smallWorks,
            history: dayRateHistoryCollection,
            policy: policy,
            organization: firebaseBackend.currentOrganization,
            scheduleOptions: scheduleOptions,
            relatedUsers: userStore.organizationUsers
        )
        return summary.lineItems
    }

    /// RULEBOOK 1.47.0 §8 `signedTimesheetBookingChanges`: whether this signed sheet's bookings changed since it was
    /// signed (only once the whole pay run's bookings have loaded — never from a partial load).
    /// RULEBOOK 1.183.0 §8: always from every booking, never from the shorter list on the sheet.
    private var bookingChange: RulebookSignedTimesheetChange? { changeSinceSigned(live: nil) }

    /// `live`: the lines from every booking, when they are at hand.
    private func changeSinceSigned(live: [TimesheetPayrollLineItem]?) -> RulebookSignedTimesheetChange? {
        guard let currentUser = userStore.displayUser, SignedTimesheetChanges.isSigned(draft) else { return nil }
        // RULEBOOK 1.97.0: pay is compared only once the pay inputs have loaded (the signing gate).
        return SignedTimesheetChanges.change(
            draft: draft, user: currentUser, period: week, inputs: changeInputs, lines: live ?? livePayrollLines,
            payLoaded: payInputsBlockMessage == nil
        )
    }

    /// The inputs of the 1.47.0 booking comparison (and the 1.77.0 change details, which run the same comparison).
    private var changeInputs: SignedTimesheetChanges.Inputs {
        SignedTimesheetChanges.Inputs(
            bookings: bookingStore.bookings,
            managerBookings: managerScheduleStore.managerSiteBookings,
            operatives: operativeStore.allOperatives,
            projects: projectStore.projects,
            smallWorks: projectStore.smallWorks,
            organization: firebaseBackend.currentOrganization,
            users: userStore.organizationUsers,
            // The person's ids come from the operatives list too (web third review #325): wait for it.
            liveLoaded: periodBookingsState.loaded && operativesLoaded
        )
    }

    // MARK: RULEBOOK 1.77.0 §8 (owner 23 Nov, points 1, 2, 3, 5)

    /// Point 3: what changed since the person signed (`signedTimesheetChangeDetails`).
    private var clarityChangeDetails: RulebookTimesheetChangeDetails {
        guard let currentUser = userStore.displayUser else { return .empty }
        return SignedTimesheetChanges.changeDetails(
            draft: draft, user: currentUser, period: week, inputs: changeInputs, lines: livePayrollLines,
            currency: OrganizationRulebookContext.currencyCode, viewerIsReviewer: false,
            payLoaded: payInputsBlockMessage == nil
        )
    }

    /// RULEBOOK 1.100.0 §8: what the line manager changed on the person's bookings from this sheet's review
    /// (`timesheetReviewerChangesForPerson`). The person's own screen only.
    private var reviewerChangesForPerson: RulebookTimesheetChangeDetails {
        SignedTimesheetChanges.reviewerChanges(
            draft: draft, period: week, inputs: changeInputs, roster: userStore.unfoldedOrganizationUsers
        )
    }

    /// Point 2 / 5: whose turn (`timesheetNextStep`).
    private func clarityNextStep(details: RulebookTimesheetChangeDetails) -> RulebookTimesheetNextStep? {
        guard let currentUser = userStore.displayUser else { return nil }
        return CanonicalBusinessEngine.timesheetNextStep(
            sheet: TimesheetDraftStore.statusPayload(for: draft),
            viewerRole: "person",
            selfSigned: !TimesheetApprovalPolicy.requiresLineManagerCounterSign(for: currentUser),
            change: bookingChange?.scriptJSON,
            revisionDue: revisionDue.due,
            revisionDueLabel: revisionDue.label,
            revisionLabel: TimesheetDraftStore.revisionLabel(for: draft),
            personName: TimesheetClarityNames.personName(currentUser),
            lineManagerName: TimesheetClarityNames.lineManagerName(for: currentUser, roster: userStore.unfoldedOrganizationUsers),
            changedDayLabel: details.firstDayLabel,
            changedBookingCount: details.bookingRows,
            hasInvoiceDays: TimesheetClarityNames.hasInvoiceDays(currentUser, period: week.start...week.end),
            hasLineManager: TimesheetClarityNames.hasLineManager(currentUser, roster: userStore.organizationUsers)
        )
    }

    /// RULEBOOK 1.55.0 §8 `canCreateTimesheetRevision` with `writerIsSubject` — the person's own revision of this pay run
    /// (review of 1.77.0: the same check web passes as `revisionAllowed`, and its `nextRevision` names it). Nil when the
    /// sheet is not exported or the script did not answer.
    private var personRevisionCheck: RulebookTimesheetRevisionCheck? {
        guard TimesheetApprovalPolicy.isExported(draft), let currentUser = userStore.displayUser else { return nil }
        let chain = TimesheetDraftStore.latestVersionChain(for: draft, userId: currentUserId, weekStart: week.start)
        let reviewerInput: [String: Any] = [
            "writerUserId": Auth.auth().currentUser?.uid ?? currentUser.id,
            "subjectUserId": currentUser.id,
            "writerIsAdmin": currentUser.isRosterAdmin,
            "writerFormerIds": currentUser.formerUserIds,
            "writerAliasIds": TimesheetDraftStore.revisionWriterAliasIds(currentUser),
            "subjectLineManagerIds": RulebookRosterSnapshot.lineManagerIds(currentUser) ?? [],
            "roster": RulebookRosterSnapshot.roster,
        ]
        return CanonicalBusinessEngine.canCreateTimesheetRevision(reviewer: reviewerInput, chain: chain, writerIsSubject: true)
    }

    /// Point 1: the one "Correct this timesheet" entry (`timesheetCorrectionOption`).
    private var clarityCorrection: RulebookTimesheetCorrectionOption {
        guard let currentUser = userStore.displayUser else { return .none }
        let revisionCheck = personRevisionCheck
        return CanonicalBusinessEngine.timesheetCorrectionOption(
            sheet: TimesheetDraftStore.statusPayload(for: draft),
            viewerIsSubject: true,
            viewerIsReviewer: false,
            selfSigned: !TimesheetApprovalPolicy.requiresLineManagerCounterSign(for: currentUser),
            reopened: bookingChange?.reopened == true,
            // Review of 1.77.0: `canCreateTimesheetRevision(...).allowed` with `writerIsSubject`, as web.
            revisionAllowed: revisionCheck?.allowed == true,
            nextRevisionLabel: revisionCheck?.nextRevision.map { CanonicalBusinessEngine.timesheetRevisionLabel($0) } ?? revisionDue.label,
            revisionDue: revisionDue.due,
            lateExtrasAllowed: lateExtrasPermission.allowed,
            personName: TimesheetClarityNames.personName(currentUser),
            lineManagerName: TimesheetClarityNames.lineManagerName(for: currentUser, roster: userStore.unfoldedOrganizationUsers),
            hasLineManager: TimesheetClarityNames.hasLineManager(currentUser, roster: userStore.organizationUsers)
        )
    }

    /// RULEBOOK 1.90.0 §8: a reviewer's draft revision — the person is never offered Sign while it is a draft.
    private var personDraftState: RulebookTimesheetRevisionDraftState {
        CanonicalBusinessEngine.timesheetRevisionDraftState(
            sheet: TimesheetDraftStore.statusPayload(for: draft),
            viewerIsReviewer: false,
            viewerIsSubject: true,
            personName: userStore.displayUser.flatMap { TimesheetClarityNames.personName($0) },
            revisionLabel: TimesheetDraftStore.revisionLabel(for: draft)
        )
    }

    /// RULEBOOK 1.77.0 §8 (owner 23 Nov, point 1): one "Correct this timesheet" entry; it only runs the existing actions
    /// (revision → `createRevisionAndOpen`, late extras → `beginAddingExtra`). 1.90.0: shown inside the status card.
    private var personCorrectionEntry: some View {
        let correction = clarityCorrection
        return TimesheetCorrectionEntryView(option: correction, busy: isCreatingRevision) {
            switch correction.action {
            case "reviewAndSignAgain", "createRevision":
                createRevisionAndOpen()
            case "addLateExtras":
                showCorrectionExtraChoice = true
            default:
                break
            }
        }
        // RULEBOOK §2: signing is online only.
        .onlineOnly(isOnline: smartCache.isOnline)
        .confirmationDialog(correction.label, isPresented: $showCorrectionExtraChoice, titleVisibility: .visible) {
            Button("Add price work") { beginAddingExtra(.priceWork) }
            Button("Add expense") { beginAddingExtra(.expense) }
            Button("Cancel", role: .cancel) {}
        }
    }

    /// RULEBOOK 1.90.0 (owner 24 Nov, point 3): every notice as one row of the notes card.
    private var personNotices: [TimesheetNoticeRow] {
        var rows: [TimesheetNoticeRow] = []
        // RULEBOOK 1.47.0 §8: bookings changed since the person signed (`SIGNED_TIMESHEET_CHANGED_MESSAGE`).
        if mustSignAgain {
            rows.append(TimesheetNoticeRow(id: "change", tone: "amber", text: bookingChange?.message ?? CanonicalBusinessEngine.signedTimesheetChangedMessage))
        }
        // RULEBOOK 1.55.0 §8: exported and a booking changed since — the person signs an update (a revision).
        if revisionDue.due {
            rows.append(TimesheetNoticeRow(id: "due", tone: "amber", text: revisionDue.message ?? CanonicalBusinessEngine.timesheetRevisionDueMessage))
        }
        if payrollLines.contains(where: { $0.isOverlapping && !$0.isPayeDay }), let note = CanonicalBusinessEngine.overlappingBookingNote(reviewing: false) {
            rows.append(TimesheetNoticeRow(id: "overlap", tone: "amber", text: note))
        }
        if let notice = signatureRemovedNotice, notice.sheet == sheetKey, draft.operativeSignedAt == nil {
            rows.append(TimesheetNoticeRow(id: "signatureRemoved", tone: "amber", text: notice.text))
        }
        return rows
    }

    /// Point 5: Generate Invoice in the whose-turn line — the existing action, under the same test as the button lower
    /// down; nil when it may not be offered now.
    private var invoiceNextStepAction: (() -> Void)? {
        guard let currentUser = userStore.displayUser,
              TimesheetApprovalPolicy.isTimesheetFullyApproved(draft: draft, user: currentUser),
              CanonicalBusinessEngine.signedTimesheetActions(bookingChange).mayGenerateInvoice,
              bookingCheckReady, !snapshotNeedsRebuild else { return nil }
        return { beginInvoiceGeneration(for: currentUser) }
    }

    /// RULEBOOK 1.181.0 §8 (P765) `timesheetGenerateButton`: the line under a grey "Generate Timesheet".
    private func generateButtonReason(for person: AppUser, signedOff: Bool) -> String? {
        CanonicalBusinessEngine.timesheetGenerateButtonReason(
            signed: draft.operativeSignedAt != nil,
            lineManagerSigns: TimesheetApprovalPolicy.requiresLineManagerCounterSign(for: person),
            signedOff: signedOff,
            loadingText: bookingCheckReady ? nil : SignedTimesheetCheckAvailability.checkingMessage,
            beingRebuilt: snapshotNeedsRebuild,
            change: bookingChange
        )
    }

    /// The person must review and sign again (1.47.0 §8).
    private var mustSignAgain: Bool { bookingChange?.waitingForPerson == true }

    /// RULEBOOK 1.47.0 §8 (review of #234 item 5): a signed sheet's booking-change answer is ready — the whole pay run's
    /// bookings and the operatives list have loaded and the script answered. Until then nothing that a reopened sheet
    /// may not do (Generate Invoice) is offered: "not loaded" is not "unchanged".
    private var bookingCheckReady: Bool {
        guard SignedTimesheetChanges.isSigned(draft) else { return true }
        return periodBookingsState.loaded && operativesLoaded && bookingChange != nil
    }

    /// Review of #234 (B): the check cannot run right now — the bookings read failed (offline) or the operatives list
    /// stopped without finishing. The screen then says so with Retry instead of "Checking…".
    private var bookingCheckUnavailable: Bool {
        guard SignedTimesheetChanges.isSigned(draft), !bookingCheckReady else { return false }
        return SignedTimesheetCheckAvailability.unavailable(
            bookingsFailed: periodBookingsState.failed,
            operativesLoaded: operativesLoaded,
            operativesStalled: SignedTimesheetCheckAvailability.operativesStalled(
                operativeStore, organizationId: firebaseBackend.currentOrganization?.firestoreDocumentId
            )
        )
    }

    /// Retry: the pay run's bookings (a failed read is asked again), the operatives list when it stalled, and the pay
    /// inputs.
    private func retryBookingCheck() {
        ensurePeriodBookings()
        retryOwnSheets()
        if SignedTimesheetCheckAvailability.operativesStalled(
            operativeStore, organizationId: firebaseBackend.currentOrganization?.firestoreDocumentId
        ) {
            operativeStore.loadData()
        }
        Task { await loadDayRateHistory() }
    }

    /// The operatives list of the open organisation has loaded (the person's booking ids depend on it).
    private var operativesLoaded: Bool {
        guard let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId else { return false }
        return operativeStore.finishedLoadOrganizationId == orgId && !operativeStore.isLoading
    }

    /// RULEBOOK 1.47.0 §8: a reopened sheet shows (and invoices) the live bookings' figures, never its stale signed
    /// snapshot (web `draftForFigures`). 1.54.0: late extras alone never discard the snapshot — its signed figures stand,
    /// with its late rows only while still approved (`TimesheetLateExtrasSupport.draftWithCurrentLateRows`).
    private var draftForFigures: TimesheetDraft {
        guard bookingChange?.reopened == true, bookingChange?.bookingsChanged != false, draft.weeklyReportOverride != nil else {
            return TimesheetLateExtrasSupport.draftWithCurrentLateRows(draft)
        }
        var live = draft
        live.weeklyReportOverride = nil
        return live
    }

    /// Approved annual leave in this period (`timesheetLeaveLines`): information rows only.
    private var leaveLines: [CanonicalTimesheetLeaveLine] {
        guard let currentUser = userStore.displayUser else { return [] }
        return TimesheetPayrollCollector.leaveLines(
            for: currentUser,
            in: week.start...week.end,
            holidays: holidayStore.bookings,
            operatives: operativeStore.allOperatives,
            organization: firebaseBackend.currentOrganization
        )
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    Text(week.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                    // RULEBOOK 1.55.0 §8: "REV 1" on a revision.
                    if !TimesheetDraftStore.revisionLabel(for: draft).isEmpty {
                        TimesheetRevisionBadge(label: TimesheetDraftStore.revisionLabel(for: draft))
                    }
                }

                // RULEBOOK 1.77.0 §8 (owner 23 Nov, points 2, 3, 5): whose turn, what changed since signing.
                // RULEBOOK 1.90.0 (owner 24 Nov, point 5): ONE status card (whose turn, any error in red, the "Correct
                // this timesheet" entry, one help line), the changes card, then ONE notes card.
                let clarityDetails = clarityChangeDetails
                let draftState = personDraftState
                if let step = clarityNextStep(details: clarityDetails) {
                    // RULEBOOK 1.90.0 point 10: whose turn, what changed and every notice are ONE card.
                    TimesheetTopCard {
                        TimesheetNextStepCard(
                            step: step,
                            generateInvoice: invoiceNextStepAction,
                            generateInvoiceBusy: isGeneratingInvoice,
                            errorText: saveErrorMessage,
                            accessory: draftState.draft ? nil : AnyView(personCorrectionEntry),
                            help: draftState.personMessage
                        )
                        if (mustSignAgain || revisionDue.due), !clarityDetails.rows.isEmpty {
                            Divider()
                            TimesheetChangesCard(details: clarityDetails)
                        }
                        if !personNotices.isEmpty {
                            Divider()
                            TimesheetNoticesCard(notices: personNotices)
                        }
                    }
                    if !earlierVersions.isEmpty {
                        TimesheetNoticesCard(notices: [], footer: AnyView(TimesheetEarlierVersionsList(versions: earlierVersions)))
                    }
                } else {
                    if let saveErrorMessage {
                        Label(saveErrorMessage, systemImage: "exclamationmark.icloud.fill")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.red)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                            .background(Color.red.opacity(0.08))
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .accessibilityIdentifier("timesheets.saveError")
                    }
                    if !draftState.draft { personCorrectionEntry }
                    if (mustSignAgain || revisionDue.due), !clarityDetails.rows.isEmpty {
                        TimesheetChangesCard(details: clarityDetails)
                    }
                    TimesheetNoticesCard(notices: personNotices)
                    if !earlierVersions.isEmpty {
                        TimesheetNoticesCard(notices: [], footer: AnyView(TimesheetEarlierVersionsList(versions: earlierVersions)))
                    }
                }

                // RULEBOOK 1.100.0 §8: "Changed by your line manager" — the same card as "Changed since you signed".
                let reviewerChanges = reviewerChangesForPerson
                if !reviewerChanges.rows.isEmpty {
                    TimesheetChangesCard(details: reviewerChanges, identifier: "timesheets.changedByLineManager")
                }

                if managerHasSigned, TimesheetDraftAdjustments.managerAdjustmentCount(draft: draft, lines: payrollLines) > 0 {
                    TimesheetManagerAdjustmentSummaryCard(
                        draft: draft,
                        lines: payrollLines,
                        managerName: draft.managerSignedByName ?? "Line manager"
                    )
                }

                sectionHeader("This period")

                VStack(alignment: .leading, spacing: 0) {
                    // RULEBOOK 1.74.0: the ordered rows are worked out once per render (one script call), not per row.
                    let shownRows = invoiceRows
                    if shownRows.isEmpty && leaveLines.isEmpty {
                        Text("No bookings found for this payment period yet. Hours from site, office, site survey and other schedule entries will appear here automatically.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .padding(14)
                    } else {
                        ForEach(Array(shownRows.enumerated()), id: \.offset) { index, shown in
                        let row = shown.item
                        let removed = shown.shownDeclined || TimesheetDraftAdjustments.isPayrollLineRemoved(
                            line: row.payrollLine,
                            draft: draft,
                            managerHasSigned: managerHasSigned,
                            applyLiveReview: TimesheetDraftAdjustments.decisionsApply(draft)
                        )
                        let review = TimesheetDraftAdjustments.payrollReview(in: draft, lineId: row.payrollLine.id, live: row.payrollLine)
                        let decision = review?.decision ?? .approved
                        let effective = TimesheetDraftAdjustments.effectivePayrollAmount(
                            line: row.payrollLine,
                            draft: draft,
                            managerHasSigned: managerHasSigned,
                            applyLiveReview: TimesheetDraftAdjustments.decisionsApply(draft)
                        )
                        HStack(alignment: .top) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.date.organizationText(date: .abbreviated, time: .omitted))
                                    .font(.subheadline.weight(.bold))
                                    .strikethrough(removed)
                                // RULEBOOK 1.70.0 `timesheetLineDisplay`: the line's title and its own times (display only).
                                let display = CanonicalBusinessEngine.timesheetLineDisplay(
                                    jobNumber: row.jobNumber,
                                    projectName: row.projectName,
                                    details: row.details,
                                    date: row.date
                                )
                                Text(display?.title ?? "\(row.jobNumber) \(row.projectName)")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .strikethrough(removed)
                                // RULEBOOK 1.43.0 §8 `timesheetLineClockText`: the line's own clock times only (standard
                                // or overtime part); the hours and any multiplied text are on the rate line below.
                                if let clock = (display?.times).flatMap({ $0.isEmpty ? nil : $0 })
                                    ?? TimesheetPayrollCollector.lineClockLabel(row.details) {
                                    Text(clock)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .strikethrough(removed)
                                }
                                Text(timesheetHoursRateLine(for: row))
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(row.shouldHighlightRateInOrange ? Color.orange : Color.primary)
                                    .strikethrough(removed)
                                // The person's own sheet: `overlappingBookingNote(reviewing: false)`.
                                // RULEBOOK 1.90.0 (owner 24 Nov, point 3): a small chip on the line; the sentence is one row of the notes card.
                                if row.isOverlapping, let note = CanonicalBusinessEngine.overlappingBookingNote(reviewing: false) {
                                    Text("Overlaps another booking")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(PPColor.warningAmber)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(PPColor.warningAmber.opacity(0.12))
                                        .clipShape(Capsule())
                                        .accessibilityLabel(note)
                                }
                            }
                            Spacer()
                            TimesheetAdjustedAmountText(
                                original: row.amount,
                                effective: effective,
                                decision: decision,
                                managerHasSigned: managerHasSigned,
                                applyLiveReview: TimesheetDraftAdjustments.decisionsApply(draft)
                            )
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(row.isOverlapping ? PPColor.warningAmber.opacity(0.12) : Color.clear)
                        .opacity(removed ? 0.55 : 1)
                        if index < shownRows.count - 1 { Divider().padding(.horizontal, 14) }
                    }
                    }
                    if !leaveLines.isEmpty {
                        if !shownRows.isEmpty { Divider().padding(.horizontal, 14) }
                        TimesheetLeaveInfoRows(lines: leaveLines)
                    }
                    // RULEBOOK 1.22.0 §8: every figure is `CanonicalBusinessEngine.timesheetTotals` (the invoice's rows).
                    let shownTotals = ownerTotalsShown
                    let totals = shownTotals?.totals
                    HStack {
                        Text("Hours subtotal")
                            .font(.headline)
                        Spacer()
                        Text(totals.map { OrgMoney.format($0.labour) } ?? "—")
                            .font(.headline)
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 10)
                    if let totals, shownTotals?.extrasShown == true {
                        HStack {
                            Text(shownTotals?.extrasLabel ?? "Extras (price work & expenses)")
                                .font(.subheadline)
                            Spacer()
                            if let was = shownTotals?.extrasWas {
                                VStack(alignment: .trailing, spacing: 2) {
                                    Text(OrgMoney.format(was))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .strikethrough()
                                    Text(OrgMoney.format(totals.extras))
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.green)
                                }
                            } else {
                                Text(OrgMoney.format(totals.extras))
                                    .font(.subheadline.weight(.semibold))
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.top, 6)
                    }
                    Divider().padding(.horizontal, 14)
                    HStack {
                        Text("Total")
                            .font(.headline)
                        Spacer()
                        Text(totals.map { OrgMoney.format($0.total) } ?? "—")
                            .font(.title3.weight(.bold))
                        if let note = shownTotals?.note {
                            Text(note)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(14)
                }
                .background(Color(.systemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))

                paymentSummary(settings: settings)

                if !draft.priceWorkEntries.isEmpty {
                    sectionCard(title: managerHasSigned ? "Price work (after review)" : "Price Work") {
                        ForEach(draft.priceWorkEntries) { item in
                            let applies = TimesheetDraftAdjustments.decisionApplies(item.managerDecision, revised: item.managerRevisedAmount, in: draft)
                            HStack(alignment: .top) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.title)
                                        .fontWeight(.semibold)
                                        .strikethrough(applies && item.managerDecision == .declined)
                                    Text(item.details)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    // RULEBOOK 1.45.0 §8: the evidence count (`claimEvidenceCountText`) and each file.
                                    let evidenceCount = CanonicalBusinessEngine.claimEvidenceCountText(item.evidence.count)
                                    if !evidenceCount.isEmpty {
                                        Text(evidenceCount)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    ClaimEvidenceLinks(evidence: item.evidence)
                                    if let status = TimesheetDraftAdjustments.entryStatus(
                                        item.managerDecision, revised: item.managerRevisedAmount, in: draft
                                    ) {
                                        Text(status.text)
                                            .font(.caption2.weight(.bold))
                                            .foregroundStyle(status.tint)
                                    }
                                    entryActions(
                                        edit: { beginEditingEntry(.priceWork(item.id)) },
                                        delete: { deletingEntry = .priceWork(item.id) }
                                    )
                                }
                                Spacer()
                                TimesheetAdjustedAmountText(
                                    original: item.amount,
                                    effective: TimesheetDraftAdjustments.effectivePriceWorkAmount(item, managerHasSigned: managerHasSigned, applyLiveReview: applies),
                                    decision: item.managerDecision,
                                    managerHasSigned: managerHasSigned,
                                    applyLiveReview: applies
                                )
                            }
                        }
                    }
                }

                if !draft.expenseEntries.isEmpty {
                    sectionCard(title: managerHasSigned ? "Expenses (after review)" : "Expenses") {
                        ForEach(draft.expenseEntries) { item in
                            let applies = TimesheetDraftAdjustments.decisionApplies(item.managerDecision, revised: item.managerRevisedAmount, in: draft)
                            HStack(alignment: .top) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.title)
                                        .fontWeight(.semibold)
                                        .strikethrough(applies && item.managerDecision == .declined)
                                    Text(item.details)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    // RULEBOOK 1.45.0 §8: the evidence count, each file, and the older-receipt note.
                                    let evidenceCount = CanonicalBusinessEngine.claimEvidenceCountText(item.evidence.count)
                                    if !evidenceCount.isEmpty {
                                        Text(evidenceCount)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    ClaimEvidenceLinks(evidence: item.evidence, legacyReceiptName: item.receiptName)
                                    if let status = TimesheetDraftAdjustments.entryStatus(
                                        item.managerDecision, revised: item.managerRevisedAmount, in: draft
                                    ) {
                                        Text(status.text)
                                            .font(.caption2.weight(.bold))
                                            .foregroundStyle(status.tint)
                                    }
                                    entryActions(
                                        edit: { beginEditingEntry(.expense(item.id)) },
                                        delete: { deletingEntry = .expense(item.id) }
                                    )
                                }
                                Spacer()
                                TimesheetAdjustedAmountText(
                                    original: item.amount,
                                    effective: TimesheetDraftAdjustments.effectiveExpenseAmount(item, managerHasSigned: managerHasSigned, applyLiveReview: applies),
                                    decision: item.managerDecision,
                                    managerHasSigned: managerHasSigned,
                                    applyLiveReview: applies
                                )
                            }
                        }
                    }
                }

                // RULEBOOK 1.54.0 §8: price work and expenses added after the line manager signed, each with where it
                // stands (`timesheetLateExtraLabel`); edited or deleted while `timesheetOwnerCanAddLateExtras` allows.
                if let late = draft.lateExtras, !late.isEmpty {
                    sectionCard(title: "Added after sign-off") {
                        // Two stored late extras may share an id (the rulebook ignores the second); a ForEach keyed by
                        // that id would hold duplicate identities, so rows are keyed by position.
                        ForEach(Array(late.enumerated()), id: \.offset) { offset, item in
                            lateExtraOwnerRow(item, actionable: TimesheetLateExtrasSupport.isFirstWithId(late, offset: offset))
                        }
                    }
                }

                sectionHeader("Add to this timesheet")
                // RULEBOOK 1.43.0 §8 `timesheetOwnerCanAddExtras`: nothing is added to the signed entries once the line
                // manager has signed (a self-signed sheet stays open; adding asks the person to sign again). 1.54.0: from
                // then until export the buttons add a late extra instead (`timesheetOwnerCanAddLateExtras`).
                let extras = extrasPermission
                let lateExtras = lateExtrasPermission
                if !extras.allowed && lateExtras.allowed {
                    Text(CanonicalBusinessEngine.timesheetLateExtraAddConfirmMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("timesheets.lateExtrasNote")
                } else if !extras.allowed, let message = lateExtras.message ?? extras.message {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(PPColor.warningAmber)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("timesheets.extrasLocked")
                }
                HStack(spacing: 10) {
                    Button {
                        beginAddingExtra(.priceWork)
                    } label: {
                        addonTile(title: "Price Work", subtitle: "Agreed extras", symbol: "bolt.fill", tint: Color(red: 0.329, green: 0.29, blue: 0.718))
                    }
                    .accessibilityIdentifier("timesheets.priceWork")
                    .buttonStyle(.plain)
                    .disabled(!extras.allowed && !lateExtras.allowed)
                    .opacity(extras.allowed || lateExtras.allowed ? 1 : 0.5)
                    Button {
                        beginAddingExtra(.expense)
                    } label: {
                        addonTile(title: "Expenses", subtitle: "+ receipts", symbol: "sterlingsign.circle.fill", tint: Color(red: 0.706, green: 0.325, blue: 0.035))
                    }
                    .accessibilityIdentifier("timesheets.expenses")
                    .buttonStyle(.plain)
                    .disabled(!extras.allowed && !lateExtras.allowed)
                    .opacity(extras.allowed || lateExtras.allowed ? 1 : 0.5)
                }

                // RULEBOOK §8: no "note to manager" on a self-signed sheet (`timesheetSelfSigned`).
                if let user = userStore.displayUser, TimesheetApprovalPolicy.requiresLineManagerCounterSign(for: user) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Note to manager")
                            .font(.subheadline.weight(.semibold))
                        TextEditor(text: $draft.managerNote)
                            .accessibilityIdentifier("timesheets.textEditor")
                            .focused($managerNoteFocused)
                            .frame(minHeight: 74)
                            .padding(8)
                            .background(ProjectWorksRevampColors.canvas)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .onChange(of: draft.managerNote) { _, _ in _ = saveDraft() }
                    }
                    .padding(14)
                    .background(Color(.systemBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }

                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    Text(
                        (userStore.displayUser.map { TimesheetApprovalPolicy.requiresLineManagerCounterSign(for: $0) } == true)
                        ? "If you don't agree with the hours shown, contact your line manager to amend your booking schedule before signing. Agreed changes appear on a new timesheet."
                        : "If you don't agree with the hours shown, amend your booking schedule before signing. Agreed changes appear on a new timesheet."
                    )
                        .font(.footnote)
                        .foregroundStyle(ProjectWorksRevampColors.requiredPillFg)
                }
                .padding(12)
                .background(ProjectWorksRevampColors.requiredPillBg)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                // RULEBOOK 1.90.0 (owner 24 Nov, point 5): the changed / revision-due notes, the "Correct this
                // timesheet" entry and Earlier versions are in the status card and the notes card at the top.
                if bookingCheckUnavailable {
                    // Review of #234 (B): a signed sheet whose bookings cannot be read says so, with Retry.
                    PayInputsFailureBanner(message: SignedTimesheetCheckAvailability.unavailableMessage) {
                        retryBookingCheck()
                    }
                } else if let blocked = payInputsBlockMessage,
                          draft.operativeSignedAt == nil || mustSignAgain || periodBookingsState.failed {
                    PayInputsFailureBanner(message: blocked) {
                        retryBookingCheck()
                    }
                }
                if !personDraftState.personMaySign {
                    // RULEBOOK 1.90.0: a draft revision is with the line manager — never offer Sign (the rules refuse it).
                    Text(CanonicalBusinessEngine.timesheetRevisionDraftRefusedMessage)
                        .font(.footnote)
                        .foregroundStyle(ProjectWorksRevampColors.muted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("timesheets.revisionDraft.personNote")
                } else if let signed = signatureBeingSaved {
                    // RULEBOOK 1.167.0 §8: never "Signed" before it is saved.
                    VStack(spacing: 8) {
                        personSignature(signed)
                        Text("Saving…")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                    }
                } else if (draft.operativeSignedAt == nil || mustSignAgain) && payInputsBlockMessage == nil {
                    NavigationLink {
                        SignTimesheetView(
                            week: week,
                            // The page's own figures (`ownerTotalsShown`).
                            hoursAmount: ownerTotalsShown?.totals.labour ?? 0,
                            priceWorkAmount: ownerTotalsShown?.totals.priceWork ?? 0,
                            expensesAmount: ownerTotalsShown?.totals.expenses ?? 0,
                            signerName: userStore.displayUser?.fullName.isEmpty == false
                                ? (userStore.displayUser?.fullName ?? "Operative")
                                : (userStore.displayUser?.email ?? "Operative"),
                            requiresLineManagerCounterSign: userStore.displayUser.map {
                                TimesheetApprovalPolicy.requiresLineManagerCounterSign(for: $0)
                            } ?? false,
                            reviewerChanges: reviewerChangesForPerson,
                            rateMissingNote: TimesheetLinesAsSigned.rateMissingNote(payrollLines),
                            inputsReady: signingInputsReady,
                            onShown: { if signingSeen == nil { signingSeen = signingSeenNow() } },
                            onClosed: { signingSeen = nil },
                            onApprove: { signatureImageData in
                                markTimesheetSigned(signatureImageData: signatureImageData)
                            }
                        )
                    } label: {
                        Label(mustSignAgain ? "Review and sign again" : "Continue to sign", systemImage: "pencil.and.scribble")
                            .frame(maxWidth: .infinity)
                            .fontWeight(.semibold)
                            .padding(.vertical, 14)
                            .background(Color.blue)
                            .foregroundStyle(.white)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .accessibilityIdentifier("timesheets.operative")
                    .buttonStyle(.plain)
                } else if let signedAt = draft.operativeSignedAt {
                    VStack(spacing: 8) {
                        personSignature(draft)
                        Text("Signed by \(draft.operativeSignedByName ?? "Operative") on \(signedAt.organizationText(date: .abbreviated, time: .shortened))")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.green)
                            .frame(maxWidth: .infinity, alignment: .center)
                    }
                }

                if let currentUser = userStore.displayUser,
                   TimesheetApprovalPolicy.requiresLineManagerCounterSign(for: currentUser),
                   // RULEBOOK 1.54.0: late extras alone never undo the counter-signature.
                   bookingChange?.reopened != true || bookingChange?.lateExtrasOnly == true
                       || bookingChange?.signedEntriesOnly == true,
                   let managerSignedAt = draft.managerSignedAt {
                    VStack(spacing: 8) {
                        if let base64 = draft.managerSignatureImageBase64,
                           let data = Data(base64Encoded: base64),
                           let image = UIImage(data: data) {
                            Image(uiImage: image)
                                .resizable()
                                .scaledToFit()
                                .frame(height: 88)
                                .frame(maxWidth: .infinity)
                                .background(Color(.systemBackground))
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .stroke(Color(.separator), lineWidth: 0.8)
                                )
                        }
                        Text("Manager: \(draft.managerSignedByName ?? "Line manager") · \(managerSignedAt.organizationText(date: .abbreviated, time: .shortened))")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.green)
                            .frame(maxWidth: .infinity, alignment: .center)
                    }
                }

                if let currentUser = userStore.displayUser,
                   TimesheetApprovalPolicy.isTimesheetFullyApproved(draft: draft, user: currentUser),
                   // RULEBOOK 1.47.0 §8: no invoice from a reopened sheet's stale snapshot.
                   CanonicalBusinessEngine.signedTimesheetActions(bookingChange).mayGenerateInvoice {
                    InvoiceTaxIdsOption(subject: currentUser, isOn: $includeTaxIds)
                    Button {
                        beginInvoiceGeneration(for: currentUser)
                    } label: {
                        HStack {
                            Spacer()
                            if isGeneratingInvoice {
                                ProgressView().tint(.white)
                            } else {
                                Text("Generate Timesheet")
                                    .fontWeight(.semibold)
                            }
                            Spacer()
                        }
                        .padding(.vertical, 14)
                        .background(Color.green)
                        .foregroundStyle(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .accessibilityIdentifier("timesheets.generateInvoice")
                    .buttonStyle(.plain)
                    .disabled(isGeneratingInvoice || !bookingCheckReady || snapshotNeedsRebuild)
                    .opacity(bookingCheckReady && !snapshotNeedsRebuild ? 1 : 0.5)

                    if snapshotNeedsRebuild {
                        // As on the website: grey while the signed copy that was saved empty waits for its rebuild.
                        Text(generateButtonReason(for: currentUser, signedOff: true) ?? "")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .accessibilityIdentifier("timesheets.generateInvoice.rebuilding")
                    } else if !bookingCheckReady && !bookingCheckUnavailable {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text(generateButtonReason(for: currentUser, signedOff: true) ?? SignedTimesheetCheckAvailability.checkingMessage)
                        }
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .accessibilityIdentifier("timesheets.generateInvoice.checking")
                    }

                    if let invoiceErrorMessage {
                        Text(invoiceErrorMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .frame(maxWidth: .infinity, alignment: .center)
                    }
                } else {
                    // Always visible: grey until fully approved (self-sign if no LM, else manager counter-sign).
                    Text("Generate Timesheet")
                        .frame(maxWidth: .infinity)
                        .fontWeight(.semibold)
                        .padding(.vertical, 14)
                        .background(Color(.systemGray4))
                        .foregroundStyle(.secondary)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    if let currentUser = userStore.displayUser {
                        Text(generateButtonReason(for: currentUser, signedOff: false) ?? "")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .accessibilityIdentifier("timesheets.generateInvoice.reason")
                    }
                }

                if false {
                    Button("Add price work") {
                        showAddPriceWork = true
                    }
                    .accessibilityIdentifier("timesheets.addPriceWork")
                    .buttonStyle(.borderedProminent)
                    .tint(.blue)

                    Button("Add expense") {
                        showAddExpense = true
                    }
                    .accessibilityIdentifier("timesheets.addExpense")
                    .buttonStyle(.bordered)

                    if draft.operativeSignedAt == nil {
                        Button("Sign timesheet") {
                            draft.operativeSignedAt = Date()
                            if let save = saveDraft() {
                                Task { Feedback.saved(refusal: await save.value) }
                            } else if firebaseBackend.currentOrganization?.firestoreDocumentId != nil {
                                Feedback.saved(false)
                            }
                        }
                        .accessibilityIdentifier("timesheets.signTimesheet")
                        .buttonStyle(.borderedProminent)
                        .tint(.green)
                        // RULEBOOK §2: timesheet signing is online only.
                        .onlineOnly(isOnline: smartCache.isOnline)
                    } else {
                        Text("Signed on \(draft.operativeSignedAt?.organizationText(date: .abbreviated, time: .shortened) ?? "")")
                            .font(.footnote)
                            .foregroundStyle(.green)
                    }
                }
            }
            .padding(16)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("Timesheet")
        .navigationBarTitleDisplayMode(.inline)
        // RULEBOOK 1.43.0 (review r318, 3rd round): while the sheet cannot be read, only the message and Retry — no
        // blank sheet to edit, sign or add to.
        .overlay {
            if periodLoadFailed {
                TimesheetPeriodLoadFailedView { Task { await refreshDraftFromCloud() } }
            }
        }
        .onAppear {
            signingSeen = nil
            loadDraft()
        }
        .task { await loadDayRateHistory() }
        // RULEBOOK 1.43.0 §8 (review r318): the period gate re-checks (and reloads the bookings if no server answer
        // covers the period) when the app comes back to the foreground or the connection returns.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                ensurePeriodBookings()
                retryOwnSheets()
            }
        }
        .onChange(of: smartCache.isOnline) { _, online in
            if online {
                ensurePeriodBookings()
                retryOwnSheets()
            }
        }
        // RULEBOOK 1.43.0 §8 `timesheetSnapshotNeedsRebuild`: a self-signed sheet whose snapshot froze empty is rebuilt
        // from the live bookings once they have loaded (signatures unchanged), once per visit.
        .onChange(of: snapshotNeedsRebuild, initial: true) { _, needs in
            guard needs, !snapshotRebuildTried, !isEditingTimesheet,
                  let user = userStore.displayUser,
                  !TimesheetApprovalPolicy.requiresLineManagerCounterSign(for: user) else { return }
            snapshotRebuildTried = true
            saveDraft()
        }
        // RULEBOOK 1.26.0 §8 `CanonicalBusinessEngine.rateHistoryQueryPlan`: the whole collection while `privatePay` is
        // off, else this person's rows.
        .listensWhileOpen("operativeDayRateHistory", key: "operativeDayRateHistory.myTimesheet",
                          targetSuffix: firebaseBackend.rateHistoryListenSuffix, firebaseBackend: firebaseBackend,
                          query: firebaseBackend.rateHistoryListenQuery(subjectId: firebaseBackend.currentUser?.uid ?? "")) { await loadDayRateHistory() }
        // Approved leave rows read the holiday list (read only); load it when nothing is cached yet.
        .task { if holidayStore.bookings.isEmpty { await holidayStore.loadData() } }
        // Live sheet while open: a line manager's sign-off or review on web shows here. An edit sheet that is
        // open is never overwritten — the server copy loads when it closes.
        .task(id: week.start) {
            isTimesheetOnScreen = true
            listenToServerTimesheet()
        }
        // RULEBOOK 1.183.0 §8: their other timesheets, only while this pay run holds a day booked while they were a manager.
        .task(id: ownSheetsKey) { await readOwnSheets(ownSheetsKey) }
        .onDisappear {
            isTimesheetOnScreen = false
            firebaseBackend.stopTimesheetListener(key: Self.liveTimesheetKey)
        }
        // A page opened again while the signature was on its way takes it at once, also while a note is being typed (the
        // copy on this phone has the note): its next save would otherwise send the sheet without it.
        .onChange(of: signatureSaving) { _, saving in if !saving { showSignatureSavedMeanwhile() } }
        .onChange(of: isEditingTimesheet) { _, editing in
            if !editing && serverTimesheetChangedWhileEditing {
                serverTimesheetChangedWhileEditing = false
                showSignatureSavedMeanwhile()
                Task { await refreshDraftAndListen() }
            }
        }
        .confirmationDialog(
            "Re-sign required",
            isPresented: $showPostSignExtraWarning,
            titleVisibility: .visible
        ) {
            Button(pendingEntryEdit == nil ? "Accept — add anyway" : "Accept") {
                if let target = pendingEntryEdit {
                    pendingEntryEdit = nil
                    openEntryEditor(target)
                    return
                }
                // RULEBOOK 1.43.0: never once the line manager has signed (that left the sheet half signed).
                guard extrasPermission.allowed else {
                    pendingExtraMode = nil
                    saveErrorMessage = extrasPermission.message
                    return
                }
                // Only opens the form (owner 24 Dec, fault 31): the new entry's own save takes the signature off
                // (RULEBOOK 1.151.0 §8), so Cancel on the form leaves the sheet signed.
                openPendingExtraSheet()
            }
                .accessibilityIdentifier("timesheets.acceptAddAnyway")
            Button("Decline", role: .cancel) {
                pendingExtraMode = nil
                pendingEntryEdit = nil
            }
                .accessibilityIdentifier("timesheets.decline")
        } message: {
            Text(postSignWarningMessage)
        }
        .sheet(isPresented: $showPriceWorkSheet) {
            NavigationStack {
                TimesheetMoneyEntrySheet(mode: .priceWork, editing: nil as TimesheetPriceWorkEntry?, sheetDays: sheetDays) { (entry: TimesheetPriceWorkEntry) async -> String? in
                    await applyEntryChange { $0.priceWorkEntries.append(entry) }
                }
                .environmentObject(userStore)
                .environmentObject(projectStore)
                .environmentObject(firebaseBackend)
            }
        }
        .sheet(isPresented: $showExpenseSheet) {
            NavigationStack {
                TimesheetMoneyEntrySheet(mode: .expense, editing: nil as TimesheetExpenseEntry?, sheetDays: sheetDays) { (entry: TimesheetExpenseEntry) async -> String? in
                    await applyEntryChange { $0.expenseEntries.append(entry) }
                }
                .environmentObject(userStore)
                .environmentObject(projectStore)
                .environmentObject(firebaseBackend)
            }
        }
        // RULEBOOK 1.45.0 §8: Edit opens the same sheet prefilled; the entry keeps its id.
        .sheet(item: $editingPriceWorkEntry) { editing in
            NavigationStack {
                TimesheetMoneyEntrySheet(mode: .priceWork, editing: editing) { (entry: TimesheetPriceWorkEntry) async -> String? in
                    await applyEntryChange { sheet in
                        if let index = sheet.priceWorkEntries.firstIndex(where: { $0.id == entry.id }) {
                            sheet.priceWorkEntries[index] = entry
                        }
                    }
                }
                .environmentObject(userStore)
                .environmentObject(projectStore)
                .environmentObject(firebaseBackend)
            }
        }
        .sheet(item: $editingExpenseEntry) { editing in
            NavigationStack {
                TimesheetMoneyEntrySheet(mode: .expense, editing: editing) { (entry: TimesheetExpenseEntry) async -> String? in
                    await applyEntryChange { sheet in
                        if let index = sheet.expenseEntries.firstIndex(where: { $0.id == entry.id }) {
                            sheet.expenseEntries[index] = entry
                        }
                    }
                }
                .environmentObject(userStore)
                .environmentObject(projectStore)
                .environmentObject(firebaseBackend)
            }
        }
        .confirmationDialog(
            CanonicalBusinessEngine.timesheetEntryDeleteLabel,
            isPresented: Binding(get: { deletingEntry != nil }, set: { if !$0 { deletingEntry = nil } }),
            titleVisibility: .visible
        ) {
            Button(CanonicalBusinessEngine.timesheetEntryDeleteLabel, role: .destructive) {
                guard let target = deletingEntry else { return }
                deletingEntry = nil
                Task { await deleteEntry(target) }
            }
            .accessibilityIdentifier("timesheets.entry.deleteConfirm")
            Button("Cancel", role: .cancel) { deletingEntry = nil }
        } message: {
            Text(entryEditClearsSignatures || entryChangeTakesSignatureOff
                ? "\(CanonicalBusinessEngine.timesheetEntryDeleteConfirmMessage)\n\n\(postSignWarningMessage)"
                : CanonicalBusinessEngine.timesheetEntryDeleteConfirmMessage)
        }
        // RULEBOOK 1.54.0 §8: late extras — confirm, add, edit and delete (never a signature cleared).
        .confirmationDialog(
            "Added after sign-off",
            isPresented: $showLateExtraConfirm,
            titleVisibility: .visible
        ) {
            Button("Continue") { openPendingLateExtraSheet() }
                .accessibilityIdentifier("timesheets.lateExtra.confirm")
            Button("Cancel", role: .cancel) { pendingLateExtraMode = nil }
        } message: {
            Text(CanonicalBusinessEngine.timesheetLateExtraAddConfirmMessage)
        }
        .sheet(isPresented: $showLatePriceWorkSheet) {
            NavigationStack {
                TimesheetMoneyEntrySheet(mode: .priceWork, editing: nil as TimesheetPriceWorkEntry?, sheetDays: sheetDays) { (entry: TimesheetPriceWorkEntry) async -> String? in
                    let late = TimesheetLateExtrasSupport.lateExtra(from: entry, id: UUID().uuidString)
                    return await applyLateExtraChange { $0.append(late) }
                }
                .environmentObject(userStore)
                .environmentObject(projectStore)
                .environmentObject(firebaseBackend)
            }
        }
        .sheet(isPresented: $showLateExpenseSheet) {
            NavigationStack {
                TimesheetMoneyEntrySheet(mode: .expense, editing: nil as TimesheetExpenseEntry?, sheetDays: sheetDays) { (entry: TimesheetExpenseEntry) async -> String? in
                    let late = TimesheetLateExtrasSupport.lateExtra(from: entry, id: UUID().uuidString)
                    return await applyLateExtraChange { $0.append(late) }
                }
                .environmentObject(userStore)
                .environmentObject(projectStore)
                .environmentObject(firebaseBackend)
            }
        }
        .sheet(item: $editingLateExtra) { editing in
            NavigationStack {
                if editing.isPriceWork {
                    TimesheetMoneyEntrySheet(mode: .priceWork, editing: TimesheetLateExtrasSupport.priceWorkEntry(editing)) { (entry: TimesheetPriceWorkEntry) async -> String? in
                        let late = TimesheetLateExtrasSupport.lateExtra(from: entry, id: editing.id)
                        return await applyLateExtraChange { list in
                            if let index = list.firstIndex(where: { $0.id == editing.id }) { list[index] = late }
                        }
                    }
                    .environmentObject(userStore)
                    .environmentObject(projectStore)
                    .environmentObject(firebaseBackend)
                } else {
                    TimesheetMoneyEntrySheet(mode: .expense, editing: TimesheetLateExtrasSupport.expenseEntry(editing)) { (entry: TimesheetExpenseEntry) async -> String? in
                        let late = TimesheetLateExtrasSupport.lateExtra(from: entry, id: editing.id)
                        return await applyLateExtraChange { list in
                            if let index = list.firstIndex(where: { $0.id == editing.id }) { list[index] = late }
                        }
                    }
                    .environmentObject(userStore)
                    .environmentObject(projectStore)
                    .environmentObject(firebaseBackend)
                }
            }
        }
        .confirmationDialog(
            CanonicalBusinessEngine.timesheetEntryDeleteLabel,
            isPresented: Binding(get: { deletingLateExtraId != nil }, set: { if !$0 { deletingLateExtraId = nil } }),
            titleVisibility: .visible
        ) {
            Button(CanonicalBusinessEngine.timesheetEntryDeleteLabel, role: .destructive) {
                guard let id = deletingLateExtraId else { return }
                deletingLateExtraId = nil
                Task {
                    if let message = await applyLateExtraChange({ $0.removeAll { $0.id == id } }) {
                        saveErrorMessage = message
                    }
                }
            }
            .accessibilityIdentifier("timesheets.lateExtra.deleteConfirm")
            Button("Cancel", role: .cancel) { deletingLateExtraId = nil }
        } message: {
            Text(CanonicalBusinessEngine.timesheetEntryDeleteConfirmMessage)
        }
        .sheet(isPresented: $showInvoiceUTRWarning) {
            InvoiceUTRBlankWarningSheet(
                onBack: { showInvoiceUTRWarning = false },
                onAccept: {
                    showInvoiceUTRWarning = false
                    Task { await runInvoiceGeneration() }
                }
            )
        }
        .sheet(isPresented: $showInvoiceSuccess) {
            if let generatedInvoiceURL {
                InvoiceGeneratedSuccessSheet(pdfURL: generatedInvoiceURL) {
                    showInvoiceSuccess = false
                    self.generatedInvoiceURL = nil
                }
            }
        }
    }

    private func beginInvoiceGeneration(for user: AppUser) {
        invoiceErrorMessage = nil
        Task {
            invoiceTaxIds = await InvoicePDFGenerationSupport.taxIdsForExport(subject: user, requested: includeTaxIds, userStore: userStore)
            if InvoicePDFGenerationSupport.shouldWarnBlankUTR(requested: includeTaxIds, taxIds: invoiceTaxIds) {
                showInvoiceUTRWarning = true
            } else {
                await runInvoiceGeneration()
            }
        }
    }

    private func runInvoiceGeneration() async {
        guard !isGeneratingInvoice else { return }
        await MainActor.run { isGeneratingInvoice = true; invoiceErrorMessage = nil }
        defer { Task { await MainActor.run { isGeneratingInvoice = false } } }

        if payInputsState != .loaded {
            await loadDayRateHistory()
        }
        if let blocked = payInputsBlockMessage {
            await MainActor.run { invoiceErrorMessage = blocked }
            return
        }
        // RULEBOOK 1.47.0 §8 `signedTimesheetActions(change).mayGenerateInvoice`: never invoice a reopened sheet, and
        // never before the check could run (review of #234 item 5).
        if !bookingCheckReady {
            await MainActor.run { invoiceErrorMessage = (bookingCheckUnavailable ? SignedTimesheetCheckAvailability.unavailableMessage : "Still checking the bookings on this timesheet. Try again in a moment.") }
            return
        }
        if !CanonicalBusinessEngine.signedTimesheetActions(bookingChange).mayGenerateInvoice {
            // RULEBOOK 1.54.0 §8: no invoice while late extras wait for the line manager (`timesheetChangesWithLateExtras`).
            let message = bookingChange?.signedEntriesOnly == true
                ? CanonicalBusinessEngine.timesheetSignedEntriesChangedPersonMessage
                : bookingChange?.lateExtrasOnly == true
                ? CanonicalBusinessEngine.timesheetLateExtraWaitingLabel
                // RULEBOOK 1.97.0: the rulebook's own text (the pay text when only pay changed).
                : bookingChange?.message ?? CanonicalBusinessEngine.signedTimesheetChangedMessage
            await MainActor.run { invoiceErrorMessage = message }
            return
        }

        let pdfURL = await InvoicePDFGenerationSupport.generatePDF(
            period: weekInvoicePeriod,
            settings: settings,
            firebaseBackend: firebaseBackend,
            userStore: userStore,
            bookingStore: bookingStore,
            operativeStore: operativeStore,
            projectStore: projectStore,
            managerScheduleStore: managerScheduleStore,
            // RULEBOOK 1.183.0 §8: the days on the sheet, when the rule decides them.
            sheetManagerBookings: ownSheetsKey == nil ? nil : sheetManagerBookings,
            dayRateHistoryCollection: dayRateHistoryCollection,
            taxIds: invoiceTaxIds
        )

        await MainActor.run {
            if let pdfURL {
                generatedInvoiceURL = pdfURL
                showInvoiceSuccess = true
            } else {
                invoiceErrorMessage = "Failed to generate the timesheet PDF."
            }
        }
    }

    /// Point 147 (26 Dec): the website's one sentence, for adding, changing and deleting alike (`timesheetEntryChangeWarning`).
    private var postSignWarningMessage: String {
        let selfSigned = userStore.displayUser.map { !TimesheetApprovalPolicy.requiresLineManagerCounterSign(for: $0) } ?? false
        return TimesheetOwnerChange.warning(signatureBeingSaved ?? draft, selfSigned: selfSigned)
            ?? CanonicalBusinessEngine.timesheetEntryChangeClearsSignatureMessage
    }

    /// RULEBOOK 1.43.0 §8 `timesheetOwnerCanAddExtras(sheet, { selfSigned: timesheetSelfSigned })`: whether the person
    /// may still add price work or expenses (not once their line manager has signed, nor on their own exported one).
    private var extrasPermission: RulebookTimesheetExtrasPermission {
        let selfSigned = userStore.displayUser.map { !TimesheetApprovalPolicy.requiresLineManagerCounterSign(for: $0) } ?? false
        return CanonicalBusinessEngine.timesheetOwnerCanAddExtras(
            managerSignedAt: draft.managerSignedAt,
            approvedAt: draft.approvedAt,
            exportedAt: draft.exportedAt,
            invoiceGeneratedAt: draft.invoiceGeneratedAt,
            selfSigned: selfSigned,
            revision: draft.revision
        )
    }

    /// RULEBOOK 1.54.0 §8 `timesheetOwnerCanAddLateExtras(sheet, { selfSigned })`: late extras only once the line manager
    /// has signed and until the stored `exportedAt` is set (`TIMESHEET_EXPORTED_EXTRAS_MESSAGE`).
    private var lateExtrasPermission: RulebookTimesheetExtrasPermission {
        let selfSigned = userStore.displayUser.map { !TimesheetApprovalPolicy.requiresLineManagerCounterSign(for: $0) } ?? false
        return CanonicalBusinessEngine.timesheetOwnerCanAddLateExtras(
            managerSignedAt: draft.managerSignedAt,
            approvedAt: draft.approvedAt,
            exportedAt: draft.exportedAt,
            exportedAtStored: draft.exportedAtStored,
            selfSigned: selfSigned,
            revision: draft.revision
        )
    }

    /// One late extra on the person's own sheet: what it is, its label (`timesheetLateExtraLabel`) and, while allowed,
    /// Edit / Delete. A late extra pays only once approved, so no amount is shown as paid until then.
    @ViewBuilder
    /// `actionable` false: a later row sharing an earlier row's id (the rulebook ignores it). Edit and Delete act by id,
    /// so they would change the first row; the row offers neither.
    private func lateExtraOwnerRow(_ item: TimesheetLateExtra, actionable: Bool) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .fontWeight(.semibold)
                    .strikethrough(item.lateState == "declined")
                Text(item.isPriceWork ? "Price work · \(CanonicalBusinessEngine.priceWorkJobNumberText(item.jobNumber))" : "Expense · \(item.jobNumber.isEmpty ? "—" : item.jobNumber)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                let evidenceCount = CanonicalBusinessEngine.claimEvidenceCountText(item.evidence.count)
                if !evidenceCount.isEmpty {
                    Text(evidenceCount)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                ClaimEvidenceLinks(evidence: item.evidence, legacyReceiptName: item.receiptName)
                if let label = CanonicalBusinessEngine.timesheetLateExtraLabel(state: item.lateState ?? "pending", reason: item.lateReason) {
                    Text(lateExtraLabelText(label, item: item))
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(item.lateState == "approved" ? Color.green : PPColor.warningAmber)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("timesheets.lateExtra.label")
                }
                if lateExtrasPermission.allowed && actionable {
                    HStack(spacing: 16) {
                        Button(CanonicalBusinessEngine.timesheetEntryEditLabel) { editingLateExtra = item }
                            .font(.caption.weight(.semibold))
                            .accessibilityIdentifier("timesheets.lateExtra.edit")
                        Button(CanonicalBusinessEngine.timesheetEntryDeleteLabel, role: .destructive) { deletingLateExtraId = item.id }
                            .font(.caption.weight(.semibold))
                            .accessibilityIdentifier("timesheets.lateExtra.delete")
                    }
                    .buttonStyle(.borderless)
                    .padding(.top, 2)
                }
            }
            Spacer()
            Text(OrgMoney.format(item.amount))
                .fontWeight(.semibold)
                .foregroundStyle(item.lateState == "approved" ? Color.primary : Color.secondary)
        }
    }

    /// RULEBOOK 1.98.0 §8: a late extra edited after approval (`stale-review`) shows, beside its label, the amount the
    /// signed copy still pays (`timesheetLateExtraSignedAmount`), never £0.
    private func lateExtraLabelText(_ label: String, item: TimesheetLateExtra) -> String {
        guard item.lateState == "pending", item.lateReason == "stale-review",
              let signed = CanonicalBusinessEngine.timesheetLateExtraSignedAmount(
                  sheet: TimesheetLateExtrasSupport.rulebookSheet(draft),
                  id: item.id
              ) else { return label }
        return "\(label) · \(OrgMoney.format(signed))"
    }

    /// Opens the add sheet for a late extra once the person confirmed.
    private func openPendingLateExtraSheet() {
        switch pendingLateExtraMode {
        case .priceWork: showLatePriceWorkSheet = true
        case .expense: showLateExpenseSheet = true
        case .none: break
        }
        pendingLateExtraMode = nil
    }

    /// Adds, replaces or removes one late extra and saves (the signed entries are never touched).
    private func applyLateExtraChange(_ change: @escaping (inout [TimesheetLateExtra]) -> Void) async -> String? {
        guard lateExtrasPermission.allowed else { return lateExtrasPermission.message ?? CanonicalBusinessEngine.timesheetExportedExtrasMessage }
        // Merge with main (1.54): no named sound for late extras; the save haptic follows the save's answer.
        let message = await applyEntryChangeSaving(lateExtra: true) { sheet in
            var late = sheet.lateExtras ?? []
            change(&late)
            sheet.lateExtras = late
        }
        Feedback.saved(refusal: message)
        return message
    }

    private func beginAddingExtra(_ mode: TimesheetExtraMode) {
        // RULEBOOK 1.43.0: no add control and no signature cleared once the line manager has signed.
        let extras = extrasPermission
        guard extras.allowed else {
            // RULEBOOK 1.54.0 §8: after the line manager signed (until export) the person adds a late extra, after the
            // confirm (`TIMESHEET_LATE_EXTRA_ADD_CONFIRM_MESSAGE`). No signature is ever cleared.
            if lateExtrasPermission.allowed {
                pendingLateExtraMode = mode
                showLateExtraConfirm = true
                return
            }
            saveErrorMessage = lateExtrasPermission.message ?? extras.message
            return
        }
        pendingEntryEdit = nil
        pendingExtraMode = mode
        // RULEBOOK 1.151.0 §8 (owner decision 23 Dec): the screen says so before a change that takes the signature off.
        if signedSheetFullyApproved || entryChangeTakesSignatureOff {
            showPostSignExtraWarning = true
            return
        }
        openPendingExtraSheet()
    }

    private var signedSheetFullyApproved: Bool {
        guard let user = userStore.displayUser, draft.operativeSignedAt != nil else { return false }
        return TimesheetApprovalPolicy.isTimesheetFullyApproved(draft: draft, user: user)
    }

    /// Changing an entry would take a signature off: the person's or, on a self-signed person's older sheet, only the
    /// earlier line manager's.
    private var entryChangeTakesSignatureOff: Bool {
        let selfSigned = userStore.displayUser.map { !TimesheetApprovalPolicy.requiresLineManagerCounterSign(for: $0) } ?? false
        // One being saved counts: the change waits for it, then takes it off.
        return TimesheetOwnerChange.takesSignatureOff(signatureBeingSaved ?? draft, selfSigned: selfSigned)
    }

    /// Edit on one of the person's entries: on a signed sheet the same warning as for adding comes first.
    private func beginEditingEntry(_ target: TimesheetEntryTarget) {
        guard entryChangeTakesSignatureOff else {
            openEntryEditor(target)
            return
        }
        pendingExtraMode = nil
        pendingEntryEdit = target
        showPostSignExtraWarning = true
    }

    private func openEntryEditor(_ target: TimesheetEntryTarget) {
        switch target {
        case .priceWork(let id): editingPriceWorkEntry = draft.priceWorkEntries.first { $0.id == id }
        case .expense(let id): editingExpenseEntry = draft.expenseEntries.first { $0.id == id }
        }
    }

    private func openPendingExtraSheet() {
        switch pendingExtraMode {
        case .priceWork:
            showPriceWorkSheet = true
        case .expense:
            showExpenseSheet = true
        case .none:
            break
        }
        pendingExtraMode = nil
    }

    @ViewBuilder
    private func metricChip(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.subheadline.weight(.bold))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color.blue.opacity(0.07))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    @ViewBuilder
    private func addonTile(title: String, subtitle: String, symbol: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 36, height: 36)
                .background(tint.opacity(0.16))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            Text(title)
                .font(.subheadline.weight(.bold))
                .foregroundStyle(.primary)
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(ProjectWorksRevampColors.surface)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(ProjectWorksRevampColors.border, lineWidth: 0.5)
        )
    }

    @ViewBuilder
    private func sectionHeader(_ value: String) -> some View {
        Text(value)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(ProjectWorksRevampColors.muted)
            .textCase(.uppercase)
            .tracking(0.4)
    }

    @ViewBuilder
    private func paymentSummary(settings: OrganizationInvoicingSettings) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Payment Runs and Payouts")
                .font(.headline)
            if settings.paymentRunMode == .dateRanges {
                ForEach(Array(settings.normalizedRanges.enumerated()), id: \.element.id) { index, range in
                    Text("• Run: \(range.startDay) - \(range.endDay)")
                        .font(.subheadline)
                    if let payout = interleavedPayoutLine(settings: settings, runIndex: index) {
                        Text(payout)
                            .font(.subheadline)
                    }
                }
            } else {
                Text("• \(settings.recurringRunDisplaySummary)")
                    .font(.subheadline)
                if let payout = interleavedPayoutLine(settings: settings, runIndex: 0) {
                    Text(payout)
                        .font(.subheadline)
                }
            }
            if !settings.normalizedUserNote.isEmpty {
                Divider()
                Text("Note")
                    .font(.subheadline.weight(.semibold))
                Text(settings.normalizedUserNote)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Color(.systemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color(.separator), lineWidth: 0.5)
        )
    }

    private func interleavedPayoutLine(settings: OrganizationInvoicingSettings, runIndex: Int) -> String? {
        if settings.paymentDateMode == .specificDates {
            let dates = settings.normalizedPaymentDates
            guard runIndex < dates.count else { return nil }
            return "• Payout day \(dates[runIndex])"
        }
        return "• Payout every \(settings.recurringPaymentDay.title)"
    }

    @ViewBuilder
    private func sectionCard<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.headline)
            content()
        }
        .padding(14)
        .background(ProjectWorksRevampColors.surface)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(ProjectWorksRevampColors.border, lineWidth: 0.5)
        )
    }

    /// The person's drawn signature on `sheet`.
    @ViewBuilder
    private func personSignature(_ sheet: TimesheetDraft) -> some View {
        if let base64 = sheet.operativeSignatureImageBase64,
           let data = Data(base64Encoded: base64),
           let image = UIImage(data: data) {
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(height: 88)
                .frame(maxWidth: .infinity)
                .background(Color(.systemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Color(.separator), lineWidth: 0.8)
                )
        }
    }

    private func loadDraft() {
        draft = TimesheetDraftStore.load(userId: currentUserId, weekStart: week.start)
        // The sign page closes while the signature is being saved: the sheet is read again when that save has answered.
        guard !signatureSaving else {
            serverTimesheetChangedWhileEditing = true
            // A page opened again meanwhile is told too why it was not saved.
            Task { if let refusal = await signatureSaves.answer(for: sheetKey)?.value { saveErrorMessage = refusal } }
            return
        }
        Task { await refreshDraftFromCloud() }
    }

    /// Everything the figures being signed are read from has loaded: the sheet, the pay run's bookings, the pay inputs, the
    /// people, the operatives list and, with days booked while they were a manager, their other timesheets (1.183.0).
    private var signingInputsReady: Bool {
        sheetReads == 0 && payInputsBlockMessage == nil && operativesLoaded && RulebookRosterSnapshot.hasLoaded && ownSheetsReady
    }

    /// The sheet and the bookings behind its labour lines as they are on the page now.
    private func signingSeenNow() -> TimesheetSigningSeen? {
        SignedTimesheetChanges.record(
            lines: payrollLines,
            bookings: bookingStore.bookings,
            managerBookings: managerScheduleStore.managerSiteBookings
        ).map { TimesheetSigningSeen(sheet: draft, bookings: $0) }
    }

    /// RULEBOOK 1.74.0 §13 (owner report 23 Nov): one tap = one signature = one "needs sign-off" notice. True while a
    /// signature is being saved; a second press is ignored (web refuses a second sign press while the first saves).
    private var signatureSaving: Bool { signatureBeingSaved != nil }

    private var signatureBeingSaved: TimesheetDraft? { signatureSaves.signed(for: sheetKey) }

    private var sheetKey: String? { TimesheetDraftStore.key(userId: currentUserId, weekStart: week.start) }

    /// The signature was saved for a page that was left: this one shows it at once.
    private func showSignatureSavedMeanwhile() {
        let onPhone = TimesheetDraftStore.load(userId: currentUserId, weekStart: week.start)
        if let signedAt = onPhone.operativeSignedAt, signedAt != draft.operativeSignedAt { draft = onPhone }
    }

    /// The figures the person is signing for stay on the page as they are.
    private var isBeingSigned: Bool { signingSeen != nil || signatureSaving }

    private static let liveTimesheetKey = "timesheet.owner"

    /// An add / edit sheet or the re-sign prompt is open, or the sheet is being signed: the person may be part-way through a
    /// change.
    private var isEditingTimesheet: Bool {
        showAddExpense || showAddPriceWork || showPriceWorkSheet || showExpenseSheet || showPostSignExtraWarning
            || showLateExtraConfirm || showLatePriceWorkSheet || showLateExpenseSheet || editingLateExtra != nil
            || managerNoteFocused || isBeingSigned || sendingHeldChange
    }

    private func listenToServerTimesheet() {
        guard let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId else { return }
        firebaseBackend.listenTimesheetState(
            key: Self.liveTimesheetKey,
            organizationId: orgId,
            userId: currentUserId,
            weekStart: week.start,
            // RULEBOOK 1.55.0 §8: the version loaded (a revision once one exists), never also the frozen original.
            documentId: draft.versionDocumentId
        ) {
            if isEditingTimesheet {
                serverTimesheetChangedWhileEditing = true
            } else {
                Task { await refreshDraftAndListen() }
            }
        }
    }

    /// The page may show another version after a reload (a revision started or taken back), so it listens again to that one.
    private func refreshDraftAndListen() async {
        await refreshDraftFromCloud()
        if isTimesheetOnScreen { listenToServerTimesheet() }
    }

    private func markTimesheetSigned(signatureImageData: Data) {
        // RULEBOOK 1.74.0 §13: a signature already being saved, or a sheet already signed that is not asking to be
        // signed again, is never signed (or notified) twice.
        guard !signatureSaving else { return }
        // RULEBOOK 1.90.0: a draft revision is with the line manager — never signed by the person.
        if !personDraftState.personMaySign {
            saveErrorMessage = CanonicalBusinessEngine.timesheetRevisionDraftRefusedMessage
            return
        }
        if draft.operativeSignedAt != nil && !mustSignAgain {
            // Review of #276: an already-signed sheet whose booking check has not answered yet (bookings not loaded, or
            // the script did not answer) is never signed again silently — say so, nothing is signed.
            if bookingChange == nil {
                saveErrorMessage = TimesheetWeeklyReportOverrideBuilder.rulebookCheckFailedMessage
                Feedback.play(.actionRefused)
            }
            return
        }
        // RULEBOOK 1.43.0 §8 (review r318): signing re-checks the period's bookings (reloads them when no server answer
        // covers the period), as the counter-signature does.
        ensurePeriodBookings()
        // Nothing is signed (or frozen) until pay can be worked out from loaded inputs.
        if let blocked = payInputsBlockMessage {
            saveErrorMessage = blocked
            Feedback.play(.actionRefused)
            return
        }
        // RULEBOOK 1.47.0 §8: what the person signs is recorded only once every input has loaded (the roster and the
        // operatives list too).
        guard RulebookRosterSnapshot.hasLoaded, operativesLoaded else {
            saveErrorMessage = TimesheetDraftStore.rosterNotLoadedMessage
            Feedback.play(.actionRefused)
            return
        }
        // RULEBOOK 1.183.0 §8: their other timesheets have not answered yet, so the days on this one are not known.
        guard ownSheetsReady else {
            saveErrorMessage = SignedTimesheetCheckAvailability.checkingMessage
            Feedback.play(.actionRefused)
            return
        }
        // RULEBOOK 1.167.0 §8: what they were shown when they opened the sheet to sign it, else what is on the page now.
        guard let seen = signingSeen ?? signingSeenNow() else {
            saveErrorMessage = TimesheetWeeklyReportOverrideBuilder.rulebookCheckFailedMessage
            Feedback.play(.actionRefused)
            return
        }
        let signedByName = userStore.displayUser?.fullName.isEmpty == false
            ? (userStore.displayUser?.fullName ?? "")
            : (userStore.displayUser?.email ?? "")
        // RULEBOOK 1.47.0 §8: a sheet reopened by a booking change rebuilds its snapshot from the live bookings when
        // this signature completes it (self-signed; with a line manager the counter-signature rebuilds it).
        let rebuild = CanonicalBusinessEngine.signedTimesheetActions(bookingChange).rebuildSnapshot
        // The page keeps the sheet as it is until the signature is saved.
        var next = draft
        guard TimesheetDraftStore.applySignOff(
            to: &next,
            role: "operative",
            signedAt: Date(),
            signedByName: signedByName,
            signedByUserId: userStore.displayUser?.id,
            signatureImageBase64: signatureImageData.base64EncodedString()
        ) else {
            Feedback.play(.actionRefused)
            return
        }
        // RULEBOOK 1.47.0 §8 `signedTimesheetBookingRecord`: the bookings this signature covers, from the lines shown.
        // RULEBOOK 1.167.0 §8: compared with the ones they were shown (`seen`) when it is saved. The bookings this page
        // already holds, as on web: signing never waits for them to be read again.
        guard SignedTimesheetChanges.stampSignedBookings(
            on: &next,
            lines: payrollLines,
            bookings: bookingStore.bookings,
            managerBookings: managerScheduleStore.managerSiteBookings
        ) else {
            saveErrorMessage = TimesheetWeeklyReportOverrideBuilder.rulebookCheckFailedMessage
            Feedback.play(.actionRefused)
            return
        }
        if let current = userStore.displayUser {
            TimesheetApprovalPolicy.applySelfApprovalIfNoLineManager(draft: &next, user: current)
        }
        // RULEBOOK 1.76.0 (review of #278): the person's signature is the signing that refreshes the signed money rows
        // (a self-signed sheet; with a line manager the owner never writes the snapshot).
        if let refusal = prepareForSave(&next, rebuildSnapshot: rebuild, refreshSignedMoney: true) {
            saveErrorMessage = refusal
            Feedback.play(.actionRefused)
            return
        }
        guard let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId,
              let key = TimesheetDraftStore.key(userId: currentUserId, weekStart: week.start, organizationId: orgId) else {
            saveErrorMessage = TimesheetWeeklyReportOverrideBuilder.rulebookCheckFailedMessage
            Feedback.play(.actionRefused)
            return
        }
        let signed = next
        let answer = Task { await saveSignature(signed, for: key, seen: seen, organizationId: orgId) }
        signatureSaves.begin(signed, for: key, answer: answer)
        Task { @MainActor in
            let refusal = await answer.value
            Feedback.play(FeedbackDecision.event(refusal: refusal, success: .timesheetSigned))
            guard refusal == nil, let current = userStore.displayUser,
                  TimesheetApprovalPolicy.requiresLineManagerCounterSign(for: current) else { return }
            // `timesheetSubmittedRecipients(subject, roster)`: active line managers, else the admins; never the owner.
            let weekStart = week.start
            // RULEBOOK 1.60.1: this signature (REV and instant, read from the signed draft) keys its notice.
            let signature = TimesheetSignatureNotices.ownerSigned(signed)
            await notificationService.notifyTimesheetSubmitted(
                signedByUser: current,
                weekStart: weekStart,
                signature: signature
            )
        }
    }

    /// Saves the person's signature: `signed` is the sheet as it was on the page when they pressed Sign, with it.
    /// RULEBOOK 1.167.0 §8: `timesheetSavePlan` refuses it when a booking, an entry or a decision is not what they were shown
    /// (`seen`). Only once it is saved is the sheet on the page, and the copy on this phone, signed. Returns why it was not
    /// saved, else nil.
    private func saveSignature(
        _ signed: TimesheetDraft, for key: String, seen: TimesheetSigningSeen, organizationId: String
    ) async -> String? {
        let userId = currentUserId
        // A change they made a moment ago is saved first, so the signature is judged against it and not refused for it.
        for save in ownSaves { _ = await save.value }
        ownSaves = []
        let refusal = await send(signed, organizationId: organizationId, signing: seen).value
        let after = signatureSaves.end(
            for: key,
            saved: refusal == nil,
            onPhone: TimesheetDraftStore.load(userId: userId, weekStart: week.start, organizationId: organizationId)
        )
        if let page = after.page {
            draft = page
            TimesheetDraftStore.save(
                page, userId: userId, weekStart: week.start, weekEnd: week.end, organizationId: organizationId
            )
        }
        saveErrorMessage = refusal
        // The sheet as it is stored now is read next: signed, or with the figures to check.
        serverTimesheetChangedWhileEditing = true
        if after.sendsHeldChange,
           organizationIdsMatch(firebaseBackend.currentOrganization?.firestoreDocumentId, organizationId),
           let save = saveDraft() {
            sendingHeldChange = true
            Task {
                // The note's own save clears the message; why the signature was refused still stands.
                if await save.value == nil, let refusal { saveErrorMessage = refusal }
                sendingHeldChange = false
            }
        }
        return refusal
    }

    /// RULEBOOK 1.45.0 §8 `canEditTimesheetEntry(sheet, { viewerIsOwner, selfSigned })`: the owner edits or deletes a
    /// price work or expense entry only while they may add one (never once the line manager has signed).
    private var entryEditPermission: RulebookTimesheetExtrasPermission {
        let selfSigned = userStore.displayUser.map { !TimesheetApprovalPolicy.requiresLineManagerCounterSign(for: $0) } ?? false
        return CanonicalBusinessEngine.canEditTimesheetEntry(
            managerSignedAt: draft.managerSignedAt,
            approvedAt: draft.approvedAt,
            exportedAt: draft.exportedAt,
            invoiceGeneratedAt: draft.invoiceGeneratedAt,
            viewerIsOwner: true,
            selfSigned: selfSigned,
            revision: draft.revision
        )
    }

    /// A signed self-signed sheet asks the person to sign again after an edit or delete, as adding does.
    private var entryEditClearsSignatures: Bool {
        draft.operativeSignedAt != nil
    }

    /// Edit / Delete on one owner entry row (only when `canEditTimesheetEntry` allows).
    @ViewBuilder
    private func entryActions(edit: @escaping () -> Void, delete: @escaping () -> Void) -> some View {
        if entryEditPermission.allowed {
            HStack(spacing: 16) {
                Button(CanonicalBusinessEngine.timesheetEntryEditLabel, action: edit)
                    .font(.caption.weight(.semibold))
                    .accessibilityIdentifier("timesheets.entry.edit")
                Button(CanonicalBusinessEngine.timesheetEntryDeleteLabel, role: .destructive, action: delete)
                    .font(.caption.weight(.semibold))
                    .accessibilityIdentifier("timesheets.entry.delete")
            }
            .buttonStyle(.borderless)
            .padding(.top, 2)
        }
    }

    private func deleteEntry(_ target: TimesheetEntryTarget) async {
        if let message = await applyEntryChange({ sheet in
            switch target {
            case .priceWork(let id): sheet.priceWorkEntries.removeAll { $0.id == id }
            case .expense(let id): sheet.expenseEntries.removeAll { $0.id == id }
            }
        }) {
            saveErrorMessage = message
        }
    }

    /// Applies an entry change, saves the sheet and waits for the save. On a refusal the sheet goes back to how it was
    /// and the message is returned (the entry sheet then discards any file it just uploaded). Plays the feedback for
    /// the save (guide §4 `timesheetSaved`, or `actionRefused`).
    private func applyEntryChange(_ change: (inout TimesheetDraft) -> Void) async -> String? {
        let message = await applyEntryChangeSaving(change)
        Feedback.play(FeedbackDecision.event(refusal: message, success: .timesheetSaved))
        return message
    }

    private func applyEntryChangeSaving(
        lateExtra: Bool = false,
        _ change: (inout TimesheetDraft) -> Void
    ) async -> String? {
        // A signature being saved has its answer first: the change is made to the sheet that leaves.
        _ = await signatureSaves.answer(for: sheetKey)?.value
        guard !periodLoadFailed else { return TimesheetDraftStore.periodReadFailedMessage }
        let previous = draft
        if lateExtra {
            change(&draft)
        } else {
            // RULEBOOK 1.151.0 §8 (owner decision 23 Dec) `timesheetOwnerEntriesNext`: adding price work or an expense takes
            // the signature off too, as an edit or delete does. A late extra never does (1.54.0).
            let selfSigned = userStore.displayUser.map { !TimesheetApprovalPolicy.requiresLineManagerCounterSign(for: $0) } ?? false
            guard let next = TimesheetOwnerChange.applying(
                change, to: previous, selfSigned: selfSigned
            ) else { return TimesheetWeeklyReportOverrideBuilder.rulebookCheckFailedMessage }
            draft = next
        }
        guard let task = saveDraft() else { return saveErrorMessage }
        let message = await task.value
        if let message {
            // A later save took its place: the page was read again since this press and stays as it is.
            guard message != TimesheetSaveOrder.tookTooLongMessage else { return message }
            draft = previous
            TimesheetDraftStore.save(previous, userId: currentUserId, weekStart: week.start, weekEnd: week.end)
            return message
        }
        return nil
    }

    /// Saves the sheet on the page. RULEBOOK 1.167.0 §8: while the person's signature is being saved nothing else is sent, so
    /// no other save can carry it unchecked. What they typed meanwhile stays on this phone and goes once the signature has
    /// its answer (`saveSignature`).
    @discardableResult
    private func saveDraft() -> Task<String?, Never>? {
        guard !signatureSaves.holdsBack(for: sheetKey) else {
            TimesheetDraftStore.save(draft, userId: currentUserId, weekStart: week.start, weekEnd: week.end)
            return nil
        }
        if let refusal = prepareForSave(&draft) {
            saveErrorMessage = refusal
            return nil
        }
        TimesheetDraftStore.save(draft, userId: currentUserId, weekStart: week.start, weekEnd: week.end)
        guard let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId else { return nil }
        return send(draft, organizationId: orgId)
    }

    /// The checks before `sheet` is saved, and its signed copy when this save completes it. Returns why it may not be saved,
    /// else nil.
    private func prepareForSave(
        _ sheet: inout TimesheetDraft,
        rebuildSnapshot: Bool = false,
        refreshSignedMoney: Bool = false
    ) -> String? {
        // RULEBOOK 1.43.0 (review r318, 2nd round): nothing is saved while the period's sheet could not be read.
        guard !periodLoadFailed else { return TimesheetDraftStore.periodReadFailedMessage }
        // A signature that completes the sheet never saves without its snapshot: while pay inputs (bookings, history or
        // the pay-profile overlays) are not ready, the save is refused rather than saved unfrozen.
        if let current = userStore.displayUser,
           let refusal = TimesheetWeeklyReportOverrideBuilder.saveRefusalWhilePayInputsBlocked(
               draft: sheet,
               user: current,
               writerIsReviewer: TimesheetApprovalPolicy.writerIsReviewer(
                   writerId: current.id,
                   writer: current,
                   subjectUserId: current.id,
                   subject: current
               ),
               blockMessage: payInputsBlockMessage,
               rebuildSnapshot: rebuildSnapshot
           ) {
            return refusal
        }
        // The agreed snapshot is never frozen from inputs that did not load (`PayInputsLoad`).
        if let current = userStore.displayUser, payInputsBlockMessage == nil || sheet.weeklyReportOverride != nil {
            // The owner's own save: with a line manager it never builds the approved snapshot.
            // RULEBOOK 1.46.0: a snapshot the rulebook could not check is never saved (fail closed).
            return TimesheetWeeklyReportOverrideBuilder.applyIfFullyApproved(
                to: &sheet,
                user: current,
                week: week,
                bookings: bookingStore.bookings,
                managerBookings: sheetManagerBookings,
                operatives: operativeStore.allOperatives,
                projects: projectStore.projects,
                smallWorks: projectStore.smallWorks,
                history: dayRateHistoryCollection,
                policy: firebaseBackend.currentOrganization?.settings.payrollTimePolicy ?? .default,
                organization: firebaseBackend.currentOrganization,
                scheduleOptions: firebaseBackend.currentOrganization?.settings.myScheduleOptions ?? MyScheduleOptions(),
                viewer: current,
                relatedUsers: userStore.organizationUsers,
                writerIsReviewer: TimesheetApprovalPolicy.writerIsReviewer(
                    writerId: current.id,
                    writer: current,
                    subjectUserId: current.id,
                    subject: current
                ),
                // RULEBOOK 1.43.0 §8: an empty frozen snapshot is rebuilt only from loaded bookings and pay inputs.
                snapshotInputsReady: payInputsBlockMessage == nil,
                // RULEBOOK 1.47.0 §8 `signedTimesheetActions(change).rebuildSnapshot`: a reopened sheet's re-signature
                // builds the snapshot fresh from the live bookings.
                rebuildSnapshot: rebuildSnapshot && payInputsBlockMessage == nil,
                // RULEBOOK 1.76.0 (web `refreshSignedMoney: sheetSelfSigned` on the person's signature): only the
                // person's signing save takes the signed price work and expenses afresh; any other owner save keeps them.
                refreshSignedMoney: refreshSignedMoney
            )
        }
        return nil
    }

    /// Sends `sheet` to be saved. `signing`: it carries the person's new signature, with what they were shown.
    private func send(_ sheet: TimesheetDraft, organizationId: String, signing: TimesheetSigningSeen? = nil) -> Task<String?, Never> {
        let current = userStore.displayUser
        let weekStart = week.start
        /// The sheet as the person had it, for `timesheetDeclinedEntryNotices`.
        let before = sheet.loadedSheet?.sheet
            ?? TimesheetDraftStore.loadedCopy(userId: currentUserId, weekStart: weekStart, organizationId: organizationId)
        let turn = TimesheetSaveOrder.shared.begin(
            sheet, for: TimesheetDraftStore.key(userId: currentUserId, weekStart: week.start, organizationId: organizationId)
        )
        let save = Task { () -> String? in
            let message = await TimesheetDraftStore.saveToCloud(
                sheet,
                userId: currentUserId,
                weekStart: week.start,
                weekEnd: week.end,
                firebaseBackend: firebaseBackend,
                organizationId: organizationId,
                writer: current,
                subject: current,
                signing: signing,
                turn: turn,
                onSignatureRemoved: { [sheet = sheetKey] text in signatureRemovedNotice = text.map { (sheet, $0) } }
            )
            saveErrorMessage = message
            // RULEBOOK 1.47.0 §8: the record's server time went with this save; clear the flag on the draft as it is
            // now (same signature only), so a later save never re-stamps it.
            if message == nil, sheet.operativeSignedBookingsAtPending == true,
               draft.operativeSignedBookingsAtPending == true,
               draft.operativeSignedBookingsSignedAt == sheet.operativeSignedBookingsSignedAt {
                draft.operativeSignedBookingsAtPending = nil
            }
            if message == nil, let current, let before {
                // Not waited for: what comes after a save never waits for a notice.
                Task { @MainActor in
                    await notificationService.notifyDeclinedEntries(
                        person: current, before: before, after: sheet, weekStart: weekStart, organizationId: organizationId
                    )
                }
            }
            return message
        }
        ownSaves.append(save)
        return save
    }

    private func projectLabel(for id: UUID) -> (jobNumber: String, siteName: String) {
        if let project = projectStore.projects.first(where: { $0.id == id }) {
            return (project.jobNumber, project.siteName)
        }
        if let project = projectStore.smallWorks.first(where: { $0.id == id }) {
            return (project.jobNumber, project.siteName)
        }
        return ("—", "Unknown Project")
    }

    private func refreshDraftFromCloud() async {
        // RULEBOOK 1.171.0 §8: a change on its way is not on the stored sheet yet: read once Firestore has it, unless the person
        // is part-way through another by then (it is read when that is over).
        let openCompany = firebaseBackend.currentOrganization?.firestoreDocumentId
        if await TimesheetSaveOrder.shared.sent(for: sheetKey) {
            guard organizationIdsMatch(firebaseBackend.currentOrganization?.firestoreDocumentId, openCompany) else { return }
            if isEditingTimesheet {
                serverTimesheetChangedWhileEditing = true
                return
            }
        }
        // The figures the person is signing stay on the page; the sheet is read again when that is over.
        guard !isBeingSigned else {
            serverTimesheetChangedWhileEditing = true
            return
        }
        guard let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId else { return }
        sheetReads += 1
        defer { sheetReads -= 1 }
        let key = sheetKey
        let signaturesSent = signatureSaves.sentCount(for: key)
        let read = await TimesheetDraftStore.refreshFromCloudReporting(
            userId: currentUserId,
            weekStart: week.start,
            firebaseBackend: firebaseBackend,
            organizationId: orgId,
            // They signed it while this read ran: what they signed for is not replaced, whatever the read answers. The save
            // compares it with the sheet as it is stored then.
            takes: { signingSeen == nil && signatureSaves.takesRead(for: key, begunAt: signaturesSent) }
        )
        guard !read.leftAlone else {
            serverTimesheetChangedWhileEditing = true
            return
        }
        // No `await` from here on, so nobody can press Sign in between.
        // RULEBOOK 1.43.0 (review r318): a read that did not answer is an error, never a new sheet.
        if read.failed {
            periodLoadFailed = true
            saveErrorMessage = TimesheetDraftStore.periodReadFailedMessage
            return
        }
        if periodLoadFailed { saveErrorMessage = nil }
        periodLoadFailed = false
        guard let remote = read.draft else {
            // No server sheet clears the local copy; show what is left (nothing) unless a change is open.
            guard !isEditingTimesheet,
                  organizationIdsMatch(firebaseBackend.currentOrganization?.firestoreDocumentId, orgId) else { return }
            draft = TimesheetDraftStore.load(userId: currentUserId, weekStart: week.start, organizationId: orgId)
            return
        }
        var updated = remote
        if let current = userStore.displayUser {
            TimesheetApprovalPolicy.applySelfApprovalIfNoLineManager(draft: &updated, user: current)
        }
        // RULEBOOK 1.55.0 §8 ("lock all"): an exported version is never saved again.
        if updated.managerSignedAt != remote.managerSignedAt, !TimesheetApprovalPolicy.isExported(remote) {
            draft = updated
            saveDraft()
        } else {
            draft = remote
        }
    }

    /// A failed read is a failure (`PayInputsLoad`), never an empty history.
    private func loadDayRateHistory() async {
        ensurePeriodBookings()
        // The Retry of a failed period read reads the sheet again.
        if periodLoadFailed { await refreshDraftFromCloud() }
        let result = await PayInputsLoad.loadHistory(firebaseBackend)
        await MainActor.run {
            if let history = result.history { dayRateHistoryCollection = history }
            payInputsState = result.state
        }
    }

    /// RULEBOOK 1.20.4: an overtime line with a break shows "6.5h × 2 − 0.5h break = 12.5h" (`multipliedHoursText`,
    /// a signed line's stored text read back with `parseMultipliedHoursText`), never the back-calculated 6.25h.
    /// RULEBOOK 1.43.0: the details line above now shows only the clock part (`timesheetLineClockText`), so the
    /// multiplied text is shown here, once.
    private func timesheetHoursRateLine(for row: InvoiceLineItem) -> String {
        // RULEBOOK 1.61.0 §8: a day-rate overtime line reads in hours (`dayRateOvertimeCalcText`).
        if let text = row.dayRateOvertimeText { return text }
        let hours = CanonicalBusinessEngine.payLineHoursText(
            details: row.details, paidHours: row.paidHours, isOvertimeLine: row.isOvertimeLine
        )
        return "\(hours) · \(row.timesheetRateAnnotation)"
    }

    private func formatTimesheetHours(_ value: Double) -> String {
        let rounded = (value * 2).rounded() / 2
        if abs(rounded - rounded.rounded()) < 0.01 {
            return String(format: "%.0f", rounded)
        }
        return String(format: "%.1f", rounded)
    }

    private func managerBookingLabels(for booking: ManagerSiteBooking) -> (jobNumber: String, siteName: String) {
        switch booking.locationType {
        case .project, .smallWork:
            if let locationId = booking.locationId {
                return projectLabel(for: locationId)
            }
            return ("—", "Site")
        case .office:
            return ("—", "Office")
        case .workingFromHome:
            return ("—", "Working from home")
        case .siteSurvey:
            return ("—", "Site survey")
        case .custom:
            let name = booking.customLocationName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return ("—", name.isEmpty ? "Custom location" : name)
        }
    }
}

private struct TimesheetAutoOpenTarget: Identifiable, Hashable {
    let userId: String
    let weekStart: Date

    var id: String {
        "\(userId)|\(OrganizationRulebookContext.dayKey(weekStart))"
    }
}

/// Survives SwiftUI view recreation so backing out of a deep-linked review cannot re-push it.
private enum TimesheetSignoffDeepLinkGate {
    static var consumedKeys = Set<String>()

    static func consume(userId: String, weekStart: Date) -> Bool {
        let key = "\(userId)|\(OrganizationRulebookContext.dayKey(weekStart))"
        return consumedKeys.insert(key).inserted
    }
}

/// The review page a link opens. RULEBOOK 1.201.0 §4.5 (website `LinkSheetNotice`): a notification carries the first day of
/// the run only, so the person's stored sheet of that day is asked first which run it is and which id it is filed under.
/// Until then nothing is shown that could be signed. A failed read is said, with Retry.
/// Internal, as the Payrun Snapshot opens the viewer's own sheet with it (`opensOwnPage`: `MyTimesheetView`).
struct LinkedTimesheetReviewView: View {
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    @EnvironmentObject var userStore: UserStore
    let operative: AppUser
    let settings: OrganizationInvoicingSettings
    let firstDay: Date
    /// The run, when the link names both its days (Payrun Snapshot).
    let namedRun: WeekRange?
    /// `operative` is the signed-in person: the sheet opens on their own page.
    var opensOwnPage = false
    /// The run that was found, for the list behind this page.
    let onRun: (WeekRange) -> Void
    @State private var found: (run: WeekRange, sheetUserId: String)?
    @State private var readFailed = false
    @State private var attempt = 0

    private static let waitSeconds: Double = 15

    var body: some View {
        Group {
            if let found {
                let otherId = found.sheetUserId == operative.id ? nil : found.sheetUserId
                if opensOwnPage {
                    MyTimesheetView(settings: settings, week: found.run, sheetUserId: otherId)
                } else {
                    OperativeTimesheetReviewView(operative: operative, settings: settings, week: found.run, sheetUserId: otherId)
                }
            } else if readFailed {
                TimesheetPeriodLoadFailedView {
                    readFailed = false
                    attempt += 1
                }
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(.systemGroupedBackground).ignoresSafeArea())
            }
        }
        .navigationTitle(opensOwnPage ? "Timesheet" : "Review Timesheet")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: attempt) { await find() }
    }

    private func find() async {
        guard found == nil, !readFailed, let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId else { return }
        let others = UserTimesheetQueueRulebook.ids(of: operative, roster: userStore.organizationUsers)
        let ids = UserTimesheetQueueRulebook.withCaseVariants([operative.id] + others.filter { $0 != operative.id })
        do {
            let linked = try await BoundedWait.run(seconds: Self.waitSeconds) {
                try await TimesheetPayrollPolicy.payRunOfLink(
                    firstDay, ids: ids, ownPage: opensOwnPage, namedRun: namedRun, settings: settings
                ) { id, day in
                    try await firebaseBackend.loadTimesheetState(organizationId: orgId, userId: id, weekStart: day)
                }
            }
            guard !Task.isCancelled,
                  organizationIdsMatch(firebaseBackend.currentOrganization?.firestoreDocumentId, orgId) else { return }
            found = (linked.run, linked.sheet?.userId ?? operative.id)
            onRun(linked.run)
        } catch {
            guard !Task.isCancelled else { return }
            readFailed = true
        }
    }
}

private struct ManagerTimesheetRow: Identifiable, Hashable {
    let id: String
    let user: AppUser
    let week: WeekRange
    /// RULEBOOK 1.66.0 §8: the id the sheet is stored under when it is not the person's own (a former invite id, a second
    /// users document on their email). Nil: the person's own id.
    var sheetUserId: String? = nil
}

/// Internal (1.33.0) so the Payrun Snapshot can open a person's timesheet for a pay run.
struct OperativeTimesheetsView: View {
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    @EnvironmentObject private var smartCache: SmartCacheService
    @EnvironmentObject var userStore: UserStore
    @EnvironmentObject var bookingStore: BookingStore
    @EnvironmentObject var operativeStore: OperativeStore
    @EnvironmentObject var projectStore: ProjectStore
    @EnvironmentObject var managerScheduleStore: ManagerScheduleStore
    @EnvironmentObject var notificationService: NotificationService
    let settings: OrganizationInvoicingSettings
    let week: WeekRange
    let initialReviewUserId: String?
    /// The link behind this page carries the first day of `week` only (a notification).
    let reviewFirstDayOnly: Bool
    let initialList: String?
    /// The run the link's timesheet turned out to be of (`LinkedTimesheetReviewView`).
    @State private var linkedRun: WeekRange?
    @State private var selectedTab: ManagerTimesheetListTab = .awaiting
    @State private var refreshVersion = 0
    @State private var isExporting = false
    /// Off each time the screen opens (`SENSITIVE_EXPORT_OPTION_LABEL`).
    @State private var includeTaxIdsInExport = false
    @State private var exportMessage: String?
    @State private var dayRateHistoryCollection = OperativeDayRateHistoryCollection.empty
    /// Pay-rate history read state: a failed read blocks sign-off, the agreed snapshot, invoices and exports.
    @State private var payInputsState: PayInputsLoadState = .loading
    /// Why pay cannot be worked out yet, else nil (`PayInputsLoad.blockMessage`).
    private var payInputsBlockMessage: String? {
        PayInputsLoad.blockMessage(state: payInputsState, organization: firebaseBackend.currentOrganization, scope: .othersPay)
    }
    @State private var exportedHistory: [ExportedTimesheetHistoryRow] = []
    /// RULEBOOK 1.43.0 (review r318): the Exported tab's Download PDF.
    @State private var exportedShareFile: ExportedPDFShareFile?
    @State private var rebuiltExportConfirmRow: ExportedTimesheetHistoryRow?
    @State private var isLoadingExportedHistory = false
    /// Issue 20: the header's figures show "–" until their first load answers, never 0 while loading.
    @State private var exportedHistoryLoadedOnce = false
    /// Review of #268 (M2): the latest Exported load; an older one's answer is dropped.
    @State private var exportedHistoryGeneration = 0
    @State private var queueLoadedOnce = false
    /// RULEBOOK §2: the three lists and their counts follow other people's sign-offs and exports while they are on the screen.
    @State private var liveQueries = TimesheetListQueries.none
    /// The list is not drawn again under an open timesheet: that could take the timesheet's row away, and its page with it.
    @State private var isOnScreen = false
    @State private var exportedSearch = ""
    @State private var exportedSort = "dateNewest"
    @State private var exportedRunKey = "all"
    /// Owner 24 Nov (web #451): each Exported row's versions list starts collapsed; opened rows are kept for the session.
    @State private var openVersionRowIds: Set<String> = ExportedVersionsDisclosure.openRowIds
    @State private var awaitingRows: [ManagerTimesheetRow] = []
    /// RULEBOOK 1.66.0 §8: Signed off — every signed, unexported sheet however old (`userTimesheetQueue`, as web).
    @State private var signedRows: [ManagerTimesheetRow] = []
    /// RULEBOOK 1.66.0 §8 (web User Timesheets): the every-age sheet load failed — shown, never an empty list.
    @State private var queueLoadError: String?
    @State private var autoOpenReview: TimesheetAutoOpenTarget?
    @State private var didAutoOpenReview = false
    /// Scope the list was last built and fetched for. Nil until the first appear.
    @State private var listScopeIds: [String]?
    /// RULEBOOK 1.32.0 §8 `timesheetExportOwnSheetNotice`: shown on Signed off while the viewer's own sheet for this
    /// period is signed and not exported (the export never includes it).
    @State private var ownSheetExportNotice: String?

    private var isAdminViewer: Bool {
        guard let u = userStore.displayUser else { return false }
        return u.isSuperAdmin || u.permissions.adminAccess || u.role == .admin
    }

    private var seesEveryTimesheet: Bool {
        guard let user = userStore.displayUser else { return false }
        return CanonicalBusinessEngine.seesEveryUserTimesheet(UserStore.staffAccountRole(for: user)) == true
    }

    init(
        settings: OrganizationInvoicingSettings,
        week: WeekRange? = nil,
        initialReviewUserId: String? = nil,
        reviewFirstDayOnly: Bool = false,
        initialList: String? = nil
    ) {
        self.settings = settings
        self.week = week ?? TimesheetPayrollPolicy.payPeriodContaining(settings: settings)
        self.initialReviewUserId = initialReviewUserId
        self.reviewFirstDayOnly = reviewFirstDayOnly
        self.initialList = initialList
        if initialList == "signed" {
            _selectedTab = State(initialValue: .signedOff)
        }
    }

    private var extraReviewUser: AppUser? {
        guard let id = initialReviewUserId?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else { return nil }
        return userStore.organizationUsers.first(where: { $0.id == id })
    }

    /// `UserStore.userTimesheetSubjectUsers` — the one list the hub, this screen and its counts use.
    private var managerScopeUsers: [AppUser] {
        var users = userStore.userTimesheetSubjectUsers()
        if let extra = extraReviewUser, !users.contains(where: { $0.id == extra.id }) {
            users.append(extra)
        }
        return users.sorted(by: { $0.fullName < $1.fullName })
    }

    private var directReports: [AppUser] {
        var users = userStore.userTimesheetSubjectUsers().filter { user in
            TimesheetPayrollPolicy.shouldAppearInOperativeTimesheetRoster(user: user, week: week)
        }
        if let extra = extraReviewUser, !users.contains(where: { $0.id == extra.id }) {
            users.append(extra)
        }
        return users.sorted(by: { $0.fullName < $1.fullName })
    }

    /// The fallback when the script does not answer: the people whose sheet for this screen's pay run is signed off.
    private var filteredSignedReportsForCurrentRun: [AppUser] {
        directReports.filter { user in
            let draft = TimesheetDraftStore.load(userId: user.id, weekStart: week.start)
            // RULEBOOK 1.47.0 §8: the bucket follows the sheet's booking change.
            return TimesheetApprovalPolicy.listBucket(draft: draft, user: user, period: week) == "signed"
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                userTimesheetsNavyHeader

            VStack(alignment: .leading, spacing: 12) {
                Picker("Status", selection: $selectedTab) {
                    Text("Awaiting sign-off").tag(ManagerTimesheetListTab.awaiting)
                    Text("Signed off").tag(ManagerTimesheetListTab.signedOff)
                    Text("Exported").tag(ManagerTimesheetListTab.exported)
                }
                .accessibilityIdentifier("timesheets.status")
                .pickerStyle(.segmented)

                Text(selectedTab.helpText)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if let queueLoadError, selectedTab != .exported {
                    Label(queueLoadError, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("timesheets.queueLoadError")
                }
                if let exportMessage {
                    Text(exportMessage)
                        .font(.caption)
                        .foregroundStyle(TimesheetExportMessages.isProblem(exportMessage) ? .red : .green)
                }

                VStack(spacing: 0) {
                    if selectedTab == .exported {
                        exportedFilterCard
                        if isLoadingExportedHistory && exportedHistory.isEmpty {
                            ProgressView("Loading exported timesheets…")
                                .padding()
                        } else if exportedHistory.isEmpty {
                            ContentUnavailableView(
                                "No Exported Timesheets",
                                systemImage: "tray",
                                description: Text("Exported timesheets stay here for years after you email them.")
                            )
                            .padding()
                        } else if filteredExportedHistory.isEmpty {
                            ContentUnavailableView(
                                "No matching exported timesheets",
                                systemImage: "magnifyingglass",
                                description: Text("Try another name, sort, or payment run.")
                            )
                            .padding()
                        } else {
                            ForEach(filteredExportedHistory) { row in
                                NavigationLink {
                                    OperativeTimesheetReviewView(operative: live(row.user), settings: settings, week: row.week)
                                        .environmentObject(firebaseBackend)
                                        .environmentObject(userStore)
                                        .environmentObject(bookingStore)
                                        .environmentObject(operativeStore)
                                        .environmentObject(projectStore)
                                        .environmentObject(managerScheduleStore)
                                        .environmentObject(notificationService)
                                } label: {
                                    HStack(spacing: 12) {
                                        initialsAvatar(for: live(row.user))
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(live(row.user).fullName.isEmpty ? live(row.user).email : live(row.user).fullName)
                                                .font(.subheadline.weight(.semibold))
                                                .foregroundStyle(.primary)
                                            // Web #414c: a deleted person's row carries the "Former person" chip.
                                            if row.formerPerson {
                                                Text(CanonicalBusinessEngine.formerPersonChip)
                                                    .font(.caption2.weight(.semibold))
                                                    .foregroundStyle(PPColor.warningAmber)
                                                    .accessibilityIdentifier("timesheets.exported.formerChip")
                                            }
                                            // Owner 24 Nov (web #451): pay run and export time on one line, in the
                                            // organisation's time zone ("16–30 Nov 2026 · Exported 24 Nov, 20:07").
                                            Text(exportedRowLine(row))
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                                .minimumScaleFactor(0.85)
                                            // Owner 24 Nov (parity with web #451): admins see the line manager,
                                            // named by the rulebook's `lineManagerSummary` like Awaiting / Signed off.
                                            if isAdminViewer {
                                                Text("Line manager: \(row.unresolvedPerson ? "—" : lineManagerName(for: live(row.user)))")
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                                    .lineLimit(1)
                                            }
                                        }
                                        Spacer()
                                        statusPill(for: row.draft, user: live(row.user), period: row.week)
                                        Image(systemName: "chevron.right")
                                            .font(.footnote.weight(.semibold))
                                            .foregroundStyle(.tertiary)
                                    }
                                    .padding(.horizontal, 14)
                                    .padding(.top, 9)
                                    .padding(.bottom, 4)
                                    .contentShape(Rectangle())
                                }
                                .accessibilityIdentifier("timesheets.row.\(row.id).exported")
                                .buttonStyle(PPMenuRowButtonStyle())
                                // Review of #259 (B1): never open a different document than the one listed; Download
                                // PDF stays.
                                .disabled(!row.opensReview)
                                // RULEBOOK 1.43.0 (review r318): rebuild this exported sheet's PDF from its saved
                                // snapshot (never re-stamped), so an undelivered sheet is always recoverable.
                                .contextMenu {
                                    Button {
                                        Task { await downloadExportedPDF(row, confirmedRebuild: false) }
                                    } label: {
                                        Label("Download PDF", systemImage: "arrow.down.doc")
                                    }
                                    .accessibilityIdentifier("timesheets.row.\(row.id).downloadPDF")
                                }
                                // Review r318: the same action, visible on every row (not long-press only). Owner 24 Nov
                                // (web #451): one line with the "Versions · N" toggle on the left.
                                HStack(spacing: 12) {
                                    if !row.earlier.isEmpty {
                                        let open = openVersionRowIds.contains(row.id)
                                        let count = max(row.versions.count, row.earlier.count + 1)
                                        Button {
                                            openVersionRowIds = TimesheetListDisplay.toggled(openVersionRowIds, rowId: row.id)
                                            ExportedVersionsDisclosure.openRowIds = openVersionRowIds
                                        } label: {
                                            HStack(spacing: 3) {
                                                Text("Versions · \(count)")
                                                Image(systemName: "chevron.right")
                                                    .rotationEffect(.degrees(open ? 90 : 0))
                                            }
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.secondary)
                                        }
                                        .buttonStyle(.borderless)
                                        .accessibilityLabel("Versions of this pay run, \(count)")
                                        .accessibilityValue(open ? "Expanded" : "Collapsed")
                                        .accessibilityHint(open ? "Hides the versions" : "Shows the versions")
                                        .accessibilityIdentifier("timesheets.row.\(row.id).versionsToggle")
                                    }
                                    Spacer()
                                    Button {
                                        Task { await downloadExportedPDF(row, confirmedRebuild: false) }
                                    } label: {
                                        Label("PDF", systemImage: "arrow.down.doc")
                                            .font(.caption.weight(.semibold))
                                    }
                                    .buttonStyle(.borderless)
                                    .accessibilityLabel(exportedDownloadLabel(row))
                                    .accessibilityIdentifier("timesheets.row.\(row.id).downloadPDFButton")
                                }
                                .padding(.horizontal, 14)
                                .padding(.bottom, 8)
                                // RULEBOOK 1.55.0 §8, owner item 23 (23 Nov): every exported version of the pay run,
                                // oldest first, each with its invoice number, signed date, total, difference and PDF.
                                // Owner 24 Nov: collapsed until the row's "Versions · N" toggle opens it.
                                if !row.earlier.isEmpty, openVersionRowIds.contains(row.id) {
                                    if row.versions.count > 1 {
                                        TimesheetExportedVersionsList(
                                            rows: TimesheetExportedVersionRow.rows(
                                                versions: row.versions,
                                                currency: OrganizationRulebookContext.currencyCode
                                            )
                                        ) { versionRow in
                                            if versionRow.latest {
                                                Task { await downloadExportedPDF(row, confirmedRebuild: false) }
                                            } else {
                                                downloadEarlierVersionPDF(versionRow.version, of: row)
                                            }
                                        }
                                        .padding(.horizontal, 14)
                                        .padding(.bottom, 8)
                                    } else {
                                        TimesheetEarlierVersionsList(versions: row.earlier) { version in
                                            downloadEarlierVersionPDF(version, of: row)
                                        }
                                        .padding(.horizontal, 14)
                                        .padding(.bottom, 8)
                                    }
                                }
                                if row.id != filteredExportedHistory.last?.id {
                                    Divider().padding(.leading, 66)
                                }
                            }
                        }
                    } else if selectedTab == .awaiting {
                    if awaitingRows.isEmpty {
                        ContentUnavailableView(
                            "No timesheets awaiting sign-off",
                            systemImage: "checkmark.circle",
                            description: Text("When someone signs a timesheet that needs your counter-signature, it appears here.")
                        )
                        .padding()
                    } else {
                    ForEach(awaitingRows) { row in
                        NavigationLink {
                            OperativeTimesheetReviewView(operative: live(row.user), settings: settings, week: row.week, sheetUserId: row.sheetUserId)
                                .environmentObject(firebaseBackend)
                                .environmentObject(userStore)
                                .environmentObject(bookingStore)
                                .environmentObject(operativeStore)
                                .environmentObject(projectStore)
                                .environmentObject(managerScheduleStore)
                                .environmentObject(notificationService)
                        } label: {
                            HStack(spacing: 12) {
                                initialsAvatar(for: live(row.user))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(live(row.user).fullName.isEmpty ? live(row.user).email : live(row.user).fullName)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    let draft = TimesheetDraftStore.load(userId: live(row.user).id, weekStart: row.week.start)
                                    let summary = operativeSummary(for: live(row.user), draft: draft, week: row.week)
                                    Text(summary.map { "\(row.week.title) · Hrs \(formatHours($0.hours)) · OT \(formatHours($0.overtimeHours)) · PW \(OrgMoney.format($0.priceWork)) · Exp \(OrgMoney.format($0.expenses))" } ?? row.week.title)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    if isAdminViewer {
                                        Text("Line manager: \(lineManagerName(for: live(row.user)))")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                statusPill(
                                    for: TimesheetDraftStore.load(userId: live(row.user).id, weekStart: row.week.start),
                                    user: live(row.user),
                                    period: row.week
                                )
                                Image(systemName: "chevron.right")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 11)
                            .contentShape(Rectangle())
                        }
                        .accessibilityIdentifier("timesheets.row.\(row.id).hrsOTPWExp")
                        .buttonStyle(PPMenuRowButtonStyle())
                        if row.id != awaitingRows.last?.id {
                            Divider().padding(.leading, 66)
                        }
                    }
                    }
                    } else {
                    // RULEBOOK 1.66.0 §8 (owner decision 17 Nov): Signed off lists every signed, unexported sheet, however
                    // old, one row per person per pay run (`userTimesheetQueue`, the rows web lists).
                    ForEach(signedRows) { row in
                        let operative = live(row.user)
                        let draft = TimesheetDraftStore.load(userId: row.sheetUserId ?? operative.id, weekStart: row.week.start)
                        NavigationLink {
                            OperativeTimesheetReviewView(operative: operative, settings: settings, week: row.week, sheetUserId: row.sheetUserId)
                                .environmentObject(firebaseBackend)
                                .environmentObject(userStore)
                                .environmentObject(bookingStore)
                                .environmentObject(operativeStore)
                                .environmentObject(projectStore)
                                .environmentObject(managerScheduleStore)
                                .environmentObject(notificationService)
                        } label: {
                            HStack(spacing: 12) {
                                initialsAvatar(for: operative)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(operative.fullName.isEmpty ? operative.email : operative.fullName)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    let summary = operativeSummary(for: operative, draft: draft, week: row.week)
                                    Text(summary.map { "\(row.week.title) · Hrs \(formatHours($0.hours)) · OT \(formatHours($0.overtimeHours)) · PW \(OrgMoney.format($0.priceWork)) · Exp \(OrgMoney.format($0.expenses))" } ?? row.week.title)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    if isAdminViewer {
                                        Text("Line manager: \(lineManagerName(for: operative))")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                statusPill(for: draft, user: operative, period: row.week)
                                Image(systemName: "chevron.right")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 11)
                            .contentShape(Rectangle())
                        }
                        .accessibilityIdentifier("timesheets.row.\(row.id).hrsOTPWExp")
                        .buttonStyle(PPMenuRowButtonStyle())
                        if row.id != signedRows.last?.id {
                            Divider().padding(.leading, 66)
                        }
                    }
                    }
                }
                .background(PPColor.card, in: RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
                .clipShape(RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))

                if selectedTab == .signedOff && !signedRows.isEmpty {
                    // Admins only: managers cannot see other people's tax identifiers.
                    if userStore.canViewSensitiveProfile(of: "") {
                        SensitiveExportToggle(isOn: $includeTaxIdsInExport, accessibilityToken: "signedTimesheetsExport")
                            .padding(14)
                            .background(PPColor.card, in: RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
                    }
                    Button {
                        Task { await exportSignedTimesheets() }
                    } label: {
                        Label(
                            isExporting ? "Sending timesheets…" : "Email and export \(signedRows.count) timesheet\(signedRows.count == 1 ? "" : "s")",
                            systemImage: "envelope.fill"
                        )
                            .font(.body.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 15)
                            .foregroundStyle(.white)
                            .background(PPColor.brand, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                    .accessibilityIdentifier("timesheets.sendingTimesheets")
                    .buttonStyle(PPPressableButtonStyle())
                    .disabled(isExporting)
                    // RULEBOOK §2: timesheet sign-off and export are online only.
                    .onlineOnly(isOnline: smartCache.isOnline)
                }
                if selectedTab == .signedOff, let ownSheetExportNotice {
                    Label(ownSheetExportNotice, systemImage: "info.circle.fill")
                        .font(.footnote)
                        .foregroundStyle(Color.primary)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(PPColor.card, in: RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
                        .accessibilityIdentifier("timesheets.ownSheetExportNotice")
                }
            }
            .padding(.top, 20)
            .padding(.bottom, 28)
            .ppContentSheet()
            }
        }
        .background(PPColor.page.ignoresSafeArea())
        .navigationTitle("User Timesheets")
        // RULEBOOK 1.47.0 §8: rows, counts and Export read each sheet's booking change.
        .attachesSignedTimesheetChanges()
        .navigationBarTitleDisplayMode(.inline)
        .ppNavyNavigationBar()
        // RULEBOOK 1.43.0 (review r318): Exported → Download PDF shares the PDF rebuilt from the stored, exported sheet.
        .sheet(item: $exportedShareFile) { file in
            InvoicingShareSheet(items: [file.url])
        }
        .alert("Rebuild this PDF?", isPresented: Binding(
            get: { rebuiltExportConfirmRow != nil },
            set: { if !$0 { rebuiltExportConfirmRow = nil } }
        )) {
            Button("Rebuild PDF") {
                if let row = rebuiltExportConfirmRow {
                    rebuiltExportConfirmRow = nil
                    Task { await downloadExportedPDF(row, confirmedRebuild: true) }
                }
            }
            Button("Cancel", role: .cancel) { rebuiltExportConfirmRow = nil }
        } message: {
            Text(TimesheetExportMessages.rebuiltExportConfirmMessage)
        }
        .navigationDestination(item: $autoOpenReview) { target in
            if let operative = userStore.organizationUsers.first(where: { $0.id == target.userId }) {
                LinkedTimesheetReviewView(
                    operative: operative, settings: settings, firstDay: target.weekStart, namedRun: reviewFirstDayOnly ? nil : week
                ) { linkedRun = $0 }
                    .environmentObject(firebaseBackend)
                    .environmentObject(userStore)
                    .environmentObject(bookingStore)
                    .environmentObject(operativeStore)
                    .environmentObject(projectStore)
                    .environmentObject(managerScheduleStore)
                    .environmentObject(notificationService)
            }
        }
        .task {
            await refreshFromCloud()
            await loadDayRateHistory()
            await loadExportedHistory()
            openDeepLinkedTimesheetIfNeeded()
        }
        .listensToTimesheetLists(
            keyPrefix: "timesheets.team", firebaseBackend: firebaseBackend, queries: liveQueries, held: { isExporting }
        ) {
            guard isOnScreen else { return }
            await loadQueue(changed: true)
            guard isOnScreen else { return }
            await loadExportedHistory(forceRefresh: true)
        }
        .onDisappear { isOnScreen = false }
        .onAppear {
            isOnScreen = true
            rebuildAwaitingRows()
        }
        // Rows were built only on appear and after the first fetch. When the roster arrives or is replaced
        // later, rebuild from the people now in scope and fetch their timesheets, instead of keeping the
        // first (empty or cached) list.
        // The rows keep each person: rebuilt when roster pay is laid over again (review of #240), never priced from a
        // copy kept from before the pay profiles arrived.
        .onChange(of: userStore.payOverlayVersion) { _, _ in rebuildAwaitingRows() }
        .task(id: managerScopeUsers.map(\.id)) {
            let ids = managerScopeUsers.map(\.id)
            guard let previous = listScopeIds else {
                listScopeIds = ids
                return
            }
            guard ids != previous else { return }
            listScopeIds = ids
            rebuildAwaitingRows()
            guard !ids.isEmpty else { return }
            await refreshFromCloud()
        }
        .onChange(of: autoOpenReview) { _, newValue in
            if newValue == nil {
                didAutoOpenReview = true
            }
        }
        .onChange(of: selectedTab) { _, tab in
            if tab == .exported {
                Task { await loadExportedHistory() }
            }
        }
        // Review of #259 (S5) / web `rosterLoaded`: "Unknown person" rows are listed only once the roster has loaded, so
        // the list is read again when it arrives (before, a list read first stayed without them — issue 20: 5 vs web 9).
        .onChange(of: userStore.organizationUsersFinishedLoadOrganizationId) { _, _ in
            Task { await loadExportedHistory() }
        }
        .task(id: selectedTab) {
            await refreshOwnSheetExportNotice()
        }
    }

    /// RULEBOOK 1.32.0 §8: reads the viewer's own sheet for this period (server copy, this organisation) while Signed off
    /// is open and asks `timesheetExportOwnSheetNotice` whether to say the export leaves it out. No notice when it
    /// cannot be read, as web.
    private func refreshOwnSheetExportNotice() async {
        guard selectedTab == .signedOff,
              let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId,
              let viewerId = userStore.currentUser?.id, !viewerId.isEmpty else {
            ownSheetExportNotice = nil
            return
        }
        let ownSheet = await TimesheetDraftStore.refreshFromCloud(
            userId: viewerId,
            weekStart: week.start,
            firebaseBackend: firebaseBackend,
            organizationId: orgId
        )
        guard selectedTab == .signedOff, let ownSheet else {
            ownSheetExportNotice = nil
            return
        }
        // RULEBOOK 1.47.0 §8: a sheet waiting for the person to sign the changed bookings again is not signed.
        // RULEBOOK §8: the viewer's own record with their pay profile laid over (PAYE days are not timesheet lines).
        let waitingForOwner = userStore.currentUserWithPay.flatMap {
            SignedTimesheetChangeContext.shared.change(draft: ownSheet, user: $0, period: week)
        }?.waitingForPerson == true
        ownSheetExportNotice = CanonicalBusinessEngine.timesheetExportOwnSheetNotice(
            ownSheetSigned: ownSheet.operativeSignedAt != nil && !waitingForOwner,
            ownSheetExported: ownSheet.exportedAt != nil
        )
    }

    private var filteredExportedHistory: [ExportedTimesheetHistoryRow] {
        let needle = exportedSearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = exportedHistory.filter { row in
            if exportedRunKey != "all" {
                let key = periodKey(for: row.week)
                if key != exportedRunKey { return false }
            }
            if needle.isEmpty { return true }
            let name = "\(row.user.firstName) \(row.user.surname) \(row.user.email)".lowercased()
            // Point 119 (26 Dec): "Nov" or "November".
            return name.contains(needle) || row.week.matchesSearch(needle)
        }
        return filtered.sorted { lhs, rhs in
            switch exportedSort {
            case "firstName":
                return lhs.user.firstName.localizedCaseInsensitiveCompare(rhs.user.firstName) == .orderedAscending
            case "lastName":
                return lhs.user.surname.localizedCaseInsensitiveCompare(rhs.user.surname) == .orderedAscending
            case "dateOldest":
                return (lhs.draft.exportedAt ?? .distantPast) < (rhs.draft.exportedAt ?? .distantPast)
            default:
                return (lhs.draft.exportedAt ?? .distantPast) > (rhs.draft.exportedAt ?? .distantPast)
            }
        }
    }

    private var exportedRunChoices: [WeekRange] {
        let observed = exportedHistory.compactMap { TimesheetPayrollPolicy.storedRun($0.week) }
        // Point 24 (26 Dec): from the day the company was created; a run with an exported sheet is always listed.
        let fromDayKey = TimesheetPayrollPolicy.payRunListStartDayKey(
            createdAt: firebaseBackend.currentOrganization?.storedCreatedAt,
            storedDayKeys: observed.map(\.startDayKey)
        )
        return TimesheetPayrollPolicy.selectablePayPeriods(settings: settings, observed: observed, notBeforeDayKey: fromDayKey)
    }

    private func periodKey(for week: WeekRange) -> String {
        let start = CanonicalBusinessEngine.dayKeyInOrganizationZone(week.start) ?? ""
        let end = CanonicalBusinessEngine.dayKeyInOrganizationZone(week.end) ?? ""
        return "\(start)|\(end)"
    }

    private var exportedFilterCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("Name or payment run", text: $exportedSearch)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("timesheets.exportedSearch")
            Picker("Sort", selection: $exportedSort) {
                Text("First name").tag("firstName")
                Text("Last name").tag("lastName")
                Text("Date newest").tag("dateNewest")
                Text("Date oldest").tag("dateOldest")
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("timesheets.exportedSort")
            Picker("Payment run", selection: $exportedRunKey) {
                Text("All payment runs").tag("all")
                ForEach(exportedRunChoices, id: \.self) { period in
                    Text(period.title).tag(periodKey(for: period))
                }
            }
            .accessibilityIdentifier("timesheets.exportedRun")
        }
        .padding(14)
        .overlay(alignment: .bottom) {
            Divider()
        }
    }

    /// Home-style navy header: the pay period this list opens on and counts the screen already holds.
    private var userTimesheetsNavyHeader: some View {
        VStack(alignment: .leading, spacing: 0) {
            PPNavyPageTitle(eyebrow: "Pay period", title: (linkedRun ?? week).title)

            HStack(alignment: .top, spacing: 12) {
                // Issue 20 (owner 17 Nov): the same three figures as web's User timesheets tile and the Timesheets
                // landing — Awaiting sign-off and Signed off from `userTimesheetQueue` (every run, RULEBOOK 1.66.0),
                // Exported the rows of the Exported tab (`ExportedTimesheetHistoryLoader`). "–" until each has loaded.
                PPStat(value: queueLoadedOnce ? "\(awaitingRows.count)" : "–", label: "Awaiting sign-off", highlight: !awaitingRows.isEmpty)
                PPStatDivider()
                PPStat(value: queueLoadedOnce ? "\(signedRows.count)" : "–", label: "Signed off")
                PPStatDivider()
                PPStat(value: exportedHistoryLoadedOnce ? "\(exportedHistory.count)" : "–", label: "Exported")
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 18)
        }
        .padding(.horizontal, PPMetrics.screenGutter)
        .padding(.top, 16)
        .padding(.bottom, PPMetrics.headerBottomPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .ppNavyHeader()
    }

    /// Gradient initials avatar for a person row.
    private func initialsAvatar(for user: AppUser) -> some View {
        Text(initials(for: user))
            .font(.system(.footnote, design: .rounded))
            .fontWeight(.bold)
            .foregroundStyle(.white)
            .frame(width: 40, height: 40)
            .background(PPFamily.people.gradient, in: Circle())
            .overlay(Circle().strokeBorder(Color.white.opacity(0.22), lineWidth: 0.5))
            .accessibilityHidden(true)
    }

    private func statusPillLabel(_ text: String, symbol: String, color: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol)
                .font(.caption2.weight(.bold))
                .accessibilityHidden(true)
            Text(text)
                .font(.caption.weight(.semibold))
                .lineLimit(1)
        }
        .padding(.horizontal, 9)
        .frame(height: 24)
        .foregroundStyle(color)
        .background(Capsule().fill(color.opacity(0.14)))
    }

    /// The row's status with — RULEBOOK 1.55.0 §8 — "REV N" beside it on a revision (`timesheetRevisionLabel`).
    private func statusPill(for draft: TimesheetDraft, user: AppUser, period: WeekRange) -> some View {
        HStack(spacing: 4) {
            let label = TimesheetDraftStore.revisionLabel(for: draft)
            if !label.isEmpty { TimesheetRevisionBadge(label: label) }
            statusPillCore(for: draft, user: user, period: period)
        }
    }

    @ViewBuilder
    private func statusPillCore(for draft: TimesheetDraft, user: AppUser, period: WeekRange) -> some View {
        let bucket = TimesheetApprovalPolicy.listBucket(draft: draft, user: user, period: week)
        if TimesheetApprovalPolicy.isExported(draft),
           SignedTimesheetChangeContext.shared.revisionDue(draft: draft, user: user, period: period).due {
            // RULEBOOK 1.55.0 §8: exported, and a booking changed since — a revision is due.
            statusPillLabel(CanonicalBusinessEngine.timesheetRevisionDueStatus, symbol: "exclamationmark.triangle.fill", color: Color(.systemYellow))
        } else if TimesheetApprovalPolicy.isExported(draft) {
            statusPillLabel("Exported", symbol: "tray.and.arrow.up.fill", color: .secondary)
        } else if SignedTimesheetChangeContext.shared.change(draft: draft, user: user, period: week)?.waitingForPerson == true {
            // RULEBOOK 1.47.0 §8: back with the person to sign again.
            statusPillLabel(CanonicalBusinessEngine.signedTimesheetChangedStatus, symbol: "exclamationmark.triangle.fill", color: Color(.systemYellow))
        } else if bucket == "signed" || (bucket == nil && TimesheetApprovalPolicy.isTimesheetFullyApproved(draft: draft, user: user)) {
            statusPillLabel("Signed off", symbol: "checkmark.circle.fill", color: PPFamily.sites.bottom)
        } else if TimesheetApprovalPolicy.operativeHasSigned(draft) {
            statusPillLabel("Pending", symbol: "clock.fill", color: PPFamily.trade.bottom)
        } else {
            statusPillLabel("Not signed", symbol: "circle", color: .secondary)
        }
    }

    private func initials(for user: AppUser) -> String {
        let name = user.fullName.isEmpty ? user.email : user.fullName
        let chunks = name.split(separator: " ").prefix(2)
        let letters = chunks.compactMap { $0.first }.map { String($0) }.joined()
        return letters.isEmpty ? "U" : letters.uppercased()
    }

    /// The people whose sheets the lists read.
    private var listedUsers: [AppUser] {
        var users = managerScopeUsers
        if let extra = extraReviewUser, !users.contains(where: { $0.id == extra.id }) {
            users.append(extra)
        }
        return users
    }

    private func refreshFromCloud() async {
        guard let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId else { return }
        let prefetchWeeks = TimesheetDraftStore.weeksToPrefetchForManagerReview(
            settings: settings,
            extraWeekStart: week.start
        )
        for user in listedUsers {
            for weekStart in prefetchWeeks {
                // Sheets under an older document id come with the list read below.
                _ = await TimesheetDraftStore.refreshFromCloud(
                    userId: user.id,
                    weekStart: weekStart,
                    firebaseBackend: firebaseBackend,
                    organizationId: orgId,
                    findsOlder: false
                )
            }
        }
        await loadQueue()
    }

    /// `changed`: a sheet changed while the lists were on the screen.
    private func loadQueue(changed: Bool = false) async {
        guard let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId else { return }
        let users = listedUsers
        // RULEBOOK 1.66.0 §8: every stored sheet of these people, under every id they go by (`personIdSet`), however old.
        let roster = userStore.organizationUsers
        var loadError: String?
        do {
            try await UserTimesheetQueueRulebook.refreshFromCloud(
                users: users, roster: roster, firebaseBackend: firebaseBackend, organizationId: orgId,
                recentRunSettings: isAdminViewer ? settings : nil
            )
        } catch {
            loadError = UserTimesheetQueueRulebook.loadFailedMessage
        }
        // Read into this phone's copy; drawn when the list comes back.
        if changed && !isOnScreen { return }
        await MainActor.run {
            liveQueries = UserTimesheetQueueRulebook.listQueries(
                users: users, roster: roster, recentRunSettings: isAdminViewer ? settings : nil, exportedUsers: usersForExportedHistory()
            )
            queueLoadError = loadError
            queueLoadedOnce = true
            rebuildAwaitingRows()
            refreshVersion += 1
        }
    }

    private func rebuildAwaitingRows() {
        let _ = refreshVersion
        // RULEBOOK 1.66.0 §8 (owner decision 17 Nov): every stored sheet awaiting sign-off or signed off, however old, one
        // row per person per pay run, PAYE runs left out — `userTimesheetQueue`, the rule web's User Timesheets list uses.
        if let viewer = userStore.displayUser,
           let queue = UserTimesheetQueueRulebook.rows(
               viewer: viewer, roster: userStore.organizationUsers, subjects: managerScopeUsers, settings: settings
           ) {
            let roster = userStore.organizationUsers + (extraReviewUser.map { [$0] } ?? [])
            func managerRows(_ bucket: String) -> [ManagerTimesheetRow] {
                queue.filter { $0.bucket == bucket }.compactMap { row -> ManagerTimesheetRow? in
                    guard let user = roster.first(where: { $0.id == row.personId }) else { return nil }
                    let storedEnd = TimesheetDraftStore.storedPeriodEnd(userId: row.sheetUserId, weekStart: row.weekStart)
                    let period = TimesheetPayrollPolicy.periodMatchingStoredStart(row.weekStart, storedEnd: storedEnd, settings: settings)
                    return ManagerTimesheetRow(
                        id: "\(user.id)|\(Int(period.start.timeIntervalSince1970))",
                        user: user,
                        week: period,
                        sheetUserId: row.sheetUserId == user.id ? nil : row.sheetUserId
                    )
                }
            }
            awaitingRows = managerRows("awaiting")
            signedRows = managerRows("signed")
            return
        }
        // The script did not answer: Signed off is the current pay run only, as before 1.66.0.
        signedRows = filteredSignedReportsForCurrentRun.map { user in
            ManagerTimesheetRow(id: "\(user.id)|\(Int(week.start.timeIntervalSince1970))", user: user, week: week)
        }
        // The script did not answer: the list this device built before 1.66.0.
        var rows: [ManagerTimesheetRow] = []
        var seen = Set<String>()
        for user in managerScopeUsers {
            let documentStarts = TimesheetDraftStore.discoverStoredWeekStarts(userId: user.id)
            for periodStart in TimesheetApprovalPolicy.awaitingPayPeriodStarts(
                user: user,
                documentStarts: documentStarts,
                settings: settings
            ) {
                let storedEnd = TimesheetDraftStore.storedPeriodEnd(userId: user.id, weekStart: periodStart)
                let period = TimesheetPayrollPolicy.periodMatchingStoredStart(
                    periodStart,
                    storedEnd: storedEnd,
                    settings: settings
                )
                let id = "\(user.id)|\(Int(period.start.timeIntervalSince1970))"
                guard seen.insert(id).inserted else { continue }
                rows.append(ManagerTimesheetRow(id: id, user: user, week: period))
            }
        }
        awaitingRows = rows.sorted { lhs, rhs in
            if lhs.week.start != rhs.week.start { return lhs.week.start > rhs.week.start }
            return lhs.user.fullName.localizedCaseInsensitiveCompare(rhs.user.fullName) == .orderedAscending
        }
    }

    private func openDeepLinkedTimesheetIfNeeded() {
        guard !didAutoOpenReview else { return }
        guard let userId = initialReviewUserId?.trimmingCharacters(in: .whitespacesAndNewlines), !userId.isEmpty else { return }
        guard extraReviewUser != nil || userStore.organizationUsers.contains(where: { $0.id == userId }) else { return }
        let weekStart = week.start
        guard TimesheetSignoffDeepLinkGate.consume(userId: userId, weekStart: weekStart) else {
            didAutoOpenReview = true
            return
        }
        didAutoOpenReview = true
        autoOpenReview = TimesheetAutoOpenTarget(userId: userId, weekStart: weekStart)
    }

    /// A failed read is a failure (`PayInputsLoad`), never an empty history.
    private func loadDayRateHistory() async {
        let result = await PayInputsLoad.loadHistory(firebaseBackend)
        await MainActor.run {
            if let history = result.history { dayRateHistoryCollection = history }
            payInputsState = result.state
        }
    }

    private func exportSignedTimesheets() async {
        guard !isExporting else { return }
        isExporting = true
        exportMessage = nil
        defer { isExporting = false }
        // Nothing is exported (or frozen) until pay can be worked out from loaded inputs. The rates are read again here: a
        // sheet without its frozen figures is priced now, and a rate may have changed since this list was opened.
        await loadDayRateHistory()
        if let blocked = payInputsBlockMessage {
            // Only the person's own sheet has a Retry button; here the same button is pressed again.
            exportMessage = blocked.replacingOccurrences(of: "tap Retry", with: "try again")
            return
        }

        guard let exporter = userStore.displayUser else {
            exportMessage = "Failed: no signed-in manager/admin to receive the export email."
            return
        }
        // The email function's `timesheet_export` sends only to the caller's own sign-in (ID token) email (web #334):
        // the signed-in Auth email, else the users-document copy.
        let recipientEmail = TimesheetExportRecipient.email(
            authEmail: Auth.auth().currentUser?.email,
            profileEmail: exporter.email
        )

        let orgName = firebaseBackend.currentOrganization?.name ?? "Organization"
        let policy = firebaseBackend.currentOrganization?.settings.payrollTimePolicy ?? .default
        let scheduleOptions = firebaseBackend.currentOrganization?.settings.myScheduleOptions ?? MyScheduleOptions()
        // RULEBOOK 1.66.0 §8: every row Signed off lists — signed, unexported sheets of any age, each with its own pay
        // run. The bookings must be loaded from the earliest of those runs (the gate below).
        let targets = signedRows
        let exportStart = targets.map(\.week.start).min() ?? week.start
        // RULEBOOK 1.43.0 §8 (review r318): an export waits for the same server-confirmed bookings gate as sign-off.
        PayInputsLoad.ensurePeriodBookings(
            firebaseBackend: firebaseBackend, bookingStore: bookingStore, managerScheduleStore: managerScheduleStore,
            from: exportStart, retryFailed: true
        )
        if let blocked = PayInputsLoad.blockMessage(
            state: payInputsState,
            organization: firebaseBackend.currentOrganization,
            bookings: PayInputsLoad.periodBookings(
                firebaseBackend: firebaseBackend, bookingStore: bookingStore, managerScheduleStore: managerScheduleStore,
                from: exportStart
            ),
            scope: .othersPay
        ) {
            exportMessage = blocked
            return
        }
        guard let exportOrgId = firebaseBackend.currentOrganization?.firestoreDocumentId else {
            exportMessage = "Failed: no organisation."
            return
        }
        // RULEBOOK 1.47.0 §8 (review of #234 item 5): the booking-change check needs the whole pay run's bookings AND the
        // operatives list (the person's ids); until both have loaded nothing is exported (never fail open).
        func gateReady() -> Bool {
            PayInputsLoad.periodBookings(
                firebaseBackend: firebaseBackend, bookingStore: bookingStore, managerScheduleStore: managerScheduleStore,
                from: exportStart
            ).loaded && operativeStore.finishedLoadOrganizationId == exportOrgId && !operativeStore.isLoading
        }
        func name(_ user: AppUser) -> String { user.fullName.isEmpty ? user.email : user.fullName }
        /// What a sheet's signed copy is checked against and made from, as this phone holds it now.
        func exportInputs() -> SignedTimesheetChanges.Inputs {
            SignedTimesheetChanges.Inputs(
                bookings: bookingStore.bookings,
                managerBookings: managerScheduleStore.managerSiteBookings,
                operatives: operativeStore.allOperatives,
                projects: projectStore.projects,
                smallWorks: projectStore.smallWorks,
                organization: firebaseBackend.currentOrganization,
                users: userStore.organizationUsers,
                liveLoaded: gateReady()
            )
        }

        // Review r318 (web `runTimesheetExport`). 1. Prepare every sheet — fresh read, snapshot built (an empty frozen one
        // rebuilt) BEFORE `exportedAt` — checking the gate before each person. Nothing is written here, so a gate that
        // closes stops the export with nobody stamped. A sheet exported elsewhere, or not signed in its fresh copy, is left.
        var prepared: [(operative: AppUser, draft: TimesheetDraft, week: WeekRange, sheetUserId: String)] = []
        var skippedElsewhere: [String] = []
        /// RULEBOOK 1.47.0 §8: sheets left out because their bookings changed since they were signed.
        var skippedChanged: [String] = []
        /// Review of #240: people whose pay details could not be loaded (their pay-profile read failed).
        var skippedPay: [String] = []
        /// RULEBOOK 1.54.0 §8: sheets left out because late extras wait for the line manager.
        var skippedLateExtras: [String] = []
        /// RULEBOOK 1.190.0 §8: sheets no longer signed, or no longer there, when they were read here.
        var skippedUnsigned: [String] = []
        var skippedMissing: [String] = []
        /// Exported people whose UTR and VAT number were asked for and could not be read.
        var taxNumbersUnread: [String] = []
        // RULEBOOK 1.134.0 §8 (row 11, `timesheetExportPayWait`): while anyone listed still has their pay details loading,
        // nobody is exported and the button reads "Loading pay details…". A person whose pay could not be read (`failed`)
        // does not hold the others: they are named and skipped below, as before.
        let payStatuses: [String] = targets.map { target in
            guard let blocked = PrivatePayOverlayReadiness.blockMessage(scope: .forPerson(live(target.user))) else { return "ready" }
            return blocked == PrivatePayOverlayReadiness.loadingMessage ? "loading" : "failed"
        }
        if let payWait = CanonicalBusinessEngine.timesheetExportPayWait(payStatuses) {
            if payWait.wait {
                exportMessage = payWait.message ?? PrivatePayOverlayReadiness.loadingMessage
                return
            }
        } else if payStatuses.contains("loading") {
            // The script did not answer: never export while pay is still loading.
            exportMessage = PrivatePayOverlayReadiness.loadingMessage
            return
        }
        for target in targets {
            // RULEBOOK §8 (review of #240): the person as the roster holds them now, pay laid over.
            let op = live(target.user)
            // RULEBOOK 1.66.0 §8: this row's own pay run, and the id its sheet is stored under (the person's own id, or a
            // former / same-email id the queue found it under).
            let week = target.week
            let sheetUserId = target.sheetUserId ?? op.id
            guard gateReady() else {
                exportMessage = TimesheetDraftStore.exportStoppedMessage
                return
            }
            // The pay gate for this person, checked again for each one (review of #240): still loading stops the export;
            // their pay could not be loaded skips and names them.
            if let blocked = PrivatePayOverlayReadiness.blockMessage(scope: .forPerson(op)) {
                if blocked == PrivatePayOverlayReadiness.loadingMessage {
                    exportMessage = blocked
                    return
                }
                skippedPay.append(name(op))
                continue
            }
            let fresh = await TimesheetDraftStore.refreshFromCloudReporting(
                userId: sheetUserId,
                weekStart: week.start,
                firebaseBackend: firebaseBackend,
                organizationId: exportOrgId
            )
            // RULEBOOK 1.190.0 §1: a sheet with a day no calendar has is named and does not hold the others.
            if fresh.draft?.datesUnread == true {
                skippedPay.append(name(op))
                continue
            }
            if fresh.failed {
                exportMessage = TimesheetDraftStore.periodReadFailedMessage
                return
            }
            guard let sheet = fresh.draft else {
                skippedMissing.append(name(op))
                continue
            }
            switch TimesheetExportReadySheet.of(
                sheet, person: op, week: week, viewer: exporter, inputs: exportInputs(),
                history: dayRateHistoryCollection, payLoaded: payInputsState == .loaded
            ) {
            case .ready(var d):
                guard TimesheetDraftStore.applyExport(to: &d, at: Date()) else { continue }
                prepared.append((operative: op, draft: d, week: week, sheetUserId: sheetUserId))
            case .exported:
                skippedElsewhere.append(name(op))
            case .unsigned:
                skippedUnsigned.append(name(op))
            case .changed:
                skippedChanged.append(name(op))
            case .lateExtras:
                skippedLateExtras.append(name(op))
            case .stopped(let message):
                exportMessage = message
                return
            }
        }
        // The gate once more after the last read, still before anything is written.
        if !prepared.isEmpty && !gateReady() {
            exportMessage = TimesheetDraftStore.exportStoppedMessage
            return
        }

        // 2. Stamp the prepared sheets exported, one by one; a failure stops the rest (those already stamped are kept).
        var stamped: [(operative: AppUser, draft: TimesheetDraft, week: WeekRange)] = []
        var stampError: String?
        // The bookings, people and jobs as last fully loaded: a reload that starts while sheets are being stamped never
        // reads as "bookings changed".
        var inputs = exportInputs()
        for row in prepared {
            // RULEBOOK 1.54.0 (third review of #337, web `stampTimesheetExport`): only the export fields — the signed
            // snapshot and `exportedAt` — in a transaction that re-reads the sheet and stamps nothing when it is already
            // exported or its late extras now wait for the line manager (a late extra added meanwhile is never overwritten).
            // RULEBOOK 1.176.0 §8: the snapshot is made from that sheet, asked the same questions as above.
            guard let exportedAt = row.draft.exportedAt else { continue }
            var asStored = TimesheetExportReadySheet.unsigned
            let result: String
            do {
                result = try await firebaseBackend.stampTimesheetExport(
                    organizationId: exportOrgId,
                    userId: row.sheetUserId,
                    weekStart: row.week.start,
                    exportedAt: exportedAt,
                    // RULEBOOK 1.55.0 §8 (review of #243 M1): the version this snapshot was prepared from, only.
                    documentId: row.draft.versionDocumentId
                ) { stored, documentId in
                    if gateReady() { inputs = exportInputs() }
                    asStored = TimesheetDraftStore.sheet(stored: stored, documentId: documentId, prepared: row.draft).map {
                        TimesheetExportReadySheet.of(
                            $0, person: row.operative, week: row.week, viewer: exporter, inputs: inputs,
                            history: dayRateHistoryCollection, payLoaded: payInputsState == .loaded
                        )
                    } ?? .stopped(TimesheetDraftStore.periodReadFailedMessage)
                    guard case .ready(let sheet) = asStored else { return nil }
                    return TimesheetDraftStore.asFirestoreMap(sheet)["weeklyReportOverride"] as? [String: Any]
                }
            } catch {
                stampError = "Couldn't export \(name(row.operative))'s timesheet: \(error.localizedDescription)"
                break
            }
            if result == "left-out", case .stopped(let message) = asStored {
                stampError = "Couldn't export \(name(row.operative))'s timesheet: \(message)"
                break
            }
            switch (result, asStored) {
            case ("stamped", .ready(var sheet)):
                sheet.exportedAt = exportedAt
                TimesheetDraftStore.save(sheet, userId: row.sheetUserId, weekStart: row.week.start, weekEnd: row.week.end)
                TimesheetDraftStore.rememberLoadedCopy(sheet, userId: row.sheetUserId, weekStart: row.week.start)
                stamped.append((operative: row.operative, draft: sheet, week: row.week))
            case ("late-extras-waiting", _), ("left-out", .lateExtras):
                skippedLateExtras.append(name(row.operative))
            case ("left-out", .changed):
                skippedChanged.append(name(row.operative))
            case ("already-exported", _), ("superseded", _), ("left-out", .exported):
                // RULEBOOK 1.55.0: `superseded` — a later revision exists; that one is exported on its own.
                skippedElsewhere.append(name(row.operative))
            case ("missing", _):
                skippedMissing.append(name(row.operative))
            default:
                skippedUnsigned.append(name(row.operative))
            }
        }

        // 3. Deliver every stamped sheet — PDF from the copy that was saved, backup, then one email — each person on
        // their own: one failure never skips the rest. Tax ids only for the people being delivered.
        var delivery = TimesheetExportHelper.Delivery()
        if !stamped.isEmpty {
            var taxIdsByUserId: [String: CanonicalBusinessEngine.CanonicalSensitiveProfile] = [:]
            for row in stamped {
                if let ids = await InvoicePDFGenerationSupport.taxIdsForExport(
                    subject: row.operative,
                    requested: includeTaxIdsInExport,
                    userStore: userStore
                ) {
                    taxIdsByUserId[row.operative.id] = ids
                } else if CanonicalBusinessEngine.exportIncludesSensitiveFields(
                    requested: includeTaxIdsInExport, canView: userStore.canViewSensitiveProfile(of: row.operative.id)
                ) {
                    taxNumbersUnread.append(name(row.operative))
                }
            }
            // RULEBOOK 1.66.0 §8 / 1.134.0 (row 10, `timesheetExportEmailBatches`): one delivery (PDFs, backup and one
            // email) per pay run, oldest first, grouped by the run's organisation-zone start and end days; each email's
            // title is the run's `paymentRunPeriodText`.
            let runSheets = stamped.map {
                (startDayKey: OrganizationWeekSupport.dayKey($0.week.start), endDayKey: OrganizationWeekSupport.dayKey($0.week.end))
            }
            typealias StampedRow = (operative: AppUser, draft: TimesheetDraft, week: WeekRange)
            var runRows: [[StampedRow]] = []
            var runTitles: [String?] = []
            let batches = CanonicalBusinessEngine.timesheetExportEmailBatches(runSheets) ?? []
            let batchedCount = batches.reduce(0) { $0 + $1.indexes.count }
            if !batches.isEmpty && batchedCount == stamped.count {
                for batch in batches {
                    let validIndexes: [Int] = batch.indexes.filter { stamped.indices.contains($0) }
                    let rowsOfRun: [StampedRow] = validIndexes.map { stamped[$0] }
                    runRows.append(rowsOfRun)
                    runTitles.append(batch.periodText)
                }
            } else {
                // The script did not answer (or left a sheet out): still one email per run, so no stamped sheet is
                // left undelivered.
                let byRun: [String: [StampedRow]] = Dictionary(grouping: stamped) { row in
                    "\(Int64(row.week.start.timeIntervalSince1970))|\(Int64(row.week.end.timeIntervalSince1970))"
                }
                for key in byRun.keys.sorted() {
                    guard let rowsOfRun = byRun[key] else { continue }
                    runRows.append(rowsOfRun)
                    runTitles.append(nil)
                }
            }
            for (runIndex, rows) in runRows.enumerated() {
                guard let runWeek = rows.first?.week else { continue }
                let part = await TimesheetExportHelper.deliver(
                    stamped: rows.map { (operative: $0.operative, draft: $0.draft) },
                    week: runWeek,
                    periodText: runTitles[runIndex],
                    bookingStore: bookingStore,
                    managerScheduleStore: managerScheduleStore,
                    operativeStore: operativeStore,
                    projectStore: projectStore,
                    dayRateHistory: dayRateHistoryCollection,
                    payrollPolicy: policy,
                    organization: firebaseBackend.currentOrganization,
                    organizationName: orgName,
                    scheduleOptions: scheduleOptions,
                    organizationUsers: userStore.organizationUsers,
                    recipientEmail: recipientEmail,
                    recipientName: name(exporter),
                    firebaseBackend: firebaseBackend,
                    taxIdsByUserId: taxIdsByUserId
                )
                delivery.sentCount += part.sentCount
                delivery.notSent += part.notSent
                delivery.backupSkipped += part.backupSkipped
                if delivery.emailProblem == nil { delivery.emailProblem = part.emailProblem }
                delivery.emailRuns += part.emailRuns
            }
            refreshVersion += 1
            rebuildAwaitingRows()
            // An export adds rows: never serve the cached list (the landing reads it again too).
            ExportedTimesheetHistoryLoader.invalidate()
            await loadExportedHistory(forceRefresh: true)
            selectedTab = .exported
        }
        exportMessage = TimesheetExportMessages.summaryMessage(
            stamped: stamped.map { name($0.operative) },
            notSent: delivery.notSent,
            emailProblem: delivery.emailProblem,
            recipientEmail: recipientEmail.isEmpty ? nil : recipientEmail,
            sentCount: delivery.sentCount,
            backupSkipped: delivery.backupSkipped,
            skipped: skippedElsewhere,
            stampError: stampError,
            emailRuns: delivery.emailRuns,
            taxNumbersUnread: taxNumbersUnread
        )
        for line in TimesheetExportMessages.skipLines(notSigned: skippedUnsigned, missing: skippedMissing) {
            exportMessage = [exportMessage, line].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
        }
        if !skippedChanged.isEmpty {
            let line = "\(skippedChanged.joined(separator: ", ")): \(CanonicalBusinessEngine.signedTimesheetExportSkippedMessage)"
            exportMessage = [exportMessage, line].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
        }
        if !skippedLateExtras.isEmpty {
            let line = "\(skippedLateExtras.joined(separator: ", ")): \(CanonicalBusinessEngine.timesheetLateExtrasExportSkippedMessage)"
            exportMessage = [exportMessage, line].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
        }
        if !skippedPay.isEmpty {
            let line = "\(skippedPay.joined(separator: ", ")): \(PrivatePayOverlayReadiness.exportSkippedMessage)"
            exportMessage = [exportMessage, line].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
        }
        // One haptic for the export: saved when sheets were stamped and none failed, refused when a stamp failed, and
        // nothing when every sheet was skipped (nothing was written).
        if stampError != nil {
            Feedback.saved(false)
        } else if !stamped.isEmpty {
            Feedback.saved(true)
        }
    }

    /// RULEBOOK 1.43.0 (review r318, web `downloadExportedPdf`): Exported → Download PDF rebuilds the PDF from the
    /// stored, exported sheet (a fresh read when it answers) — never re-stamps it. A sheet exported before signed copies
    /// were kept (no stored `weeklyReportOverride`) is rebuilt from today's bookings and rates, so the person confirms
    /// first and the PDF says so.
    private func downloadExportedPDF(_ row: ExportedTimesheetHistoryRow, confirmedRebuild: Bool) async {
        // Review of #259 (web `UNRESOLVED_PDF_NO_SNAPSHOT_MESSAGE`): a sheet whose person is nobody in the organisation
        // has no pay record to read — its PDF is drawn only from the stored signed snapshot.
        if row.unresolvedPerson {
            guard row.draft.weeklyReportOverride != nil else {
                exportMessage = "This sheet was exported before signed copies were kept and its person is no longer in the organisation, so its PDF can't be rebuilt."
                return
            }
        } else if let blocked = await payInputsBlockForExportedPDF(row) {
            exportMessage = blocked
            return
        }
        await drawExportedPDF(row, confirmedRebuild: confirmedRebuild)
    }

    /// The pay inputs a rebuilt PDF needs: nil when they are loaded, else the message to show.
    private func payInputsBlockForExportedPDF(_ row: ExportedTimesheetHistoryRow) async -> String? {
        // A PDF rebuilt from today's rates reads them again; one drawn from the saved copy needs none.
        if payInputsState != .loaded || row.draft.weeklyReportOverride == nil { await loadDayRateHistory() }
        PayInputsLoad.ensurePeriodBookings(
            firebaseBackend: firebaseBackend, bookingStore: bookingStore, managerScheduleStore: managerScheduleStore,
            from: row.week.start, retryFailed: true
        )
        if let blocked = PayInputsLoad.blockMessage(
            state: payInputsState,
            organization: firebaseBackend.currentOrganization,
            bookings: PayInputsLoad.periodBookings(
                firebaseBackend: firebaseBackend, bookingStore: bookingStore, managerScheduleStore: managerScheduleStore,
                from: row.week.start
            ),
            scope: .forPerson(live(row.user))
        ) {
            return blocked
        }
        return nil
    }

    private func drawExportedPDF(_ row: ExportedTimesheetHistoryRow, confirmedRebuild: Bool) async {
        var sheet = row.draft
        // Review of #259 (B1): a fresh copy is read only when the listed row IS `timesheet_{uid}_{start}` — for any
        // other stored document that read would name a different sheet (and clear this device's copy of it).
        if row.opensReview, let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId {
            let fresh = await TimesheetDraftStore.refreshFromCloudReporting(
                userId: live(row.user).id,
                weekStart: row.week.start,
                firebaseBackend: firebaseBackend,
                organizationId: orgId
            )
            // RULEBOOK 1.55.0 §8: only a fresh copy of the SAME version (an earlier version, or an open revision on
            // top, never replaces the version this row shows).
            if let draft = fresh.draft, draft.exportedAt != nil,
               row.draft.versionDocumentId == nil || draft.versionDocumentId == row.draft.versionDocumentId {
                sheet = draft
            }
        }
        // RULEBOOK 1.190.0 §1: no figures from a sheet with a day no calendar has.
        guard sheet.datesUnread != true else {
            exportMessage = TimesheetDraftStore.periodReadFailedMessage
            return
        }
        let rebuilt = sheet.weeklyReportOverride == nil
        if rebuilt && !confirmedRebuild {
            rebuiltExportConfirmRow = row
            return
        }
        let taxIds = await InvoicePDFGenerationSupport.taxIdsForExport(
            subject: live(row.user),
            requested: includeTaxIdsInExport,
            userStore: userStore
        )
        let name = live(row.user).fullName.isEmpty ? live(row.user).email : live(row.user).fullName
        let attachment: TimesheetExportHelper.PDFAttachment
        do {
            attachment = try TimesheetExportHelper.makeSheetPDF(
            operative: live(row.user),
            week: row.week,
            draft: sheet,
            bookingStore: bookingStore,
            managerScheduleStore: managerScheduleStore,
            operativeStore: operativeStore,
            projectStore: projectStore,
            dayRateHistory: dayRateHistoryCollection,
            payrollPolicy: firebaseBackend.currentOrganization?.settings.payrollTimePolicy ?? .default,
            organization: firebaseBackend.currentOrganization,
            organizationName: firebaseBackend.currentOrganization?.name ?? "Organization",
            scheduleOptions: firebaseBackend.currentOrganization?.settings.myScheduleOptions ?? MyScheduleOptions(),
            organizationUsers: userStore.organizationUsers,
            taxIds: taxIds,
            rebuiltNote: rebuilt ? TimesheetExportMessages.rebuiltExportNote() : nil
            )
        } catch {
            exportMessage = TimesheetExportHelper.pdfFailureMessage(name: name, error: error)
            return
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(attachment.fileName)
        do {
            try attachment.data.write(to: url, options: .atomic)
            exportedShareFile = ExportedPDFShareFile(url: url)
        } catch {
            exportMessage = "Couldn't build the PDF for \(name) (\(error.localizedDescription))."
        }
    }

    /// RULEBOOK 1.55.0 §8: Download PDF of an earlier (frozen) version under an Exported row — built from that
    /// version's own stored copy (its snapshot), with its invoice number and REV label; never re-stamped.
    private func downloadEarlierVersionPDF(_ version: TimesheetVersionInfo, of row: ExportedTimesheetHistoryRow) {
        let chain = TimesheetVersionChainCache.chain(for: version.documentId)
        guard let decoded = TimesheetDraftStore.decodeFirestoreMap(FirebaseBackend.versionRow(version, chain: chain)),
              decoded.datesUnread != true else {
            exportMessage = "Couldn't read this version of the timesheet."
            return
        }
        let earlierRow = ExportedTimesheetHistoryRow(id: "\(row.id)|\(version.documentId)", user: row.user, week: row.week, draft: decoded)
        Task { await downloadExportedPDF(earlierRow, confirmedRebuild: false) }
    }

    /// Keep exported timesheets discoverable across many pay periods (not just the current filter week).
    private func loadExportedHistory(forceRefresh: Bool = false) async {
        // Review of #268 (M2): several loads can overlap (.task, the tab, the roster arriving); only the latest one's
        // answer is shown, so an older read made before the roster loaded never replaces a newer one.
        exportedHistoryGeneration += 1
        let generation = exportedHistoryGeneration
        let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId
        isLoadingExportedHistory = true
        let rows = await ExportedTimesheetHistoryLoader.load(
            users: usersForExportedHistory(),
            viewer: userStore.displayUser,
            firebaseBackend: firebaseBackend,
            userStore: userStore,
            settings: settings,
            extraWeekStart: week.start,
            forceRefresh: forceRefresh
        )
        guard generation == exportedHistoryGeneration else { return }
        guard orgId == firebaseBackend.currentOrganization?.firestoreDocumentId else {
            // The organisation changed while loading: drop the answer, never leave the list stuck on loading.
            isLoadingExportedHistory = false
            return
        }
        exportedHistory = rows
        exportedHistoryLoadedOnce = true
        isLoadingExportedHistory = false
    }

    /// RULEBOOK 1.31.0 §8 `exportedTimesheetHistorySubjects`: User Timesheets people, the viewer's own exported sheets
    /// (read-only: `timesheetWriterIsReviewer` still refuses a review of one's own sheet) and inactive or deleted people
    /// in scope. The Exported list and its count both read this.
    private func usersForExportedHistory() -> [AppUser] {
        guard let currentUser = userStore.displayUser else { return [] }
        return userStore.exportedTimesheetHistoryUsers(viewer: currentUser)
    }

    /// RULEBOOK 1.22.0 §8 `CanonicalBusinessEngine.timesheetTotals` for a list row: decided, as the export invoice
    /// (a declined expense never counts). Nil when the script did not answer.
    /// RULEBOOK §8 (review of #240): a person kept on a row, as the roster holds them now (pay laid over).
    private func live(_ user: AppUser) -> AppUser { UserStore.livePerson(user, in: userStore.organizationUsers) }

    private func operativeSummary(for user: AppUser, draft: TimesheetDraft, week reviewWeek: WeekRange? = nil) -> RulebookTimesheetTotals? {
        let policy = firebaseBackend.currentOrganization?.settings.payrollTimePolicy ?? .default
        let scheduleOptions = firebaseBackend.currentOrganization?.settings.myScheduleOptions ?? MyScheduleOptions()
        let range = reviewWeek ?? week
        let summary = TimesheetPayrollCollector.collect(
            for: user,
            week: range,
            bookings: bookingStore.bookings,
            managerBookings: managerScheduleStore.managerSiteBookings,
            operatives: operativeStore.allOperatives,
            projects: projectStore.projects,
            smallWorks: projectStore.smallWorks,
            history: dayRateHistoryCollection,
            policy: policy,
            organization: firebaseBackend.currentOrganization,
            scheduleOptions: scheduleOptions,
            relatedUsers: userStore.organizationUsers
        )
        .asSigned(
            draft: draft, waitingFor: SignedTimesheetChangeContext.shared.change(draft: draft, user: user, period: range)?.waitingFor,
            bookings: bookingStore.bookings, managerBookings: managerScheduleStore.managerSiteBookings
        )
        return TimesheetTotalsSource.totals(lines: summary.lineItems, draft: draft, decided: true, subject: user, period: range.start...range.end)
    }

    private func formatHours(_ value: Double) -> String {
        let rounded = (value * 2).rounded() / 2
        if abs(rounded - rounded.rounded()) < 0.001 {
            return String(format: "%.0f", rounded)
        }
        return String(format: "%.1f", rounded)
    }

    /// "16–30 Nov 2026 · Exported 24 Nov, 20:07" in the organisation's time zone (web `formatCompactPayRun`,
    /// `formatExportedStamp`). Before 24 Nov the export time used the device's zone.
    private func exportedRowLine(_ row: ExportedTimesheetHistoryRow) -> String {
        let zone = OrganizationRulebookContext.timeZone
        let run = TimesheetListDisplay.compactPayRun(start: row.week.start, end: row.week.end, timeZone: zone)
        guard let exportedAt = row.draft.exportedAt else { return run }
        return "\(run) · Exported \(TimesheetListDisplay.exportedStamp(exportedAt, timeZone: zone))"
    }

    /// VoiceOver: "Download PDF of Luke Baldino, 16–30 Nov 2026, REV 1".
    private func exportedDownloadLabel(_ row: ExportedTimesheetHistoryRow) -> String {
        let person = live(row.user).fullName.isEmpty ? live(row.user).email : live(row.user).fullName
        let run = TimesheetListDisplay.compactPayRun(start: row.week.start, end: row.week.end, timeZone: OrganizationRulebookContext.timeZone)
        let revisionNumber = row.draft.revision ?? 0
        let revision = revisionNumber > 0 ? ", REV \(revisionNumber)" : ""
        return "Download PDF of \(person), \(run)\(revision)"
    }

    /// RULEBOOK §11 `lineManagerSummary` over every users document of the organisation (owner 24 Nov, web #451):
    /// "Not set", "No line manager", a name, "First +N more", or "Unknown person" for an id nobody goes by. Before,
    /// only `assignedManagerUserId` was matched exactly against the folded roster ("Unknown" / "Unassigned").
    private func lineManagerName(for user: AppUser) -> String {
        LineManagerLabelCache.shared.label(for: user, roster: userStore.unfoldedOrganizationUsers)
    }
}

/// A PDF to share from the Exported tab.
private struct ExportedPDFShareFile: Identifiable {
    let id = UUID()
    let url: URL
}

/// RULEBOOK 1.31.0 §8 `exportedTimesheetHistorySubjects` (web `loadExportedTimesheetHistory`): the rows of User Timesheets →
/// Exported. Shared by that list and the Timesheets landing's "Exported" figure, so the two always count the same rows —
/// before, the landing counted only the current pay run's sheets (issue 20: it read 0 while the list held 5). An admin
/// also gets the sheets whose stored person is nobody in the organisation ("Unknown person · <hint>"), once the roster
/// has loaded (web `includeUnresolved` + `rosterLoaded`).
private enum ExportedTimesheetHistoryLoader {
    /// Review of #268 (M1): how long a result is reused. The landing and User Timesheets both ask for the list (and a line
    /// manager whose organisation-wide read is refused falls back to up to 400 sheets per person), so one answer serves
    /// both for a short while instead of reading everything twice.
    static let cacheSeconds: TimeInterval = 60

    private struct Entry {
        let rows: [ExportedTimesheetHistoryRow]
        let at: Date
    }

    private static var cache: [String: Entry] = [:]
    /// A load already running for a key; a second caller waits for it rather than starting its own.
    private static var inFlight: [String: Task<[ExportedTimesheetHistoryRow], Never>] = [:]

    /// The cache key: organisation, viewer, the people asked about and whether the roster had loaded (an admin's
    /// "Unknown person" rows depend on it). A roster or scope change is a new key, so it is never served a stale answer.
    static func cacheKey(organizationId: String?, viewerId: String?, userIds: [String], rosterLoaded: Bool, extraWeekStart: Date?) -> String {
        let ids = userIds.map { $0.lowercased() }.sorted().joined(separator: ",")
        let week = extraWeekStart.map { String(Int($0.timeIntervalSince1970)) } ?? "-"
        return [organizationId ?? "-", viewerId ?? "-", ids, rosterLoaded ? "roster" : "noRoster", week].joined(separator: "|")
    }

    /// Web #414c / review of #414: the organisation's `deletedPeople` records (admins and managers may read them), never
    /// waiting more than 5 s. A refused, failed or slow read gives [] (the rows keep "Unknown person · <hint>"). The names
    /// are kept for `cacheSeconds`, so a list that follows other people's exports does not read them again each time.
    static func formerPeople(firebaseBackend: FirebaseBackend, organizationId: String) async -> [[String: Any]] {
        if let held = formerPeopleHeld, held.organizationId == organizationId, Date().timeIntervalSince(held.at) < cacheSeconds {
            return held.rows
        }
        let rows = await readFormerPeople(firebaseBackend: firebaseBackend, organizationId: organizationId)
        if !rows.isEmpty { formerPeopleHeld = (organizationId, rows, Date()) }
        return rows
    }

    private static var formerPeopleHeld: (organizationId: String, rows: [[String: Any]], at: Date)?

    private static func readFormerPeople(firebaseBackend: FirebaseBackend, organizationId: String) async -> [[String: Any]] {
        await withTaskGroup(of: [[String: Any]]?.self) { group -> [[String: Any]] in
            group.addTask { await firebaseBackend.loadFormerPeople(organizationId: organizationId) }
            group.addTask {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? []
        }
    }

    /// Drops every cached answer (after an export, which adds rows).
    static func invalidate() {
        cache.removeAll()
        inFlight.removeAll()
        FirebaseBackend.forgetExportedTimesheets()
    }

    /// `users` is `UserStore.exportedTimesheetHistoryUsers(viewer:)`; `extraWeekStart` a pay run this device's own copies
    /// are also looked for under (the list's open period). `forceRefresh` skips a cached answer (it still joins a load
    /// that is already running only when not forced).
    static func load(
        users: [AppUser],
        viewer: AppUser?,
        firebaseBackend: FirebaseBackend,
        userStore: UserStore,
        settings: OrganizationInvoicingSettings,
        extraWeekStart: Date?,
        forceRefresh: Bool = false,
        now: Date = Date()
    ) async -> [ExportedTimesheetHistoryRow] {
        let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId
        let rosterLoaded = orgId.map { org in
            (userStore.organizationUsersFinishedLoadOrganizationId ?? "").caseInsensitiveCompare(org) == .orderedSame
        } ?? false
        let key = cacheKey(
            organizationId: orgId,
            viewerId: viewer?.id,
            userIds: users.map(\.id),
            rosterLoaded: rosterLoaded,
            extraWeekStart: extraWeekStart
        )
        if forceRefresh {
            FirebaseBackend.forgetExportedTimesheets()
        } else {
            if let entry = cache[key], now.timeIntervalSince(entry.at) < cacheSeconds { return entry.rows }
            if let running = inFlight[key] { return await running.value }
        }
        let task = Task { @MainActor in
            await loadUncached(
                users: users,
                viewer: viewer,
                firebaseBackend: firebaseBackend,
                userStore: userStore,
                settings: settings,
                extraWeekStart: extraWeekStart
            )
        }
        inFlight[key] = task
        let rows = await task.value
        // Only the load still registered for this key may store its answer, so an older load that finishes after a
        // forced one (or after `invalidate()`) never puts a stale list back in the cache.
        if inFlight[key] == task {
            inFlight[key] = nil
            cache[key] = Entry(rows: rows, at: Date())
        }
        return rows
    }

    private static func loadUncached(
        users: [AppUser],
        viewer: AppUser?,
        firebaseBackend: FirebaseBackend,
        userStore: UserStore,
        settings: OrganizationInvoicingSettings,
        extraWeekStart: Date?
    ) async -> [ExportedTimesheetHistoryRow] {
        // Web `includeUnresolved` (17 Nov follow-up): an admin also sees exported sheets whose stored person is nobody in
        // the organisation (a deleted person) as "Unknown person · <hint>", never dropped.
        let viewerIsAdmin = viewer?.isRosterAdmin == true
        guard !users.isEmpty || viewerIsAdmin else { return [] }

        let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId
        let roster = userStore.organizationUsers
        // Review of #259 (S5): no "Unknown person" row until the organisation roster has loaded.
        let rosterLoaded = orgId.map { org in
            (userStore.organizationUsersFinishedLoadOrganizationId ?? "").caseInsensitiveCompare(org) == .orderedSame
        } ?? false
        let viewerIsOperative = viewer.map { $0.rosterListKind == .operatives } ?? true
        // Guardrail 1 (`w-timesheet-lookups`): a sheet belongs to a person under every id they go by (`personIdSet` via
        // `RulebookPeople.ownerIds`), and one person's several records are one person (web `exportedSheetOwnerResolver`).
        let idsOf: (AppUser) -> [String] = { RulebookPeople.ownerIds(for: $0, users: roster) }
        // Web #414c (owner 23 Nov, issue 20): an admin's "Unknown person" row of a deleted person reads "Former: <name>"
        // (`formerPersonForId` over `deletedPeople`). A refused, failed or slow (over 5 s) read gives none, and the rows
        // keep "Unknown person · <hint>".
        let includeUnresolved = viewerIsAdmin && rosterLoaded
        var formerPeople: [[String: Any]] = []
        if includeUnresolved, let orgId {
            formerPeople = await ExportedTimesheetHistoryLoader.formerPeople(firebaseBackend: firebaseBackend, organizationId: orgId)
        }
        let owner = PersonTimesheetLookup.exportedOwnerResolver(
            users: users,
            roster: roster,
            idsOf: idsOf,
            includeUnresolved: includeUnresolved,
            organizationId: orgId ?? "",
            formerPeople: formerPeople
        )
        // The people on the list once each (their records folded).
        var people: [AppUser] = []
        var seenPeople = Set<String>()
        for member in users {
            let person = owner(member.id)?.user ?? member
            if seenPeople.insert(person.id).inserted { people.append(person) }
        }

        let began = TimesheetSaveOrder.shared.now
        // Cloud rows per listed person (keyed by their id), plus admins' unresolved people.
        var cloudByUser: [String: (user: AppUser, rows: [[String: Any]], unresolved: Bool, former: Bool)] = [:]
        /// Whether the rows hold every version of each pay run (the per-person read). Only then is a version chain
        /// remembered (`TimesheetVersionChainCache`); the organisation-wide read holds exported versions only (S4).
        var complete = false
        if let orgId {
            do {
                // Web fast path: one organisation-wide read of every exported sheet, each matched to its person. A read
                // that answers with none is the answer (review of #259, S3); only a refused read falls back.
                let all = try await firebaseBackend.listExportedTimesheets(organizationId: orgId)
                for row in all {
                    guard let found = owner((row["__subjectId"] as? String) ?? "") else { continue }
                    cloudByUser[found.user.id.lowercased(), default: (found.user, [], found.unresolved, found.former)].rows.append(row)
                }
            } catch {
                complete = true
                // Each person under every id, up to 8 people at a time (review of #259, S2; web `mapInBatches`).
                let backend = firebaseBackend
                let privatePay = PersonTimesheetLookup.privatePayForLookups(organizationId: orgId)
                let results = await PersonTimesheetLookup.mapInBatches(people, size: 8) { (person: AppUser) -> (AppUser, [[String: Any]]) in
                    // Final review of #259: only the queries this viewer may run — an operative their own id; while
                    // privatePay is on, everyone but an admin the person's current id (web `timesheetLookupPlan`).
                    let plan = PersonTimesheetLookup.lookupPlan(
                        ids: idsOf(person),
                        viewerIsOperative: viewerIsOperative,
                        viewerIsAdmin: viewerIsAdmin,
                        privatePay: privatePay
                    )
                    return (person, await backend.listPersonTimesheetStates(
                        organizationId: orgId,
                        ids: plan.ids,
                        limit: 400,
                        // RULEBOOK 1.55.0 §8: every version, grouped below into one row per pay run.
                        versions: .all,
                        includeDocumentPrefix: plan.includeDocumentPrefix
                    ))
                }
                for (person, rows) in results {
                    // A sheet goes to the one person it names (exact id first, records folded).
                    let mine = rows.filter { owner(($0["__subjectId"] as? String) ?? "")?.user.id == person.id }
                    cloudByUser[person.id.lowercased()] = (person, mine, false, false)
                }
            }
        }

        var byId: [String: ExportedTimesheetHistoryRow] = [:]

        for (_, entry) in cloudByUser {
            let user = entry.user
            for item in PersonTimesheetLookup.exportedPlan(rows: entry.rows, ownId: user.id) {
                let row = item.row
                guard let weekStart = firestoreDate(row["weekStart"]),
                      let day = TimesheetDraftStore.organizationDay(weekStart),
                      let decoded = TimesheetDraftStore.decodeFirestoreMap(row) else { continue }
                if item.chain.isEmpty, TimesheetDraftStore.listBucket(
                    for: decoded,
                    hasLineManager: TimesheetApprovalPolicy.requiresLineManagerCounterSign(for: user)
                ) != "exported" { continue }
                // Review of #259 (B1, S7): only a row whose stored document is the one the period screens open
                // (`timesheet_{uid}_{start}` or its revision) may open, be cached on this device or refresh it.
                let startKey = CanonicalBusinessEngine.dayKeyInOrganizationZone(day) ?? ""
                let opens = !entry.unresolved
                    && PersonTimesheetLookup.opensStoredDocument(documentId: item.documentId, ownId: user.id, startDayKey: startKey)
                if opens {
                    if complete, !item.chain.isEmpty { TimesheetVersionChainCache.remember(item.chain) }
                    TimesheetDraftStore.rememberBounds(from: row, userId: user.id, weekStart: day)
                    // S4: the local copy of the pay run is its latest version — from a complete read only when the
                    // shown version is the last one; from the exported-only read only when the copy held is not a
                    // later version (an open revision on top is never overwritten).
                    let held = TimesheetDraftStore.load(userId: user.id, weekStart: day)
                    let replace = complete
                        ? item.shownIsLastRead
                        : PersonTimesheetLookup.mayReplaceLocalCopy(
                            heldVersionDocumentId: held.versionDocumentId,
                            shownDocumentId: item.documentId
                        )
                    if replace, TimesheetSaveOrder.shared.takesRead(for: TimesheetDraftStore.key(userId: user.id, weekStart: day), begunAt: began) {
                        let end = TimesheetDraftStore.storedPeriodEnd(userId: user.id, weekStart: day)
                        TimesheetDraftStore.save(decoded, userId: user.id, weekStart: day, weekEnd: end)
                    }
                }
                let period = rowPeriod(row: row, day: day, user: user, local: opens, settings: settings)
                let rowId = "\(user.id)|\(CanonicalBusinessEngine.dayKeyInOrganizationZone(period.start) ?? "")|\(CanonicalBusinessEngine.dayKeyInOrganizationZone(period.end) ?? "")"
                // N5: rows filed under the person's own id come last in the plan, so they win their pay run.
                byId[rowId] = ExportedTimesheetHistoryRow(
                    id: rowId,
                    user: user,
                    week: period,
                    draft: decoded,
                    earlier: item.earlier,
                    versions: item.chain.firstIndex { $0.documentId == item.documentId }.map { Array(item.chain[...$0]) } ?? [],
                    unresolvedPerson: entry.unresolved,
                    formerPerson: entry.former,
                    opensReview: opens
                )
            }
        }

        // This device's own copies (a sheet exported here before the server answered), under every id of each listed
        // person (final review of #259: a sheet saved locally under a second users document of the person still lists).
        var candidateStarts = Set(TimesheetPayrollPolicy.previousPayPeriods(count: 260, settings: settings).map(\.start))
        if let extraWeekStart { candidateStarts.insert(extraWeekStart) }
        for person in people {
            var copyIds: [String] = []
            let sameRecords = users.filter { owner($0.id)?.user.id == person.id }.map(\.id)
            for id in [person.id] + sameRecords + idsOf(person) where !id.isEmpty && !copyIds.contains(id) {
                copyIds.append(id)
            }
            for copyId in copyIds {
                let weekStarts = candidateStarts.union(TimesheetDraftStore.discoverStoredWeekStarts(userId: copyId))
                for start in weekStarts {
                    let draft = TimesheetDraftStore.load(userId: copyId, weekStart: start)
                    guard TimesheetDraftStore.listBucket(for: draft, hasLineManager: TimesheetApprovalPolicy.requiresLineManagerCounterSign(for: person)) == "exported" else { continue }
                    let storedEnd = TimesheetDraftStore.storedPeriodEnd(userId: copyId, weekStart: start)
                    let period = TimesheetPayrollPolicy.periodMatchingStoredStart(start, storedEnd: storedEnd, settings: settings)
                    let startKey = CanonicalBusinessEngine.dayKeyInOrganizationZone(period.start) ?? ""
                    let endKey = CanonicalBusinessEngine.dayKeyInOrganizationZone(period.end) ?? ""
                    let rowId = "\(person.id)|\(startKey)|\(endKey)"
                    // RULEBOOK 1.55.0 §8: a pay run read from the server keeps that row (latest exported version); the
                    // own id's copy comes first and wins its pay run.
                    if byId[rowId] != nil { continue }
                    // B1: only the copy kept under the person's own id may open the review screen.
                    byId[rowId] = ExportedTimesheetHistoryRow(
                        id: rowId,
                        user: person,
                        week: period,
                        draft: draft,
                        opensReview: copyId == person.id
                    )
                }
            }
        }

        let sorted = byId.values.sorted { lhs, rhs in
            let l = lhs.draft.exportedAt ?? .distantPast
            let r = rhs.draft.exportedAt ?? .distantPast
            if l != r { return l > r }
            return lhs.user.fullName.localizedCaseInsensitiveCompare(rhs.user.fullName) == .orderedAscending
        }
        return sorted
    }

    /// The pay run an exported row shows: its stored start and end (`weekStartKey` / `weekEndKey`, else `weekEnd`)
    /// matched to a payment run (`periodMatchingStoredStart`). A row saved locally reads the bounds remembered for it.
    static func rowPeriod(row: [String: Any], day: Date, user: AppUser, local: Bool, settings: OrganizationInvoicingSettings) -> WeekRange {
        if local {
            let end = TimesheetDraftStore.storedPeriodEnd(userId: user.id, weekStart: day)
            return TimesheetPayrollPolicy.periodMatchingStoredStart(day, storedEnd: end, settings: settings)
        }
        return TimesheetPayrollPolicy.periodMatchingStoredStart(day, storedEnd: TimesheetSheetTarget.lastDay(of: row), settings: settings)
    }

}

private struct ExportedTimesheetHistoryRow: Identifiable {
    let id: String
    let user: AppUser
    let week: WeekRange
    let draft: TimesheetDraft
    /// RULEBOOK 1.55.0 §8: the pay run's earlier versions (before the one this row shows), newest first, read only.
    var earlier: [TimesheetVersionInfo] = []
    /// Owner item 23 (23 Nov): the pay run's versions up to and including the one this row shows, oldest first.
    var versions: [TimesheetVersionInfo] = []
    /// Web `isUnresolvedTimesheetPerson`: the stored person is nobody in the organisation (admins only) — the row shows
    /// "Unknown person · <hint>" and has no profile or review screen to open; Download PDF still works.
    var unresolvedPerson: Bool = false
    /// Web #414c: an unresolved person a former-person record names — the row reads "Former: Jane Smith" and carries the
    /// "Former person" chip (`FORMER_PERSON_CHIP`).
    var formerPerson: Bool = false
    /// Review of #259 (B1): the review screen opens `timesheet_{uid}_{start}` (and its revisions) only; a row whose
    /// stored document is another one (a former id, another record of the person, an unknown person) never opens it,
    /// so it can never show a blank sheet or save a second copy. Download PDF still works from the listed copy.
    var opensReview: Bool = true
}

private enum ManagerTimesheetListTab {
    case awaiting
    case signedOff
    case exported

    var helpText: String {
        switch self {
        case .awaiting:
            return "Operative signed — yellow pending clock until you counter-sign."
        case .signedOff:
            return "Counter-signed and ready. Email and export sends timesheet PDFs to your email for filing. Once exported a timesheet never changes; a correction is made as a revision."
        case .exported:
            // RULEBOOK 1.55.0 §8: exported timesheets never change; corrections are revisions (REV 1, REV 2 …).
            return "Exported timesheets stay here for years and never change. A correction is made as a revision (REV 1, REV 2 …); earlier versions are listed under the latest."
        }
    }
}

private struct OperativeTimesheetReviewView: View {
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    @EnvironmentObject private var smartCache: SmartCacheService
    /// RULEBOOK 1.43.0 §8 (review r318): the period's bookings are asked for again when the app becomes active.
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject var userStore: UserStore
    @EnvironmentObject var bookingStore: BookingStore
    @EnvironmentObject var operativeStore: OperativeStore
    @EnvironmentObject var projectStore: ProjectStore
    @EnvironmentObject var managerScheduleStore: ManagerScheduleStore
    @EnvironmentObject var notificationService: NotificationService
    @EnvironmentObject var holidayStore: HolidayStore
    /// The person as passed in. Pricing and decisions use `operative`, the person as the roster holds them now.
    private let operativeSeed: AppUser
    let settings: OrganizationInvoicingSettings
    let week: WeekRange

    /// RULEBOOK 1.66.0 §8: the id the listed sheet is stored under when it is not the person's own (a former invite id, a
    /// second users document on their email). Nil: the person's own id.
    private let sheetUserIdSeed: String?

    init(operative: AppUser, settings: OrganizationInvoicingSettings, week: WeekRange, sheetUserId: String? = nil) {
        self.operativeSeed = operative
        self.settings = settings
        self.week = week
        self.sheetUserIdSeed = sheetUserId
    }

    /// The id the sheet's document is filed under (`timesheet_{id}_{start}`): the listed row's stored id, else the
    /// person's own (`TimesheetSheetTarget.userId`). Load, the live listener and every save use it, so a row Awaiting /
    /// Signed off lists under another id the person goes by opens that same sheet, never a blank second copy.
    private var sheetUserId: String { TimesheetSheetTarget.userId(sheetUserId: sheetUserIdSeed, personId: operative.id) }

    /// RULEBOOK §8 (review of #240): the reviewed person with their pay laid over now — looked up again by id, never the
    /// copy a list kept from before the roster's pay profiles arrived.
    private var operative: AppUser { UserStore.livePerson(operativeSeed, in: userStore.organizationUsers) }
    @State private var draft = TimesheetDraft()
    @State private var showingManagerSignSheet = false
    /// RULEBOOK 1.47.0 §8: the counter-signature of a reopened sheet rebuilds its snapshot on the save that follows.
    @State private var rebuildSnapshotOnSave = false
    @State private var dayRateHistoryCollection = OperativeDayRateHistoryCollection.empty
    /// Pay-rate history read state: a failed read blocks sign-off, the agreed snapshot, invoices and exports.
    @State private var payInputsState: PayInputsLoadState = .loading
    /// Why pay cannot be worked out yet, else nil (`PayInputsLoad.blockMessage`).
    private var payInputsBlockMessage: String? {
        if periodLoadFailed { return TimesheetDraftStore.periodReadFailedMessage }
        if let blocked = PayInputsLoad.blockMessage(
            state: payInputsState,
            organization: firebaseBackend.currentOrganization,
            bookings: periodBookingsState,
            scope: .forPerson(operative)
        ) {
            return blocked
        }
        // A script call that did not answer is "could not calculate", never £0 (money audit #15).
        return payrollSummary.calculationFailed ? TimesheetPayrollSummary.calculationFailedMessage : nil
    }
    /// RULEBOOK 1.43.0 §8 `timesheetSnapshotReady`: the period's labour and manager site bookings have arrived
    /// (`PayInputsLoad.periodBookings`). Sign-off, the counter-signature, the agreed snapshot and invoices wait for them.
    private var periodBookingsState: (loaded: Bool, failed: Bool) {
        PayInputsLoad.periodBookings(
            firebaseBackend: firebaseBackend,
            bookingStore: bookingStore,
            managerScheduleStore: managerScheduleStore,
            from: week.start
        )
    }

    /// Asks for the period's bookings when the download does not reach it, or when the last read failed (Retry).
    private func ensurePeriodBookings() {
        PayInputsLoad.ensurePeriodBookings(
            firebaseBackend: firebaseBackend,
            bookingStore: bookingStore,
            managerScheduleStore: managerScheduleStore,
            from: week.start,
            retryFailed: true
        )
    }
    @State private var editingPayrollLineId: String?
    /// RULEBOOK 1.76.0 §8 (A1): the reviewer pressed "Make changes" on a signed-off sheet (nothing is written until they
    /// change a booking). Review of #427 (finding 2): held as the counter-signature it was pressed on, so it ends by itself
    /// once that sheet reopens (first change), is signed off again, is exported or another sheet opens.
    @State private var makingChangesFor: Date?

    private var makingChanges: Bool {
        guard makeChangesAction == .reopenReview, let pressed = makingChangesFor, let signed = draft.managerSignedAt else { return false }
        return pressed == signed
    }
    /// RULEBOOK 1.72.0 §8: the message after a reviewer's ⚙ / ✕ changed or refused a booking.
    @State private var reviewBookingNotice: String?
    /// RULEBOOK 1.72.0 §8: the ✕ waiting for its confirm (`timesheetReviewDeleteBookingWarning` / the overtime trim).
    @State private var pendingReviewRemoval: TimesheetReviewRemoval?
    @State private var reviewBookingBusy = false
    @State private var editingExpenseId: UUID?
    @State private var editingPriceWorkId: UUID?
    /// RULEBOOK 1.54.0 §8: the late extra whose amount the reviewer is editing (⚙).
    @State private var editingLateExtraId: String?
    /// A server copy of this sheet arrived while the reviewer was editing; it loads when they finish.
    @State private var serverTimesheetChangedWhileEditing = false
    /// This page is showing: only then does it listen again after a reload (the listener's key is shared by every such page).
    @State private var isTimesheetOnScreen = false
    @State private var showExtrasReviewRequiredAlert = false
    /// The sheet read again once the presses on their way are with Firestore (`refreshDraftFromCloud`).
    @State private var heldRefresh = TimesheetHeldRefresh()
    /// Shown when the cloud save failed.
    @State private var saveErrorMessage: String?
    /// RULEBOOK 1.43.0 §8: the empty-snapshot rebuild runs once per visit.
    @State private var snapshotRebuildTried = false
    /// RULEBOOK 1.43.0 (review r318, 2nd round): the period's sheet could not be read. Nothing is saved, signed or
    /// invoiced and no blank sheet is opened until a Retry reads it.
    @State private var periodLoadFailed = false

    /// RULEBOOK 1.43.0 §8 `timesheetSnapshotNeedsRebuild`: the stored snapshot has no labour lines, the period's live
    /// bookings (loaded) have some, and the sheet was not exported.
    private var snapshotNeedsRebuild: Bool {
        guard payInputsBlockMessage == nil, let stored = draft.weeklyReportOverride, stored.lines.isEmpty else { return false }
        return CanonicalBusinessEngine.timesheetSnapshotNeedsRebuild(
            storedOverrideLineCount: stored.lines.count,
            overrideApprovedAt: stored.approvedAt,
            exportedAt: draft.exportedAt,
            managerSignedAt: draft.managerSignedAt,
            liveLabourLines: TimesheetPayrollCollector.snapshotRebuildLines(payrollSummary.lineItems)
        )
    }

    /// RULEBOOK 1.30.2 `timesheetWriterIsReviewer`: the viewer reviews this sheet only as the subject's line manager
    /// or an admin, never their own under any of their ids (admins and the Super Admin included). Their own sheet is
    /// the owner flow (My Timesheets); the counter-signature is never offered on it.
    private var viewerIsReviewer: Bool {
        guard let viewer = userStore.displayUser else { return false }
        return TimesheetApprovalPolicy.writerIsReviewer(
            writerId: viewer.id,
            writer: viewer,
            subjectUserId: operative.id,
            subject: operative
        )
    }

    private var canManagerReview: Bool {
        guard viewerIsReviewer else { return false }
        // RULEBOOK 1.55.0 §8 / §16 ("lock all"): an exported timesheet never changes, admins included — a correction is
        // a revision (Create revision below).
        if TimesheetApprovalPolicy.isExported(draft) { return false }
        // RULEBOOK 1.71.0 §8 (issue 22A) `timesheetLineReviewActionsAllowed`: no ✓ ✕ ⚙ on an exported sheet.
        guard TimesheetApprovalPolicy.lineReviewActionsAllowed(draft) else { return false }
        // RULEBOOK 1.47.0 §8: while the person must sign the changed bookings again nothing is reviewed or
        // counter-signed; once they have, the line manager reviews and counter-signs again.
        if bookingChange?.waitingForPerson == true { return false }
        // RULEBOOK 1.54.0 §8: late extras alone open only the late extras for review (below), never the signed lines.
        return TimesheetApprovalPolicy.requiresLineManagerCounterSign(for: operative)
            && (TimesheetApprovalPolicy.recordedSignatureDate(draft.managerSignedAt) == nil
                || (bookingChange?.waitingForLineManager == true && bookingChange?.lateExtrasOnly != true))
            && TimesheetApprovalPolicy.operativeHasSigned(draft)
            && !TimesheetApprovalPolicy.isExported(draft)
    }

    /// RULEBOOK 1.76.0 §8 (owner decisions 23 Nov, A1 / B1) `timesheetMakeChangesAction`: what the reviewer's "Make
    /// changes" button does on this sheet — reopen the review (signed off, not exported) or create the next revision
    /// (exported). Nil: no button.
    private var makeChangesAction: RulebookTimesheetMakeChangesAction? {
        guard viewerIsReviewer else { return nil }
        // Wait for the booking-change check on a signed sheet (a reopened sheet is already in review).
        if !TimesheetApprovalPolicy.isExported(draft), !bookingCheckReady { return nil }
        return CanonicalBusinessEngine.timesheetMakeChangesAction(
            sheet: makeChangesSheet,
            viewerIsReviewer: true,
            viewerIsSubject: false,
            selfSigned: !TimesheetApprovalPolicy.requiresLineManagerCounterSign(for: operative),
            reopened: bookingChange?.reopened == true,
            revisionAllowed: reviewerMayCreateRevision
        )
    }

    // MARK: RULEBOOK 1.77.0 §8 (owner 23 Nov, points 1, 2, 3)

    /// Point 3: what changed since the person signed, worded for the reviewer (`signedTimesheetChangeDetails`).
    private var reviewerChangeDetails: RulebookTimesheetChangeDetails {
        SignedTimesheetChanges.changeDetails(
            draft: draft, user: operative, period: week, inputs: reviewerChangeInputs, lines: livePayrollSummary.lineItems,
            currency: OrganizationRulebookContext.currencyCode, viewerIsReviewer: true,
            payLoaded: payInputsBlockMessage == nil
        )
    }

    /// Point 2: whose turn (`timesheetNextStep`), as the reviewer (an admin reads "ready to export").
    private func reviewerNextStep(details: RulebookTimesheetChangeDetails) -> RulebookTimesheetNextStep? {
        guard let viewer = userStore.displayUser else { return nil }
        let viewerIsAdmin = CanonicalBusinessEngine.seesEveryUserTimesheet(UserStore.staffAccountRole(for: viewer)) == true
        return CanonicalBusinessEngine.timesheetNextStep(
            sheet: makeChangesSheet,
            viewerRole: viewerIsAdmin ? "admin" : "reviewer",
            selfSigned: !TimesheetApprovalPolicy.requiresLineManagerCounterSign(for: operative),
            change: bookingChange?.scriptJSON,
            revisionDue: revisionDue.due,
            revisionDueLabel: revisionDue.label,
            revisionLabel: TimesheetDraftStore.revisionLabel(for: draft),
            personName: TimesheetClarityNames.personName(operative),
            lineManagerName: TimesheetClarityNames.lineManagerName(for: operative, roster: userStore.unfoldedOrganizationUsers),
            changedDayLabel: details.firstDayLabel,
            changedBookingCount: details.bookingRows,
            hasInvoiceDays: TimesheetClarityNames.hasInvoiceDays(operative, period: week.start...week.end),
            hasLineManager: TimesheetClarityNames.hasLineManager(operative, roster: userStore.organizationUsers)
        )
    }

    /// Point 1: the reviewer's one "Correct this timesheet" entry (`timesheetCorrectionOption`); its action is
    /// `timesheetMakeChangesAction` (reopen the review / create the next revision).
    private var reviewerCorrection: RulebookTimesheetCorrectionOption {
        CanonicalBusinessEngine.timesheetCorrectionOption(
            sheet: makeChangesSheet,
            viewerIsSubject: false,
            viewerIsReviewer: viewerIsReviewer,
            selfSigned: !TimesheetApprovalPolicy.requiresLineManagerCounterSign(for: operative),
            reopened: bookingChange?.reopened == true,
            revisionAllowed: reviewerMayCreateRevision,
            // Review of 1.77.0 (fix 1): the next revision's label from `canCreateTimesheetRevision(...).nextRevision`, as
            // web (`revisionCheck.nextRevision`) — `revisionDue.label` is empty unless a revision is due.
            nextRevisionLabel: reviewerRevisionCheck?.nextRevision.map { CanonicalBusinessEngine.timesheetRevisionLabel($0) },
            revisionDue: revisionDue.due,
            lateExtrasAllowed: false,
            personName: TimesheetClarityNames.personName(operative),
            lineManagerName: TimesheetClarityNames.lineManagerName(for: operative, roster: userStore.unfoldedOrganizationUsers),
            hasLineManager: TimesheetClarityNames.hasLineManager(operative, roster: userStore.organizationUsers),
            // RULEBOOK 1.90.0: the reviewer's revision is created as a draft.
            revisionDraft: true
        )
    }

    /// RULEBOOK 1.90.0 §8 (owner 24 Nov, point 4): the draft revision's state for this reviewer
    /// (`timesheetRevisionDraftState`): Send grey until the draft holds a booking change, Cancel revision.
    private var reviewerDraftState: RulebookTimesheetRevisionDraftState {
        var sheet = makeChangesSheet
        sheet["reviewerBookingEdits"] = TimesheetReviewerBookingEdits.stored(draft)
        // Review of #304 (as web TimesheetPeriodPage): the draft's own review maps against the version it corrects, so a
        // draft whose only change is a price work / expense (or labour) decision can be sent.
        sheet["payrollLineReviews"] = FirebaseBackend.firestoreJSON(draft.payrollLineReviews.mapValues { $0.storedFields })
        sheet["extraEntryReviews"] = TimesheetLateExtrasSupport.storedReviews(draft)
        let chain = TimesheetVersionChainCache.chain(for: draft.versionDocumentId)
        let previous: [String: Any]? = chain.count > 1 && chain.last?.documentId == draft.versionDocumentId
            ? FirebaseBackend.firestoreJSON(chain[chain.count - 2].data) as? [String: Any]
            : nil
        return CanonicalBusinessEngine.timesheetRevisionDraftState(
            sheet: sheet,
            previous: previous,
            viewerIsReviewer: viewerIsReviewer,
            viewerIsSubject: false,
            personName: TimesheetClarityNames.personName(operative),
            revisionLabel: TimesheetDraftStore.revisionLabel(for: draft)
        )
    }

    @State private var isSendingDraftRevision = false
    @State private var confirmCancelDraftRevision = false
    /// RULEBOOK 1.90.0 §8: the confirm before Cancel changes.
    @State private var confirmCancelReviewerChanges = false
    @State private var isCancellingReviewerChanges = false

    /// RULEBOOK 1.90.0: Save changes and send — end the draft, then tell the person (`timesheet_revision_to_sign`).
    private func sendDraftRevision() {
        guard !isSendingDraftRevision, reviewerDraftState.canSend,
              let documentId = draft.versionDocumentId,
              let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId else { return }
        isSendingDraftRevision = true
        let subject = operative
        Task {
            do {
                try await ownPressesSaved(organizationId: orgId)
                let sent = try await firebaseBackend.sendTimesheetRevisionDraft(organizationId: orgId, documentId: documentId)
                if sent {
                    await notificationService.notifyTimesheetRevisionToSign(subject: subject, revisionDocumentId: documentId, weekStart: week.start)
                }
                await refreshDraftFromCloud()
                await MainActor.run {
                    isSendingDraftRevision = false
                    saveErrorMessage = nil
                    reviewBookingNotice = sent ? CanonicalBusinessEngine.timesheetRevisionDraftSentMessage : nil
                    Feedback.saved(sent)
                }
            } catch {
                await MainActor.run {
                    isSendingDraftRevision = false
                    saveErrorMessage = "Couldn't send the revision: \(error.localizedDescription)"
                    Feedback.saved(false)
                }
            }
        }
    }

    /// RULEBOOK 1.90.0: Cancel revision — undo the draft's changes (item 9), then delete the draft (after the confirm).
    private func cancelDraftRevision() {
        guard !isSendingDraftRevision, reviewerDraftState.canCancel,
              let documentId = draft.versionDocumentId,
              let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId else { return }
        isSendingDraftRevision = true
        Task {
            do {
                try await ownPressesSaved(organizationId: orgId)
                // RULEBOOK 1.90.0 §8 (item 9): the draft's booking and decision changes are undone FIRST
                // (`timesheetReviewerUndoPlan`), then the draft is deleted while it is still a draft.
                let undo = try await firebaseBackend.cancelTimesheetReviewerChanges(organizationId: orgId, documentId: documentId)
                // RULEBOOK 1.98.0 §8 `timesheetRevisionCancelOutcome`: anything not undone keeps the draft, with the
                // rulebook's "kept" text and the reasons.
                let outcome = CanonicalBusinessEngine.timesheetRevisionCancelOutcome(refusedCount: undo.refused.count)
                guard outcome.deleteDraft else {
                    await refreshDraftFromCloud()
                    await MainActor.run {
                        isSendingDraftRevision = false
                        saveErrorMessage = [outcome.message, undo.message].filter { !$0.isEmpty }.joined(separator: "\n")
                        Feedback.saved(false)
                    }
                    return
                }
                let cancelled = try await firebaseBackend.cancelTimesheetRevisionDraft(organizationId: orgId, documentId: documentId)
                await refreshDraftFromCloud()
                await MainActor.run {
                    isSendingDraftRevision = false
                    saveErrorMessage = nil
                    reviewBookingNotice = cancelled ? outcome.message : nil
                    Feedback.saved(true)
                }
            } catch {
                await MainActor.run {
                    isSendingDraftRevision = false
                    saveErrorMessage = "Couldn't cancel the revision: \(error.localizedDescription)"
                    Feedback.saved(false)
                }
            }
        }
    }

    /// RULEBOOK 1.90.0 §8: the sheet as the undo rules read it (`reviewerBookingEdits`, the signatures as ms).
    private var reviewerUndoSheet: [String: Any] {
        SignedTimesheetChangeInputs.sheet(draft, keys: [:])
    }

    /// RULEBOOK 1.90.0 §8: "Cancel changes" is offered (`timesheetReviewerCancelChangesOffered`) — never on a draft
    /// revision (its Cancel revision undoes the same changes), never to the person.
    private var reviewerCancelChangesOffered: Bool {
        guard viewerIsReviewer, draft.revisionDraft != true else { return false }
        return CanonicalBusinessEngine.timesheetReviewerCancelChangesOffered(
            sheet: reviewerUndoSheet,
            viewerIsReviewer: true,
            viewerIsSubject: false
        )
    }

    /// The number of changes Cancel changes undoes (`timesheetReviewerSessionRecords`).
    private var reviewerSessionChangeCount: Int {
        CanonicalBusinessEngine.timesheetReviewerSessionRecords(reviewerUndoSheet).count
    }

    /// RULEBOOK 1.90.0 §8: the red "Cancel changes" button (asks first).
    @ViewBuilder
    private var cancelReviewerChangesButton: some View {
        if reviewerCancelChangesOffered {
            Button(role: .destructive) {
                confirmCancelReviewerChanges = true
            } label: {
                Text(CanonicalBusinessEngine.timesheetReviewerCancelChangesLabel)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .foregroundStyle(.red)
                    .background(Color.red.opacity(0.1))
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(isCancellingReviewerChanges || !smartCache.isOnline)
            .onlineOnly(isOnline: smartCache.isOnline)
            .accessibilityIdentifier("operativeTimesheetReview.cancelChanges")
        }
    }

    /// RULEBOOK 1.171.0 §8: a ✓ / ✕ pressed just before is stored first, so it is undone with the others and not written after
    /// them. Throws when its save has no answer (`TimesheetSaveOrder.answered`): nothing is undone or sent then.
    private func ownPressesSaved(organizationId: String) async throws {
        try await TimesheetSaveOrder.shared.answered(
            for: TimesheetDraftStore.key(userId: sheetUserId, weekStart: week.start, organizationId: organizationId)
        )
    }

    /// RULEBOOK 1.90.0 §8: Cancel changes — undo the session's booking and decision changes
    /// (`FirebaseBackend.cancelTimesheetReviewerChanges`, one transaction per booking).
    private func cancelReviewerChanges() {
        guard !isCancellingReviewerChanges,
              let documentId = draft.versionDocumentId,
              let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId else { return }
        isCancellingReviewerChanges = true
        Task {
            do {
                try await ownPressesSaved(organizationId: orgId)
                let result = try await firebaseBackend.cancelTimesheetReviewerChanges(organizationId: orgId, documentId: documentId)
                await refreshDraftFromCloud()
                await MainActor.run {
                    isCancellingReviewerChanges = false
                    if result.refused.isEmpty { makingChangesFor = nil }
                    saveErrorMessage = nil
                    reviewBookingNotice = result.message
                    Feedback.saved(result.refused.isEmpty)
                }
            } catch {
                await MainActor.run {
                    isCancellingReviewerChanges = false
                    reviewBookingNotice = TimesheetReviewBookingWriteError.from(error).message
                    Feedback.saved(false)
                }
            }
        }
    }

    /// RULEBOOK 1.76.0 §8: ⚙ / ✕ (no ✓) on the labour lines — A1 after "Make changes" until the first booking change
    /// reopens the review, B1 on an open revision the person has not signed yet
    /// (`timesheetRevisionReviewerMayEditBookings`).
    private var reviewerBookingEditsOpen: Bool {
        guard viewerIsReviewer, !canManagerReview else { return false }
        if makingChanges { return true }
        return CanonicalBusinessEngine.timesheetRevisionReviewerMayEditBookings(sheet: makeChangesSheet, viewerIsReviewer: true, viewerIsSubject: false)
    }

    /// RULEBOOK 1.76.0 §8: the sheet as `timesheetMakeChangesAction` reads it — signatures and export
    /// (`statusPayload`), `revision` / `revisionOf` (finding 9) and the signed copy's lines (finding 1: a copy signed
    /// before 1.46.0 has no `bookingFingerprint`).
    private var makeChangesSheet: [String: Any] {
        var sheet = TimesheetDraftStore.statusPayload(for: draft)
        if let revision = draft.revision, revision > 0 { sheet["revision"] = revision }
        if let ref = CanonicalBusinessEngine.parseTimesheetRevisionDocId(draft.versionDocumentId), ref.revision > 0 {
            sheet["revisionOf"] = ref.baseDocumentId
        }
        if let copy = draft.weeklyReportOverride {
            sheet["weeklyReportOverride"] = [
                "lines": copy.lines.map { line -> [String: Any] in
                    var row: [String: Any] = [
                        "id": line.id,
                        "bookingId": line.bookingId ?? "",
                        "isPayeDay": line.isPayeDay == true,
                        "isLeave": line.isLeave == true,
                    ]
                    if let fingerprint = line.bookingFingerprint, !fingerprint.isEmpty { row["bookingFingerprint"] = fingerprint }
                    if let part = line.reviewPartOf, !part.isEmpty { row["reviewPartOf"] = part }
                    return row
                },
                // Owner answer 23 Nov (b): a copy with signed price work or expenses (not late extras) can be changed.
                "priceWork": copy.priceWork.map { ["id": $0.id, "lateExtra": $0.lateExtra == true] },
                "expenses": copy.expenses.map { ["id": $0.id, "lateExtra": $0.lateExtra == true] },
            ]
        }
        return sheet
    }

    /// RULEBOOK 1.76.0 (owner answer 23 Nov, b): while making changes (before the first change reopens the review), the
    /// signed price work and expenses get ✕ / ⚙ — no ✓.
    private var signedEntryChangesOpen: Bool {
        viewerIsReviewer && !canManagerReview && makingChanges
    }

    /// Review of #427 (finding 1): a signed-off sheet whose signed copy cannot tell a changed booking gets this line in
    /// place of the button ('' otherwise).
    private var makeChangesOldSheetHelp: String {
        guard viewerIsReviewer, makeChangesAction == nil, !TimesheetApprovalPolicy.isExported(draft), bookingCheckReady else { return "" }
        return CanonicalBusinessEngine.timesheetMakeChangesHelpWithoutAction(
            sheet: makeChangesSheet,
            viewerIsReviewer: true,
            viewerIsSubject: false,
            selfSigned: !TimesheetApprovalPolicy.requiresLineManagerCounterSign(for: operative),
            reopened: bookingChange?.reopened == true
        )
    }

    /// RULEBOOK 1.47.0 §8 `signedTimesheetBookingChanges` for the subject's sheet (nil until the pay run's bookings
    /// have loaded).
    private var bookingChange: RulebookSignedTimesheetChange? {
        guard SignedTimesheetChanges.isSigned(draft) else { return nil }
        // RULEBOOK 1.97.0: pay is compared only once the pay inputs have loaded (the signing gate).
        return SignedTimesheetChanges.change(
            draft: draft, user: operative, period: week, inputs: reviewerChangeInputs, lines: livePayrollSummary.lineItems,
            payLoaded: payInputsBlockMessage == nil
        )
    }

    /// The inputs of the 1.47.0 booking comparison (and the 1.77.0 change details, the same comparison).
    private var reviewerChangeInputs: SignedTimesheetChanges.Inputs {
        SignedTimesheetChanges.Inputs(
            bookings: bookingStore.bookings,
            managerBookings: managerScheduleStore.managerSiteBookings,
            operatives: operativeStore.allOperatives,
            projects: projectStore.projects,
            smallWorks: projectStore.smallWorks,
            organization: firebaseBackend.currentOrganization,
            users: userStore.organizationUsers,
            // The person's ids come from the operatives list too (web third review #325): wait for it.
            liveLoaded: periodBookingsState.loaded && operativesLoaded
        )
    }

    /// The operatives list of the open organisation has loaded (the person's booking ids depend on it).
    private var operativesLoaded: Bool {
        guard let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId else { return false }
        return operativeStore.finishedLoadOrganizationId == orgId && !operativeStore.isLoading
    }

    /// RULEBOOK 1.47.0 §8 (review of #234 item 5): the booking-change answer is ready (the pay run's bookings and the
    /// operatives list loaded, the script answered). Until then nothing is counter-signed: "not loaded" is not "unchanged".
    private var bookingCheckReady: Bool {
        guard SignedTimesheetChanges.isSigned(draft) else { return true }
        return periodBookingsState.loaded && operativesLoaded && bookingChange != nil
    }

    /// Review of #234 (B): the check cannot run right now — the bookings read failed (offline) or the operatives list
    /// stopped without finishing. The screen then says so with Retry instead of "Checking…".
    private var bookingCheckUnavailable: Bool {
        guard SignedTimesheetChanges.isSigned(draft), !bookingCheckReady else { return false }
        return SignedTimesheetCheckAvailability.unavailable(
            bookingsFailed: periodBookingsState.failed,
            operativesLoaded: operativesLoaded,
            operativesStalled: SignedTimesheetCheckAvailability.operativesStalled(
                operativeStore, organizationId: firebaseBackend.currentOrganization?.firestoreDocumentId
            )
        )
    }

    /// Retry: the pay run's bookings (a failed read is asked again), the operatives list when it stalled, and the pay
    /// inputs.
    private func retryBookingCheck() {
        ensurePeriodBookings()
        if SignedTimesheetCheckAvailability.operativesStalled(
            operativeStore, organizationId: firebaseBackend.currentOrganization?.firestoreDocumentId
        ) {
            operativeStore.loadData()
        }
        Task { await loadDayRateHistory() }
    }

    /// RULEBOOK 1.47.0 §8: a reopened sheet's figures are the live bookings, never its stale snapshot. 1.54.0: late
    /// extras alone never discard the snapshot; its late rows count only while still approved.
    private var draftForFigures: TimesheetDraft {
        guard bookingChange?.reopened == true, bookingChange?.bookingsChanged != false, draft.weeklyReportOverride != nil else {
            return TimesheetLateExtrasSupport.draftWithCurrentLateRows(draft)
        }
        var live = draft
        live.weeklyReportOverride = nil
        return live
    }

    private var managerHasSigned: Bool {
        TimesheetApprovalPolicy.recordedSignatureDate(draft.managerSignedAt) != nil
    }

    /// RULEBOOK 1.167.0 (web `decisionsApply`).
    private var decisionsApply: Bool { TimesheetDraftAdjustments.decisionsApply(draft) }

    /// RULEBOOK 1.167.0: a self-signed person's sheet has no review, so a reviewer decides on it only a declined entry the
    /// person changed since, until it is exported.
    private var decidesDeclinedEntries: Bool {
        viewerIsReviewer
            && !TimesheetApprovalPolicy.requiresLineManagerCounterSign(for: operative)
            && !TimesheetLateExtrasSupport.exportedStored(draft)
    }

    /// RULEBOOK 1.22.0 §8 `CanonicalBusinessEngine.timesheetTotals`: decided once signed or while this viewer reviews
    /// it; a reviewer before signing sees their own labour reviews and entry decisions (web `draftTimesheetTotals`).
    private var reviewTotals: RulebookTimesheetTotals? {
        TimesheetTotalsSource.totals(
            lines: payrollSummary.lineItems,
            draft: draftForFigures,
            // RULEBOOK 1.55.0: a revision is priced `decided` for everyone.
            // Point 8 (26 Dec, rulebook 1.190.0): a reviewer sees an exported, unsigned sheet with its decisions, as its
            // invoice has them.
            decided: TimesheetDraftAdjustments.decisionsCountInTotals(draft, viewerIsReviewer: viewerIsReviewer) || canManagerReview,
            reviewing: canManagerReview && !managerHasSigned,
            subject: operative,
            period: week.start...week.end
        )
    }

    var body: some View {
        reviewScrollContent
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("Review Timesheet")
            .navigationBarTitleDisplayMode(.inline)
            // RULEBOOK 1.43.0 (review r318, 3rd round): while the sheet cannot be read, only the message and Retry.
            .overlay {
                if periodLoadFailed {
                    TimesheetPeriodLoadFailedView { Task { await refreshDraftFromCloud() } }
                }
            }
            .onAppear {
                draft = TimesheetDraftStore.load(userId: sheetUserId, weekStart: week.start)
                Task { await refreshDraftFromCloud() }
            }
            .task { await loadDayRateHistory() }
            // RULEBOOK 1.43.0 §8 (review r318): the period gate re-checks (and reloads the bookings if no server answer
            // covers the period) when the app comes back to the foreground or the connection returns.
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { ensurePeriodBookings() }
            }
            .onChange(of: smartCache.isOnline) { _, online in
                if online { ensurePeriodBookings() }
            }
            // RULEBOOK 1.43.0 §8 `timesheetSnapshotNeedsRebuild`: a snapshot frozen with no labour lines (counter-signed
            // before the bookings loaded) is rebuilt by the reviewer once they have, signatures unchanged, once per visit.
            .onChange(of: snapshotNeedsRebuild, initial: true) { _, needs in
                guard needs, !snapshotRebuildTried, viewerIsReviewer, !serverTimesheetChangedWhileEditing else { return }
                snapshotRebuildTried = true
                saveDraft(byItself: true)
            }
            // RULEBOOK 1.26.0 §8 `CanonicalBusinessEngine.rateHistoryQueryPlan`: the subject's rows while `privatePay` is on.
            .listensWhileOpen("operativeDayRateHistory", key: "operativeDayRateHistory.review",
                              targetSuffix: firebaseBackend.rateHistoryListenSuffix, firebaseBackend: firebaseBackend,
                              query: firebaseBackend.rateHistoryListenQuery(subjectId: operative.id)) { await loadDayRateHistory() }
            .task { if holidayStore.bookings.isEmpty { await holidayStore.loadData() } }
            // Live sheet while open: the person's own edit or another reviewer's decision on web shows here.
            // An entry being edited, or the sign sheet, is never overwritten — the server copy loads after.
            .task(id: week.start) {
                isTimesheetOnScreen = true
                listenToServerTimesheet()
            }
            .onDisappear {
                isTimesheetOnScreen = false
                firebaseBackend.stopTimesheetListener(key: Self.liveTimesheetKey)
            }
            .onChange(of: isEditingReview) { _, editing in
                if !editing && serverTimesheetChangedWhileEditing {
                    serverTimesheetChangedWhileEditing = false
                    Task { await refreshDraftAndListen() }
                }
            }
            .sheet(isPresented: Binding(get: { editingLateExtraId != nil }, set: { if !$0 { editingLateExtraId = nil } })) {
                if let id = editingLateExtraId, let item = draft.lateExtras?.first(where: { $0.id == id }) {
                    TimesheetManagerAmountEditSheet(
                        title: item.isPriceWork ? "Edit price work" : "Edit expense",
                        subtitle: item.title,
                        originalAmount: item.managerRevisedAmount ?? item.amount,
                        onSave: { value in applyLateExtraAmount(id, entered: value) },
                        onDelete: nil
                    )
                }
            }
            .alert("Review required", isPresented: $showExtrasReviewRequiredAlert) {
                Button("OK", role: .cancel) {}
                    .accessibilityIdentifier("operativeTimesheetReview.ok")
            } message: {
                Text("Please approve, decline or edit each expense and price-work item using the buttons provided.")
            }
            .modifier(OperativeTimesheetReviewSheetsModifier(
                draft: $draft,
                operative: operative,
                sheetUserId: sheetUserId,
                week: week,
                payrollLines: payrollSummary.lineItems,
                policy: firebaseBackend.currentOrganization?.settings.payrollTimePolicy ?? .default,
                organization: firebaseBackend.currentOrganization,
                bookingStore: bookingStore,
                managerScheduleStore: managerScheduleStore,
                editingPayrollLineId: $editingPayrollLineId,
                editingExpenseId: $editingExpenseId,
                editingPriceWorkId: $editingPriceWorkId,
                showingManagerSignSheet: $showingManagerSignSheet,
                userStore: userStore,
                notificationService: notificationService,
                onSaveDraft: { playSaved(saveDraft()) },
                // RULEBOOK 1.76.0 (owner answer 23 Nov, b): the counter-signature takes the signed price work and
                // expenses afresh from the decided entries; no other save does.
                onCounterSignSave: { saveDraft(refreshSignedMoney: true) },
                counterSignAllowed: counterSignAllowedNow,
                payChangedBeforeSign: {
                    guard let change = bookingChange else { return false }
                    return change.waitingFor == "lineManager" && !change.payChangedBookingIds.isEmpty
                },
                firebaseBackend: firebaseBackend,
                isOnline: smartCache.isOnline,
                reviewBookingNotice: $reviewBookingNotice,
                saveErrorMessage: $saveErrorMessage
            ))
            .alert(
                pendingReviewRemoval?.warning.title ?? "",
                isPresented: Binding(get: { pendingReviewRemoval != nil }, set: { if !$0 { pendingReviewRemoval = nil } }),
                presenting: pendingReviewRemoval
            ) { pending in
                Button(pending.warning.confirmLabel, role: .destructive) { confirmReviewRemoval(pending) }
                    .accessibilityIdentifier("timesheets.review.removeBooking.confirm")
                Button(pending.warning.cancelLabel, role: .cancel) { pendingReviewRemoval = nil }
            } message: { pending in
                Text(pending.messageText)
            }
            .alert(
                "Timesheet review",
                isPresented: Binding(get: { reviewBookingNotice != nil }, set: { if !$0 { reviewBookingNotice = nil } })
            ) {
                Button("OK", role: .cancel) { reviewBookingNotice = nil }
            } message: {
                Text(reviewBookingNotice ?? "")
            }
    }

    /// RULEBOOK 1.77.0 §8 (owner 23 Nov, points 2, 3): whose turn, and — while the sheet waits for this reviewer (or an
    /// update is due) — what changed since it was signed.
    /// RULEBOOK 1.90.0 (owner 24 Nov, point 5): one status card (whose turn, any error in red, this state's buttons:
    /// a draft revision's Send / Cancel, else the "Correct this timesheet" entry), the changes card, then ONE notes card.
    @ViewBuilder
    private var reviewClaritySection: some View {
        let details = reviewerChangeDetails
        let draftState = reviewerDraftState
        let showChanges = (revisionDue.due || bookingChange?.waitingForLineManager == true) && !details.rows.isEmpty
        if let step = reviewerNextStep(details: details) {
            // RULEBOOK 1.90.0 point 10: whose turn, what changed, every notice and the buttons are ONE card.
            TimesheetTopCard {
                TimesheetNextStepCard(
                    step: step,
                    errorText: saveErrorMessage,
                    accessory: reviewStatusAccessory(draftState),
                    help: draftState.reviewerActs ? draftState.help : nil
                )
                if showChanges {
                    Divider()
                    TimesheetChangesCard(details: details)
                }
                if !reviewNotices.isEmpty {
                    Divider()
                    TimesheetNoticesCard(notices: reviewNotices)
                }
            }
        } else {
            if let saveErrorMessage {
                Label(saveErrorMessage, systemImage: "exclamationmark.icloud.fill")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("operativeTimesheetReview.saveError")
            }
            if showChanges { TimesheetChangesCard(details: details) }
            TimesheetNoticesCard(notices: reviewNotices)
        }
        // Earlier versions is its own section below the card.
        if !earlierVersions.isEmpty {
            TimesheetNoticesCard(notices: [], footer: AnyView(TimesheetEarlierVersionsList(versions: earlierVersions)))
        }
    }

    /// The status card's buttons for this state.
    private func reviewStatusAccessory(_ draftState: RulebookTimesheetRevisionDraftState) -> AnyView? {
        if draftState.reviewerActs {
            return AnyView(
                TimesheetRevisionDraftButtons(
                    state: draftState,
                    busy: isSendingDraftRevision,
                    onSend: sendDraftRevision,
                    onCancel: { confirmCancelDraftRevision = true }
                )
                .onlineOnly(isOnline: smartCache.isOnline)
            )
        }
        // RULEBOOK 1.77.0 §8 (point 1): one "Correct this timesheet" entry wrapping the existing actions — reopen the
        // review (1.76.0 A1, `makingChangesFor`) or create the next revision (B1, `createRevisionForPerson`).
        guard makeChangesAction != nil, !makingChanges else { return nil }
        let correction = reviewerCorrection
        return AnyView(
            TimesheetCorrectionEntryView(
                option: correction,
                busy: isCreatingRevision,
                disabled: correction.action == "makeChanges" && payInputsBlockMessage != nil
            ) {
                switch correction.action {
                case "makeChanges": makingChangesFor = draft.managerSignedAt
                case "createRevision": createRevisionForPerson()
                default: break
                }
            }
            .onlineOnly(isOnline: smartCache.isOnline)
            .accessibilityIdentifier("operativeTimesheetReview.correct")
        )
    }

    /// RULEBOOK 1.90.0 (owner 24 Nov, point 3): every notice as one row of the notes card.
    private var reviewNotices: [TimesheetNoticeRow] {
        var rows: [TimesheetNoticeRow] = []
        // RULEBOOK 1.47.0 / 1.55.0: on an exported sheet whose bookings changed, the revision note; else the change note.
        if revisionDue.due {
            rows.append(TimesheetNoticeRow(id: "due", tone: "amber", text: revisionDue.reviewerMessage ?? CanonicalBusinessEngine.timesheetRevisionDueReviewerMessage))
        } else if let note = bookingChange?.reviewerMessage {
            rows.append(TimesheetNoticeRow(id: "change", tone: "amber", text: note))
        }
        if reviewerBookingEditsOpen, makeChangesAction != .reopenReview {
            // RULEBOOK 1.76.0 §8 (B1): the reviewer may change an open revision's bookings before the person signs it.
            rows.append(TimesheetNoticeRow(id: "revedit", tone: "info", text: CanonicalBusinessEngine.timesheetRevisionReviewerEditNote))
        }
        // Point 3: overlapping bookings are one row here, not a coloured note on every line.
        if payrollSummary.lineItems.contains(where: { $0.isOverlapping && !$0.isPayeDay }), let note = CanonicalBusinessEngine.overlappingBookingNote(reviewing: true) {
            rows.append(TimesheetNoticeRow(id: "overlap", tone: "amber", text: note))
        }
        return rows
    }

    private var reviewScrollContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                reviewHeaderCard
                reviewClaritySection
                reviewBreakdownCard
                reviewExpensesCard
                reviewPriceWorkCard
                reviewLateExtrasCard
                reviewSignaturesCard
                reviewSignOffSection
            }
            .padding(16)
        }
        // RULEBOOK 1.90.0: the confirm before Cancel revision (`timesheetRevisionCancelConfirmMessage`).
        .alert(
            CanonicalBusinessEngine.timesheetRevisionCancelConfirmMessage(
                revisionLabel: TimesheetDraftStore.revisionLabel(for: draft),
                changeCount: reviewerDraftState.bookingEdits,
                removedCount: CanonicalBusinessEngine.timesheetReviewerSessionRecords(reviewerUndoSheet)
                    .filter { $0.kind == "booking" && $0.value["deleted"] as? Bool == true }
                    .count
            ),
            isPresented: $confirmCancelDraftRevision
        ) {
            Button(reviewerDraftState.cancelLabel, role: .destructive) { cancelDraftRevision() }
            Button("Keep it", role: .cancel) {}
        }
        // RULEBOOK 1.90.0 §8: the confirm before Cancel changes (`timesheetReviewerCancelChangesConfirmMessage`).
        .alert(
            CanonicalBusinessEngine.timesheetReviewerCancelChangesConfirmMessage(reviewerSessionChangeCount),
            isPresented: $confirmCancelReviewerChanges
        ) {
            Button(CanonicalBusinessEngine.timesheetReviewerCancelChangesLabel, role: .destructive) { cancelReviewerChanges() }
            Button("Keep them", role: .cancel) {}
        }
    }

    private var reviewHeaderCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(operative.fullName.isEmpty ? operative.email : operative.fullName)
                .font(.title3.weight(.semibold))
            HStack(spacing: 8) {
                Text(week.title)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                // RULEBOOK 1.55.0 §8: "REV 1" on a revision.
                if !TimesheetDraftStore.revisionLabel(for: draft).isEmpty {
                    TimesheetRevisionBadge(label: TimesheetDraftStore.revisionLabel(for: draft))
                }
            }
            statusLine
            // RULEBOOK 1.90.0: a save error is shown in red inside the status card (`reviewClaritySection`).
            if bookingCheckUnavailable {
                // Review of #234 (B): the bookings or the operatives list could not be read — say so, with Retry.
                PayInputsFailureBanner(message: SignedTimesheetCheckAvailability.unavailableMessage) {
                    retryBookingCheck()
                }
            } else if let blocked = payInputsBlockMessage {
                PayInputsFailureBanner(message: blocked) {
                    retryBookingCheck()
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.systemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var reviewBreakdownCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Breakdown")
                .font(.headline)
            if canManagerReview {
                Text("Review each day, expense and price-work line. Use ✓ approve, ✕ decline, or ⚙ edit. Changes are shown to the operative when you sign off.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            // RULEBOOK 1.74.0 §8 `timesheetLineDisplayOrder`: booking by booking, each booking's standard line then its
            // overtime line; an all-overtime booking's empty 0h / £0 standard line is not shown. Display only.
            let shownLines = TimesheetLineDisplayOrder.payrollLines(payrollSummary.lineItems, draft: draft)
            ForEach(shownLines, id: \.item.id) { shown in
                managerPayrollLineRow(shown.item, shownDeclined: shown.shownDeclined)
            }
            if !leaveLines.isEmpty {
                TimesheetLeaveInfoRows(lines: leaveLines)
            }
            if shownLines.isEmpty && leaveLines.isEmpty {
                Text("No bookings found for this period.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Divider()
            let totals = reviewTotals
            rowLine(
                title: "Hours · \(shiftCount) shifts (\(formatHours(totals?.hours ?? 0))h)",
                amount: totals?.standardLabour ?? 0
            )
            rowLine(title: "Overtime", amount: totals?.overtimeLabour ?? 0)
            rowLine(title: "Price work · \(draft.priceWorkEntries.count)", amount: totals?.priceWork ?? 0)
            rowLine(title: "Expenses · \(draft.expenseEntries.count)", amount: totals?.expenses ?? 0)
            // RULEBOOK 1.54.0 §8 `timesheetLateExtrasSummary(...).pending`: late extras still waiting (not in any figure).
            if let pending = lateExtrasSummary?.pending, pending > 0 {
                Text("\(pending) added after sign-off waiting for a decision (not in the total)")
                    .font(.caption)
                    .foregroundStyle(PPColor.warningAmber)
            }
            Divider()
            rowLine(title: managerHasSigned ? "Approved total" : "Total", amount: totals?.total ?? 0)
            if !draft.managerNote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Divider()
                Text("Note to manager")
                    .font(.subheadline.weight(.semibold))
                Text(draft.managerNote)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .background(Color(.systemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    /// RULEBOOK 1.45.0 §8 `claimEvidenceCountText`: "… · 2 pieces of evidence" (nothing added for none).
    private static func extraSubtitle(_ base: String, evidenceCount: Int) -> String {
        let count = CanonicalBusinessEngine.claimEvidenceCountText(evidenceCount)
        return count.isEmpty ? base : "\(base) · \(count)"
    }

    @ViewBuilder
    private var reviewExpensesCard: some View {
        if !draft.expenseEntries.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text(canManagerReview ? "Expenses — review required" : "Expenses")
                    .font(.headline)
                ForEach(draft.expenseEntries, id: \.id) { entry in
                    // RULEBOOK 1.45.0 §8: the evidence count in the subtitle and a link to each file.
                    managerExtraRow(
                        title: entry.title,
                        subtitle: Self.extraSubtitle(
                            "\(entry.date.organizationText(date: .abbreviated, time: .omitted)) · \(entry.jobNumber)",
                            evidenceCount: entry.evidence.count
                        ),
                        amount: entry.amount,
                        decision: entry.managerDecision,
                        revisedAmount: entry.managerRevisedAmount,
                        // RULEBOOK 1.76.0 (owner answer 23 Nov, b): while making changes, ✕ / ⚙ (no ✓) on signed expenses.
                        canReview: canManagerReview || signedEntryChangesOpen,
                        canApprove: canManagerReview,
                        decidesDeclined: decidesDeclinedEntries,
                        onApprove: { updateExpenseDecision(id: entry.id, decision: .approved) },
                        onDecline: { updateExpenseDecision(id: entry.id, decision: .declined) },
                        onEdit: { editingExpenseId = entry.id }
                    )
                    .id("\(entry.id)-\(entry.managerDecision.rawValue)-\(entry.managerRevisedAmount ?? -1)")
                    ClaimEvidenceLinks(evidence: entry.evidence, legacyReceiptName: entry.receiptName)
                }
            }
            .padding(14)
            .background(Color(.systemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    @ViewBuilder
    private var reviewPriceWorkCard: some View {
        if !draft.priceWorkEntries.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text(canManagerReview ? "Price work — review required" : "Price work")
                    .font(.headline)
                ForEach(draft.priceWorkEntries, id: \.id) { row in
                    managerExtraRow(
                        title: row.title,
                        subtitle: Self.extraSubtitle(
                            "Agreed with: \(row.agreedManagerName) · \(row.startDate.organizationText(date: .abbreviated, time: .omitted)) · \(CanonicalBusinessEngine.priceWorkJobNumberText(row.jobNumber))",
                            evidenceCount: row.evidence.count
                        ),
                        amount: row.amount,
                        decision: row.managerDecision,
                        revisedAmount: row.managerRevisedAmount,
                        canReview: canManagerReview || signedEntryChangesOpen,
                        canApprove: canManagerReview,
                        decidesDeclined: decidesDeclinedEntries,
                        onApprove: { updatePriceWorkDecision(id: row.id, decision: .approved) },
                        onDecline: { updatePriceWorkDecision(id: row.id, decision: .declined) },
                        onEdit: { editingPriceWorkId = row.id }
                    )
                    .id("\(row.id)-\(row.managerDecision.rawValue)-\(row.managerRevisedAmount ?? -1)")
                    ClaimEvidenceLinks(evidence: row.evidence)
                }
            }
            .padding(14)
            .background(Color(.systemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    /// RULEBOOK 1.54.0 §8 `timesheetLateExtrasSummary` for this sheet (nil without late extras).
    private var lateExtrasSummary: RulebookLateExtrasSummary? {
        TimesheetLateExtrasSupport.summary(draft)
    }

    /// RULEBOOK 1.54.0 §8 `timesheetLateExtraReviewable(decision, { exported })` for one late extra, for this viewer:
    /// the line manager or an admin (never the person), after the line manager signed, never once exported, never an
    /// ignored one (its id is a signed entry's) and never while the person must sign changed bookings again.
    private func canReviewLateExtra(_ item: TimesheetLateExtra) -> Bool {
        guard viewerIsReviewer, managerHasSigned, bookingChange?.waitingForPerson != true else { return false }
        // RULEBOOK 1.71.0 §8 (issue 22A): an exported sheet offers no ✓ ✕ ⚙, late extras included.
        guard TimesheetApprovalPolicy.lineReviewActionsAllowed(draft) else { return false }
        return CanonicalBusinessEngine.timesheetLateExtraReviewable(
            state: item.lateState ?? "pending",
            exported: TimesheetLateExtrasSupport.exportedStored(draft)
        )
    }

    @ViewBuilder
    private var reviewLateExtrasCard: some View {
        if let late = draft.lateExtras, !late.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("Added after sign-off")
                    .font(.headline)
                if late.contains(where: canReviewLateExtra) {
                    Text(CanonicalBusinessEngine.timesheetLateExtrasReviewerMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                // Keyed by position: two stored late extras may share an id (see the person's list).
                ForEach(Array(late.enumerated()), id: \.offset) { offset, item in
                    lateExtraReviewRow(item, actionable: TimesheetLateExtrasSupport.isFirstWithId(late, offset: offset))
                    ClaimEvidenceLinks(evidence: item.evidence, legacyReceiptName: item.receiptName)
                }
            }
            .padding(14)
            .background(Color(.systemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .accessibilityIdentifier("operativeTimesheetReview.lateExtras")
        }
    }

    /// One late extra with ✓ ✕ ⚙ (nothing pre-selected while it is pending) or, when it cannot be reviewed, its label.
    @ViewBuilder
    private func lateExtraReviewRow(_ item: TimesheetLateExtra, actionable: Bool) -> some View {
        // A later row sharing an earlier row's id is never decided (✓ ✕ ⚙ act by id, so they would decide the first).
        let reviewable = actionable && canReviewLateExtra(item)
        let subtitle = item.isPriceWork
            ? "Price work · Agreed with: \(item.agreedManagerName) · \(item.date.organizationText(date: .abbreviated, time: .omitted)) · \(CanonicalBusinessEngine.priceWorkJobNumberText(item.jobNumber))"
            : "Expense · \(item.date.organizationText(date: .abbreviated, time: .omitted)) · \(item.jobNumber.isEmpty ? "—" : item.jobNumber)"
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title)
                    .font(.subheadline.weight(.semibold))
                    .strikethrough(item.managerDecision == .declined)
                Text(Self.extraSubtitle(subtitle, evidenceCount: item.evidence.count))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if !reviewable, let label = CanonicalBusinessEngine.timesheetLateExtraLabel(state: item.lateState ?? "pending", reason: item.lateReason) {
                    Text(label)
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(PPColor.warningAmber)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if reviewable {
                    HStack(spacing: 14) {
                        Button { updateLateExtraDecision(item.id, decision: .approved) } label: {
                            Image(systemName: item.managerDecision == .approved || item.managerDecision == .edited ? "checkmark.circle.fill" : "checkmark.circle")
                        }
                        .accessibilityLabel("Approve")
                        .accessibilityIdentifier("operativeTimesheetReview.lateExtra.approve")
                        .foregroundStyle(Color.green)
                        Button { updateLateExtraDecision(item.id, decision: .declined) } label: {
                            Image(systemName: item.managerDecision == .declined ? "xmark.circle.fill" : "xmark.circle")
                        }
                        .accessibilityLabel("Decline")
                        .accessibilityIdentifier("operativeTimesheetReview.lateExtra.decline")
                        .foregroundStyle(Color.red)
                        Button { editingLateExtraId = item.id } label: {
                            Image(systemName: "gearshape")
                        }
                        .accessibilityLabel("Edit amount")
                        .accessibilityIdentifier("operativeTimesheetReview.lateExtra.edit")
                        .foregroundStyle(Color.secondary)
                    }
                    .font(.title3)
                    .buttonStyle(.borderless)
                    .onlineOnly(isOnline: smartCache.isOnline)
                }
            }
            Spacer()
            let shown = item.managerDecision == .edited ? (item.managerRevisedAmount ?? item.amount) : item.amount
            Text(OrgMoney.format(shown))
                .fontWeight(.semibold)
                .strikethrough(item.managerDecision == .declined)
        }
    }

    /// The reviewer's ✓ / ✕ on one late extra; the save writes its review (`lateExtra: true`) with the snapshot.
    private func updateLateExtraDecision(_ id: String, decision: TimesheetManagerDecision, revisedAmount: Double? = nil) {
        guard var late = draft.lateExtras, let index = late.firstIndex(where: { $0.id == id }),
              canReviewLateExtra(late[index]) else { return }
        late[index].managerDecision = decision
        late[index].managerRevisedAmount = revisedAmount
        draft.lateExtras = late
        playSaved(saveDraft())
    }

    /// ⚙: the reviewer's revised amount for one late extra (in pennies, `roundPennies`), as for a signed entry
    /// (`timesheetEntryAmountEdit`).
    private func applyLateExtraAmount(_ id: String, entered: Double) {
        guard let item = draft.lateExtras?.first(where: { $0.id == id }) else { return }
        editingLateExtraId = nil
        guard let edit = TimesheetDraftAdjustments.reviewerAmountEdit(
            prior: item.managerDecision,
            originalAmount: item.amount,
            enteredAmount: entered
        ) else {
            saveErrorMessage = TimesheetWeeklyReportOverrideBuilder.rulebookCheckFailedMessage
            Feedback.play(.actionRefused)
            return
        }
        updateLateExtraDecision(id, decision: edit.decision, revisedAmount: edit.revisedAmount)
    }

    private var reviewSignaturesCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Signatures")
                .font(.headline)
            operativeSignatureBlock
            if TimesheetApprovalPolicy.requiresLineManagerCounterSign(for: operative) {
                managerSignatureBlock
            }
        }
        .padding(14)
        .background(Color(.systemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    /// RULEBOOK 1.55.0 §8: the versions before the one shown, read only (`timesheetEarlierVersions`).
    private var earlierVersions: [TimesheetVersionInfo] {
        let chain = TimesheetVersionChainCache.chain(for: draft.versionDocumentId)
        guard chain.last?.documentId == draft.versionDocumentId else { return [] }
        return CanonicalBusinessEngine.timesheetEarlierVersions(chain)
    }

    /// RULEBOOK 1.55.0 §8 `timesheetRevisionDue` of the subject's exported sheet (bookings changed since export).
    private var revisionDue: RulebookTimesheetRevisionDue {
        guard TimesheetApprovalPolicy.isExported(draft) else { return .notDue }
        return TimesheetDraftStore.revisionDue(for: draft, userId: sheetUserId, weekStart: week.start, change: bookingChange)
    }

    /// RULEBOOK 1.55.0 §8 `canCreateTimesheetRevision`: this viewer (an admin or the person's line manager,
    /// `timesheetWriterIsReviewer`) may create the next revision of this exported latest version ("Create revision").
    private var reviewerMayCreateRevision: Bool {
        reviewerRevisionCheck?.allowed == true
    }

    /// The `canCreateTimesheetRevision` answer behind `reviewerMayCreateRevision` (its `nextRevision` names the revision
    /// in the correction help). Nil when not a reviewer, not exported, or the script did not answer.
    private var reviewerRevisionCheck: RulebookTimesheetRevisionCheck? {
        guard viewerIsReviewer, TimesheetApprovalPolicy.isExported(draft), let viewer = userStore.displayUser else { return nil }
        let chain = TimesheetDraftStore.latestVersionChain(for: draft, userId: sheetUserId, weekStart: week.start)
        let reviewerInput: [String: Any] = [
            "writerUserId": viewer.id,
            "subjectUserId": operative.id,
            "writerIsAdmin": viewer.isRosterAdmin,
            "writerFormerIds": viewer.formerUserIds,
            "writerAliasIds": TimesheetDraftStore.revisionWriterAliasIds(viewer),
            "subjectLineManagerIds": RulebookRosterSnapshot.lineManagerIds(operative) ?? [],
            "roster": RulebookRosterSnapshot.roster,
        ]
        return CanonicalBusinessEngine.canCreateTimesheetRevision(reviewer: reviewerInput, chain: chain, writerIsSubject: false)
    }

    @State private var isCreatingRevision = false

    /// RULEBOOK 1.55.0 §8: a reviewer's "Create revision" — creates `…_rev{N}`, tells the person
    /// (`timesheet_revision_to_sign`), then shows the new (open) revision.
    private func createRevisionForPerson() {
        guard !isCreatingRevision, let viewer = userStore.displayUser,
              let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId else { return }
        // The live lines decide which labour decisions the revision keeps: only once bookings and pay inputs loaded.
        if let blocked = payInputsBlockMessage {
            saveErrorMessage = blocked
            return
        }
        isCreatingRevision = true
        let subject = operative
        let lines = payrollSummary.lineItems
        Task {
            // RULEBOOK 1.171.0 §8: a late extra decided just before is stored on the version it was decided on.
            try? await ownPressesSaved(organizationId: orgId)
            let result = await TimesheetDraftStore.createRevision(
                subject: subject,
                weekStart: week.start,
                writer: viewer,
                writerIsSubject: false,
                liveLines: lines,
                firebaseBackend: firebaseBackend,
                organizationId: orgId,
                // The id the sheet is filed under (an older id of the person, `TimesheetSheetTarget`), the same id the
                // review screen loads and `reviewerRevisionCheck` reads its chain from — without it a sheet filed under
                // an older id was looked up under the person's current id and never found.
                sheetUserId: sheetUserId
            )
            // RULEBOOK 1.90.0 (owner 24 Nov, point 4): the revision is a draft — the person is told only when the
            // reviewer sends it (`sendDraftRevision`), never at create.
            _ = subject
            // Created, or already open (review of #243 L1): show the open revision and listen to it.
            if result.documentId != nil || result.revisionOpen {
                await refreshDraftFromCloud()
                await MainActor.run { listenToServerTimesheet() }
            }
            await MainActor.run {
                isCreatingRevision = false
                // An already-open revision is simply opened (no error).
                saveErrorMessage = result.revisionOpen ? nil : result.message
                if result.documentId != nil {
                    Feedback.saved(true)
                } else if !result.revisionOpen {
                    Feedback.saved(false)
                }
            }
        }
    }

    @ViewBuilder
    private var reviewSignOffSection: some View {
        // RULEBOOK 1.90.0 (owner 24 Nov, point 5): the change / revision notes, the "Correct this timesheet" entry, the
        // revision edit note and Earlier versions moved to the status card and the notes card at the top
        // (`reviewClaritySection`).
        if bookingChange?.lateExtrasOnly == true {
            // RULEBOOK 1.54.0 §8: only late extras wait — each ✓ / ✕ saves with the snapshot; no counter-signature.
            EmptyView()
        } else if bookingChange?.waitingForLineManager == true, viewerIsReviewer {
            if needsExtrasReviewMessage {
                Text("Approve, decline or edit every expense and price-work line before signing off.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            Button(action: handleSignOffTapped) {
                Label("Counter-sign again", systemImage: "checkmark")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .foregroundStyle(.white)
                    .background(Color.green)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .accessibilityIdentifier("operativeTimesheetReview.counterSignAgain")
            .buttonStyle(.plain)
            .disabled(!bookingCheckReady || !CanonicalBusinessEngine.signedTimesheetActions(bookingChange).lineManagerMayCounterSign)
            .onlineOnly(isOnline: smartCache.isOnline)
            // RULEBOOK 1.90.0 §8: after a change made while making changes, the session can still be undone.
            cancelReviewerChangesButton
        } else if bookingChange?.reopened == true {
            EmptyView()
        } else if TimesheetApprovalPolicy.isTimesheetFullyApproved(draft: draft, user: operative) {
            VStack(alignment: .leading, spacing: 8) {
                Label("Signed off", systemImage: "checkmark.circle.fill")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .foregroundStyle(Color.green)
                    .background(Color.green.opacity(0.14))
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                // RULEBOOK 1.55.0 §8: once exported a timesheet never changes; a correction is a revision.
                // Review of #427 (finding 5): not while Make changes (or its old-sheet line) speaks for the sheet, as web.
                if makeChangesAction != .reopenReview, makeChangesOldSheetHelp.isEmpty {
                    Text(TimesheetApprovalPolicy.isExported(draft)
                         ? "Exported timesheets never change. A correction is made as a revision (REV 1, REV 2 …), signed again by the person and you."
                         : "Signed off. Once exported it never changes; a later correction is made as a revision.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if !makeChangesOldSheetHelp.isEmpty {
                    Text(makeChangesOldSheetHelp)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("operativeTimesheetReview.makeChangesOldSheet")
                }
                if makeChangesAction == .reopenReview {
                    // RULEBOOK 1.76.0 §8 (A1): reopen the review on this screen; nothing is written until a booking
                    // is changed (then the sheet waits for the line manager to sign it off again).
                    if makingChanges {
                        Text(CanonicalBusinessEngine.timesheetMakeChangesActiveNote)
                            .font(.caption)
                            .foregroundStyle(.orange)
                        Button(CanonicalBusinessEngine.timesheetMakeChangesCancelLabel) { makingChangesFor = nil }
                            .frame(maxWidth: .infinity)
                            .accessibilityIdentifier("operativeTimesheetReview.stopMakingChanges")
                    }
                }
                // RULEBOOK 1.90.0 §8: Cancel changes next to Stop making changes (or after it while the session holds changes).
                cancelReviewerChangesButton
            }
        } else if viewerIsReviewer,
                  TimesheetApprovalPolicy.requiresLineManagerCounterSign(for: operative),
                  draft.managerSignedAt == nil {
            if needsExtrasReviewMessage {
                Text("Approve, decline or edit every expense and price-work line before signing off.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            Button(action: handleSignOffTapped) {
                Label("Sign off & finalise", systemImage: "checkmark")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .foregroundStyle(.white)
                    .background(Color.green)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .accessibilityIdentifier("operativeTimesheetReview.signOffFinalise")
            .buttonStyle(.plain)
            .disabled(!TimesheetApprovalPolicy.operativeHasSigned(draft) || !bookingCheckReady)
            .opacity(TimesheetApprovalPolicy.operativeHasSigned(draft) && bookingCheckReady ? 1 : 0.5)
            // RULEBOOK §2: timesheet signing is online only.
            .onlineOnly(isOnline: smartCache.isOnline)
            if TimesheetApprovalPolicy.operativeHasSigned(draft), !bookingCheckReady, !bookingCheckUnavailable {
                HStack(spacing: 8) {
                    ProgressView()
                    Text(SignedTimesheetCheckAvailability.checkingMessage)
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .center)
                .accessibilityIdentifier("operativeTimesheetReview.checkingBookings")
            }
        }
    }

    private var needsExtrasReviewMessage: Bool {
        TimesheetDraftAdjustments.extrasPendingReview(in: draft)
            && (!draft.expenseEntries.isEmpty || !draft.priceWorkEntries.isEmpty || !(draft.lateExtras ?? []).isEmpty)
    }

    /// RULEBOOK 1.47.0 §8 (review of #234 item 5): the counter-signature waits for the booking-change check and follows
    /// `signedTimesheetActions(change).lineManagerMayCounterSign`; the reason is shown when it may not.
    private func counterSignAllowedNow() -> Bool {
        guard bookingCheckReady else {
            saveErrorMessage = (bookingCheckUnavailable ? SignedTimesheetCheckAvailability.unavailableMessage : "Still checking the bookings on this timesheet. Try again in a moment.")
            return false
        }
        guard CanonicalBusinessEngine.signedTimesheetActions(bookingChange).lineManagerMayCounterSign else {
            saveErrorMessage = bookingChange?.reviewerMessage
            return false
        }
        return true
    }

    private func handleSignOffTapped() {
        // RULEBOOK 1.30.2: nobody counter-signs their own sheet (`timesheetWriterIsReviewer`).
        guard viewerIsReviewer else { return }
        // RULEBOOK 1.47.0 §8 `signedTimesheetActions`: no counter-signature while the person must sign again; a
        // counter-signature of a reopened sheet rebuilds the snapshot from the live bookings.
        ensurePeriodBookings()
        guard counterSignAllowedNow() else { return }
        let actions = CanonicalBusinessEngine.signedTimesheetActions(bookingChange)
        // RULEBOOK 1.76.0: signed price work or expenses changed alone never rebuild the labour (web `bookingsReopened`).
        rebuildSnapshotOnSave = actions.rebuildSnapshot && bookingChange?.bookingsChanged != false
        // RULEBOOK 1.43.0 §8 (review r318): tapping re-checks the period's bookings (reloads them when no server answer
        // covers the period), so a stuck "Loading bookings…" recovers.
        ensurePeriodBookings()
        // Nothing is counter-signed (and frozen) until pay can be worked out from loaded inputs.
        if let blocked = payInputsBlockMessage {
            saveErrorMessage = blocked
            return
        }
        if TimesheetDraftAdjustments.extrasPendingReview(in: draft)
            && (!draft.expenseEntries.isEmpty || !draft.priceWorkEntries.isEmpty || !(draft.lateExtras ?? []).isEmpty) {
            showExtrasReviewRequiredAlert = true
        } else {
            showingManagerSignSheet = true
        }
    }

    /// Crash fix (owner report 29 Nov): the entry is found by id when ✓ / ✕ is tapped. A position captured when the
    /// row was drawn could be past the end (or another entry) once a listener snapshot replaced the sheet.
    private func updateExpenseDecision(id: UUID, decision: TimesheetManagerDecision) {
        var entries = draft.expenseEntries
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].managerDecision = decision
        entries[index].managerRevisedAmount = nil
        draft.expenseEntries = entries
        playSaved(saveDraft())
    }

    private func updatePriceWorkDecision(id: UUID, decision: TimesheetManagerDecision) {
        var entries = draft.priceWorkEntries
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].managerDecision = decision
        entries[index].managerRevisedAmount = nil
        draft.priceWorkEntries = entries
        playSaved(saveDraft())
    }

    @ViewBuilder
    private var operativeSignatureBlock: some View {
        if TimesheetApprovalPolicy.operativeHasSigned(draft), let signedAt = draft.operativeSignedAt {
            signatureImageView(base64: draft.operativeSignatureImageBase64)
            Text("Operative: \(draft.operativeSignedByName ?? (operative.fullName.isEmpty ? operative.email : operative.fullName)) · \(signedAt.organizationText(date: .abbreviated, time: .shortened))")
                .font(.footnote)
                .foregroundStyle(.green)
        } else {
            Text("Operative has not signed this week yet.")
                .font(.footnote)
                .foregroundStyle(.orange)
        }
    }

    @ViewBuilder
    private var managerSignatureBlock: some View {
        if let managerSignedAt = draft.managerSignedAt {
            signatureImageView(base64: draft.managerSignatureImageBase64)
            Text("Manager approved: \(draft.managerSignedByName ?? "Manager") · \(managerSignedAt.organizationText(date: .abbreviated, time: .shortened))")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.green)
        } else {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(style: StrokeStyle(lineWidth: 1, dash: [5]))
                .frame(height: 82)
                .overlay(
                    Text("Manager signature")
                        .font(.system(size: 22, weight: .regular, design: .serif))
                        .italic()
                        .foregroundStyle(.primary.opacity(0.7))
                )
        }
    }

    @ViewBuilder
    private func signatureImageView(base64: String?) -> some View {
        if let base64,
           let data = Data(base64Encoded: base64),
           let image = UIImage(data: data) {
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(height: 82)
                .frame(maxWidth: .infinity)
                .background(Color(.systemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(Color(.separator), lineWidth: 0.8)
                )
        }
    }

    /// `shownDeclined` (RULEBOOK 1.74.0 `timesheetLineShownDeclined`): a £0 standard line kept beside its booking's
    /// declined overtime line, drawn struck through.
    @ViewBuilder
    private func managerPayrollLineRow(_ row: TimesheetPayrollLineItem, shownDeclined: Bool = false) -> some View {
        let review = TimesheetDraftAdjustments.payrollReview(in: draft, lineId: row.id, live: row)
        let decisionsApply = self.decisionsApply
        let removed = shownDeclined || TimesheetDraftAdjustments.isPayrollLineRemoved(
            line: row,
            draft: draft,
            managerHasSigned: decisionsApply,
            applyLiveReview: canManagerReview
        )
        let effective = TimesheetDraftAdjustments.effectivePayrollAmount(
            line: row,
            draft: draft,
            managerHasSigned: decisionsApply,
            applyLiveReview: canManagerReview
        )

        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(row.date.organizationText(date: .abbreviated, time: .omitted))
                    .font(.subheadline.weight(.semibold))
                    .strikethrough(removed)
                // RULEBOOK 1.70.0 `timesheetLineDisplay`: the line's title and its own times (display only).
                let display = CanonicalBusinessEngine.timesheetLineDisplay(
                    jobNumber: row.jobNumber,
                    projectName: row.projectName,
                    details: row.details,
                    date: row.date
                )
                Text(display?.title ?? "\(row.jobNumber) · \(row.projectName)")
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .strikethrough(removed)
                Text(display.map { $0.times.isEmpty ? row.details : $0.times } ?? row.details)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .strikethrough(removed)
                // The reviewer row has no rate line: keep the overtime calculation stored on the line
                // ("OT 6.5h × 2 − 0.5h break = 12.5h") under the times (display only).
                if let display, !display.times.isEmpty, display.times != row.details,
                   let overtime = TimesheetPayrollCollector.lineOvertimeText(row.details) {
                    Text(overtime)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .strikethrough(removed)
                }
                // `overlappingBookingIds`: still paid. The reviewer (line manager or admin) reads
                // `overlappingBookingNote(reviewing: true)` (RULEBOOK 1.70.0 §8).
                // RULEBOOK 1.90.0 (owner 24 Nov, point 3): a small chip on the line; the sentence is one row of the notes card.
                if row.isOverlapping, let note = CanonicalBusinessEngine.overlappingBookingNote(reviewing: true) {
                    Text("Overlaps another booking")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(PPColor.warningAmber)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(PPColor.warningAmber.opacity(0.12))
                        .clipShape(Capsule())
                        .accessibilityLabel(note)
                }
            }
            Spacer()
            TimesheetAdjustedAmountText(
                original: row.amount,
                effective: effective,
                decision: review?.decision ?? .approved,
                managerHasSigned: decisionsApply,
                applyLiveReview: canManagerReview
            )
            // RULEBOOK 1.72.0 §8 `timesheetLabourLineReviewActions`: ✓ approves the line as it is; ✕ and ⚙ change the
            // BOOKING (decisions A and B) and need the line to name a labour or manager site booking.
            let actions = CanonicalBusinessEngine.timesheetLabourLineReviewActions(
                sheet: TimesheetDraftStore.statusPayload(for: draft),
                bookingId: row.bookingId,
                bookingCollection: row.bookingCollection,
                isPayeDay: row.isPayeDay,
                isLeave: false
            )
            if canManagerReview || reviewerBookingEditsOpen, actions.approve {
                TimesheetManagerReviewActionBar(
                    decision: review?.decision ?? .approved,
                    canEdit: actions.editBooking,
                    canDecline: actions.removeBooking,
                    canApprove: canManagerReview,
                    onApprove: {
                        draft.payrollLineReviews[row.id] = TimesheetPayrollLineReview(decision: .approved, revisedAmount: nil)
                        playSaved(saveDraft())
                    },
                    onDecline: { requestReviewRemoval(row) },
                    onEdit: {
                        guard smartCache.isOnline else {
                            reviewBookingNotice = OfflinePolicy.onlineOnlyMessage
                            return
                        }
                        editingPayrollLineId = row.id
                    }
                )
                .disabled(reviewBookingBusy)
            }
        }
        .padding(.vertical, 4)
        .background(row.isOverlapping ? PPColor.warningAmber.opacity(0.12) : Color.clear)
        .opacity(removed ? 0.55 : 1)
    }

    /// RULEBOOK 1.72.0 §8: ✕ on a labour line under review. The live booking is read fresh. On the booking's OVERTIME
    /// line `timesheetReviewOvertimeStrike` trims it to its standard part (owner answer 23 Nov, #416 Q3), or — with no
    /// standard part — falls back to the delete; on the standard line ✕ deletes the booking with its tombstone
    /// (decision B). Each asks first (`timesheetReviewDeleteBookingWarning` / the trim's copy). No `declined` review.
    private func requestReviewRemoval(_ row: TimesheetPayrollLineItem) {
        guard smartCache.isOnline else {
            reviewBookingNotice = OfflinePolicy.onlineOnlyMessage
            return
        }
        guard !reviewBookingBusy, let uid = firebaseBackend.currentUser?.uid else { return }
        let collection = TimesheetPayrollLineBookingLookup.reviewBookingCollection(row)
        let ids = TimesheetPayrollLineBookingLookup.reviewBookingDocumentIds(
            row,
            bookings: bookingStore.bookings,
            managerBookings: managerScheduleStore.managerSiteBookings
        )
        let summary = TimesheetPayrollLineBookingLookup.reviewBookingSummary(row)
        reviewBookingBusy = true
        Task { @MainActor in
            defer { reviewBookingBusy = false }
            do {
                let booking = try await firebaseBackend.readTimesheetReviewBooking(collection: collection, documentIds: ids)
                // Review of #276: a copy read before 1.55.0 has no document id, so nothing could be recorded — read it.
                await readSheetVersionIfMissing()
                if row.isOvertimeLine {
                    var input = booking
                    input["dayKey"] = OrganizationRulebookContext.dayKey(row.date)
                    guard let strike = CanonicalBusinessEngine.timesheetReviewOvertimeStrike(
                        booking: input,
                        organization: OvertimeOrganizationDocument.document(firebaseBackend.currentOrganization),
                        summary: summary
                    ) else {
                        reviewBookingNotice = TimesheetWeeklyReportOverrideBuilder.rulebookCheckFailedMessage
                        return
                    }
                    switch strike {
                    case .trim(let collection, let bookingId, let set, let remove, let warning):
                        pendingReviewRemoval = TimesheetReviewRemoval(
                            warning: warning,
                            action: .trim(collection: collection, bookingId: bookingId, set: set, remove: remove),
                            // RULEBOOK 1.74.0: the trim is recorded on this sheet in the same batch.
                            sheetRecord: TimesheetReviewerEditRecorder.record(
                                draft: draft,
                                collection: collection,
                                bookingId: bookingId,
                                booking: booking,
                                write: (set: set, remove: remove),
                                editedBy: uid
                            )
                        )
                        return
                    case .refused(let message):
                        reviewBookingNotice = message
                        return
                    case .delete:
                        break
                    }
                }
                // RULEBOOK 1.96.0: whether the viewer may book it again (`canWriteBooking`), for the rebook note.
                let canRebook = reviewViewerCanRebook(row, collection: collection)
                guard let warning = CanonicalBusinessEngine.timesheetReviewDeleteBookingWarning(
                          summary: summary,
                          overtimeLine: row.isOvertimeLine,
                          viewerCanRebook: canRebook
                      ),
                      let plan = CanonicalBusinessEngine.timesheetReviewBookingDelete(
                          bookingId: booking["id"] as? String ?? "",
                          collection: collection,
                          deletedBy: uid
                      ) else {
                    reviewBookingNotice = TimesheetWeeklyReportOverrideBuilder.rulebookCheckFailedMessage
                    return
                }
                pendingReviewRemoval = TimesheetReviewRemoval(
                    warning: warning,
                    action: .delete(plan),
                    // RULEBOOK 1.74.0: the delete is recorded on this sheet in the same batch.
                    sheetRecord: TimesheetReviewerEditRecorder.record(
                        draft: draft,
                        collection: plan.collection,
                        bookingId: plan.bookingId,
                        booking: booking,
                        write: nil,
                        editedBy: uid
                    ),
                    // RULEBOOK 1.138.1 §13: the booking as just read, before it goes.
                    cancelledBooking: CancelledBookingInput(
                        collection: plan.collection, documentId: plan.bookingId, document: booking
                    )
                )
            } catch {
                reviewBookingNotice = TimesheetReviewBookingWriteError.from(error).message
            }
        }
    }

    /// RULEBOOK 1.96.0 `viewerCanRebook`: `canWriteBooking` for the line's booking as the stores hold it. Nil when the
    /// booking is not loaded or the rulebook did not answer (no note is shown on a guess).
    private func reviewViewerCanRebook(_ row: TimesheetPayrollLineItem, collection: String) -> Bool? {
        guard let uuid = TimesheetPayrollLineBookingLookup.bookingId(from: row.bookingId ?? row.id) else { return nil }
        if collection == "managerSiteBookings" {
            guard let booking = managerScheduleStore.managerSiteBookings.first(where: { $0.id == uuid }) else { return nil }
            let jobLocation = booking.locationType == .project || booking.locationType == .smallWork
            let locationId: String? = jobLocation
                ? (booking.locationKey ?? booking.locationId.map { WorkDocumentKeys.storedId(for: $0) })
                : nil
            return JobAccessContext.viewerCanRebook(
                collection: collection,
                userId: booking.userId,
                locationType: booking.locationType.rawValue,
                locationId: locationId
            )
        }
        guard let booking = bookingStore.bookings.first(where: { $0.id == uuid }) else { return nil }
        return JobAccessContext.viewerCanRebook(collection: "bookings", projectId: booking.storedProjectId)
    }

    /// Review of #276 (RULEBOOK 1.74.0): the reviewer's record needs the stored sheet's document id. A copy read before
    /// 1.55.0 has none, so the sheet is read from the cloud first (`ensureVersionRead`); only the version it came from
    /// and the stored reviewer edits are taken over (the reviewer's unsaved decisions on screen are kept).
    private func readSheetVersionIfMissing() async {
        guard draft.versionDocumentId == nil else { return }
        let read = await TimesheetDraftStore.ensureVersionRead(draft, userId: sheetUserId, weekStart: week.start, firebaseBackend: firebaseBackend)
        TimesheetReviewerEditRecorder.takeVersion(from: read, into: &draft)
    }

    /// The confirmed ✕: the booking delete and its tombstone in one batch, or the overtime trim as a partial update.
    private func confirmReviewRemoval(_ pending: TimesheetReviewRemoval) {
        pendingReviewRemoval = nil
        reviewBookingBusy = true
        Task { @MainActor in
            defer { reviewBookingBusy = false }
            do {
                switch pending.action {
                case .delete(let plan):
                    let writtenOrganizationId = firebaseBackend.currentOrganization?.firestoreDocumentId
                    try await firebaseBackend.deleteTimesheetReviewBooking(plan, sheetRecord: pending.sheetRecord)
                    // RULEBOOK 1.138.1 §13: the booker and the job's managers (the reviewer is never told).
                    if let cancelled = pending.cancelledBooking {
                        BookingCancelledNotice.send(cancelled, organizationId: writtenOrganizationId)
                    }
                case .trim(let collection, let bookingId, let set, let remove):
                    try await firebaseBackend.applyTimesheetReviewBookingUpdate(
                        collection: collection,
                        bookingId: bookingId,
                        set: set,
                        remove: remove,
                        sheetRecord: pending.sheetRecord
                    )
                }
                // RULEBOOK 1.74.0: the local copy carries the record at once; the sheet stays with the reviewer.
                if let record = pending.sheetRecord { TimesheetReviewerBookingEdits.adding(record.edit, to: &draft) }
                reviewBookingNotice = TimesheetReviewerEditRecorder.notice(recorded: pending.sheetRecord != nil, draft: draft)
                Feedback.saved(true)
            } catch {
                reviewBookingNotice = TimesheetReviewBookingWriteError.from(error).message
                Feedback.saved(false)
            }
        }
    }

    @ViewBuilder
    private func managerExtraRow(
        title: String,
        subtitle: String,
        amount: Double,
        decision: TimesheetManagerDecision,
        revisedAmount: Double?,
        canReview: Bool,
        canApprove: Bool = true,
        decidesDeclined: Bool = false,
        onApprove: @escaping () -> Void,
        onDecline: @escaping () -> Void,
        onEdit: @escaping () -> Void
    ) -> some View {
        let displayDecision = decision.reviewSelection
        let declined = displayDecision == .declined
        // RULEBOOK 1.167.0: declined, and changed by the person since: it pays 0 until a reviewer decides again.
        let waiting = CanonicalBusinessEngine.timesheetEntryDeclinedWaiting(decision: decision.rawValue, revisedAmount: revisedAmount)
        let decidesWaiting = decidesDeclined && waiting
        // `timesheetEntryEffectiveAmount`: what the entry pays under the decision.
        let decidedAmount = CanonicalBusinessEngine.timesheetEntryEffectiveAmount(
            decision: decision.rawValue,
            revisedAmount: revisedAmount,
            amount: amount
        ) ?? amount
        let effectiveAmount: Double = canReview ? decidedAmount : amount
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .strikethrough(declined)
                Text(subtitle)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .strikethrough(declined)
                if waiting, let label = CanonicalBusinessEngine.timesheetEntryDeclinedWaitingLabel {
                    Text(label)
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(PPColor.warningAmber)
                }
            }
            Spacer()
            if canReview {
                VStack(alignment: .trailing, spacing: 2) {
                    if decision == .edited, let revised = revisedAmount, abs(revised - amount) >= 0.01 {
                        Text(OrgMoney.format(amount))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .strikethrough(true, color: .secondary)
                        Text(OrgMoney.format(revised))
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.blue)
                    } else if declined || waiting {
                        Text(OrgMoney.format(amount))
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.secondary)
                            .strikethrough(true, color: .secondary)
                    } else {
                        Text(OrgMoney.format(effectiveAmount))
                            .font(.subheadline.weight(.bold))
                    }
                }
            } else {
                TimesheetAdjustedAmountText(
                    original: amount,
                    effective: decidedAmount,
                    decision: decision,
                    managerHasSigned: true
                )
            }
            if canReview || decidesWaiting {
                TimesheetManagerReviewActionBar(
                    decision: decision,
                    undecided: waiting,
                    canEdit: true,
                    canApprove: canApprove || decidesWaiting,
                    onApprove: onApprove,
                    onDecline: onDecline,
                    onEdit: onEdit
                )
            }
        }
        .padding(.vertical, 4)
        .opacity(declined ? 0.55 : 1)
    }

    @ViewBuilder
    private var statusLine: some View {
        if TimesheetApprovalPolicy.operativeHasSigned(draft) {
            Text("Operative signed")
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.green.opacity(0.15))
                .foregroundStyle(.green)
                .clipShape(Capsule())
        } else {
            Text("Awaiting operative signature")
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.orange.opacity(0.15))
                .foregroundStyle(.orange)
                .clipShape(Capsule())
        }
    }

    @ViewBuilder
    private func rowLine(title: String, amount: Double) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(OrgMoney.format(amount))
                .fontWeight(.semibold)
        }
        .padding(.vertical, 2)
    }

    /// Returns the cloud save's task (started here, as before) so the counter-signature can play its feedback once the
    /// save has answered (guide §4). Nil when nothing was sent. `byItself`: the page saves, nobody pressed anything.
    @discardableResult
    private func saveDraft(refreshSignedMoney: Bool = false, byItself: Bool = false) -> Task<String?, Never>? {
        // RULEBOOK 1.43.0 (review r318, 2nd round): nothing is saved while the period's sheet could not be read.
        guard !periodLoadFailed else {
            saveErrorMessage = TimesheetDraftStore.periodReadFailedMessage
            return nil
        }
        // A counter-signature never saves without its snapshot (review of #240): while pay inputs (bookings, history or
        // the roster's pay-profile overlay) are not ready, the save is refused rather than saved unfrozen.
        if let refusal = TimesheetWeeklyReportOverrideBuilder.saveRefusalWhilePayInputsBlocked(
            draft: draft,
            user: operative,
            writerIsReviewer: userStore.displayUser.map {
                TimesheetApprovalPolicy.writerIsReviewer(
                    writerId: $0.id,
                    writer: $0,
                    subjectUserId: operative.id,
                    subject: operative
                )
            },
            blockMessage: payInputsBlockMessage,
            rebuildSnapshot: rebuildSnapshotOnSave
        ) {
            saveErrorMessage = refusal
            return nil
        }
        // The agreed snapshot is never frozen from inputs that did not load (`PayInputsLoad`).
        if payInputsBlockMessage == nil || draft.weeklyReportOverride != nil {
        // RULEBOOK 1.46.0: a snapshot the rulebook could not check is never saved (fail closed).
        let refusal = TimesheetWeeklyReportOverrideBuilder.applyIfFullyApproved(
            to: &draft,
            user: operative,
            week: week,
            bookings: bookingStore.bookings,
            managerBookings: managerScheduleStore.managerSiteBookings,
            operatives: operativeStore.allOperatives,
            projects: projectStore.projects,
            smallWorks: projectStore.smallWorks,
            history: dayRateHistoryCollection,
            policy: firebaseBackend.currentOrganization?.settings.payrollTimePolicy ?? .default,
            organization: firebaseBackend.currentOrganization,
            scheduleOptions: firebaseBackend.currentOrganization?.settings.myScheduleOptions ?? MyScheduleOptions(),
            viewer: userStore.displayUser,
            relatedUsers: userStore.organizationUsers,
            writerIsReviewer: userStore.displayUser.map {
                TimesheetApprovalPolicy.writerIsReviewer(
                    writerId: $0.id,
                    writer: $0,
                    subjectUserId: operative.id,
                    subject: operative
                )
            },
            // RULEBOOK 1.43.0 §8: an empty frozen snapshot is rebuilt only from loaded bookings and pay inputs.
            snapshotInputsReady: payInputsBlockMessage == nil,
            // RULEBOOK 1.47.0 §8 `rebuildSnapshot`: only on the save after a counter-signature of a reopened sheet.
            rebuildSnapshot: rebuildSnapshotOnSave && payInputsBlockMessage == nil,
            // RULEBOOK 1.76.0: only the counter-signature refreshes the signed price work and expense rows.
            refreshSignedMoney: refreshSignedMoney
        )
        if let refusal {
            saveErrorMessage = refusal
            return nil
        }
        }
        rebuildSnapshotOnSave = false
        TimesheetDraftStore.save(draft, userId: sheetUserId, weekStart: week.start, weekEnd: week.end)
        guard let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId else { return nil }
        let snapshot = draft
        let writer = userStore.displayUser
        let subject = operative
        let sheetId = sheetUserId
        // RULEBOOK 1.90.0 (Cancel changes): a decision made while Make changes is open is recorded for undo.
        let makingChangesNow = makingChanges
        // RULEBOOK 1.171.0 §8: from here on nothing older than this press is drawn (`refreshDraftFromCloud`).
        let turn = TimesheetSaveOrder.shared.begin(
            snapshot, for: TimesheetDraftStore.key(userId: sheetId, weekStart: week.start, organizationId: orgId),
            page: heldRefresh, byItself: byItself
        )
        return Task {
            // Owner-or-reviewer partial write, plus changed `extraEntryReviews` (`timesheetEntryReviewWriteFields`).
            // The sheet's own stored id (`sheetUserId`): the save goes to the document the screen loaded, and its stored
            // `userId` is kept (`TimesheetSheetTarget.userIdWrite`).
            let message = await TimesheetDraftStore.saveToCloud(
                snapshot,
                userId: sheetId,
                weekStart: week.start,
                weekEnd: week.end,
                firebaseBackend: firebaseBackend,
                organizationId: orgId,
                writer: writer,
                subject: subject,
                makingChanges: makingChangesNow,
                turn: turn
            )
            // The timesheet changed meanwhile: a save nobody pressed is left out, and the sheet is loaded again.
            if byItself, let message, [
                CanonicalBusinessEngine.timesheetReviewChangedMessage, CanonicalBusinessEngine.timesheetSignChangedMessage,
                CanonicalBusinessEngine.timesheetCounterSignChangedMessage, TimesheetSaveOrder.tookTooLongMessage,
            ].contains(message) {
                await refreshDraftFromCloud()
                return message
            }
            saveErrorMessage = message
            // The sign-off was not saved because the timesheet changed meanwhile: it does not stay on the screen, which
            // shows the timesheet as it is now with the reason (web `handleManagerSign`).
            if let message, message == CanonicalBusinessEngine.timesheetCounterSignChangedMessage {
                await refreshDraftFromCloud()
            } else if let message, message == CanonicalBusinessEngine.timesheetSignChangedMessage
                || message == CanonicalBusinessEngine.timesheetReviewChangedMessage || message == TimesheetSaveOrder.tookTooLongMessage {
                // RULEBOOK 1.171.0 §8: nor was a save that would pay from figures another device changed, nor one a later save of
                // the sheet took the place of.
                await refreshDraftFromCloud()
            }
            return message
        }
    }

    /// Owner 7 Dec: a reviewer's own save (✓ / ✕ / amount) gives the save haptic once the cloud save answers. A save
    /// refused before it started (`saveDraft` returned nil with an organisation open) is a refusal.
    private func playSaved(_ save: Task<String?, Never>?) {
        guard let save else {
            if firebaseBackend.currentOrganization?.firestoreDocumentId != nil { Feedback.saved(false) }
            return
        }
        Task { Feedback.saved(refusal: await save.value) }
    }

    private static let liveTimesheetKey = "timesheet.review"

    private var isEditingReview: Bool {
        showingManagerSignSheet || editingPayrollLineId != nil || editingExpenseId != nil || editingPriceWorkId != nil
            || editingLateExtraId != nil
    }

    private func listenToServerTimesheet() {
        guard let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId else { return }
        firebaseBackend.listenTimesheetState(
            key: Self.liveTimesheetKey,
            organizationId: orgId,
            userId: sheetUserId,
            weekStart: week.start,
            // RULEBOOK 1.55.0 §8: the version loaded (a revision once one exists), never also the frozen original.
            documentId: draft.versionDocumentId
        ) {
            if isEditingReview {
                serverTimesheetChangedWhileEditing = true
            } else {
                Task { await refreshDraftAndListen() }
            }
        }
    }

    /// The page may show another version after a reload (a revision started or taken back), so it listens again to that one.
    private func refreshDraftAndListen() async {
        await refreshDraftFromCloud()
        if isTimesheetOnScreen { listenToServerTimesheet() }
    }

    private func refreshDraftFromCloud() async {
        guard let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId else { return }
        // RULEBOOK 1.171.0 §8: the stored sheet is without a decision that is still on its way, so the page is not drawn from
        // it. It is read once, when Firestore has the last one or refused it.
        let saves = TimesheetSaveOrder.shared
        let key = TimesheetDraftStore.key(userId: sheetUserId, weekStart: week.start, organizationId: orgId)
        guard !saves.isBusy(for: key) else {
            await heldRefresh.run(for: key, in: saves) {
                guard organizationIdsMatch(firebaseBackend.currentOrganization?.firestoreDocumentId, orgId) else { return }
                if isEditingReview {
                    serverTimesheetChangedWhileEditing = true
                } else {
                    await refreshDraftFromCloud()
                }
            }
            return
        }
        let began = saves.now
        let read = await TimesheetDraftStore.refreshFromCloudReporting(
            userId: sheetUserId,
            weekStart: week.start,
            firebaseBackend: firebaseBackend,
            organizationId: orgId,
            takes: { saves.takesRead(for: key, begunAt: began) }
        )
        // They pressed something while it was read.
        guard !read.leftAlone else { return await refreshDraftFromCloud() }
        // RULEBOOK 1.43.0 (review r318): a read that did not answer is an error, never a new sheet.
        if read.failed {
            await MainActor.run {
                periodLoadFailed = true
                saveErrorMessage = TimesheetDraftStore.periodReadFailedMessage
            }
            return
        }
        await MainActor.run {
            if periodLoadFailed { saveErrorMessage = nil }
            periodLoadFailed = false
        }
        guard let remote = read.draft else {
            // No server sheet clears the local copy; show what is left (nothing) unless a review is open.
            await MainActor.run {
                guard !isEditingReview,
                      organizationIdsMatch(firebaseBackend.currentOrganization?.firestoreDocumentId, orgId) else { return }
                draft = TimesheetDraftStore.load(userId: sheetUserId, weekStart: week.start, organizationId: orgId)
            }
            return
        }
        await MainActor.run { draft = remote }
        var updated = remote
        TimesheetApprovalPolicy.applySelfApprovalIfNoLineManager(draft: &updated, user: operative)
        if updated.managerSignedAt != remote.managerSignedAt {
            draft = updated
            saveDraft(byItself: true)
        } else {
            draft = remote
        }
    }

    /// A failed read is a failure (`PayInputsLoad`), never an empty history.
    private func loadDayRateHistory() async {
        ensurePeriodBookings()
        // The Retry of a failed period read reads the sheet again.
        if periodLoadFailed { await refreshDraftFromCloud() }
        let result = await PayInputsLoad.loadHistory(firebaseBackend)
        await MainActor.run {
            if let history = result.history { dayRateHistoryCollection = history }
            payInputsState = result.state
        }
    }

    /// The person's approved leave in this period (`timesheetLeaveLines`), for the line manager.
    private var leaveLines: [CanonicalTimesheetLeaveLine] {
        TimesheetPayrollCollector.leaveLines(
            for: operative,
            in: week.start...week.end,
            holidays: holidayStore.bookings,
            operatives: operativeStore.allOperatives,
            organization: firebaseBackend.currentOrganization
        )
    }

    /// The sheet's labour as it is shown, totalled and counter-signed. RULEBOOK 1.189.0 §8: what was signed stands on
    /// somebody whose own company is another one; for everybody else it is `livePayrollSummary`.
    private var payrollSummary: TimesheetPayrollSummary {
        livePayrollSummary.asSigned(
            draft: draft, waitingFor: bookingChange?.waitingFor,
            bookings: bookingStore.bookings, managerBookings: managerScheduleStore.managerSiteBookings
        )
    }

    /// Every booking at today's pay: what a signed sheet is compared with.
    private var livePayrollSummary: TimesheetPayrollSummary {
        let policy = firebaseBackend.currentOrganization?.settings.payrollTimePolicy ?? .default
        let scheduleOptions = firebaseBackend.currentOrganization?.settings.myScheduleOptions ?? MyScheduleOptions()
        return TimesheetPayrollCollector.collect(
            for: operative,
            week: week,
            bookings: bookingStore.bookings,
            managerBookings: managerScheduleStore.managerSiteBookings,
            operatives: operativeStore.allOperatives,
            projects: projectStore.projects,
            smallWorks: projectStore.smallWorks,
            history: dayRateHistoryCollection,
            policy: policy,
            organization: firebaseBackend.currentOrganization,
            scheduleOptions: scheduleOptions,
            relatedUsers: userStore.organizationUsers
        )
    }

    private var shiftCount: Int {
        payrollSummary.shiftCount
    }

    private func formatHours(_ value: Double) -> String {
        let rounded = (value * 2).rounded() / 2
        if abs(rounded - rounded.rounded()) < 0.001 {
            return String(format: "%.0f", rounded)
        }
        return String(format: "%.1f", rounded)
    }
}

private struct OperativeTimesheetReviewSheetsModifier: ViewModifier {
    @Binding var draft: TimesheetDraft
    let operative: AppUser
    /// The id the sheet's document is filed under (the review screen's `sheetUserId`).
    let sheetUserId: String
    let week: WeekRange
    let payrollLines: [TimesheetPayrollLineItem]
    let policy: OrgPayrollTimePolicy
    /// RULEBOOK 1.19.0 §4.3/§8: a line is reviewed under the working hours in effect on ITS day (history first).
    let organization: Organization?
    let bookingStore: BookingStore
    let managerScheduleStore: ManagerScheduleStore
    @Binding var editingPayrollLineId: String?
    @Binding var editingExpenseId: UUID?
    @Binding var editingPriceWorkId: UUID?
    @Binding var showingManagerSignSheet: Bool
    let userStore: UserStore
    let notificationService: NotificationService
    let onSaveDraft: () -> Void
    /// The same save as `onSaveDraft`, returning its task so the counter-signature plays its feedback once the save
    /// has answered (feedback guide §4 `timesheetSigned`).
    let onCounterSignSave: () -> Task<String?, Never>?
    /// RULEBOOK 1.47.0 §8: whether the counter-signature may be saved now (the review screen's check; it shows why not).
    let counterSignAllowed: () -> Bool
    /// RULEBOOK 1.98.0 §8: the sheet waits for the line manager because pay changed after sign-off
    /// (`payChangedBookingIds`, `waitingFor: 'lineManager'`), read before the counter-signature replaces it.
    var payChangedBeforeSign: () -> Bool = { false }
    /// RULEBOOK 1.72.0 §8: ⚙ writes the booking (online only).
    let firebaseBackend: FirebaseBackend
    let isOnline: Bool
    /// RULEBOOK 1.74.0: `TIMESHEET_REVIEW_BOOKING_UPDATED_MESSAGE` (or `_NOT_RECORDED_MESSAGE`) after a booking change.
    @Binding var reviewBookingNotice: String?
    /// The review screen's save message: why a new amount was not saved (RULEBOOK 1.145.0 §8).
    @Binding var saveErrorMessage: String?

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: payrollEditPresented) {
                payrollEditSheet
            }
            .sheet(isPresented: expenseEditPresented) {
                expenseEditSheet
            }
            .sheet(isPresented: priceWorkEditPresented) {
                priceWorkEditSheet
            }
            .sheet(isPresented: $showingManagerSignSheet) {
                managerSignSheet
            }
    }

    private var payrollEditPresented: Binding<Bool> {
        Binding(
            get: { editingPayrollLineId != nil },
            set: { if !$0 { editingPayrollLineId = nil } }
        )
    }

    private var expenseEditPresented: Binding<Bool> {
        Binding(
            get: { editingExpenseId != nil },
            set: { if !$0 { editingExpenseId = nil } }
        )
    }

    private var priceWorkEditPresented: Binding<Bool> {
        Binding(
            get: { editingPriceWorkId != nil },
            set: { if !$0 { editingPriceWorkId = nil } }
        )
    }

    /// RULEBOOK 1.72.0 §8 (decision A): a reviewer's ⚙ changes the BOOKING, never a `payrollLineReviews` entry. The
    /// live booking is read fresh, `timesheetReviewBookingEditWrites` gives the partial update (a rate only when changed,
    /// `timesheetReviewOvertimeRate`; an unchanged Full day writes nothing) and it is written with write metadata.
    /// RULEBOOK 1.74.0: the edit is recorded on the sheet in the same batch, so the sheet is not sent back to the person.
    /// Returns a refusal message when nothing was saved, else nil.
    private func saveReviewBookingEdit(row: TimesheetPayrollLineItem, input: TimesheetReviewBookingEditInput) async -> String? {
        guard isOnline else { return OfflinePolicy.onlineOnlyMessage }
        let collection = TimesheetPayrollLineBookingLookup.reviewBookingCollection(row)
        let ids = TimesheetPayrollLineBookingLookup.reviewBookingDocumentIds(
            row,
            bookings: bookingStore.bookings,
            managerBookings: managerScheduleStore.managerSiteBookings
        )
        guard !ids.isEmpty else { return CanonicalBusinessEngine.timesheetReviewBookingMissingMessage }
        do {
            let booking = try await firebaseBackend.readTimesheetReviewBooking(collection: collection, documentIds: ids)
            // Review of #276: a copy read before 1.55.0 has no document id, so nothing could be recorded — read it first.
            if draft.versionDocumentId == nil {
                let read = await TimesheetDraftStore.ensureVersionRead(draft, userId: sheetUserId, weekStart: week.start, firebaseBackend: firebaseBackend)
                TimesheetReviewerEditRecorder.takeVersion(from: read, into: &draft)
            }
            // An overtime line shows no break controls: the booking keeps its stored break toggle.
            let breakRemoved = row.isOvertimeLine ? (booking["isBreakRemoved"] as? Bool == true) : input.breakRemoved
            let organizationRate = CanonicalBusinessEngine.overtimeRateCreateControl(on: row.date)?.organizationMultiplier
            let overtimeRate: (typed: Double?, opened: Double?, organizationMultiplier: Double?)? = row.isOvertimeLine
                ? (typed: input.typedRate ?? organizationRate, opened: input.openedRate ?? organizationRate, organizationMultiplier: organizationRate)
                : nil
            guard let edit = CanonicalBusinessEngine.timesheetReviewBookingEditWrites(
                booking: booking,
                startTime: input.startTime,
                endTime: input.endTime,
                isBreakRemoved: breakRemoved,
                overtimeRate: overtimeRate,
                slotWindow: input.openingTimes
            ) else { return TimesheetWeeklyReportOverrideBuilder.rulebookCheckFailedMessage }
            switch edit {
            case .refused(let message):
                return message
            case .write(let collection, let bookingId, let set, let remove, let changed):
                guard changed else {
                    editingPayrollLineId = nil
                    return nil
                }
                // RULEBOOK 1.74.0: the edit is recorded on this sheet in the same batch (`timesheetReviewerBookingEditRecord`),
                // so the sheet stays with the reviewer; without a record the booking is written alone (1.72.0).
                let record = TimesheetReviewerEditRecorder.record(
                    draft: draft,
                    collection: collection,
                    bookingId: bookingId,
                    booking: booking,
                    write: (set: set, remove: remove),
                    editedBy: firebaseBackend.currentUser?.uid ?? ""
                )
                try await firebaseBackend.applyTimesheetReviewBookingUpdate(
                    collection: collection,
                    bookingId: bookingId,
                    set: set,
                    remove: remove,
                    sheetRecord: record
                )
                if let record { TimesheetReviewerBookingEdits.adding(record.edit, to: &draft) }
                editingPayrollLineId = nil
                reviewBookingNotice = TimesheetReviewerEditRecorder.notice(recorded: record != nil, draft: draft)
                Feedback.saved(true)
                return nil
            }
        } catch {
            Feedback.saved(false)
            return TimesheetReviewBookingWriteError.from(error).message
        }
    }

    private func applyExtraReviewSave(
        expenseId: UUID?,
        priceWorkId: UUID?,
        revisedAmount enteredAmount: Double
    ) {
        // RULEBOOK 1.145.0 §8 `timesheetEntryAmountEdit`: the decision and amount come from the rulebook, never from a
        // Swift copy. When the script did not answer nothing is saved and the person is told.
        func refuse() {
            saveErrorMessage = TimesheetWeeklyReportOverrideBuilder.rulebookCheckFailedMessage
            Feedback.play(.actionRefused)
        }
        if let expenseId, let index = draft.expenseEntries.firstIndex(where: { $0.id == expenseId }) {
            editingExpenseId = nil
            var entries = draft.expenseEntries
            guard let edit = TimesheetDraftAdjustments.reviewerAmountEdit(
                prior: entries[index].managerDecision,
                originalAmount: entries[index].amount,
                enteredAmount: enteredAmount
            ) else { return refuse() }
            entries[index].managerDecision = edit.decision
            entries[index].managerRevisedAmount = edit.revisedAmount
            draft.expenseEntries = entries
        }
        if let priceWorkId, let index = draft.priceWorkEntries.firstIndex(where: { $0.id == priceWorkId }) {
            editingPriceWorkId = nil
            var entries = draft.priceWorkEntries
            guard let edit = TimesheetDraftAdjustments.reviewerAmountEdit(
                prior: entries[index].managerDecision,
                originalAmount: entries[index].amount,
                enteredAmount: enteredAmount
            ) else { return refuse() }
            entries[index].managerDecision = edit.decision
            entries[index].managerRevisedAmount = edit.revisedAmount
            draft.priceWorkEntries = entries
        }
        onSaveDraft()
    }

    @ViewBuilder
    private var payrollEditSheet: some View {
        if let lineId = editingPayrollLineId,
           let row = payrollLines.first(where: { $0.id == lineId }) {
            let bookingId = TimesheetPayrollLineBookingLookup.bookingId(from: lineId)
            let operativeBooking = bookingId.flatMap { id in bookingStore.bookings.first(where: { $0.id == id }) }
            let managerBooking = bookingId.flatMap { id in managerScheduleStore.managerSiteBookings.first(where: { $0.id == id }) }
            let linePolicy = organization.map { PayrollTimePolicyCatalog.policy(for: row.date, organization: $0) } ?? policy
            let initialChoice = TimesheetPayrollLineBookingLookup.initialChoice(
                for: row,
                operativeBooking: operativeBooking,
                managerBooking: managerBooking,
                policy: linePolicy
            )
            TimesheetPayrollLineEditHoursSheet(
                row: row,
                lines: payrollLines,
                policy: linePolicy,
                initialChoice: initialChoice,
                employment: CanonicalBusinessEngine.timesheetPerson(operative),
                onSaveBooking: { input in
                    await saveReviewBookingEdit(row: row, input: input)
                }
            )
        }
    }

    @ViewBuilder
    private var expenseEditSheet: some View {
        if let expenseId = editingExpenseId,
           let entry = draft.expenseEntries.first(where: { $0.id == expenseId }) {
            TimesheetManagerAmountEditSheet(
                title: "Edit expense",
                subtitle: entry.title,
                originalAmount: TimesheetDraftAdjustments.reviewerEditStartAmount(entry.managerDecision, revised: entry.managerRevisedAmount, amount: entry.amount),
                onSave: { value in
                    applyExtraReviewSave(expenseId: expenseId, priceWorkId: nil, revisedAmount: value)
                },
                onDelete: nil
            )
        }
    }

    @ViewBuilder
    private var priceWorkEditSheet: some View {
        if let priceWorkId = editingPriceWorkId,
           let entry = draft.priceWorkEntries.first(where: { $0.id == priceWorkId }) {
            TimesheetManagerAmountEditSheet(
                title: "Edit price work",
                subtitle: entry.title,
                originalAmount: TimesheetDraftAdjustments.reviewerEditStartAmount(entry.managerDecision, revised: entry.managerRevisedAmount, amount: entry.amount),
                onSave: { value in
                    applyExtraReviewSave(expenseId: nil, priceWorkId: priceWorkId, revisedAmount: value)
                },
                onDelete: nil
            )
        }
    }

    /// The line manager's signature was not saved: it does not stay on the screen or on this phone. The screen's own save
    /// message says why. Not when a later save of theirs has stored it meanwhile.
    private func takeOffFailedSignOff(signed: TimesheetDraft, before: TimesheetDraft) {
        guard TimesheetDraftStore.loadedCopy(userId: sheetUserId, weekStart: week.start)?.managerSignedAt != signed.managerSignedAt else { return }
        draft = TimesheetDraftStore.withoutFailedSignOff(draft, signed: signed, before: before)
        let onPhone = TimesheetDraftStore.load(userId: sheetUserId, weekStart: week.start)
        guard onPhone.managerSignedAt == signed.managerSignedAt else { return }
        TimesheetDraftStore.save(
            TimesheetDraftStore.withoutFailedSignOff(onPhone, signed: signed, before: before),
            userId: sheetUserId, weekStart: week.start, weekEnd: week.end
        )
    }

    private var managerSignSheet: some View {
        NavigationStack {
            ManagerTimesheetSignOffView(
                signerName: userStore.displayUser?.fullName.isEmpty == false
                    ? (userStore.displayUser?.fullName ?? "Line manager")
                    : (userStore.displayUser?.email ?? "Line manager"),
                rateMissingNote: TimesheetLinesAsSigned.rateMissingNote(payrollLines)
            ) { signatureImageData in
                let signedByName = userStore.displayUser?.fullName.isEmpty == false
                    ? (userStore.displayUser?.fullName ?? "")
                    : (userStore.displayUser?.email ?? "")
                // RULEBOOK 1.47.0 §8 (review of #234 item 5): re-checked when the signature is saved — never counter-sign
                // before the booking-change check could run, nor a sheet waiting for the person.
                guard counterSignAllowed() else {
                    showingManagerSignSheet = false
                    Feedback.play(.actionRefused)
                    return
                }
                // RULEBOOK 1.76.0 (owner answer 23 Nov, b): signed price work or expenses changed in Make changes also
                // count as "changed and signed off" (read before the new counter-signature replaces the old one).
                let signedEntriesChanged = TimesheetLateExtrasSupport.summary(draft)?.signedEntriesChanged == true
                // RULEBOOK 1.98.0 §13: "pay changed and signed off" (read before the new counter-signature).
                let payChanged = payChangedBeforeSign()
                let beforeSigning = draft
                guard TimesheetDraftStore.applySignOff(
                    to: &draft,
                    role: "manager",
                    signedAt: Date(),
                    signedByName: signedByName,
                    signedByUserId: userStore.displayUser?.id,
                    signatureImageBase64: signatureImageData.base64EncodedString()
                ) else {
                    Feedback.play(.actionRefused)
                    return
                }
                let counterSignSave = onCounterSignSave()
                let signedDraft = draft
                let signer = draft.managerSignedByName ?? "Line manager"
                // RULEBOOK 1.60.1: the counter-signature (REV and instant, read from the signed draft) keys the signed
                // notice and the line-manager peer rows.
                let counterSignature = TimesheetSignatureNotices.counterSigned(draft)
                // RULEBOOK 1.74.0 §13: the person is told when the sheet carries a reviewer edit for their current
                // signature (`timesheetSheetChangedByReviewer` on the sheet as counter-signed).
                let changedByReviewer = CanonicalBusinessEngine.timesheetSheetChangedByReviewer(
                    SignedTimesheetChangeInputs.sheet(draft, keys: [:])
                ) || signedEntriesChanged
                showingManagerSignSheet = false
                // Feedback guide §4: once the counter-signature's save has answered (it is not delayed by this).
                if let counterSignSave {
                    Task {
                        let message = await counterSignSave.value
                        if message != nil { takeOffFailedSignOff(signed: signedDraft, before: beforeSigning) }
                        Feedback.play(FeedbackDecision.event(refusal: message, success: .timesheetSigned))
                    }
                } else {
                    takeOffFailedSignOff(signed: signedDraft, before: beforeSigning)
                    Feedback.play(.actionRefused)
                }
                Task {
                    // Only a saved sign-off is told to anyone (web sends the notice after the save).
                    guard let counterSignSave, await counterSignSave.value == nil else { return }
                    await notificationService.notifyTimesheetCounterSigned(
                        operative: operative,
                        signedByName: signer,
                        weekStart: week.start,
                        weekEnd: week.end,
                        signature: counterSignature,
                        changedByReviewer: changedByReviewer,
                        payChanged: payChanged && !changedByReviewer
                    )
                }
            }
        }
        .presentationDetents([.large])
    }
}

/// Add / Edit Price Work and Add / Edit Expense on My Timesheets (RULEBOOK 1.30.1 / 1.43.0 / 1.45.0 §8). Evidence is
/// the shared claim control (`ClaimEvidenceEditor`: Take photo, Choose photo, Add site audit, Add file), uploaded into
/// the person's own claim folder on save; an expense needs at least one piece (`EXPENSE_EVIDENCE_REQUIRED_MESSAGE`),
/// price work's is optional. The amount reads `EXPENSE_AMOUNT_LABEL` ("Amount inc VAT") / `PRICE_WORK_AMOUNT_LABEL`.
/// The owner's save is checked by `timesheetOwnerEntriesError` (job number, evidence) in `TimesheetDraftStore.saveToCloud`;
/// when it is refused, the files just uploaded are discarded (`payeClaimEvidenceToDelete`) and the message is shown.
private struct TimesheetMoneyEntrySheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var userStore: UserStore
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    @EnvironmentObject var projectStore: ProjectStore
    let mode: Mode
    /// The entry being edited (same id on save), nil to add.
    private let editingExpense: TimesheetExpenseEntry?
    private let editingPriceWork: TimesheetPriceWorkEntry?
    /// Saves the entry into the sheet; returns the message when the save was refused (nil = saved).
    private let onSaveExpense: (TimesheetExpenseEntry) async -> String?
    private let onSavePriceWork: (TimesheetPriceWorkEntry) async -> String?

    @State private var entryTitle = ""
    @State private var details = ""
    @State private var jobNumber = ""
    @State private var amountText = ""
    @State private var managerName = ""
    @State private var date = Date()
    @State private var endDate: Date?
    @State private var includeEndDate = false
    @State private var existingEvidence: [PayeClaimEvidence] = []
    @State private var pendingEvidence: [PendingPayeClaimEvidence] = []
    @State private var evidenceMessage: String?
    @State private var saveError: String?
    @State private var saving: String?
    @State private var didPrefill = false
    @FocusState private var managerFieldFocused: Bool

    private var isEditing: Bool { editingExpense != nil || editingPriceWork != nil }

    /// RULEBOOK 1.181.0 §4.2 `typedMoney`: the typed amount, or the entry's own while the field still shows it.
    private var typedAmount: RulebookTypedMoney {
        CanonicalBusinessEngine.typedMoney(amountText, stored: editingExpense?.amount ?? editingPriceWork?.amount)
    }

    private var amount: Double? { typedAmount.amount }

    /// RULEBOOK 1.43.0 §8 `agreedManagerSuggestions`: the price work approvers' rule (`priceWorkApproverCandidates`:
    /// active admins and managers of this organisation, one per person, never the person), name containing the text, at
    /// most 6. The roster rows carry each users document's stored organisation (`PayeClaimPeople.approverRow`), as web
    /// passes `homeOrganizationId`. The field stays free text.
    private var managerSuggestions: [String] {
        guard let person = userStore.displayUser else { return [] }
        return CanonicalBusinessEngine.agreedManagerSuggestions(
            query: managerName,
            person: PayeClaimPeople.approverRow(person),
            roster: PayeClaimPeople.approverRoster(userStore.organizationUsers),
            organizationId: firebaseBackend.payeClaimsOrganizationId
        )
    }

    private var jobSuggestions: [String] {
        let query = jobNumber.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        var seen = Set<String>()
        return ProjectWorksMerge.uniqueWorks(projectStore.projects)
            .compactMap { project -> String? in
                let number = project.jobNumber.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !number.isEmpty else { return nil }
                let haystack = "\(number) \(project.siteName)"
                guard haystack.localizedCaseInsensitiveContains(query),
                      number.caseInsensitiveCompare(query) != .orderedSame,
                      seen.insert(number.lowercased()).inserted else { return nil }
                return number
            }
            .prefix(6)
            .map { $0 }
    }

    init(mode: Mode, editing: TimesheetExpenseEntry? = nil, sheetDays: [String]? = nil, onSave: @escaping (TimesheetExpenseEntry) async -> String?) {
        self.mode = mode
        self.editingExpense = editing
        self.editingPriceWork = nil
        self.onSaveExpense = onSave
        self.onSavePriceWork = { _ in nil }
        _date = State(initialValue: CanonicalBusinessEngine.timesheetEntryStartDay(dayKeys: sheetDays ?? []))
    }

    init(mode: Mode, editing: TimesheetPriceWorkEntry? = nil, sheetDays: [String]? = nil, onSave: @escaping (TimesheetPriceWorkEntry) async -> String?) {
        self.mode = mode
        self.editingExpense = nil
        self.editingPriceWork = editing
        self.onSaveExpense = { _ in nil }
        self.onSavePriceWork = onSave
        _date = State(initialValue: CanonicalBusinessEngine.timesheetEntryStartDay(dayKeys: sheetDays ?? []))
    }

    /// RULEBOOK 1.30.1 `priceWorkJobNumberError`: price work only (an expense's job number stays optional).
    private var jobNumberError: String? {
        mode == .priceWork ? CanonicalBusinessEngine.priceWorkJobNumberError(jobNumber) : nil
    }

    /// RULEBOOK 1.45.0 §8: an expense needs at least one piece of evidence before it can be saved.
    private var evidenceMissing: Bool {
        mode == .expense && existingEvidence.isEmpty && pendingEvidence.isEmpty
    }

    private var canSave: Bool {
        guard let amount, amount > 0, jobNumberError == nil, !evidenceMissing, saving == nil else { return false }
        return true
    }

    private var saveTitle: String {
        if let saving { return saving }
        if isEditing { return CanonicalBusinessEngine.timesheetEntrySaveChangesLabel }
        return mode == .expense ? "Add expense" : "Add price work"
    }

    private var screenTitle: String {
        if isEditing { return CanonicalBusinessEngine.timesheetEntryEditTitle(isExpense: mode == .expense) }
        return mode == .expense ? "Add Expense" : "Add Price Work"
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    moneyCard {
                        labeledField(mode == .expense ? "Expense name" : "Price work name", text: $entryTitle)
                        Divider().overlay(ProjectWorksRevampColors.border)
                        labeledMultiline("Description", text: $details)
                        Divider().overlay(ProjectWorksRevampColors.border)
                        labeledField(mode == .priceWork ? "Job number (required)" : "Job number", text: $jobNumber)
                        suggestionRow(jobSuggestions) { jobNumber = $0 }
                        // RULEBOOK 1.30.1: a new price work entry needs a job number (`priceWorkJobNumberError`).
                        if let jobNumberError, !(entryTitle.isEmpty && amountText.isEmpty) {
                            Text(jobNumberError)
                                .font(.system(size: 12))
                                .foregroundStyle(.red)
                        }
                        Divider().overlay(ProjectWorksRevampColors.border)
                        // RULEBOOK 1.45.0: "Amount inc VAT" for an expense, "Amount" for price work.
                        labeledField(CanonicalBusinessEngine.claimAmountLabel(isExpense: mode == .expense), text: $amountText, keyboard: .money)
                        if let amountError = typedAmount.error {
                            Text(amountError)
                                .font(.system(size: 12))
                                .foregroundStyle(.red)
                                .accessibilityIdentifier("timesheets.amountError")
                        }
                    }

                    if mode == .priceWork {
                        moneyCard {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("MANAGER WHO AGREED THIS")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(ProjectWorksRevampColors.muted)
                                    .tracking(0.4)
                                TextField("Manager who agreed this", text: $managerName)
                                    .focused($managerFieldFocused)
                                    .textInputAutocapitalization(.words)
                                    .autocorrectionDisabled()
                                    .accessibilityIdentifier("timesheets.\(AccessibilityID.token("Manager who agreed this"))")
                                    .font(.system(size: 14, weight: .medium))
                            }
                            // RULEBOOK 1.43.0 `agreedManagerSuggestions`: shown as the person types, right under the
                            // field, as a list (the horizontal chips sat under the keyboard and were missed).
                            managerSuggestionList
                        }
                        .id("managerCard")
                    }

                    moneyCard {
                        DatePicker(mode == .expense ? "Date" : "Start date", selection: $date, displayedComponents: .date)
                            .closesCalendarOnDayPick(date)
                            .environment(\.timeZone, OrganizationRulebookContext.timeZone)
                            .accessibilityIdentifier("timesheets.date")
                            .font(.system(size: 13, weight: .medium))
                        if mode == .priceWork {
                            Divider().overlay(ProjectWorksRevampColors.border)
                            Toggle("Add end date", isOn: $includeEndDate)
                                .accessibilityIdentifier("timesheets.addEndDate")
                                .font(.system(size: 13, weight: .medium))
                            if includeEndDate {
                                DatePicker("End date", selection: Binding(
                                    get: { endDate ?? date },
                                    set: { endDate = $0 }
                                ), displayedComponents: .date)
                                .closesCalendarOnDayPick(endDate ?? date)
                                .environment(\.timeZone, OrganizationRulebookContext.timeZone)
                                .accessibilityIdentifier("timesheets.endDate")
                                .font(.system(size: 13, weight: .medium))
                            }
                        }
                    }

                    ClaimEvidenceEditor(
                        existing: $existingEvidence,
                        pending: $pendingEvidence,
                        message: $evidenceMessage,
                        required: mode == .expense,
                        identifier: "timesheets.evidence"
                    )
                    .environmentObject(firebaseBackend)

                    if let saveError {
                        PayeClaimFieldMessage(text: saveError)
                            .accessibilityIdentifier("timesheets.entry.error")
                    }
                }
                .padding(16)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: managerName) { _, _ in
                guard managerFieldFocused, !managerSuggestions.isEmpty else { return }
                withAnimation { proxy.scrollTo("managerCard", anchor: .top) }
            }
        }
        .background(ProjectWorksRevampColors.canvas.ignoresSafeArea())
        .navigationTitle(screenTitle)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
                    .disabled(saving != nil)
                    .accessibilityIdentifier("timesheets.cancel")
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(saveTitle) {
                    Task { await save() }
                }
                .accessibilityIdentifier("timesheets.addExpense")
                .disabled(!canSave)
            }
        }
        .interactiveDismissDisabled(saving != nil)
        .onAppear(perform: prefill)
    }

    @ViewBuilder
    private var managerSuggestionList: some View {
        let suggestions = managerSuggestions
        if !suggestions.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(suggestions, id: \.self) { suggestion in
                    Button {
                        managerName = suggestion
                        managerFieldFocused = false
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "person.crop.circle")
                                .foregroundStyle(ProjectWorksRevampColors.blue)
                            Text(suggestion)
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(ProjectWorksRevampColors.ink)
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("timesheets.managerSuggestion.\(AccessibilityID.token(suggestion))")
                    if suggestion != suggestions.last {
                        Divider().overlay(ProjectWorksRevampColors.border)
                    }
                }
            }
            .padding(.horizontal, 10)
            .background(ProjectWorksRevampColors.blue.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .accessibilityIdentifier("timesheets.managerSuggestions")
        }
    }

    private func prefill() {
        guard !didPrefill else { return }
        didPrefill = true
        if let entry = editingExpense {
            entryTitle = entry.title
            details = entry.details
            jobNumber = entry.jobNumber
            amountText = Self.amountText(entry.amount)
            date = entry.date
            existingEvidence = entry.evidence
        } else if let entry = editingPriceWork {
            entryTitle = entry.title
            details = entry.details
            jobNumber = entry.jobNumber
            amountText = Self.amountText(entry.amount)
            managerName = entry.agreedManagerName
            date = entry.startDate
            endDate = entry.endDate
            includeEndDate = entry.endDate != nil
            existingEvidence = entry.evidence
        }
    }

    /// "45", "45.50", or in full when the stored amount has more than two decimals (RULEBOOK 1.181.0 §4.2).
    private static func amountText(_ value: Double) -> String {
        CanonicalBusinessEngine.moneyFieldText(value, usual: value == value.rounded() ? String(Int(value)) : String(format: "%.2f", value))
    }

    private func save() async {
        guard canSave, let amount else { return }
        saveError = nil
        var uploaded: [PayeClaimEvidence] = []
        do {
            uploaded = try await ClaimEvidenceUpload.upload(pendingEvidence, firebaseBackend: firebaseBackend) { step in
                saving = step
            }
        } catch {
            saving = nil
            saveError = error.localizedDescription
            // The evidence upload failed before the entry save ran (that save plays its own feedback).
            Feedback.saved(false)
            return
        }
        saving = "Saving…"
        let evidence = existingEvidence + uploaded
        let refused: String?
        if mode == .expense {
            var entry = editingExpense ?? TimesheetExpenseEntry(
                id: UUID(), title: "", details: "", jobNumber: "", date: date, amount: amount, receiptName: nil
            )
            // Web #347: never a blank or spaces-only title (the reader skips such a row; web `title.trim() || …`).
            let trimmedTitle = entryTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            entry.title = trimmedTitle.isEmpty ? "Untitled expense" : trimmedTitle
            entry.details = details
            entry.jobNumber = jobNumber
            entry.date = date
            entry.amount = amount
            entry.evidence = evidence
            // The stored row changes with this save: its old fingerprint no longer describes it.
            entry.reviewFingerprint = nil
            refused = await onSaveExpense(entry)
        } else {
            var entry = editingPriceWork ?? TimesheetPriceWorkEntry(
                id: UUID(), title: "", details: "", jobNumber: "", agreedManagerName: "", startDate: date, endDate: nil, amount: amount
            )
            let trimmedTitle = entryTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            entry.title = trimmedTitle.isEmpty ? "Untitled price work" : trimmedTitle
            entry.details = details
            entry.jobNumber = jobNumber.trimmingCharacters(in: .whitespacesAndNewlines)
            entry.agreedManagerName = managerName.isEmpty ? "Manager" : managerName
            entry.startDate = date
            // The date on show is the one saved: untouched, the picker shows the start date.
            entry.endDate = includeEndDate ? (endDate ?? date) : nil
            entry.amount = amount
            entry.evidence = evidence
            // The stored row changes with this save: its old fingerprint no longer describes it.
            entry.reviewFingerprint = nil
            refused = await onSavePriceWork(entry)
        }
        saving = nil
        if let refused {
            // RULEBOOK 1.45.0 §24: a refused save leaves no copy behind (the just-uploaded files only).
            // The picked files stay on the form, so another save uploads them again.
            await firebaseBackend.discardPayeClaimEvidence(uploaded)
            saveError = refused
            return
        }
        dismiss()
    }

    private func moneyCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ProjectWorksRevampColors.surface)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(ProjectWorksRevampColors.border, lineWidth: 0.5)
        )
    }

    private func labeledField(_ title: String, text: Binding<String>, keyboard: UIKeyboardType = .default) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title.uppercased())
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(ProjectWorksRevampColors.muted)
                .tracking(0.4)
            TextField(title, text: text)
                .accessibilityIdentifier("timesheets.\(AccessibilityID.token(title))")
                .font(.system(size: 14, weight: .medium))
                .keyboardType(keyboard)
        }
    }

    private func labeledMultiline(_ title: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title.uppercased())
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(ProjectWorksRevampColors.muted)
                .tracking(0.4)
            TextField(title, text: text, axis: .vertical)
                .accessibilityIdentifier("timesheets.\(AccessibilityID.token(title))2")
                .font(.system(size: 14))
                .lineLimit(3, reservesSpace: true)
        }
    }

    @ViewBuilder
    private func suggestionRow(_ suggestions: [String], onSelect: @escaping (String) -> Void) -> some View {
        if !suggestions.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(suggestions, id: \.self) { suggestion in
                        Button {
                            onSelect(suggestion)
                        } label: {
                            Text(suggestion)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(ProjectWorksRevampColors.blue)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(ProjectWorksRevampColors.blue.opacity(0.1))
                                .clipShape(Capsule())
                        }
                        .accessibilityIdentifier("timesheets.row.\(suggestion).\(AccessibilityID.token(suggestion))")
                        .buttonStyle(.plain)
                    }
                }
                .padding(.bottom, 4)
            }
        }
    }

    enum Mode {
        case expense
        case priceWork
    }
}

private struct SignTimesheetView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var smartCache: SmartCacheService
    let week: WeekRange
    let hoursAmount: Double
    let priceWorkAmount: Double
    let expensesAmount: Double
    let signerName: String
    /// When true, confirm sends the timesheet to line managers for counter-sign.
    let requiresLineManagerCounterSign: Bool
    /// RULEBOOK 1.100.0 §8: what the line manager changed on the person's bookings (`timesheetReviewerChangesForPerson`).
    var reviewerChanges: RulebookTimesheetChangeDetails = .empty
    /// RULEBOOK 1.189.0 §8 `timesheetRateMissingNote`: days with work and no rate here. Words only, never a reason to wait.
    var rateMissingNote: String? = nil
    /// Everything the figures are read from has loaded. `onShown` is then told once that the person sees them (1.167.0).
    let inputsReady: Bool
    let onShown: () -> Void
    let onClosed: () -> Void
    let onApprove: (Data) -> Void
    @State private var signatureImageData: Data?
    /// RULEBOOK 1.74.0 §13: the Sign button calls `onApprove` once (a double tap is one signature, one notice).
    @State private var submitting = false

    var total: Double { hoursAmount + priceWorkAmount + expensesAmount }

    private var confirmButtonTitle: String {
        requiresLineManagerCounterSign
            ? "Confirm and send to line managers"
            : "Confirm Signature and Approve"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("You're approving")
                        .font(.headline)
                    Divider()
                    stat("Period", week.title)
                    stat("Hours", OrgMoney.format(hoursAmount))
                    stat("Price work", OrgMoney.format(priceWorkAmount))
                    stat("Expenses", OrgMoney.format(expensesAmount))
                    HStack {
                        Text("Timesheet total")
                            .foregroundStyle(.white.opacity(0.75))
                        Spacer()
                        Text(OrgMoney.format(total))
                            .foregroundStyle(.white)
                            .font(.title3.weight(.bold))
                    }
                    .padding(12)
                    .background(Color(red: 0.055, green: 0.122, blue: 0.2))
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .padding(14)
                .background(Color(.systemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

                if !reviewerChanges.rows.isEmpty {
                    TimesheetChangesCard(details: reviewerChanges, identifier: "timesheets.sign.changedByLineManager")
                }

                if let rateMissingNote {
                    Text(rateMissingNote)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.orange)
                        .accessibilityIdentifier("timesheets.sign.rateMissing")
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("Your signature")
                        .font(.headline)
                    Text("Signing as \(signerName)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TimesheetSignaturePad(imageData: $signatureImageData)
                        .frame(height: 120)
                    Text("Sign above · tap to clear")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(14)
                .background(Color(.systemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    Text("By signing you confirm these hours match the work you carried out.")
                        .font(.footnote)
                        .foregroundStyle(ProjectWorksRevampColors.requiredPillFg)
                }
                .padding(12)
                .background(ProjectWorksRevampColors.requiredPillBg)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                Button {
                    guard !submitting, let signatureImageData else { return }
                    submitting = true
                    onApprove(signatureImageData)
                    dismiss()
                } label: {
                    Label(confirmButtonTitle, systemImage: "checkmark")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .foregroundStyle(.white)
                        .background(Color.green)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .accessibilityIdentifier("timesheets.checkmark")
                .buttonStyle(.plain)
                .disabled(signatureImageData == nil || submitting)
                .opacity(signatureImageData == nil ? 0.5 : 1)
                // RULEBOOK §2: timesheet signing is online only.
                .onlineOnly(isOnline: smartCache.isOnline)
            }
            .padding(16)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("Sign Timesheet")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: inputsReady, initial: true) { _, ready in
            if ready { onShown() }
        }
        .onDisappear(perform: onClosed)
    }

    @ViewBuilder
    private func stat(_ key: String, _ value: String) -> some View {
        HStack {
            Text(key).foregroundStyle(.secondary)
            Spacer()
            Text(value).fontWeight(.semibold)
        }
    }
}

private struct ManagerTimesheetSignOffView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var smartCache: SmartCacheService
    let signerName: String
    /// RULEBOOK 1.189.0 §8 `timesheetRateMissingNote`: days with work and no rate here. Words only.
    var rateMissingNote: String? = nil
    let onApprove: (Data) -> Void
    @State private var signatureImageData: Data?
    /// One signature a sheet: a second tap while it closes does nothing.
    @State private var submitting = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Manager sign-off")
                    .font(.title3.weight(.bold))
                Text("Sign as \(signerName) to finalise this timesheet.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if let rateMissingNote {
                    Text(rateMissingNote)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.orange)
                        .accessibilityIdentifier("timesheets.signOff.rateMissing")
                }

                TimesheetSignaturePad(imageData: $signatureImageData)
                    .frame(height: 140)

                Button {
                    guard !submitting, let signatureImageData else { return }
                    submitting = true
                    onApprove(signatureImageData)
                    dismiss()
                } label: {
                    Label("Sign off & finalise", systemImage: "checkmark")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .foregroundStyle(.white)
                        .background(Color.green)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .accessibilityIdentifier("timesheets.signOffFinalise")
                .buttonStyle(.plain)
                .disabled(signatureImageData == nil || submitting)
                .opacity(signatureImageData == nil ? 0.5 : 1)
                // RULEBOOK §2: timesheet signing is online only.
                .onlineOnly(isOnline: smartCache.isOnline)
            }
            .padding(16)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("Sign Off")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
                    .accessibilityIdentifier("timesheets.cancel")
            }
        }
    }
}

/// `SENSITIVE_EXPORT_OPTION_LABEL` toggle, shown only when `canViewSensitiveProfile` is true for this subject.
private struct InvoiceTaxIdsOption: View {
    @EnvironmentObject var userStore: UserStore
    let subject: AppUser
    @Binding var isOn: Bool
    var token: String = "invoice"

    var body: some View {
        if userStore.canViewSensitiveProfile(of: subject.id) {
            SensitiveExportToggle(isOn: $isOn, accessibilityToken: token)
                .padding(14)
                .background(Color(.systemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }
}

private struct InvoiceUTRBlankWarningSheet: View {
    let onBack: () -> Void
    let onAccept: () -> Void

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 20) {
                Text(CanonicalBusinessEngine.timesheetUTRBlankMessage)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button("Accept") { onAccept() }
                    .accessibilityIdentifier("invoiceUTRBlankWarning.accept")
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                    .frame(maxWidth: .infinity)
            }
            .padding(20)
            .navigationTitle("Before you generate your timesheet")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Back") { onBack() }
                        .accessibilityIdentifier("invoiceUTRBlankWarning.back")
                }
            }
        }
        .presentationDetents([.medium])
    }
}

private struct InvoiceGeneratedSuccessSheet: View {
    let pdfURL: URL
    let onDismiss: () -> Void
    @State private var showShare = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 58))
                    .foregroundStyle(.green)
                Text("Timesheet generated successfully")
                    .font(.title3.weight(.semibold))
                    .multilineTextAlignment(.center)
                Button {
                    showShare = true
                } label: {
                    Label("Share timesheet", systemImage: "square.and.arrow.up")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                }
                .accessibilityIdentifier("invoiceGeneratedSuccess.shareInvoice")
                .buttonStyle(.borderedProminent)
                .tint(.green)
            }
            .padding(24)
            .navigationTitle("Timesheet")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { onDismiss() }
                        .accessibilityIdentifier("invoiceGeneratedSuccess.done")
                }
            }
            .sheet(isPresented: $showShare) {
                InvoicingShareSheet(items: [pdfURL])
            }
        }
        .presentationDetents([.medium])
    }
}

private enum InvoicePDFGenerationSupport {
    /// UTR / VAT for one PDF, read only when `exportIncludesSensitiveFields` allows it. Nil leaves them off.
    @MainActor
    static func taxIdsForExport(
        subject: AppUser,
        requested: Bool,
        userStore: UserStore
    ) async -> CanonicalBusinessEngine.CanonicalSensitiveProfile? {
        let canView = userStore.canViewSensitiveProfile(of: subject.id)
        guard CanonicalBusinessEngine.exportIncludesSensitiveFields(requested: requested, canView: canView) else { return nil }
        return await userStore.loadSensitiveProfile(for: subject)
    }

    /// The blank-UTR warning only applies when the export option is on.
    static func shouldWarnBlankUTR(requested: Bool, taxIds: CanonicalBusinessEngine.CanonicalSensitiveProfile?) -> Bool {
        requested && (taxIds?.utrNumber ?? "").isEmpty
    }

    @MainActor
    static func generatePDF(
        period: InvoicePeriodOption,
        settings _: OrganizationInvoicingSettings,
        firebaseBackend: FirebaseBackend,
        userStore: UserStore,
        bookingStore: BookingStore,
        operativeStore: OperativeStore,
        projectStore: ProjectStore,
        managerScheduleStore: ManagerScheduleStore,
        sheetManagerBookings: [ManagerSiteBooking]?,
        dayRateHistoryCollection: OperativeDayRateHistoryCollection,
        taxIds: CanonicalBusinessEngine.CanonicalSensitiveProfile?
    ) async -> URL? {
        // Review of #243 (L4): the invoice number needs the version the sheet was read from.
        if let user = userStore.displayUser {
            let local = TimesheetDraftStore.load(userId: user.id, weekStart: period.startDate)
            _ = await TimesheetDraftStore.ensureVersionRead(local, userId: user.id, weekStart: period.startDate, firebaseBackend: firebaseBackend)
        }
        guard let made = invoicePDF(
            period: period, firebaseBackend: firebaseBackend, userStore: userStore, bookingStore: bookingStore,
            operativeStore: operativeStore, projectStore: projectStore, managerScheduleStore: managerScheduleStore,
            sheetManagerBookings: sheetManagerBookings, dayRateHistoryCollection: dayRateHistoryCollection, taxIds: taxIds
        ) else { return nil }
        // RULEBOOK 1.45.0 §8 `timesheetEvidencePages`: one page per piece of evidence on the invoice's price work and
        // expense rows, after the invoice. If the pages cannot be added the invoice is still given without them.
        guard !made.evidence.isEmpty else { return made.url }
        let footer = [firebaseBackend.currentOrganization?.name ?? "Organisation", "Timesheet", made.userName]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
        let appended = await PayeClaimReportPDF.appendTimesheetEvidence(
            to: made.url,
            pages: made.evidence,
            footerText: footer,
            readFile: { path in try await firebaseBackend.payeClaimStoredFileData(path: path) }
        )
        return appended?.url ?? made.url
    }

    @MainActor
    private static func invoicePDF(
        period: InvoicePeriodOption,
        firebaseBackend: FirebaseBackend,
        userStore: UserStore,
        bookingStore: BookingStore,
        operativeStore: OperativeStore,
        projectStore: ProjectStore,
        managerScheduleStore: ManagerScheduleStore,
        sheetManagerBookings: [ManagerSiteBooking]?,
        dayRateHistoryCollection: OperativeDayRateHistoryCollection,
        taxIds: CanonicalBusinessEngine.CanonicalSensitiveProfile?
    ) -> (url: URL, evidence: [PayeClaimEvidencePage], userName: String)? {
        guard let currentUser = userStore.displayUser else { return nil }
        let bookings = bookingStore.bookings
        // RULEBOOK 1.183.0 §8: the days on their own sheet when the rule decides them, else every booking, as before.
        let managerBookings = sheetManagerBookings ?? managerScheduleStore.managerSiteBookings
        let operatives = operativeStore.allOperatives
        let projects = projectStore.projects
        let smallWorks = projectStore.smallWorks
        let organization = firebaseBackend.currentOrganization
        let policy = organization?.settings.payrollTimePolicy ?? .default
        let scheduleOptions = organization?.settings.myScheduleOptions ?? MyScheduleOptions()
        let orgName = organization?.name ?? "Organization"
        let userName = currentUser.fullName.isEmpty ? currentUser.email : currentUser.fullName
        let history = dayRateHistoryCollection

        let (rows, evidence) = invoiceLineItems(
            for: period,
            currentUser: currentUser,
            policy: policy,
            scheduleOptions: scheduleOptions,
            organization: organization,
            bookings: bookings,
            managerBookings: managerBookings,
            operatives: operatives,
            projects: projects,
            smallWorks: smallWorks,
            history: history,
            relatedUsers: userStore.organizationUsers
        )
        // RULEBOOK 1.53.0: the total in pennies (`roundPennies`).
        let total = CanonicalBusinessEngine.roundPennies(rows.reduce(0) { $0 + $1.amount })
        let notes = rateChangeNotes(
            for: period,
            currentUser: currentUser,
            operatives: operatives,
            dayRateHistoryCollection: history
        )
        // RULEBOOK 1.55.0 §8: the invoice number and, on a revision, the difference from the previous version.
        let copy = TimesheetDraftStore.revisionCopy(
            for: TimesheetDraftStore.load(userId: currentUser.id, weekStart: period.startDate),
            subjectId: currentUser.id,
            weekStart: period.startDate,
            total: total,
            currency: OrganizationRulebookContext.currencyCode
        )
        var context = InvoicePDFBuilder.Context(
            organizationName: orgName,
            userName: userName,
            vatNumber: taxIds.flatMap { $0.vatNumber.isEmpty ? nil : $0.vatNumber },
            utrNumber: taxIds.flatMap { $0.utrNumber.isEmpty ? nil : $0.utrNumber },
            generatedAt: Date(),
            periodTitle: period.title,
            // Point 149 (26 Dec): "16 – 30 September 2026", as on the website.
            periodDateRange: CanonicalBusinessEngine.paymentRunPeriodText(start: period.startDate, end: period.endDate) ?? period.dateRangeText,
            lineItems: rows,
            totalAmount: total,
            rateChangeNotes: notes
        )
        context.invoiceNumber = copy.invoiceNumber
        context.revisionNote = copy.note
        guard let url = InvoicePDFBuilder.makePDF(context: context) else { return nil }
        return (url, evidence, userName)
    }

    private static func invoiceLineItems(
        for period: InvoicePeriodOption,
        currentUser: AppUser,
        policy: OrgPayrollTimePolicy,
        scheduleOptions: MyScheduleOptions,
        organization: Organization?,
        bookings: [Booking],
        managerBookings: [ManagerSiteBooking],
        operatives: [Operative],
        projects: [Project],
        smallWorks: [Project],
        history: OperativeDayRateHistoryCollection,
        relatedUsers: [AppUser] = []
    ) -> (rows: [InvoiceLineItem], evidence: [PayeClaimEvidencePage]) {
        let summary = TimesheetPayrollCollector.collect(
            for: currentUser,
            in: period.startDate...period.endDate,
            bookings: bookings,
            managerBookings: managerBookings,
            operatives: operatives,
            projects: projects,
            smallWorks: smallWorks,
            history: history,
            policy: policy,
            organization: organization,
            scheduleOptions: scheduleOptions,
            relatedUsers: relatedUsers
        )
        let draft = TimesheetDraftStore.load(
            userId: currentUser.id,
            weekStart: OrganizationRulebookContext.calendar.startOfDay(for: period.startDate)
        )
        // RULEBOOK 1.189.0 §8: what was signed stands on somebody whose own company is another one.
        let signed = summary.asSigned(draft: draft, waitingFor: nil, bookings: bookings, managerBookings: managerBookings)
        // RULEBOOK 1.10.0 §8 `timesheetInvoiceRows`: the signed snapshot first, else the live lines; PAYE and leave
        // lines never go on an invoice. 1.53.0 (B12): `decided` once the line manager has signed (their review
        // decisions apply); 1.167.0: on a self-signed sheet too, as the page shows it, unless it is exported already.
        // RULEBOOK 1.55.0: a revision's invoice is `decided` (its copied decisions stand).
        let extrasMode: TimesheetInvoiceRows.ExtrasMode = TimesheetDraftAdjustments.decisionsCountInTotals(draft) ? .decided : .raw
        let rows = TimesheetInvoiceRows.rows(
            for: currentUser, summary: signed, draft: draft, extrasMode: extrasMode, period: period.startDate...period.endDate
        )
        // RULEBOOK 1.74.0 §8: the rows come in the rulebook's display order (`timesheetLineDisplayOrder`).
        let sorted = TimesheetInvoiceRows.withDocumentDetails(
            InvoiceLineItem.invoiceLines(rows),
            for: currentUser, summary: summary, draft: draft, extrasMode: extrasMode, period: period.startDate...period.endDate
        )
        // RULEBOOK 1.45.0 §8: the evidence pages of this invoice's price work and expense rows.
        let evidence = TimesheetInvoiceRows.evidencePages(
            for: currentUser, summary: signed, draft: draft, extrasMode: extrasMode, period: period.startDate...period.endDate
        )
        return (sorted, evidence)
    }

    private static func rateChangeNotes(
        for period: InvoicePeriodOption,
        currentUser: AppUser,
        operatives: [Operative],
        dayRateHistoryCollection: OperativeDayRateHistoryCollection
    ) -> [String] {
        // Which changes are noted is unchanged; `timesheetRateChangeNotes` (point 149) writes them as on the website.
        let cal = OrganizationRulebookContext.calendar  // pay periods are organisation-zone days
        func inPeriod(_ entry: OperativeDayRateHistoryEntry) -> Bool {
            let day = cal.startOfDay(for: entry.effectiveAt)
            return day >= period.startDate && day <= period.endDate
        }
        func row(_ entry: OperativeDayRateHistoryEntry, _ field: String, _ id: String) -> [String: Any] {
            [
                "id": entry.documentId ?? entry.id.uuidString, field: id, "dayRate": RulebookJSON.orNull(entry.dayRate),
                "payBasis": RulebookJSON.orNull(entry.payBasis), "effectiveAtMs": (entry.effectiveAt.timeIntervalSince1970 * 1000).rounded(),
            ]
        }
        let email = currentUser.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let matchedOperatives = operatives.filter {
            $0.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == email
        }
        var history = (dayRateHistoryCollection.byUserId[currentUser.id] ?? []).filter(inPeriod).map { row($0, "userId", currentUser.id) }
        for operative in matchedOperatives {
            let entries = (dayRateHistoryCollection.byOperativeId[operative.id.uuidString] ?? []).filter(inPeriod)
            history += entries.map { row($0, "operativeId", operative.id.uuidString) }
        }
        guard !history.isEmpty else { return [] }
        return CanonicalBusinessEngine.timesheetRateChangeNotes([
            "history": history,
            "person": ["id": currentUser.id, "email": email],
            "operatives": matchedOperatives.map { ["id": $0.id.uuidString, "email": email] },
            "startDayKey": OrganizationRulebookContext.dayKey(period.startDate),
            "endDayKey": OrganizationRulebookContext.dayKey(period.endDate),
            "timeZone": OrganizationRulebookContext.timeZoneIdentifier,
            "currency": OrganizationRulebookContext.currencyCode,
        ]) ?? []
    }
}

private struct InvoicePeriodOption: Identifiable, Hashable {
    let id: String
    let title: String
    let dateRangeText: String
    let startDate: Date
    let endDate: Date
}

/// Approved annual leave on a timesheet (`timesheetLeaveLines`): no hours, no pay, no edit control,
/// never on an invoice. Shown to the person and to their line manager.
private struct TimesheetLeaveInfoRows: View {
    let lines: [CanonicalTimesheetLeaveLine]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(lines) { line in
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(Self.dayText(line.dayKey))
                            .font(.subheadline.weight(.bold))
                        Text(line.displayLabel)
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(Color.blue)
                    }
                    Spacer()
                    Text("No hours or pay")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Color.blue.opacity(0.06))
                .accessibilityElement(children: .combine)
            }
        }
        .accessibilityIdentifier("timesheets.leaveRows")
    }

    private static func dayText(_ dayKey: String) -> String {
        guard let date = OrganizationRulebookContext.date(fromDayKey: dayKey) else { return dayKey }
        return date.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, timeZone: OrganizationRulebookContext.timeZone))
    }
}

/// RULEBOOK 1.44.0 §8 (web `signedLabourSlice`): how a signed labour line reads — the pay basis stored on the line
/// (else the live line's, else day) and the rate that gives its signed amount: day rate = amount ÷ stored days;
/// hourly = amount ÷ stored hours (0 when none). A signed line is never re-priced at today's rate or paid day.
/// Display only. Known gap: a day line with no stored days uses 0, where web divides its hours by today's paid day.
enum TimesheetSignedLineRate {
    static func storedBasis(_ value: Any?) -> String? {
        guard let raw = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty else { return nil }
        return raw == "hourly" ? "hourly" : "day"
    }

    static func rate(
        storedBasis: String?,
        liveBasis: PayrollRateBasis?,
        paidHours: Double,
        days: Double,
        amount: Double
    ) -> (basis: PayrollRateBasis, rate: Double) {
        let basis: PayrollRateBasis = storedBasis.map { $0 == "hourly" ? .hourly : .dayRate } ?? liveBasis ?? .dayRate
        switch basis {
        case .hourly:
            return (basis, paidHours > 0.0001 ? amount / paidHours : 0)
        case .dayRate:
            return (basis, days > 0.0001 ? amount / days : 0)
        }
    }
}

/// The rows one person's timesheet puts on an invoice, before `invoiceLines` and sorting. Shared by the
/// owner's "Generate invoice" and the signed-sheet export so both read the same sheet the same way:
/// a signed `weeklyReportOverride` wins when present (declined and zero lines left out); otherwise live
/// payroll lines with their `payrollLineReviews` applied, then price work and expenses at the decision in
/// effect (`timesheetEntryDecision`, already resolved by `parseTimesheetEntries` when the sheet is read)
/// through `timesheetEntryEffectiveAmount` (declined left out, revised amount used).
/// RULEBOOK 1.10.0 §8: the rows of a generated invoice are `timesheetInvoiceRows({ sheet, payrollLines, extrasMode })`
/// — the signed snapshot (`weeklyReportOverride`) first, else the live lines (`invoiceLines`), with reviews
/// (`payrollLineReview`) and entry decisions (`timesheetEntryDecision`) in `decided` mode. This only maps the
/// script's rows back onto the line items the PDF prints; nothing is decided here. PAYE price work and expenses follow
/// the function (kept today; owner decision pending).
enum TimesheetInvoiceRows {
    enum ExtrasMode: String {
        /// A sheet exported without a line manager's signature, as it was exported (web `TimesheetPeriodPage`).
        case raw
        /// Every other one: what the decisions pay.
        case decided
    }

    /// `timesheetInvoiceRows({ sheet, payrollLines, extrasMode, timeZone, timesheetDays })`; nil when the script did
    /// not answer.
    private static func scriptRows(
        for user: AppUser,
        summary: TimesheetPayrollSummary,
        draft: TimesheetDraft,
        extrasMode: ExtrasMode,
        period: ClosedRange<Date>
    ) -> [[String: Any]]? {
        var input = scriptInput(for: user, draft: draft, extrasMode: extrasMode, period: period)
        input["payrollLines"] = summary.lineItems.map(\.rulebookTotalsJSON)
        return CanonicalBusinessEngine.callJSON("timesheetInvoiceRows", arguments: [input]) as? [[String: Any]]
    }

    /// What `timesheetInvoiceRows` and `timesheetDocumentLines` both read, without the live lines.
    private static func scriptInput(
        for user: AppUser,
        draft: TimesheetDraft,
        extrasMode: ExtrasMode,
        period: ClosedRange<Date>
    ) -> [String: Any] {
        // RULEBOOK 1.54.0 §8: approved late extras are invoice rows (`timesheetInvoiceRows` reads them from the sheet).
        let sheet = TimesheetLateExtrasSupport.rulebookSheet(draft)
        var input: [String: Any] = [
            "sheet": sheet, "extrasMode": extrasMode.rawValue,
            "timeZone": OrganizationRulebookContext.timeZoneIdentifier,
            // RULEBOOK 1.74.0 §8 (owner answer 23 Nov, choice 6): a live invoice leaves off the £0 empty standard row of a
            // booking with an overtime line, declined or not — decided by the rulebook, never dropped in Swift.
            "omitEmptyStandardParts": true,
        ]
        // RULEBOOK 1.45.0 §8: the loaded copy's stored-row fingerprints, handed over explicitly (`entryFingerprints`).
        let fingerprints = TimesheetDraftStore.entryFingerprints(draft)
        if !fingerprints.isEmpty { input["entryFingerprints"] = fingerprints }
        // RULEBOOK 1.11.0 / 1.22.0 §8: `timesheetDays` (`CanonicalBusinessEngine.timesheetDaysForPerson`) leaves out
        // labour, price work and expenses dated on a PAYE day, as web does (`timesheetDayKeysForPeriod`).
        if let days = TimesheetTotalsSource.timesheetDays(for: user, period: period) { input["timesheetDays"] = days }
        return input
    }

    /// Owner 26 Dec, point 149 (RULEBOOK 1.142.0 §8 `timesheetDocumentLines`): `rows` with the website's words for the PDF,
    /// the whole sum on each labour line ("07:30–16:00 · 1.00 day × £225.00/day = £225.00"). Words only: the rows, their
    /// order and amounts are the ones given. A line keeps the iPhone's words when it has no rate ("rate not set"), when its
    /// amount is not what the sum in the words comes to (an amount the line manager edited), or when it was signed without
    /// its pay basis and the booking has changed since.
    static func withDocumentDetails(
        _ rows: [InvoiceLineItem],
        for user: AppUser,
        summary: TimesheetPayrollSummary,
        draft: TimesheetDraft,
        extrasMode: ExtrasMode,
        period: ClosedRange<Date>
    ) -> [InvoiceLineItem] {
        func key(_ value: String) -> String { value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        let signed = draft.weeklyReportOverride.map { copy in
            Dictionary(copy.lines.map { (key($0.id), $0) }, uniquingKeysWith: { first, _ in first })
        }
        let live = summary.lineItems.filter { line in
            guard line.standardDayHours != nil, line.dayRate > 0 || (line.hourlyRate ?? 0) > 0 else { return false }
            guard let signed else { return true }
            // A signed line reads as it was signed: from its live line only while that is still the same line.
            guard let stored = signed[key(line.id)] else { return false }
            return abs(stored.paidHours - line.paidHours) < 0.0001 && abs(stored.amount - line.amount) < 0.005
                && stored.details == line.details
                && (stored.payBasis == nil || (stored.payBasis == "hourly") == (line.payrollBasis == .hourly))
        }
        let liveAmounts = Dictionary(live.map { (key($0.id), $0.amount) }, uniquingKeysWith: { first, _ in first })
        var input = scriptInput(for: user, draft: draft, extrasMode: extrasMode, period: period)
        input["lines"] = live.map(\.rulebookDocumentJSON)
        input["currency"] = OrganizationRulebookContext.currencyCode
        input["policyState"] = RulebookJSON.orNull(CanonicalBusinessEngine.openOrganizationPayrollPolicyState)
        let words = CanonicalBusinessEngine.timesheetLabourWords(input)
        return rows.map { row -> InvoiceLineItem in
            let id = key(row.lineId)
            guard row.moneyDescription == nil, let word = words[id], abs(word.amount - row.amount) < 0.005 else { return row }
            if let liveAmount = liveAmounts[id] {
                // The live line's hours and rate make the live line's amount: any other amount would read as a false sum
                // ("1.00 day × £225.00/day = £200.00").
                guard abs(liveAmount - row.amount) < 0.005 else { return row }
            } else if signed?[id]?.payBasis == nil {
                return row
            }
            var worded = row
            worded.documentDetails = word.details
            return worded
        }
    }

    /// RULEBOOK 1.45.0 §8 `timesheetEvidencePages({ rows, entries, currency })`: one page per piece of evidence on the
    /// invoice's price work and expense rows (the same `timesheetInvoiceRows`, so a declined entry has none), the entries
    /// read with `parseTimesheetEntries` (the sheet owner's own claim files only). Empty when there is none.
    static func evidencePages(
        for user: AppUser,
        summary: TimesheetPayrollSummary,
        draft: TimesheetDraft,
        extrasMode: ExtrasMode = .raw,
        period: ClosedRange<Date>
    ) -> [PayeClaimEvidencePage] {
        let hasEvidence = draft.expenseEntries.contains { !$0.evidence.isEmpty }
            || draft.priceWorkEntries.contains { !$0.evidence.isEmpty }
        guard hasEvidence,
              let result = scriptRows(for: user, summary: summary, draft: draft, extrasMode: extrasMode, period: period) else { return [] }
        let rows: [[String: Any]] = result.compactMap { row in
            guard let kind = row["kind"] as? String, kind == "priceWork" || kind == "expense",
                  let id = row["id"] as? String else { return nil }
            var out: [String: Any] = ["kind": kind, "id": id, "amount": (row["amount"] as? NSNumber)?.doubleValue ?? 0]
            if let jobNumber = row["jobNumber"] as? String { out["jobNumber"] = jobNumber }
            return out
        }
        guard !rows.isEmpty else { return [] }
        var sheet = TimesheetDraftStore.asFirestoreMap(draft)
        sheet["userId"] = user.id
        guard let entries = CanonicalBusinessEngine.parseTimesheetEntries(
            sheetDocumentId: "",
            sheet: sheet,
            // The rulebook person-id set (`personIdSet`), as the sheet reader uses.
            ownerUserIds: Array(Set(RulebookRosterSnapshot.personIds(forUserId: user.id) + [user.id] + user.formerUserIds + user.sameEmailUserIds))
        ) else { return [] }
        return CanonicalBusinessEngine.timesheetEvidencePages(
            rows: rows,
            entries: entries.raw,
            currency: OrganizationRulebookContext.currencyCode
        )
    }

    static func rows(
        for user: AppUser,
        summary: TimesheetPayrollSummary,
        draft: TimesheetDraft,
        extrasMode: ExtrasMode = .raw,
        period: ClosedRange<Date>
    ) -> [InvoiceLineItem] {
        guard let result = scriptRows(for: user, summary: summary, draft: draft, extrasMode: extrasMode, period: period) else {
            // The script did not answer: nothing unchecked is invoiced.
            return []
        }
        func key(_ value: String) -> String { value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        let liveById = Dictionary(summary.lineItems.map { (key($0.id), $0) }, uniquingKeysWith: { first, _ in first })
        let override = draft.weeklyReportOverride
        let overrideLines = Dictionary((override?.lines ?? []).map { (key($0.id), $0) }, uniquingKeysWith: { first, _ in first })
        let overridePriceWork = Dictionary((override?.priceWork ?? []).map { (key($0.id), $0) }, uniquingKeysWith: { first, _ in first })
        let overrideExpenses = Dictionary((override?.expenses ?? []).map { (key($0.id), $0) }, uniquingKeysWith: { first, _ in first })
        func entryKey(_ storedId: String?, _ id: UUID) -> String { key(storedId ?? WorkDocumentKeys.storedId(for: id)) }
        let priceWork = Dictionary(draft.priceWorkEntries.map { (entryKey($0.storedId, $0.id), $0) }, uniquingKeysWith: { first, _ in first })
        let expenses = Dictionary(draft.expenseEntries.map { (entryKey($0.storedId, $0.id), $0) }, uniquingKeysWith: { first, _ in first })
        // RULEBOOK 1.54.0 §8: an approved late extra's row (`timesheetInvoiceRows` adds only approved ones).
        let late = Dictionary((draft.lateExtras ?? []).map { (key($0.id), $0) }, uniquingKeysWith: { first, _ in first })

        var rows: [InvoiceLineItem] = []
        for row in result {
            let id = row["id"] as? String ?? ""
            let amount = (row["amount"] as? NSNumber)?.doubleValue ?? 0
            let fromOverride = (row["source"] as? String) == "override"
            switch row["kind"] as? String {
            case "labour":
                // RULEBOOK 1.43.0 (review r318): a row the script took from the signed snapshot is shown as stored in it
                // (Export and the Exported tab's Download PDF), never re-read from the live line; the snapshot stores no
                // rate, so the rate label still comes from the live line when there is one.
                if fromOverride, let line = overrideLines[key(id)] {
                    let live = liveById[key(id)]
                    // RULEBOOK 1.44.0 §8: a signed line is never re-priced, and neither is how it reads: the basis stored
                    // on the signed line, and the rate that gives its signed amount (`TimesheetSignedLineRate`).
                    let signed = TimesheetSignedLineRate.rate(
                        storedBasis: line.payBasis,
                        liveBasis: live?.payrollBasis,
                        paidHours: line.paidHours,
                        days: line.days,
                        amount: amount
                    )
                    var item = InvoiceLineItem(
                        lineId: line.id, date: line.date, jobNumber: line.jobNumber, projectName: line.projectName,
                        details: line.details, paidHours: line.paidHours, payrollBasis: signed.basis,
                        dayRate: signed.basis == .dayRate ? signed.rate : 0,
                        hourlyRate: signed.basis == .hourly ? signed.rate : nil,
                        amount: amount,
                        isPayeDay: false, isOvertimeLine: line.isOvertime
                    )
                    item.isOverlapping = live?.isOverlapping ?? false
                    item.bookingId = line.bookingId ?? live?.bookingId
                    // RULEBOOK 1.61.0 §8 (review of #378, S1): a signed overtime line reads in hours only from the day
                    // rate and divisor stored at signing, when its amount is exactly what they pay
                    // (`signedDayRateOvertimeText`). Never a rate worked out from the signed amount or stored days; any
                    // other signed line keeps the older wording.
                    item.signedHoursText = CanonicalBusinessEngine.signedDayRateOvertimeText(line: line, amount: amount)
                    rows.append(item)
                } else if let live = liveById[key(id)] {
                    var item = InvoiceLineItem(
                        lineId: live.id, date: live.date, jobNumber: live.jobNumber, projectName: live.projectName,
                        details: live.details, paidHours: live.paidHours, payrollBasis: live.payrollBasis,
                        dayRate: live.dayRate, hourlyRate: live.hourlyRate, amount: amount,
                        isPayeDay: live.isPayeDay, isOvertimeLine: live.isOvertimeLine
                    )
                    item.isOverlapping = live.isOverlapping
                    item.bookingId = live.bookingId
                    // RULEBOOK 1.70.0 §8 `timesheetLineDisplay` (web #414b, owner 23 Nov): a live Full day / AM / PM
                    // line reads its window on that day on the invoice and the Email and export PDF. Live rows only: a
                    // signed snapshot row keeps its stored wording exactly.
                    item.liveSlotTimes = InvoiceLineItem.liveSlotTimes(details: live.details, projectName: live.projectName, date: live.date)
                    // RULEBOOK 1.61.0 §8 (review of #378, S2): Generate invoice and Export read a day-rate overtime line in
                    // hours like web — the live line's multiplier, the person's own day rate and its divisor.
                    item.applyLiveOvertimeFigures(from: live)
                    rows.append(item)
                }
            case "priceWork":
                if fromOverride, let line = overridePriceWork[key(id)] {
                    rows.append(moneyRow(prefix: "pw", id: line.id, date: line.date, jobNumber: line.jobNumber, projectName: "Price work", details: line.title, description: line.details, amount: amount))
                } else if let entry = priceWork[key(id)] {
                    rows.append(moneyRow(prefix: "pw", id: entry.id.uuidString, date: entry.startDate, jobNumber: CanonicalBusinessEngine.priceWorkJobNumberText(entry.jobNumber), projectName: "Price work", details: entry.title, description: entry.details, amount: amount))
                } else if let entry = late[key(id)], entry.isPriceWork {
                    rows.append(moneyRow(prefix: "pw", id: entry.id, date: entry.date, jobNumber: CanonicalBusinessEngine.priceWorkJobNumberText(entry.jobNumber), projectName: "Price work", details: entry.title, description: entry.details, amount: amount))
                }
            case "expense":
                if fromOverride, let line = overrideExpenses[key(id)] {
                    rows.append(moneyRow(prefix: "exp", id: line.id, date: line.date, jobNumber: line.jobNumber.isEmpty ? "—" : line.jobNumber, projectName: "Expense", details: line.title, description: line.details, amount: amount))
                } else if let entry = expenses[key(id)] {
                    rows.append(moneyRow(prefix: "exp", id: entry.id.uuidString, date: entry.date, jobNumber: entry.jobNumber.isEmpty ? "—" : entry.jobNumber, projectName: "Expense", details: entry.title, description: entry.details, amount: amount))
                } else if let entry = late[key(id)], !entry.isPriceWork {
                    rows.append(moneyRow(prefix: "exp", id: entry.id, date: entry.date, jobNumber: entry.jobNumber.isEmpty ? "—" : entry.jobNumber, projectName: "Expense", details: entry.title, description: entry.details, amount: amount))
                }
            default:
                continue
            }
        }
        return displayOrdered(rows, live: liveById, key: key)
    }

    /// RULEBOOK 1.74.0 §8 `timesheetLineDisplayOrder` (web `timesheetExport.ts`): the labour rows booking by booking
    /// (each booking's standard row then its overtime row); price work and expenses keep their order after the labour
    /// rows. Order only: which rows exist is `timesheetInvoiceRows` (`omitEmptyStandardParts`), so nothing is dropped here.
    private static func displayOrdered(
        _ rows: [InvoiceLineItem],
        live: [String: TimesheetPayrollLineItem],
        key: (String) -> String
    ) -> [InvoiceLineItem] {
        func isMoney(_ row: InvoiceLineItem) -> Bool { row.lineId.hasPrefix("pw-") || row.lineId.hasPrefix("exp-") }
        let labour = rows.filter { !isMoney($0) }
        let ordered = TimesheetLineDisplayOrder.orderedKeepingAll(labour) { row in
            let line = live[key(row.lineId)]
            return TimesheetLineOrderInput(
                id: row.lineId,
                bookingId: row.bookingId ?? line?.bookingId,
                bookingCollection: line?.bookingCollection,
                date: row.date,
                isOvertimeLine: row.isOvertimeLine,
                paidHours: row.paidHours,
                amount: row.amount,
                bookingStartTime: line?.bookingStartTime,
                bookingEndTime: line?.bookingEndTime,
                details: row.details
            )
        }
        return ordered + rows.filter(isMoney)
    }

    /// A price work or expense row (no hours). Not a PAYE day: `timesheetInvoiceRows` already decided it goes on.
    private static func moneyRow(prefix: String, id: String, date: Date, jobNumber: String, projectName: String, details: String, description: String = "", amount: Double) -> InvoiceLineItem {
        var item = InvoiceLineItem(
            lineId: "\(prefix)-\(id)", date: date, jobNumber: jobNumber, projectName: projectName, details: details,
            paidHours: 0, payrollBasis: .dayRate, dayRate: 0, hourlyRate: nil, amount: amount,
            isPayeDay: false
        )
        item.moneyDescription = description
        return item
    }
}

struct InvoiceLineItem {
    /// `invoiceLines`: the rows a generated invoice carries (never PAYE or leave lines), in input order.
    /// Empty when the script did not answer, so nothing unchecked is invoiced.
    static func invoiceLines(_ rows: [InvoiceLineItem]) -> [InvoiceLineItem] {
        guard let kept = CanonicalBusinessEngine.invoiceLineIndexes(
            rows.map { (isPayeDay: $0.isPayeDay, isLeave: false) }
        ) else { return [] }
        return kept.compactMap { rows.indices.contains($0) ? rows[$0] : nil }
    }

    let lineId: String
    let date: Date
    let jobNumber: String
    let projectName: String
    let details: String
    let paidHours: Double
    let payrollBasis: PayrollRateBasis
    let dayRate: Double
    let hourlyRate: Double?
    let amount: Double
    let isPayeDay: Bool
    let isOvertimeLine: Bool
    /// `overlappingBookingIds`: shown amber with `OVERLAPPING_BOOKING_NOTE`; still paid.
    var isOverlapping: Bool = false
    var bookingId: String? = nil
    /// RULEBOOK 1.61.0 §8 (display only): an overtime line's multiplier, the person's own day rate (never multiplied)
    /// and the line's day-rate divisor, so a day-rate overtime line reads in hours (`dayRateOvertimeText`). Nil when
    /// unknown (the older "hours · rate" text stays).
    var otMultiplier: Double? = nil { didSet { refreshDayRateOvertimeText() } }
    var baseDayRate: Double? = nil { didSet { refreshDayRateOvertimeText() } }
    var dayRateDivisor: Double? = nil { didSet { refreshDayRateOvertimeText() } }
    /// RULEBOOK 1.61.0 §8: a signed line's hours wording (`signedDayRateOvertimeText`), or nil for the older wording.
    var signedHoursText: String? = nil { didSet { refreshDayRateOvertimeText() } }
    /// RULEBOOK 1.61.0 §8 `dayRateOvertimeCalcText`: the whole hours-and-rate text of a day-rate overtime line, e.g.
    /// "6h × 1.5 = 9h · 9h × £26.47/h (rounded) = £238.24 (£225.00/day ÷ 8.5h)". Nil for every other line (standard,
    /// hourly, PAYE) or when the multiplier, day rate or divisor is unknown. Worked out once when its inputs are set
    /// (review of #378: never several script calls per SwiftUI render); every other input is a `let`.
    private(set) var dayRateOvertimeText: String? = nil

    private mutating func refreshDayRateOvertimeText() {
        dayRateOvertimeText = computeDayRateOvertimeText()
    }

    /// RULEBOOK 1.61.0 §8: a live overtime line's multiplier, the person's own day rate (never the multiplied rate ÷ N)
    /// and its divisor. Without the collector's own rate, nothing is set (the older wording).
    mutating func applyLiveOvertimeFigures(from line: TimesheetPayrollLineItem) {
        guard line.isOvertimeLine, let multiplier = line.otMultiplier, multiplier > 0,
              let base = line.otBaseDayRate, base > 0 else { return }
        // The divisor is set last: until it is, the text stops at its guard without calling the script.
        otMultiplier = multiplier
        baseDayRate = base
        dayRateDivisor = line.standardDayHours
    }

    /// A price work or expense row (no hours, no rate): its description ('' when none). Nil on labour rows.
    var moneyDescription: String? = nil

    /// The PDF's words of a labour row (`TimesheetInvoiceRows.withDocumentDetails`). Nil: the PDF builds them as before.
    var documentDetails: String? = nil

    /// RULEBOOK 1.70.0 §8 `timesheetLineDisplay` (web #414b `invoiceLinesForTimesheet`): a live booking line stored as
    /// a named slot ("FULL DAY", "AM", "PM") with no clock times, read as its window on that day under the working hours
    /// in effect ("Full day 07:30–16:00"). Nil for a line with clock times, a signed snapshot row (kept as stored) and
    /// every money row. Display only: the amount, hours and stored details never change.
    var liveSlotTimes: String? = nil

    /// The window text `liveSlotTimes` carries, worked out as web does: `timesheetLineDisplay` times when they differ
    /// from the stored details and the stored clock part has no clock times. Nil when the script did not answer.
    static func liveSlotTimes(details: String, projectName: String, date: Date) -> String? {
        let stored = details.trimmingCharacters(in: .whitespacesAndNewlines)
        let storedClock = CanonicalBusinessEngine.timesheetLineClockText(stored)
        guard storedClock.range(of: #"\d{1,2}:\d{2}"#, options: .regularExpression) == nil,
              let display = CanonicalBusinessEngine.timesheetLineDisplay(
                jobNumber: "", projectName: projectName, details: stored, date: date
              ) else { return nil }
        let times = display.times.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !times.isEmpty, times != stored else { return nil }
        return times
    }

    /// Web 1.57.0 (owner, 17 Nov; web `extraInvoiceDetails`): a price work or expense row's details on the PDF read its
    /// title, then its description when it has one — never "0h · rate not set" (no rate prices those amounts).
    static func moneyRowDetails(title: String, description: String) -> String {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let more = description.trimmingCharacters(in: .whitespacesAndNewlines)
        return !more.isEmpty && more != name ? "\(name) · \(more)" : name
    }

    init(
        lineId: String,
        date: Date,
        jobNumber: String,
        projectName: String,
        details: String,
        paidHours: Double,
        payrollBasis: PayrollRateBasis,
        dayRate: Double,
        hourlyRate: Double?,
        amount: Double,
        isPayeDay: Bool = false,
        isOvertimeLine: Bool = false
    ) {
        self.lineId = lineId
        self.date = date
        self.jobNumber = jobNumber
        self.projectName = projectName
        self.details = details
        self.paidHours = paidHours
        self.payrollBasis = payrollBasis
        self.dayRate = dayRate
        self.hourlyRate = hourlyRate
        self.amount = amount
        self.isPayeDay = isPayeDay
        self.isOvertimeLine = isOvertimeLine
        refreshDayRateOvertimeText()
    }

    var payrollLine: TimesheetPayrollLineItem {
        TimesheetPayrollLineItem(
            id: lineId,
            date: date,
            jobNumber: jobNumber,
            projectName: projectName,
            details: details,
            paidHours: paidHours,
            payrollBasis: payrollBasis,
            dayRate: dayRate,
            hourlyRate: hourlyRate,
            amount: amount,
            isPayeDay: isPayeDay,
            isOvertimeLine: isOvertimeLine,
            bookingId: bookingId,
            isOverlapping: isOverlapping
        )
    }

    var resolvedPayrollRate: ResolvedPayrollRate {
        ResolvedPayrollRate(basis: payrollBasis, dayRate: dayRate, hourlyRate: hourlyRate)
    }

    var hasPayrollRate: Bool {
        resolvedPayrollRate.hasRate
    }

    var timesheetRateAnnotation: String {
        if isPayeDay { return "PAYE" }
        if let label = resolvedPayrollRate.displayRateLabel() { return label }
        return "rate not set"
    }

    var shouldHighlightRateInOrange: Bool {
        isPayeDay || !hasPayrollRate
    }

    /// Works out `dayRateOvertimeText` (see there); called only when an input changes.
    private func computeDayRateOvertimeText() -> String? {
        if let signedHoursText { return signedHoursText }
        guard isOvertimeLine, !isPayeDay, payrollBasis == .dayRate,
              let multiplier = otMultiplier, multiplier > 0,
              let dayRate = baseDayRate, dayRate > 0,
              let divisor = dayRateDivisor, divisor >= 1 else { return nil }
        // The clock hours and any unpaid break come from the line's multiplied text when it has one (1.20.3);
        // otherwise the line's hours are its clock hours at the multiplier.
        // RULEBOOK 1.67.0 §8 `liveDayRateOvertimeText`: the script builds the text and checks it shows this line's own
        // figures (hours × multiplier, and `amount` — the decided amount — exactly what the day rate pays); otherwise nil
        // and the older wording stays. The amount never depends on the text.
        let parsed = CanonicalBusinessEngine.parseMultipliedHoursText(details)
        return CanonicalBusinessEngine.liveDayRateOvertimeText(
            paidHours: paidHours,
            clockHours: parsed?.clockHours,
            breakHours: parsed?.breakHours,
            multiplier: multiplier,
            dayRate: dayRate,
            dayRateHours: divisor,
            amount: amount
        )
    }

    init(payrollLine: TimesheetPayrollLineItem) {
        self.init(
            lineId: payrollLine.id,
            date: payrollLine.date,
            jobNumber: payrollLine.jobNumber,
            projectName: payrollLine.projectName,
            details: payrollLine.details,
            paidHours: payrollLine.paidHours,
            payrollBasis: payrollLine.payrollBasis,
            dayRate: payrollLine.dayRate,
            hourlyRate: payrollLine.hourlyRate,
            amount: payrollLine.amount,
            isPayeDay: payrollLine.isPayeDay,
            isOvertimeLine: payrollLine.isOvertimeLine
        )
        self.isOverlapping = payrollLine.isOverlapping
        self.bookingId = payrollLine.bookingId
        // RULEBOOK 1.61.0: the live overtime line's multiplier, the person's own day rate and divisor.
        applyLiveOvertimeFigures(from: payrollLine)
        refreshDayRateOvertimeText()
    }
}

private struct TimesheetSignaturePad: View {
    @Binding var imageData: Data?
    @State private var canvas = PKCanvasView()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Signature")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Clear") {
                    canvas.drawing = PKDrawing()
                    imageData = nil
                }
                .accessibilityIdentifier("timesheetSignaturePad.clear")
                .font(.system(size: 12, weight: .semibold))
            }
            TimesheetCanvasRepresentable(canvas: $canvas) { exportSignaturePNG() }
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(style: StrokeStyle(lineWidth: 1.2, dash: [5]))
                        .foregroundStyle(Color(.separator))
                )
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .padding(12)
        .background(Color(.systemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func exportSignaturePNG() {
        let bounds = canvas.drawing.bounds
        guard !bounds.isEmpty else {
            imageData = nil
            return
        }
        imageData = canvas.drawing.image(from: bounds, scale: UIScreen.main.scale).pngData()
    }
}

private struct TimesheetCanvasRepresentable: UIViewRepresentable {
    @Binding var canvas: PKCanvasView
    let onChange: () -> Void

    func makeUIView(context: Context) -> PKCanvasView {
        canvas.drawingPolicy = .anyInput
        canvas.tool = PKInkingTool(.pen, color: UIColor(red: 0.086, green: 0.125, blue: 0.18, alpha: 1), width: 3)
        canvas.delegate = context.coordinator
        canvas.backgroundColor = UIColor(red: 0.98, green: 0.985, blue: 0.992, alpha: 1)
        return canvas
    }

    func updateUIView(_ uiView: PKCanvasView, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onChange: onChange)
    }

    final class Coordinator: NSObject, PKCanvasViewDelegate {
        let onChange: () -> Void
        init(onChange: @escaping () -> Void) {
            self.onChange = onChange
        }
        func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
            onChange()
        }
    }
}

private struct InvoicingShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/// Not private: `TimesheetPDFLayoutTests` reads a finished page.
enum InvoicePDFBuilder {
    struct Context {
        let organizationName: String
        let userName: String
        let vatNumber: String?
        let utrNumber: String?
        let generatedAt: Date
        let periodTitle: String
        let periodDateRange: String
        let lineItems: [InvoiceLineItem]
        let totalAmount: Double
        let rateChangeNotes: [String]
        /// Owner 26 Nov (CIS): the generated PDF is a "Timesheet", never an "Invoice".
        var documentTitle: String = "Timesheet"
        /// Optional override for the on-disk PDF filename.
        var preferredFileName: String? = nil
        var periodMetaLabel: String = "TIMESHEET PERIOD"
        var totalLabel: String = "Total timesheet amount"
        var emptyStateMessage: String = "No work entries were found for this timesheet period."
        /// RULEBOOK 1.55.0 §8: "TS-20261101-6A9632" (+ "-REV1" on a revision; `timesheetInvoiceNumberForRevision`).
        var invoiceNumber: String = ""
        /// RULEBOOK 1.55.0 §8: "REV 1 · +£44.12 from the previous version" (`TimesheetRevisionCopy.note`), or "".
        var revisionNote: String = ""
    }

    static func makePDF(context: Context) -> URL? {
        guard let document = makeDocument(for: context) else { return nil }
        let defaultName = "\(context.documentTitle)-\(context.userName.replacingOccurrences(of: " ", with: "_"))-\(Int(Date().timeIntervalSince1970)).pdf"
        let fileName = sanitizeFileName(context.preferredFileName ?? defaultName)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
        let renderer = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 595, height: 842))
        do {
            try renderer.writePDF(to: url) { pdf in
                pdf.beginPage()
                var y = drawTitleBlock(document)
                y = drawRows(document, pdf: pdf, startY: y)
                y = drawTotal(document, pdf: pdf, startY: y)
                drawNotes(document, pdf: pdf, startY: y)
            }
            return url
        } catch {
            return nil
        }
    }

    private static func sanitizeFileName(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let invalid = CharacterSet(charactersIn: "/:\\?%*|\"<>")
        let cleaned = trimmed.components(separatedBy: invalid).joined(separator: "-")
        return cleaned.isEmpty ? "Timesheet.pdf" : cleaned
    }

    /// Owner 26 Dec, point 149 (RULEBOOK 1.142.0 §8 `timesheetDocument`): the blocks of the page, their order and words, as
    /// the website prints them. The rows, amounts, total and period are the context's own. Nil when the script did not answer.
    static func makeDocument(for context: Context) -> TimesheetDocument? {
        let lines: [[String: Any]] = context.lineItems.map { item in
            [
                "date": CanonicalBusinessEngine.timesheetDocumentDayText(item.date) ?? item.date.organizationText(date: .abbreviated, time: .omitted),
                "jobNumber": item.jobNumber,
                "projectName": item.projectName,
                "details": details(of: item),
                "description": "",
                "amount": item.amount,
            ]
        }
        var input: [String: Any] = [
            "organizationName": context.organizationName,
            "personName": context.userName,
            // The period is already in words (`periodDateRange`), put in below.
            "startDayKey": "",
            "endDayKey": "",
            "timeZone": OrganizationRulebookContext.timeZoneIdentifier,
            "generatedAtMs": (context.generatedAt.timeIntervalSince1970 * 1000).rounded(),
            "lines": lines,
            "amount": context.totalAmount,
            "currency": OrganizationRulebookContext.currencyCode,
            "notes": context.rateChangeNotes,
            "title": context.documentTitle,
            "periodLabel": context.periodMetaLabel,
            "totalLabel": context.totalLabel,
            "emptyMessage": context.emptyStateMessage,
        ]
        if let vat = context.vatNumber { input["vatNumber"] = vat }
        if let utr = context.utrNumber { input["utrNumber"] = utr }
        if !context.invoiceNumber.isEmpty { input["invoiceNumber"] = context.invoiceNumber }
        if !context.revisionNote.isEmpty { input["revisionNote"] = context.revisionNote }
        return CanonicalBusinessEngine.timesheetDocument(input)?.withPeriod(context.periodDateRange, label: context.periodMetaLabel)
    }

    /// A row's details: `documentDetails` (the website's words), else the iPhone's.
    private static func details(of item: InvoiceLineItem) -> String {
        if let words = item.documentDetails { return words }
        if let description = item.moneyDescription {
            // Web 1.57.0 (owner, 17 Nov): a price work or expense row reads its title (and description), never
            // "0h · rate not set".
            return InvoiceLineItem.moneyRowDetails(title: item.details, description: description)
        }
        // RULEBOOK 1.43.0 §8: the clock part of the details (`timesheetLineClockText`), then the hours
        // (`payLineHoursText`: an overtime line with a break reads "6.5h × 2 − 0.5h break = 12.5h") — never both.
        // RULEBOOK 1.61.0 §8: a day-rate overtime line reads in hours (`dayRateOvertimeCalcText`).
        // RULEBOOK 1.70.0 §8 (web #414b): a live Full day / AM / PM line names its window on that day.
        let clockPart = item.liveSlotTimes ?? TimesheetPayrollCollector.lineClockLabel(item.details) ?? ""
        let hoursPart = CanonicalBusinessEngine.payLineHoursText(details: item.details, paidHours: item.paidHours, isOvertimeLine: item.isOvertimeLine)
        let ratePart = item.dayRateOvertimeText.map { [$0] } ?? [hoursPart, item.timesheetRateAnnotation]
        return ([clockPart] + ratePart).filter { !$0.isEmpty }.joined(separator: " · ")
    }

    // MARK: Drawing (web `buildTimesheetInvoicePdf`: the same places, sizes, colours and page breaks)

    private static let margin: CGFloat = 28
    private static let tableWidth: CGFloat = 595 - 28 * 2
    /// The website starts a new page rather than draw below this.
    private static let bottom: CGFloat = 842 - 40
    private static let navy = UIColor(red: 0.055, green: 0.122, blue: 0.2, alpha: 1)
    private static let slate = UIColor(red: 0.36, green: 0.42, blue: 0.5, alpha: 1)
    private static let noteGrey = UIColor(white: 0.3, alpha: 1)

    private static func newPageIfNeeded(_ need: CGFloat, _ y: CGFloat, _ pdf: UIGraphicsPDFRendererContext) -> CGFloat {
        guard y + need > bottom else { return y }
        pdf.beginPage()
        return margin
    }

    private static func fill(_ color: UIColor, _ rect: CGRect) {
        color.setFill()
        UIRectFill(rect)
    }

    private static func drawTitleBlock(_ document: TimesheetDocument) -> CGFloat {
        PDFFittedText.draw(document.title, x: margin, baseline: 59, font: PDFFittedText.helvetica(31, bold: true), color: navy)
        PDFFittedText.draw(
            document.brand, x: margin, baseline: 73, font: PDFFittedText.helvetica(10, bold: true),
            color: UIColor(red: 0.169, green: 0.733, blue: 0.937, alpha: 1)
        )
        fill(navy, CGRect(x: margin, y: 83.4, width: tableWidth, height: 1.6))
        var y: CGFloat = 101
        let columnWidth = (tableWidth - 14) / 2
        for pair in document.metaRows {
            for (index, side) in pair.enumerated() {
                guard let side else { continue }
                let x = margin + CGFloat(index) * (columnWidth + 14)
                PDFFittedText.draw(
                    side.label.uppercased(), x: x, baseline: y, font: PDFFittedText.helvetica(9, bold: true),
                    color: UIColor(red: 0.54, green: 0.54, blue: 0.56, alpha: 1)
                )
                // Two lines, then smaller (web P597): the end of a long value is never lost.
                var font = PDFFittedText.helvetica(12.5, bold: true)
                var lines = PDFFittedText.lines(side.value, font: font, width: columnWidth)
                while lines.count > 2, font.pointSize > 1 {
                    font = font.withSize(font.pointSize - 0.5)
                    lines = PDFFittedText.lines(side.value, font: font, width: columnWidth)
                }
                for (line, text) in lines.enumerated() {
                    PDFFittedText.draw(text, x: x, baseline: y + 14 + CGFloat(line) * 13, font: font, color: navy)
                }
            }
            y += 40
        }
        return y + 8
    }

    private static func drawRows(_ document: TimesheetDocument, pdf: UIGraphicsPDFRendererContext, startY: CGFloat) -> CGFloat {
        var y = startY
        fill(navy, CGRect(x: margin, y: y, width: tableWidth, height: 24))
        for (title, x) in zip(document.columns, [margin + 10, margin + 156, margin + tableWidth - 54]) {
            PDFFittedText.draw(title, x: x, baseline: y + 16, font: PDFFittedText.helvetica(9.5, bold: true), color: .white)
        }
        y += 24
        guard !document.rows.isEmpty else {
            y += 12
            PDFFittedText.draw(document.emptyMessage, x: margin, baseline: y + 12, font: PDFFittedText.helvetica(11), color: noteGrey)
            return y + 24
        }

        let nameFont = PDFFittedText.helvetica(11.5, bold: true)
        let smallFont = PDFFittedText.helvetica(9.5)
        let dateFont = PDFFittedText.helvetica(10.5, bold: true)
        let nameX = margin + 84
        for row in document.rows {
            // The name and the details wrap onto as many lines as they need, never cut off, and the row grows to fit
            // (owner, 17 Nov). A long job number wraps under the date (P597).
            let names = PDFFittedText.lines(row.name, font: nameFont, width: 370)
            let details = PDFFittedText.lines(row.details, font: smallFont, width: 370)
            let jobLines = PDFFittedText.lines(row.jobNumber, font: smallFont, width: 70)
            let jobBottom = 32 + 10.5 * CGFloat(jobLines.count - 1)
            let detailsOffset = 34 + 14 * CGFloat(names.count - 1)
            let rowHeight = max(50, detailsOffset + 12 * CGFloat(details.count - 1) + 16, jobBottom + 8)
            y = newPageIfNeeded(min(rowHeight, bottom - 60), y, pdf)
            let rowTop = y
            func drawDateAndJob() {
                PDFFittedText.draw(row.date, x: margin + 10, baseline: y + 18, font: dateFont, color: navy)
                for (index, line) in jobLines.enumerated() {
                    PDFFittedText.draw(line, x: margin + 10, baseline: y + 32 + 10.5 * CGFloat(index), font: smallFont, color: slate)
                }
            }
            fill(UIColor(white: 0.93, alpha: 1), CGRect(x: margin, y: y, width: tableWidth, height: 0.8))
            drawDateAndJob()

            // Web 1.159.0 (P597): always the whole amount on one line, clear of the name and the details.
            let widest = max(
                names.map { PDFFittedText.width($0, font: nameFont) }.max() ?? 0,
                details.map { PDFFittedText.width($0, font: smallFont) }.max() ?? 0
            )
            let amount = PDFFittedText.amount(row.amountText, x: margin + tableWidth - 64, width: 56, leftLimit: nameX + widest + 10, font: nameFont)
            PDFFittedText.draw(row.amountText, x: amount.x, baseline: y + 26, font: amount.font, color: navy)

            var cursor = y + 18
            var continued = false
            func place(_ text: String, font: UIFont, color: UIColor, step: CGFloat) {
                if cursor + 4 > bottom {
                    // A row taller than the page carries on: its date and job number again, marked "(cont.)".
                    pdf.beginPage()
                    y = margin
                    continued = true
                    cursor = y + 18
                    drawDateAndJob()
                    PDFFittedText.draw("(cont.)", x: margin + 10, baseline: y + jobBottom + 13, font: smallFont, color: slate)
                }
                PDFFittedText.draw(text, x: nameX, baseline: cursor, font: font, color: color)
                cursor += step
            }
            for (index, name) in names.enumerated() { place(name, font: nameFont, color: navy, step: index == names.count - 1 ? 16 : 14) }
            for detail in details { place(detail, font: smallFont, color: slate, step: 12) }
            y = continued ? max(cursor + 4, y + jobBottom + 18) : rowTop + rowHeight
        }
        return y
    }

    private static func drawTotal(_ document: TimesheetDocument, pdf: UIGraphicsPDFRendererContext, startY: CGFloat) -> CGFloat {
        let y = newPageIfNeeded(46, startY + 12, pdf)
        fill(UIColor(red: 0.071, green: 0.149, blue: 0.243, alpha: 1), CGRect(x: margin, y: y, width: tableWidth, height: 46))
        let labelFont = PDFFittedText.helvetica(12, bold: true)
        PDFFittedText.draw(document.totalLabel, x: margin + 16, baseline: y + 28, font: labelFont, color: .white)
        // Web 1.159.0 (P597): a total too wide for its place ends inside the box, never past it.
        let total = PDFFittedText.amount(
            document.totalText, x: margin + tableWidth - 90, width: 74,
            leftLimit: margin + 16 + PDFFittedText.width(document.totalLabel, font: labelFont) + 16,
            font: PDFFittedText.helvetica(14, bold: true)
        )
        PDFFittedText.draw(document.totalText, x: total.x, baseline: y + 28, font: total.font, color: .white)
        return y + 58
    }

    private static func drawNotes(_ document: TimesheetDocument, pdf: UIGraphicsPDFRendererContext, startY: CGFloat) {
        guard !document.notes.isEmpty else { return }
        // The heading and the first line of the first note stay together.
        var y = newPageIfNeeded(40, startY, pdf)
        PDFFittedText.draw(document.notesTitle, x: margin, baseline: y + 14, font: PDFFittedText.helvetica(12, bold: true), color: .black)
        y += 20
        let font = PDFFittedText.helvetica(10)
        for note in document.notes {
            // Web 1.159.0 (P597): a long note takes the lines it needs, and the next one starts under it.
            let lines = PDFFittedText.lines("• \(note)", font: font, width: tableWidth)
            for (index, line) in lines.enumerated() {
                let step: CGFloat = index == lines.count - 1 ? 20 : 12
                y = newPageIfNeeded(step, y, pdf)
                PDFFittedText.draw(line, x: margin, baseline: y + 12, font: font, color: noteGrey)
                y += step
            }
        }
    }
}

private enum TimesheetExportHelper {
    /// RULEBOOK 1.43.0 (review r318): what the delivery of the stamped sheets did — the per-person PDFs that were built
    /// (and so sent), the people whose PDF could not be built (with the reason), backups skipped, and an email problem.
    struct Delivery {
        var sentCount = 0
        var notSent: [String] = []
        var backupSkipped: [String] = []
        /// Why no email could be sent at all (no address, no organisation open).
        var emailProblem: String?
        /// The run's email, sent or not (none when no PDF could be built).
        var emailRuns: [TimesheetExportEmailRun] = []
    }

    struct PDFAttachment {
        let fileName: String
        let data: Data
    }

    /// Why a sheet's PDF could not be built (its text is shown, as web shows the error message).
    struct PDFBuildError: LocalizedError {
        let message: String
        /// True when `message` is a whole sentence for the person (shown as it is, not wrapped in "Couldn't build…").
        var isPlain: Bool = false
        var errorDescription: String? { message }
    }

    /// Review #231: the PDF was drawn but its file could not be read back.
    static let pdfReadBackFailedMessage = "Couldn't open the PDF file — try again."

    /// The message for a PDF that could not be built for `name`: a plain sentence as it is, else the reason in brackets.
    static func pdfFailureMessage(name: String, error: Error) -> String {
        if let build = error as? PDFBuildError, build.isPlain { return build.message }
        return "Couldn't build the PDF for \(name) (\(error.localizedDescription))."
    }

    /// One sheet's PDF from the copy that was saved (its stored snapshot) — the same builder for Export and for the
    /// Exported tab's Download. Throws with the reason when it could not be built.
    static func makeSheetPDF(
        operative: AppUser,
        week: WeekRange,
        draft: TimesheetDraft,
        bookingStore: BookingStore,
        managerScheduleStore: ManagerScheduleStore,
        operativeStore: OperativeStore,
        projectStore: ProjectStore,
        dayRateHistory: OperativeDayRateHistoryCollection,
        payrollPolicy: OrgPayrollTimePolicy,
        organization: Organization?,
        organizationName: String,
        scheduleOptions: MyScheduleOptions = MyScheduleOptions(),
        organizationUsers: [AppUser] = [],
        taxIds: CanonicalBusinessEngine.CanonicalSensitiveProfile? = nil,
        rebuiltNote: String? = nil
    ) throws -> PDFAttachment {
        let userName = operative.fullName.isEmpty ? operative.email : operative.fullName
        let paymentRunStamp = paymentRunDateStamp(for: week)
        let rows = buildLineItems(
            for: operative,
            week: week,
            draft: draft,
            bookingStore: bookingStore,
            managerScheduleStore: managerScheduleStore,
            operativeStore: operativeStore,
            projectStore: projectStore,
            dayRateHistory: dayRateHistory,
            payrollPolicy: payrollPolicy,
            organization: organization,
            scheduleOptions: scheduleOptions,
            relatedUsers: organizationUsers
        )
        // RULEBOOK 1.53.0: the total in pennies (`roundPennies`).
        let grandTotal = CanonicalBusinessEngine.roundPennies(rows.reduce(0) { $0 + $1.amount })
        guard let fileName = CanonicalBusinessEngine.timesheetExportFileName(personName: userName, paymentRunStamp: paymentRunStamp) else {
            throw PDFBuildError(message: TimesheetPayrollSummary.calculationFailedMessage, isPlain: true)
        }
        var notes = signatureNotes(for: draft)
        // Point 149: the note on a rebuilt PDF comes last, as on the website.
        if let rebuiltNote { notes.append(rebuiltNote) }
        // RULEBOOK 1.55.0 §8: the invoice number ("-REV1" on a revision) and the difference from the previous version.
        let copy = TimesheetDraftStore.revisionCopy(
            for: draft,
            subjectId: operative.id,
            weekStart: week.start,
            total: grandTotal,
            currency: OrganizationRulebookContext.currencyCode
        )
        var context = InvoicePDFBuilder.Context(
            organizationName: organizationName,
            userName: userName,
            vatNumber: taxIds.flatMap { $0.vatNumber.isEmpty ? nil : $0.vatNumber },
            utrNumber: taxIds.flatMap { $0.utrNumber.isEmpty ? nil : $0.utrNumber },
            generatedAt: Date(),
            periodTitle: "Signed timesheet",
            periodDateRange: paymentRunText(for: week),
            lineItems: rows,
            totalAmount: grandTotal,
            rateChangeNotes: notes,
            documentTitle: "Timesheet",
            preferredFileName: fileName,
            periodMetaLabel: "PAYMENT RUN",
            totalLabel: "Total timesheet amount",
            emptyStateMessage: "No work entries were found for this timesheet period."
        )
        context.invoiceNumber = copy.invoiceNumber
        context.revisionNote = copy.note
        guard let pdfURL = InvoicePDFBuilder.makePDF(context: context) else {
            throw PDFBuildError(message: "the PDF could not be drawn")
        }
        guard let data = try? Data(contentsOf: pdfURL) else {
            // Review #231: a file that cannot be read back gets a short plain message, never the raw system error.
            throw PDFBuildError(message: pdfReadBackFailedMessage, isPlain: true)
        }
        return PDFAttachment(fileName: fileName, data: data)
    }

    /// RULEBOOK 1.43.0 (review r318, web `runTimesheetExport` deliver): every STAMPED sheet gets its PDF (from the copy
    /// that was saved) and storage backup, each person on their own — one failure never skips the rest — then one email
    /// with every PDF that was built.
    static func deliver(
        stamped: [(operative: AppUser, draft: TimesheetDraft)],
        week: WeekRange,
        /// RULEBOOK 1.134.0 (rows 10, 15): the email's title line, `paymentRunPeriodText` of the run. Nil: worked out here.
        periodText: String? = nil,
        bookingStore: BookingStore,
        managerScheduleStore: ManagerScheduleStore,
        operativeStore: OperativeStore,
        projectStore: ProjectStore,
        dayRateHistory: OperativeDayRateHistoryCollection,
        payrollPolicy: OrgPayrollTimePolicy,
        organization: Organization?,
        organizationName: String,
        scheduleOptions: MyScheduleOptions = MyScheduleOptions(),
        organizationUsers: [AppUser] = [],
        recipientEmail: String,
        recipientName: String,
        firebaseBackend: FirebaseBackend? = nil,
        taxIdsByUserId: [String: CanonicalBusinessEngine.CanonicalSensitiveProfile] = [:]
    ) async -> Delivery {
        var delivery = Delivery()
        var attachments: [PDFAttachment] = []
        var downloadLinks: [(fileName: String, url: String)] = []
        /// Beside `attachments`: each PDF's backup link, nil when its backup did not upload.
        var backupURLs: [String?] = []
        let paymentRunStamp = paymentRunDateStamp(for: week)

        for row in stamped {
            let userName = row.operative.fullName.isEmpty ? row.operative.email : row.operative.fullName
            let attachment: PDFAttachment
            do {
                attachment = try makeSheetPDF(
                operative: row.operative,
                week: week,
                draft: row.draft,
                bookingStore: bookingStore,
                managerScheduleStore: managerScheduleStore,
                operativeStore: operativeStore,
                projectStore: projectStore,
                dayRateHistory: dayRateHistory,
                payrollPolicy: payrollPolicy,
                organization: organization,
                organizationName: organizationName,
                scheduleOptions: scheduleOptions,
                organizationUsers: organizationUsers,
                taxIds: taxIdsByUserId[row.operative.id]
                )
            } catch {
                let reason = (error as? PDFBuildError).map(\.message) ?? error.localizedDescription
                delivery.notSent.append("\(userName) (\(reason))")
                continue
            }
            attachments.append(attachment)
            backupURLs.append(nil)
            if let firebaseBackend, let orgId = organization?.firestoreDocumentId {
                do {
                    let url = try await firebaseBackend.uploadTimesheetExportPDF(
                        attachment.data,
                        fileName: attachment.fileName,
                        organizationId: orgId
                    )
                    downloadLinks.append((attachment.fileName, url))
                    backupURLs[backupURLs.count - 1] = url
                } catch {
                    delivery.backupSkipped.append(userName)
                }
            }
        }
        delivery.sentCount = attachments.count

        guard !recipientEmail.isEmpty else {
            delivery.emailProblem = "no email address on your account"
            return delivery
        }
        guard !attachments.isEmpty else { return delivery }

        // The authenticated `sendEmail` function, template `timesheet_export` (web docs/EMAIL_FUNCTION.md): it renders
        // `managerExportEmailHTML` itself and sends only to an active member of the organisation (the exporter).
        guard let orgId = organization?.firestoreDocumentId.trimmingCharacters(in: .whitespacesAndNewlines),
              !orgId.isEmpty else {
            delivery.emailProblem = "no organisation is open"
            return delivery
        }
        let files = attachments.map { (fileName: $0.fileName, data: $0.data) }
        // RULEBOOK 1.134.0 (row 15): the run's dates in the organisation zone ("1 – 15 December 2026"), never the phone's.
        let emailTitle = periodText
            ?? CanonicalBusinessEngine.paymentRunPeriodText(start: week.start, end: week.end)
            ?? week.title
        // RULEBOOK 1.142.0 §8 `timesheetExportEmailData`: the count, the links, and whether the PDFs are attached, only
        // linked (over the function's 10 MB / 80-file limit) or too large to send. The run's stamp stays the phone's own,
        // as in the file names (owner question, P235: dates on the PDF and in the file name). When the script does not
        // answer the email still goes, worked out as before (owner 21 Dec, "keep all 7", choice 7).
        let email = CanonicalBusinessEngine.timesheetExportEmailData(
            periodText: emailTitle,
            paymentRunStamp: paymentRunStamp,
            files: attachments.indices.map { index in
                (fileName: attachments[index].fileName, downloadUrl: backupURLs[index], byteLength: attachments[index].data.count)
            }
        ) ?? TimesheetExportEmailContent(
            weekTitle: emailTitle,
            paymentRunStamp: paymentRunStamp,
            timesheetCount: attachments.count,
            downloadLinks: downloadLinks,
            delivery: AppEmailPayload.attachmentsFit(files) ? .attach : downloadLinks.count < attachments.count ? .tooLarge : .linksOnly
        )
        func emailRun(sent: Bool, reason: String? = nil) -> TimesheetExportEmailRun {
            TimesheetExportEmailRun(run: email.weekTitle, sent: sent, count: email.timesheetCount, reason: reason)
        }
        if email.delivery == .tooLarge {
            delivery.emailRuns = [emailRun(sent: false, reason: CanonicalBusinessEngine.timesheetExportTooLargeReason)]
            return delivery
        }
        let data = AppEmailPayload.timesheetExportData(
            weekTitle: email.weekTitle,
            paymentRunStamp: email.paymentRunStamp,
            timesheetCount: email.timesheetCount,
            downloadLinks: email.downloadLinks
        )
        // One id for this export, reused on the retry, so a send that went but timed out is never emailed twice.
        let requestId = UUID().uuidString
        // Point 13 (26 Dec, rulebook 1.190.0 `timesheetExportEmailRetry`): once more when the email service is busy too, after
        // the wait it asks for. A refusal (bad data, not allowed, too large) will not change on a retry.
        let transport = TimesheetExportEmailTransport()
        let lastError = await TimesheetExportEmailSend.run(transport: transport, send: {
            _ = try await AppEmailClient.send(
                template: .timesheetExport,
                organizationId: orgId,
                to: [recipientEmail],
                data: data,
                attachments: email.delivery == .attach ? files : [],
                requestId: requestId,
                transport: transport
            )
        })
        delivery.emailRuns = [emailRun(sent: lastError == nil, reason: lastError.map { AppEmailClient.message(for: $0) })]
        return delivery
    }

    /// Point 107 (26 Dec): the pay run on an exported timesheet, "16 – 30 September 2026" as on the website
    /// (`paymentRunPeriodText`). The file name and the email keep `paymentRunDateStamp`.
    static func paymentRunText(for week: WeekRange) -> String {
        CanonicalBusinessEngine.paymentRunPeriodText(start: week.start, end: week.end)
            ?? paymentRunDateStamp(for: week).replacingOccurrences(of: " ", with: " – ")
    }

    static func paymentRunDateStamp(for week: WeekRange) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = OrganizationRulebookContext.timeZone
        formatter.dateFormat = "dd.MM.yy"
        return "\(formatter.string(from: week.start)) \(formatter.string(from: week.end))"
    }

    private static func signatureNotes(for draft: TimesheetDraft) -> [String] {
        // Point 149: `timesheetSignatureNotes`, the time in the company's time zone as on the website.
        CanonicalBusinessEngine.timesheetSignatureNotes(
            operative: (name: draft.operativeSignedByName, at: draft.operativeSignedAt),
            manager: (name: draft.managerSignedByName, at: draft.managerSignedAt)
        ) ?? []
    }

    private static func buildLineItems(
        for user: AppUser,
        week: WeekRange,
        draft: TimesheetDraft,
        bookingStore: BookingStore,
        managerScheduleStore: ManagerScheduleStore,
        operativeStore: OperativeStore,
        projectStore: ProjectStore,
        dayRateHistory: OperativeDayRateHistoryCollection,
        payrollPolicy: OrgPayrollTimePolicy,
        organization: Organization?,
        scheduleOptions: MyScheduleOptions = MyScheduleOptions(),
        relatedUsers: [AppUser] = []
    ) -> [InvoiceLineItem] {
        let summary = TimesheetPayrollCollector.collect(
            for: user,
            week: week,
            bookings: bookingStore.bookings,
            managerBookings: managerScheduleStore.managerSiteBookings,
            operatives: operativeStore.allOperatives,
            projects: projectStore.projects,
            smallWorks: projectStore.smallWorks,
            history: dayRateHistory,
            policy: payrollPolicy,
            organization: organization,
            scheduleOptions: scheduleOptions,
            relatedUsers: relatedUsers
        )
        // RULEBOOK 1.189.0 §8: what was signed stands on somebody whose own company is another one.
        .asSigned(draft: draft, waitingFor: nil, bookings: bookingStore.bookings, managerBookings: managerScheduleStore.managerSiteBookings)
        // RULEBOOK 1.10.0 §8: an export reads decisions (`extrasMode` `decided`).
        // RULEBOOK 1.74.0 §8: the rows come in the rulebook's display order (`timesheetLineDisplayOrder`).
        let rows = TimesheetInvoiceRows.rows(for: user, summary: summary, draft: draft, extrasMode: .decided, period: week.start...week.end)
        return TimesheetInvoiceRows.withDocumentDetails(
            rows, for: user, summary: summary, draft: draft, extrasMode: .decided, period: week.start...week.end
        )
    }

}

