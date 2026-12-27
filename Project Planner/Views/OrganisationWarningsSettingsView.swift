//
//  OrganisationWarningsSettingsView.swift
//  Project Planner
//
//  Company-wide warning detection defaults (org settings).
//

import SwiftUI

struct OrganisationWarningsSettingsView: View {
    var exitsToHomeOnBack: Bool = false
    var onExitToHome: (() -> Void)?
    var onSaved: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    @EnvironmentObject var operativeStore: OperativeStore
    @EnvironmentObject var bookingStore: BookingStore
    @EnvironmentObject var projectStore: ProjectStore
    @EnvironmentObject var userStore: UserStore
    @EnvironmentObject var managerScheduleStore: ManagerScheduleStore
    @EnvironmentObject var holidayStore: HolidayStore
    @EnvironmentObject var appSettings: AppSettingsStore
    @EnvironmentObject private var smartCache: SmartCacheService

    @State private var draft = OrgWarningDetectionSettings.default
    @State private var baseline = OrgWarningDetectionSettings.default
    @State private var isSaving = false
    /// "Set up payment runs" opens Payment runs & timesheets from this stable page, not from the link inside the
    /// not-configured box (that box goes once runs are saved, and a removed link pops its screen).
    @State private var showingPaymentRunsSetUp = false
    @State private var errorMessage: String?
    @State private var saveSucceeded = false
    @State private var excludedExpanded = false
    @State private var showingLeaveConfirm = false

    private var isDirty: Bool { draft != baseline }

    private var invoicingSettings: OrganizationInvoicingSettings {
        firebaseBackend.currentOrganization?.settings.invoicing ?? .default
    }

    /// `activePaymentRunSummary` over the organisation's `invoicing` map. Nil when the script did not answer.
    private var paymentRunSummary: WarningsPaymentRunSummary? {
        let invoicing = firebaseBackend.currentOrganization.map { FirebaseBackend.invoicingFirestoreMap($0.settings.invoicing) }
        return CanonicalBusinessEngine.warningsPaymentRunSummary(invoicing: invoicing)
    }

    /// The payment runs shown are the organisation's own, read from `organizations/{orgId}` (not the defaults
    /// in memory before that read). Until then the panel says it is loading, never "No payment runs".
    private var paymentRunsLoaded: Bool {
        organizationIdsMatch(
            firebaseBackend.warningSettingsLoadedOrganizationId,
            firebaseBackend.currentOrganization?.firestoreDocumentId
        )
    }

    /// The draft's scan window from the script (`coverageWindow`, with its fallback reason).
    private var draftScanWindow: WarningScanWindow? {
        CanonicalBusinessEngine.warningScanWindow(detection: draft, invoicing: invoicingSettings)
    }

    /// The draft scan window in words. Dates are the script's; only the wording is here.
    private var scanSummary: String {
        guard let window = draftScanWindow else {
            return "The scan window could not be worked out right now. Save still updates the setting."
        }
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        formatter.timeZone = OrganizationRulebookContext.timeZone
        let startLabel = formatter.string(from: window.start)
        let endLabel = formatter.string(from: window.end)
        switch draft.clashLookaheadMode {
        case .numberOfDays:
            return "Scans \(startLabel) through \(endLabel), today included. Includes clashes, unbooked labour, and materials cut-off in that window."
        case .endOfInvoicingPeriod:
            return "Scans the active payment run: \(startLabel) through \(endLabel). Every past, present, and future day in it is included."
        case .endOfWorkingWeek:
            return "Monday–Friday of this week, including days already past (\(startLabel) through \(endLabel)). Saturday and Sunday are added for unbooked labour when Include weekends is on."
        }
    }

    /// RULEBOOK §5: a "Set number of days" fallback is always said, never silent.
    @ViewBuilder
    private var lookaheadFallbackNotice: some View {
        if let notice = OrgWarningDetectionSettings.lookaheadFallbackNotice(draftScanWindow?.fallbackReason) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                Text(notice)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(12)
            .background(Color.orange.opacity(0.10))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.orange.opacity(0.3), lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .accessibilityIdentifier("organisationWarningsSettings.lookaheadFallback")
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                headerBar

                VStack(alignment: .leading, spacing: 20) {
                    detectionPeriodCard
                    excludedUsersCard
                    warningTypesCard
                    severityGuideCard

                    if let errorMessage {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .padding(.horizontal, 4)
                    }

                    if saveSucceeded, onSaved == nil {
                        Text("Settings saved. Warnings have been updated.")
                            .font(.caption)
                            .foregroundStyle(ProjectWorksRevampColors.activeGreen)
                            .padding(.horizontal, 4)
                    }
                }
                .padding(.top, 18)
                .padding(.bottom, 12)
                .ppContentSheet()
            }
        }
        .background(PPColor.page.ignoresSafeArea())
        .navigationTitle("Warnings")
        .navigationBarTitleDisplayMode(.inline)
        .ppNavyNavigationBar()
        .navigationDestination(isPresented: $showingPaymentRunsSetUp) {
            OrganisationInvoicingSettingsView()
                .environmentObject(firebaseBackend)
        }
        .navigationBarBackButtonHidden(true)
        .background(SettingsSwipeBackGuard(disabled: isDirty))
        .safeAreaInset(edge: .bottom) {
            SettingsStickySaveBar(isDirty: isDirty, isSaving: isSaving, isOnline: smartCache.isOnline) {
                Task { await save() }
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    requestLeave()
                } label: {
                    if exitsToHomeOnBack {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left")
                            Text("Warnings")
                        }
                    } else {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                }
                .tint(.white)
                .accessibilityIdentifier("organisationWarningsSettings.back")
            }
        }
        .alert("Unsaved changes", isPresented: $showingLeaveConfirm) {
            Button("Cancel", role: .cancel) {}
                .accessibilityIdentifier("organisationWarningsSettings.cancel")
            Button("Continue") {
                draft = baseline
                leave()
            }
            .accessibilityIdentifier("organisationWarningsSettings.continue")
        } message: {
            Text("You have changes that have not been saved. Leave this page and discard them?")
        }
        .onAppear { syncDraftFromOrganization(force: true) }
        .task {
            await firebaseBackend.refreshWarningDetectionFromServer()
            syncDraftFromOrganization(force: false)
        }
        .onChange(of: firebaseBackend.currentOrganization?.firestoreDocumentId) { _, _ in
            syncDraftFromOrganization(force: false)
        }
        .onChange(of: firebaseBackend.currentOrganization?.settings.warningDetection) { _, newValue in
            guard let newValue, OpenedSettings.takesNewer(draft: draft, opened: baseline, saving: false) else { return }
            draft = newValue
            baseline = newValue
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        PPNavyPageTitle(
            title: "Warnings",
            subtitle: "Control how and when your team is alerted to scheduling issues"
        )
        .padding(.horizontal, PPMetrics.screenGutter)
        .padding(.top, 16)
        .padding(.bottom, PPMetrics.headerBottomPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .ppNavyHeader()
    }

    // MARK: - Detection period

    private var detectionPeriodCard: some View {
        warningsCard {
            sectionHeader(icon: "clock.fill", title: "Detection period", subtitle: "How far ahead Project Planner scans for clashes, unbooked labour, and material cut-off dates. Warnings refresh automatically each day.")

            VStack(spacing: 10) {
                modeOption(.numberOfDays, label: "Set number of days", description: "Scan today through the next N calendar days (inclusive). Example: 7 days = today + the next 6 days.")
                modeOption(.endOfInvoicingPeriod, label: "Invoicing period", description: "Scan the active payment run from Organisation Hub — every past, present, and future day inside it.")
                modeOption(.endOfWorkingWeek, label: "Full week", description: "Monday–Friday of this week, including days already past. Saturday and Sunday are added for unbooked labour when Include weekends is on.")
            }

            lookaheadFallbackNotice

            if draft.clashLookaheadMode == .numberOfDays {
                daysStepperBox
            }

            if draft.clashLookaheadMode == .endOfInvoicingPeriod {
                invoicingPeriodPanel
            }

            if draft.clashLookaheadMode == .endOfWorkingWeek {
                infoBox(text: scanSummary)
            }

            Text("Save updates the organisation setting. The Warnings list refreshes automatically when you leave settings; you can also tap Refresh anytime.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .padding(.top, 4)
        }
    }

    private func modeOption(_ mode: WarningClashLookaheadMode, label: String, description: String) -> some View {
        Button {
            markEdited()
            draft.clashLookaheadMode = mode
            draft.clashLookaheadDaysFallback = nil
        } label: {
            HStack(alignment: .top, spacing: 12) {
                ZStack {
                    Circle()
                        .strokeBorder(draft.clashLookaheadMode == mode ? PPColor.brand : Color(.systemGray4), lineWidth: 2)
                        .frame(width: 18, height: 18)
                    if draft.clashLookaheadMode == mode {
                        Circle()
                            .fill(PPColor.brand)
                            .frame(width: 8, height: 8)
                    }
                }
                .padding(.top, 2)

                VStack(alignment: .leading, spacing: 2) {
                    Text(label)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(draft.clashLookaheadMode == mode ? PPColor.brand : .primary)
                    Text(description)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                }
                Spacer(minLength: 0)
            }
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(draft.clashLookaheadMode == mode ? PPColor.brand.opacity(0.08) : Color(.secondarySystemBackground))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(draft.clashLookaheadMode == mode ? PPColor.brand : Color.clear, lineWidth: 2)
            )
        }
        .accessibilityIdentifier("organisationWarningsSettings.\(AccessibilityID.token(label))")
        .buttonStyle(.plain)
    }

    private var daysStepperBox: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Days ahead")
                        .font(.subheadline.weight(.semibold))
                    Text("Minimum 1 day · Maximum 365 days")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                HStack(spacing: 4) {
                    stepButton(systemName: "minus") {
                        markEdited()
                        draft.clashLookaheadDays = max(1, draft.clashLookaheadDays - 1)
                        draft.clashLookaheadDaysFallback = nil
                    }
                    Text("\(draft.clashLookaheadDays)")
                        .font(.title3.bold())
                        .frame(width: 44)
                    stepButton(systemName: "plus") {
                        markEdited()
                        draft.clashLookaheadDays = min(365, draft.clashLookaheadDays + 1)
                        draft.clashLookaheadDaysFallback = nil
                    }
                }
            }
            infoBox(text: scanSummary)
        }
        .padding(14)
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .padding(.top, 8)
    }

    /// "Invoicing period" only (RULEBOOK §4.5, §5): the active payment run from `activePaymentRunSummary`,
    /// or a prompt to set payment runs up when the organisation has none.
    @ViewBuilder
    private var invoicingPeriodPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !paymentRunsLoaded {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Loading payment runs…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(.secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .accessibilityIdentifier("organisationWarningsSettings.paymentRunsLoading")
            } else {
                switch paymentRunSummary {
                case .configured(let label, _):
                    VStack(spacing: 0) {
                        HStack {
                            Text("YOUR INVOICING SCHEDULE")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(Color(.tertiarySystemBackground))

                        HStack(alignment: .top) {
                            Text("Active payment run")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 12)
                            Text(label)
                                .font(.subheadline.weight(.medium))
                                .multilineTextAlignment(.trailing)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color(.separator), lineWidth: 0.5))
                    .accessibilityIdentifier("organisationWarningsSettings.invoicingSchedule")

                    infoBox(text: scanSummary)
                case .notConfigured:
                    VStack(alignment: .leading, spacing: 8) {
                        Text("No payment runs are set up for this company, so there is no invoicing period to scan.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Button {
                            showingPaymentRunsSetUp = true
                        } label: {
                            Text("Set up payment runs")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(PPColor.brand)
                        }
                        .accessibilityIdentifier("organisationWarningsSettings.setUpPaymentRuns")
                    }
                    .padding(14)
                    .background(Color(.secondarySystemBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                case nil:
                    infoBox(text: scanSummary)
                }
            }
        }
        .padding(.top, 8)
    }

    // MARK: - Excluded users

    private var excludedUsersCard: some View {
        warningsCard {
            sectionHeader(icon: "person.2.fill", title: "Excluded users", subtitle: "Some staff (e.g. PAYE employees) don't need to appear in unbooked labour warnings. Users added here are silently skipped. Pending users who have not finished sign-up are never unbooked-labour warnings.")

            Button {
                withAnimation { excludedExpanded.toggle() }
            } label: {
                HStack {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color(.systemBackground))
                            .frame(width: 30, height: 30)
                        Image(systemName: "person.2")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Text("Manage excluded users")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    if !draft.excludedUserIdsFromUnbookedWarnings.isEmpty {
                        Text("\(draft.excludedUserIdsFromUnbookedWarnings.count)")
                            .font(.caption2.weight(.bold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(PPColor.brand.opacity(0.15))
                            .foregroundStyle(PPColor.brand)
                            .clipShape(Capsule())
                    }
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(excludedExpanded ? 90 : 0))
                }
                .padding(14)
                .background(Color(.secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .accessibilityIdentifier("organisationWarningsSettings.person2")
            .buttonStyle(.plain)

            NavigationLink {
                WarningExcludedUsersPickerView(
                    selectedUserIds: $draft.excludedUserIdsFromUnbookedWarnings
                )
                .environmentObject(userStore)
                .environmentObject(operativeStore)
                .environmentObject(firebaseBackend)
                .environmentObject(bookingStore)
                .environmentObject(projectStore)
                .environmentObject(managerScheduleStore)
                .environmentObject(holidayStore)
                .environmentObject(appSettings)
                .onDisappear { markEdited() }
            } label: {
                Text("Open full exclusion list")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(PPColor.brand)
            }
            .accessibilityIdentifier("organisationWarningsSettings.openFullExclusionList")
            .padding(.top, 4)

            if excludedExpanded {
                excludedUsersPreview
            }

            Text("Only exclude users who are permanently not bookable (e.g. office-based PAYE staff). For operatives working elsewhere temporarily, use the inactive flag in Manage Users instead.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .padding(.top, 4)
        }
    }

    @ViewBuilder
    private var excludedUsersPreview: some View {
        let users = draft.excludedUserIdsFromUnbookedWarnings.compactMap { id in
            userStore.organizationUsers.first(where: { $0.id == id })
        }
        if users.isEmpty {
            Text("No users excluded — all operatives will appear in warnings.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
        } else {
            VStack(spacing: 8) {
                ForEach(users, id: \.id) { user in
                    HStack {
                        Circle()
                            .fill(Color(.systemGray4))
                            .frame(width: 28, height: 28)
                            .overlay {
                                Text(String((user.fullName.isEmpty ? user.email : user.fullName).prefix(1)).uppercased())
                                    .font(.caption2.weight(.semibold))
                            }
                        Text(user.fullName.isEmpty ? user.email : user.fullName)
                            .font(.subheadline)
                        Spacer()
                        Button {
                            markEdited()
                            draft.excludedUserIdsFromUnbookedWarnings.removeAll { $0 == user.id }
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.red)
                                .padding(6)
                                .background(Color.red.opacity(0.12))
                                .clipShape(Circle())
                        }
                        .accessibilityLabel("Remove \(user.fullName.isEmpty ? user.email : user.fullName)")
                        .accessibilityIdentifier("organisationWarningsSettings.row.\(user.id).close")
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(Color(.secondarySystemBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
            .padding(.top, 6)
        }
    }

    // MARK: - Warning types

    private var warningTypesCard: some View {
        warningsCard {
            sectionHeader(icon: "shield.fill", title: "Warning types", subtitle: "Choose which categories of issue Project Planner actively monitors and flags.")

            toggleRow(
                title: "Booking clashes",
                subtitle: "Flags when a person is double-booked on the same date. Operative clashes are high; manager and admin overlaps are medium. Each can be approved for the weekly report.",
                isOn: $draft.detectClashes
            )

            Divider()

            toggleRow(
                title: "Include weekends in unbooked labour",
                subtitle: "When on, Saturday and Sunday are checked for unbooked labour inside the detection window (including Full week). Turn off to exclude weekends.",
                footnote: "Clash warnings still appear if someone has overlapping weekend bookings.",
                isOn: Binding(
                    get: { draft.includeWeekendsForUnbookedLabour },
                    set: { isOn in
                        draft.includeWeekendsForUnbookedLabour = isOn
                        // RULEBOOK 1.19.0 §4.6: turning include-weekends on starts with both days on.
                        if isOn {
                            setCoverage(.saturday) { $0.enabled = true }
                            setCoverage(.sunday) { $0.enabled = true }
                        }
                    }
                )
            )

            if draft.includeWeekendsForUnbookedLabour {
                weekendCoverageRow(.saturday, title: "Saturday")
                weekendCoverageRow(.sunday, title: "Sunday")
            }
        }
    }

    // MARK: - Weekend hours to cover (RULEBOOK 1.19.0 §4.6)

    /// Today's working hours, for the default "Hours to cover" window (`resolveWeekendCoverageDay`).
    private var coveragePolicy: OrgPayrollTimePolicy {
        PayrollTimePolicyCatalog.policy(for: Date(), organization: firebaseBackend.currentOrganization)
    }

    /// The draft's stored day (`parseWeekendCoverage` defaults when the map was never saved).
    private func coverageDay(_ day: RulebookWeekendDay) -> OrgWeekendCoverageDay {
        let coverage = draft.weekendCoverage
            ?? CanonicalBusinessEngine.parseWeekendCoverage(nil, includeWeekends: draft.includeWeekendsForUnbookedLabour)
        switch day {
        case .saturday: return coverage?.saturday ?? OrgWeekendCoverageDay(enabled: draft.includeWeekendsForUnbookedLabour)
        case .sunday: return coverage?.sunday ?? OrgWeekendCoverageDay(enabled: draft.includeWeekendsForUnbookedLabour)
        }
    }

    private func setCoverage(_ day: RulebookWeekendDay, _ change: (inout OrgWeekendCoverageDay) -> Void) {
        var coverage = draft.weekendCoverage ?? OrgWeekendCoverage(
            saturday: coverageDay(.saturday),
            sunday: coverageDay(.sunday)
        )
        switch day {
        case .saturday: change(&coverage.saturday)
        case .sunday: change(&coverage.sunday)
        }
        draft.weekendCoverage = coverage
        markEdited()
    }

    /// The window shown: the saved "Hours to cover", else that day's working-hours set window, else the standard day.
    private func resolvedCoverage(_ day: RulebookWeekendDay) -> RulebookWeekendCoverageDay? {
        var settings = draft
        settings.weekendCoverage = OrgWeekendCoverage(saturday: coverageDay(.saturday), sunday: coverageDay(.sunday))
        return settings.resolvedWeekendCoverage(day, policy: coveragePolicy)
    }

    private func weekendCoverageRow(_ day: RulebookWeekendDay, title: String) -> some View {
        let stored = coverageDay(day)
        let resolved = resolvedCoverage(day)
        return VStack(alignment: .leading, spacing: 10) {
            Divider()
            toggleRow(
                title: title,
                subtitle: "Check \(title) for unbooked labour against the hours below. Time inside that day's lunch break never needs covering.",
                isOn: Binding(
                    get: { stored.enabled },
                    set: { value in setCoverage(day) { $0.enabled = value } }
                )
            )
            if stored.enabled {
                HStack(spacing: 12) {
                    Text("Hours to cover")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    WarningCoverageTimeField(
                        text: stored.start ?? resolved?.start ?? "",
                        accessibilityId: "organisationWarningsSettings.\(day.rawValue).coverStart"
                    ) { value in
                        setCoverage(day) { row in
                            row.start = value
                            if row.end == nil { row.end = resolved?.end }
                        }
                    }
                    Text("–").foregroundStyle(.secondary)
                    WarningCoverageTimeField(
                        text: stored.end ?? resolved?.end ?? "",
                        accessibilityId: "organisationWarningsSettings.\(day.rawValue).coverEnd"
                    ) { value in
                        setCoverage(day) { row in
                            row.end = value
                            if row.start == nil { row.start = resolved?.start }
                        }
                    }
                }
                .padding(.leading, 2)
            }
        }
    }

    private var materialCutOffSeverityDescription: String {
        let clock = OrgMaterialCutOff.resolve(
            stored: firebaseBackend.currentOrganization?.settings.materialCutOff,
            organizationLoaded: firebaseBackend.currentOrganization != nil
        )
        if let label = clock.flatMap({ CanonicalBusinessEngine.formatMaterialCutOffClock($0) }) {
            return "Materials not ordered by the \(label) cut-off, qualification expiry (including already expired), and unverified accounts."
        }
        return "Materials not ordered by the daily cut-off, qualification expiry (including already expired), and unverified accounts."
    }

    private var severityGuideCard: some View {
        warningsCard {
            sectionHeader(icon: "exclamationmark.triangle.fill", title: "Warning severity guide", subtitle: "For reference — severity levels are assigned automatically based on warning type.")

            severityRow(title: "High", description: "Operative booking clashes and unbooked labour. Approve a clash to note it on the weekly report.", tint: .red)
            severityRow(title: "Medium", description: "Manager and admin booking overlaps. Approve if intentional so they appear on the weekly report.", tint: .orange)
            severityRow(title: "Low", description: materialCutOffSeverityDescription, tint: .blue)
        }
    }

    // MARK: - Shared components

    private func warningsCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            content()
        }
        .padding(18)
        .background(PPColor.card)
        .clipShape(RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
    }

    private func sectionHeader(icon: String, title: String, subtitle: String) -> some View {
        HStack(alignment: .top, spacing: 13) {
            PPIconTile(symbol: icon, family: sectionFamily(for: icon), size: 36)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.headline)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func sectionFamily(for icon: String) -> PPFamily {
        switch icon {
        case "clock.fill": return .plan
        case "person.2.fill": return .people
        case "exclamationmark.triangle.fill": return .alert
        default: return .system
        }
    }

    private func infoBox(text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "info.circle.fill")
                .font(.caption)
                .foregroundStyle(PPColor.brand)
            Text(text)
                .font(.caption)
                .foregroundStyle(PPColor.brand)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .background(PPColor.brand.opacity(0.08))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(PPColor.brand.opacity(0.2), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func stepButton(systemName: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.footnote.weight(.bold))
                .frame(width: 32, height: 32)
                .background(Color(.systemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color(.separator), lineWidth: 0.5))
        }
        .accessibilityLabel(systemName == "minus" ? "One day fewer" : "One day more")
        .accessibilityIdentifier("organisationWarningsSettings.step")
        .buttonStyle(.plain)
    }

    private func toggleRow(title: String, subtitle: String, footnote: String? = nil, isOn: Binding<Bool>) -> some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let footnote {
                    Text(footnote)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .italic()
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Toggle("", isOn: isOn)
                .accessibilityIdentifier("organisationWarningsSettings.\(AccessibilityID.token(title))")
                .labelsHidden()
                .tint(PPColor.brand)
                .onChange(of: isOn.wrappedValue) { _, _ in markEdited() }
        }
        .padding(.vertical, 4)
    }

    private func severityRow(title: String, description: String, tint: Color) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Circle()
                .fill(tint)
                .frame(width: 8, height: 8)
                .padding(.top, 5)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(tint.opacity(0.85))
                Text(description)
                    .font(.caption)
                    .foregroundStyle(tint.opacity(0.75))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.08))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(tint.opacity(0.2), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - Persistence

    private func requestLeave() {
        if isDirty {
            showingLeaveConfirm = true
        } else {
            leave()
        }
    }

    private func leave() {
        if exitsToHomeOnBack {
            onExitToHome?()
        } else {
            dismiss()
        }
    }

    private func syncDraftFromOrganization(force: Bool) {
        guard force || !isDirty else { return }
        guard let saved = firebaseBackend.currentOrganization?.settings.warningDetection else { return }
        draft = saved
        baseline = saved
    }

    private func markEdited() {
        saveSucceeded = false
    }

    private func save() async {
        guard !isSaving else { return }
        isSaving = true
        errorMessage = nil
        saveSucceeded = false
        defer { isSaving = false }
        do {
            try await firebaseBackend.updateOrganizationWarningDetectionSettings(draft, opened: baseline)
            // What now stands, with what a colleague changed meanwhile (`settingsWithMyChanges`).
            draft = firebaseBackend.currentOrganization?.settings.warningDetection ?? draft
            baseline = draft
            let didRefresh = await WarningsRefreshHelper.refreshSharedWarnings(
                operativeStore: operativeStore,
                bookingStore: bookingStore,
                projectStore: projectStore,
                userStore: userStore,
                managerScheduleStore: managerScheduleStore,
                holidayStore: holidayStore,
                firebaseBackend: firebaseBackend,
                appSettings: appSettings,
                force: true,
                manualUserInitiated: true
            )
            if !didRefresh {
                errorMessage = "Settings saved, but warnings could not refresh yet. Go back and tap Refresh."
            }
            if let onSaved {
                await MainActor.run { onSaved() }
            } else {
                saveSucceeded = true
            }
            // The settings write went through; a late warnings refresh is reported in the message only.
            Feedback.saved(true)
        } catch {
            errorMessage = error.localizedDescription
            Feedback.saved(false)
        }
    }

}

// MARK: - Weekend "Hours to cover" time field

/// An `HH:MM` field that hands back a valid 24h time on commit (and puts the last value back otherwise). The window
/// itself is read by `parseWeekendCoverage`, which ignores a window whose end is not after its start.
private struct WarningCoverageTimeField: View {
    let text: String
    let accessibilityId: String
    let onCommit: (String) -> Void
    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextField("07:30", text: $draft)
            .keyboardType(.numbersAndPunctuation)
            .multilineTextAlignment(.center)
            .font(.subheadline.weight(.semibold))
            .monospacedDigit()
            .frame(width: 72)
            .padding(.vertical, 8)
            .background(Color(.secondarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .focused($focused)
            .onSubmit { commit() }
            .onChange(of: focused) { _, isFocused in if !isFocused { commit() } }
            .onAppear { draft = text }
            .onChange(of: text) { _, value in if !focused { draft = value } }
            .accessibilityIdentifier(accessibilityId)
    }

    private func commit() {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: ":")
        guard parts.count == 2, parts[1].count == 2,
              let hour = Int(parts[0]), let minute = Int(parts[1]),
              (0..<24).contains(hour), (0..<60).contains(minute) else {
            draft = text
            return
        }
        let value = String(format: "%02d:%02d", hour, minute)
        draft = value
        if value != text { onCommit(value) }
    }
}

// MARK: - Excluded users picker

private struct WarningExcludedUsersPickerView: View {
    @Binding var selectedUserIds: [String]

    @EnvironmentObject var userStore: UserStore
    @EnvironmentObject var operativeStore: OperativeStore

    @State private var searchText = ""
    /// The current people (`currentPeople`), worked out once when the roster changes, never per render.
    @State private var eligibleUsers: [AppUser] = []
    /// Every id each listed person goes by (`personIdSet`: own, former and same-email ids), lower case, by user id.
    @State private var personIdKeys: [String: Set<String>] = [:]
    /// False until the first `refreshPeople`, so no stored id is shown as "Removed user" before the people are known.
    @State private var peopleLoaded = false

    /// The people who can be excluded: the current people of the organisation, as the warnings read them —
    /// `listedCurrentLabourPeople` (never an anonymised deleted profile) and `rosterSegment` Active (never a pending
    /// invite or an inactive person; a ghost is Active). When the script does not answer, the active accounts.
    private static func currentPeople(_ users: [AppUser]) -> [AppUser] {
        let current = CanonicalBusinessEngine.listedCurrentLabourPeople(users) ?? users
        return current
            .filter { user in
                if let segment = GhostRulebook.segment(user) {
                    return segment == UserRosterSegment.active.canonicalSegment
                }
                return user.isActive
            }
            .sorted { lhs, rhs in
                lhs.fullName.localizedCaseInsensitiveCompare(rhs.fullName) == .orderedAscending
            }
    }

    /// `users` is the roster as published (`@Published` sends the new value before the property changes).
    private func refreshPeople(_ users: [AppUser]) {
        let people = Self.currentPeople(users)
        eligibleUsers = people
        var keys: [String: Set<String>] = [:]
        for user in people {
            let ids = RulebookPeople.ownerIds(for: user, users: users)
            keys[user.id] = Set((ids + [user.id]).map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        }
        personIdKeys = keys
        peopleLoaded = true
    }

    private func idKey(_ id: String) -> String {
        id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Whether a listed person is excluded: a stored id is any id they go by, without case.
    private func isExcluded(_ user: AppUser) -> Bool {
        let keys = personIdKeys[user.id] ?? [idKey(user.id)]
        return selectedUserIds.contains { keys.contains(idKey($0)) }
    }

    /// Stored excluded ids that match no id a current person goes by (deleted, pending, inactive or unknown). Shown
    /// as "Removed user" rows so the admin can untick them; nothing is written until Save.
    private var removedSelectedIds: [String] {
        guard peopleLoaded else { return [] }
        let current = personIdKeys.values.reduce(into: Set<String>()) { $0.formUnion($1) }
        return selectedUserIds.filter { !current.contains(idKey($0)) }
    }

    private func removedUserDetail(_ id: String) -> String {
        guard let user = userStore.organizationUsers.first(where: { $0.id == id }) else { return id }
        let name = user.fullName.isEmpty ? user.email : user.fullName
        return name.isEmpty ? id : name
    }

    private var filteredUsers: [AppUser] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return eligibleUsers }
        return eligibleUsers.filter {
            $0.fullName.localizedCaseInsensitiveContains(q) ||
            $0.email.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        List {
            if !removedSelectedIds.isEmpty {
                Section {
                    ForEach(removedSelectedIds, id: \.self) { id in
                        Button {
                            toggle(id)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Removed user")
                                        .foregroundStyle(.primary)
                                    Text(removedUserDetail(id))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(ProjectWorksRevampColors.activeGreen)
                            }
                        }
                        .accessibilityIdentifier("warningExcludedUsersPicker.removed.\(id)")
                        .accessibilityLabel("Removed user, excluded. Tap to untick.")
                        .buttonStyle(.plain)
                    }
                } footer: {
                    Text("No longer a current user of this organisation. Untick to take them off the list.")
                }
            }
            if eligibleUsers.isEmpty {
                Text("No active manager or admin users to exclude.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(filteredUsers) { user in
                    Button {
                        togglePerson(user)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(user.fullName.isEmpty ? user.email : user.fullName)
                                    .foregroundStyle(.primary)
                                Text(user.email)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if isExcluded(user) {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(ProjectWorksRevampColors.activeGreen)
                            } else {
                                Image(systemName: "circle")
                                    .foregroundStyle(Color(.systemGray3))
                            }
                        }
                    }
                    .accessibilityIdentifier("warningExcludedUsersPicker.row.\(user.id).done")
                    .buttonStyle(.plain)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(PPColor.page.ignoresSafeArea())
        .navigationTitle("Excluded users")
        .navigationBarTitleDisplayMode(.inline)
        .ppNavyNavigationBar()
        .searchable(text: $searchText, prompt: "Search users")
        .onAppear { refreshPeople(userStore.organizationUsers) }
        .onReceive(userStore.$organizationUsers) { users in refreshPeople(users) }
    }

    /// Unticking a listed person removes every stored id they go by; ticking stores their own id.
    private func togglePerson(_ user: AppUser) {
        if isExcluded(user) {
            let keys = personIdKeys[user.id] ?? [idKey(user.id)]
            selectedUserIds.removeAll { keys.contains(idKey($0)) }
        } else {
            selectedUserIds.append(user.id)
        }
    }

    private func toggle(_ userId: String) {
        if let idx = selectedUserIds.firstIndex(of: userId) {
            selectedUserIds.remove(at: idx)
        } else {
            selectedUserIds.append(userId)
        }
    }
}
