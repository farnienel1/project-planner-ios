//
//  DailyOverviewView.swift
//  Project Planner
//
//  Created by Assistant on 27/10/2025.
//

import SwiftUI

// MARK: - Daily overview booking edit

enum DailyOverviewEditTarget: Identifiable {
    case operative(booking: Booking, project: Project, personName: String)
    case manager(booking: ManagerSiteBooking, locationTitle: String, personName: String)
    case subcontractor(booking: SubcontractorBooking, project: Project, personName: String)

    var id: String {
        switch self {
        case .operative(let b, _, _): return "op-\(b.id.uuidString)"
        case .manager(let b, _, _): return "mgr-\(b.id.uuidString)"
        case .subcontractor(let b, _, _): return "sub-\(b.id.uuidString)"
        }
    }
}

/// RULEBOOK 1.118.0 §6: the last `dailyOverviewDay` answer and the input it was for, so the script runs once per change
/// of what the screen sends (stores, day, viewer, settings), not once per render or per row.
final class DailyOverviewDayMemo {
    private var input: CanonicalDailyOverviewDayInput?
    private var answer: CanonicalDailyOverviewDay?

    func day(for input: CanonicalDailyOverviewDayInput) -> CanonicalDailyOverviewDay? {
        if let cached = self.input, cached == input { return answer }
        let day = CanonicalBusinessEngine.dailyOverviewDay(input)
        self.input = input
        answer = day
        return day
    }
}

/// Daily Overview (RULEBOOK 1.118.0–1.121.3 §6, P16 / P18). Every row, count, hour, text and order on this screen is
/// the rulebook's `dailyOverviewDay` answer for the day; the screen only builds its input (`DailyOverviewInput`, the open
/// organisation's stores), lays it out and opens the edit sheets. Web shows the same day from the same function.
struct DailyOverviewView: View {
    /// When nil, shows today. When set, shows that day (for historic overview).
    var displayDate: Date? = nil

    @EnvironmentObject var bookingStore: BookingStore
    @EnvironmentObject var projectStore: ProjectStore
    @EnvironmentObject var operativeStore: OperativeStore
    @EnvironmentObject var userStore: UserStore
    @EnvironmentObject var holidayStore: HolidayStore
    @EnvironmentObject var managerScheduleStore: ManagerScheduleStore
    @EnvironmentObject var subcontractorStore: SubcontractorStore
    @EnvironmentObject var appSettings: AppSettingsStore
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    @EnvironmentObject var taskStore: ProjectTaskStore
    @EnvironmentObject var notificationService: NotificationService
    @EnvironmentObject private var smartCache: SmartCacheService
    /// RULEBOOK 1.120.0 §5: redraw when the region's bank holidays load (nobody is unbooked on one).
    @ObservedObject private var bankHolidayService = BankHolidayService.shared
    @Environment(\.dismiss) private var dismiss
    @State private var showingPastBookings = false
    @State private var showingBookLabour = false
    @State private var bookingEditTarget: DailyOverviewEditTarget?
    /// Point 168: the job picked under "Move to another job" on the open Edit booking; written with its Save.
    @State private var bookingMoveJob: Project?
    /// Why a labour booking delete did not happen (refused or offline), shown once the edit sheet has closed.
    @State private var labourDeleteRefusalMessage: String?
    /// Why an Edit booking save did not happen, shown once the sheet has closed.
    @State private var bookingEditRefusalMessage: String?
    /// True while this screen presents something the "Booking not saved" alert cannot go on top of.
    private var bookingRefusalCovered: Bool {
        bookingEditTarget != nil
            || showingPastBookings
            || leaveGate.pending != nil
            || labourDeleteRefusalMessage != nil
    }
    /// RULEBOOK 1.16.0 `bookingLeaveConflicts`: leave on a changed booking's day is ticked or dropped first.
    @StateObject private var leaveGate = BookingConflictGate()
    @State private var scheduleRefreshTask: Task<Void, Never>?
    @State private var dayMemo = DailyOverviewDayMemo()
    /// When `displayDate` is nil, the user can change the day from the strip (today’s overview sheet).
    @State private var selectedCalendarDay: Date = OrganizationRulebookContext.calendar.startOfDay(for: Date())

    /// Organisation-zone midnight of the day shown. Bookings are stored at that instant, so a phone in
    /// another zone lists the same day's bookings as the web app. Callers pass organisation-zone days
    /// (`date(fromDayKey:)`, warning days, the org-zone pickers below).
    private var overviewDate: Date {
        let picked = displayDate ?? selectedCalendarDay
        let key = OrganizationRulebookContext.dayKey(picked)
        return OrganizationRulebookContext.date(fromDayKey: key)
            ?? CanonicalBusinessEngine.businessCalendar.startOfDay(for: picked)
    }

    private var overviewDayKey: String {
        OrganizationRulebookContext.dayKey(overviewDate)
    }

    /// A day before the launch query window (the warning window / current week) is loaded on demand,
    /// so a historic date does not show everyone as not booked.
    private func coverOverviewDay() {
        guard firebaseBackend.noteScheduleNeedsDate(overviewDate) else { return }
        bookingStore.loadData()
        managerScheduleStore.loadData(force: true)
    }

    /// The standard-hours figure's label for the day shown (`dailyOverviewStandardHoursLabel`, the policy state with
    /// its history; `loaded: false` until the organisation's settings have loaded).
    private var standardHoursLabel: RulebookStandardHoursLabel? {
        CanonicalBusinessEngine.dailyOverviewStandardHoursLabel(
            policyState: firebaseBackend.currentOrganization == nil ? nil : CanonicalBusinessEngine.openOrganizationPayrollPolicyState,
            dayKey: overviewDayKey
        )
    }

    /// Staff open Book Labour; which jobs they may book onto is `canWriteBooking` per job (RULEBOOK 1.10.0 §16).
    /// RULEBOOK §2 `canScheduleOperatives` (`UserStore.canOpenJobScheduling`): Book labour and editing bookings here
    /// are for admins and managers, never operatives; which bookings stays `canWriteBooking`. Worked out once per
    /// render (`onChange` below), not once per row.
    @State private var canBookLabour = false

    private var isHistoric: Bool {
        displayDate != nil
    }

    // MARK: The day (RULEBOOK 1.118.0 §6 `dailyOverviewDay`)

    /// What the screen sends to `dailyOverviewDay`: the open organisation's documents, the day in its zone, the
    /// signed-in viewer (`dailyOverviewScopeFor` inside the rule: admins see everyone, a manager their team) and the
    /// day's settings (`dailyOverviewSettings`, plus the region's bank holidays). Nil while the viewer's profile has not
    /// loaded: the team is not known yet, so nobody is shown rather than everyone.
    private var overviewInput: CanonicalDailyOverviewDayInput? {
        guard !JobAccessContext.viewerPending else { return nil }
        let dayKey = overviewDayKey
        let zone = OrganizationRulebookContext.timeZoneIdentifier
        // To the minute: `now` only decides "today" and the working hours promoted to today.
        let now = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 / 60).rounded(.down) * 60)
        return DailyOverviewInput.make(
            dayKey: dayKey,
            now: now,
            timeZone: zone,
            documents: .init(
                jobs: projectStore.projects,
                bookings: bookingStore.bookings,
                managerBookings: managerScheduleStore.managerSiteBookings,
                holidays: holidayStore.bookings,
                users: userStore.bookingNameUsers,
                userIdAliases: userStore.organizationUserIdAliases,
                operatives: operativeStore.allOperatives,
                subcontractorBookings: subcontractorStore.bookings,
                subcontractors: subcontractorStore.subcontractors
            ),
            settings: DailyOverviewInput.settings(
                organization: firebaseBackend.currentOrganization,
                dayKey: dayKey,
                now: now,
                timeZone: zone,
                payrollPolicyDocument: OrganizationRulebookContext.payrollPolicyDocument,
                bankHolidayDayKeys: OrganizationBankHolidays.dayKeys
            ),
            viewer: JobAccessContext.readViewer,
            enforcedReads: SecuritySwitchContext.enforcedReads
        )
    }

    /// The rulebook's answer for the day; nil while the viewer is pending or when the script did not answer.
    private var overviewDay: CanonicalDailyOverviewDay? {
        overviewInput.flatMap { dayMemo.day(for: $0) }
    }

    /// RULEBOOK §6 `dailyOverviewMayPublish`: unbooked is "in neither booking list", so nobody is named or counted while a
    /// list is still loading and still empty; the website shows "…" meanwhile. A list whose first read has not started
    /// counts as loading (`startUnreadBookingLists`); a refused read and a phone without a signal end it too.
    private var mayNameUnbooked: Bool {
        #if DEBUG
        if UITestingMode.shouldSkipNetworkBootstrap { return true }
        #endif
        let bookingsLoading = Self.stillLoading(bookingStore.isLoading, finishedFor: bookingStore.finishedLoadOrganizationId)
        let managerLoading = Self.stillLoading(
            managerScheduleStore.isLoading, finishedFor: managerScheduleStore.finishedLoadOrganizationId
        )
        guard bookingsLoading || managerLoading else { return true }
        return CanonicalBusinessEngine.dailyOverviewMayPublish(
            bookingsLoading: bookingsLoading,
            bookingCount: bookingStore.bookings.count,
            managerLoading: managerLoading,
            managerBookingCount: managerScheduleStore.managerSiteBookings.count
        ) ?? true
    }

    /// Until a read of the list has finished, stored or refused, it is not known to be empty.
    static func stillLoading(_ isLoading: Bool, finishedFor organizationId: String?) -> Bool {
        isLoading || organizationId == nil
    }

    /// The open company while a booking list has not been read and nothing is reading it (nil otherwise).
    private var unreadBookingListsOrganizationId: String? {
        #if DEBUG
        if UITestingMode.shouldSkipNetworkBootstrap { return nil }
        #endif
        let bookingsUnread = !bookingStore.isLoading && bookingStore.finishedLoadOrganizationId == nil
        let managerUnread = !managerScheduleStore.isLoading && managerScheduleStore.finishedLoadOrganizationId == nil
        guard bookingsUnread || managerUnread else { return nil }
        return firebaseBackend.currentOrganization?.firestoreDocumentId
    }

    /// Reads a list nobody has started reading, so "…" always ends (a read that ran before the company was known
    /// finished for none).
    private func startUnreadBookingLists() {
        guard unreadBookingListsOrganizationId != nil else { return }
        if !bookingStore.isLoading, bookingStore.finishedLoadOrganizationId == nil { bookingStore.loadData() }
        if !managerScheduleStore.isLoading, managerScheduleStore.finishedLoadOrganizationId == nil {
            managerScheduleStore.loadData(force: true)
        }
    }

    /// The stored documents behind the rows (edit sheets and "Pending sync"), by the ids the rows carry.
    private struct RowDocuments {
        var labour: [String: Booking] = [:]
        var manager: [String: ManagerSiteBooking] = [:]
        var subcontractor: [String: SubcontractorBooking] = [:]
        var jobs: [String: Project] = [:]
    }

    private func rowDocuments(for day: CanonicalDailyOverviewDay) -> RowDocuments {
        var ids = Set<String>()
        for card in day.jobCards { for row in card.people { ids.insert(row.id) } }
        for group in day.otherGroups { for row in group.rows { ids.insert(row.id) } }
        for row in day.siteSurveyRows { ids.insert(row.id) }
        let jobIds = Set(day.jobCards.compactMap(\.jobId))
        var documents = RowDocuments()
        for booking in bookingStore.bookings where ids.contains("op-\(booking.documentKey)") {
            documents.labour[booking.documentKey] = booking
        }
        for booking in managerScheduleStore.managerSiteBookings where ids.contains("mgr-\(booking.documentKey)") {
            documents.manager[booking.documentKey] = booking
        }
        for booking in subcontractorStore.bookings where ids.contains("sub-\(booking.documentId)") {
            documents.subcontractor[booking.documentId] = booking
        }
        // The card names its job by the id the input sent (`Project.documentId`); no second job match here.
        for project in projectStore.projects where jobIds.contains(project.documentId) && documents.jobs[project.documentId] == nil {
            documents.jobs[project.documentId] = project
        }
        return documents
    }

    private func shiftOverviewDay(_ delta: Int) {
        guard displayDate == nil else { return }
        // `selectedCalendarDay` is an organisation-zone day; `overviewDate` reads its day key.
        let cal = OrganizationRulebookContext.calendar
        guard let d = cal.date(byAdding: .day, value: delta, to: selectedCalendarDay) else { return }
        selectedCalendarDay = cal.startOfDay(for: d)
    }

    /// RULEBOOK 1.121.0 §1 `dayLabel` ("Tuesday, 17 November 2026"), the same words as web.
    private func dayTitle(_ day: CanonicalDailyOverviewDay?) -> String {
        day?.dayLabel
            ?? (CanonicalBusinessEngine.callJSON("englishDayKeyText", arguments: [overviewDayKey, "weekdayDayMonthYear"]) as? String)
            ?? overviewDayKey
    }

    private var overviewContent: some View {
        let day = overviewDay
        let documents = day.map { rowDocuments(for: $0) } ?? RowDocuments()
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                overviewNavyHeader(day)

                VStack(alignment: .leading, spacing: 0) {
                    if !smartCache.isOnline {
                        // RULEBOOK §2: Daily Overview is read-only offline data, labelled "Last updated".
                        LastUpdatedOfflineLabel()
                            .padding(.top, 14)
                    }
                    if JobAccessContext.viewerPending {
                        // Review of #242: the profile has not loaded, so the team is not known yet — never an empty
                        // "nobody unbooked" day.
                        HStack(spacing: 8) {
                            if smartCache.isOnline { ProgressView() }
                            Text(JobAccessContext.viewerPendingMessage(isOnline: smartCache.isOnline))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.top, 20)
                    } else if let day {
                        dayContent(day, documents: documents)
                    } else {
                        // Review of #235: no Swift fallback — the screen says the day could not be worked out.
                        Text("This day could not be worked out. Pull to refresh or try again shortly.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("dailyOverview.dayUnavailable")
                            .padding(.top, 20)
                    }
                }
                .padding(.bottom, 28)
                .ppContentSheet()
            }
        }
        .background(PPColor.page.ignoresSafeArea())
        // Midnight: only when the person was looking at today; a day they chose stays.
        .onOrganizationDayChange {
            selectedCalendarDay = OrganizationDayWatch.shownDay(selectedCalendarDay, whenTodayWas: $0)
        }
        // Once per render (not per row); `onChange` sees the new user / preset, unlike `onReceive` on a `@Published`
        // (which fires on willSet and would read the old value).
        .onChange(of: userStore.canOpenJobScheduling(), initial: true) { _, allowed in canBookLabour = allowed }
        .navigationDestination(isPresented: $showingBookLabour) {
            BookLabourFlowView(bookDate: overviewDate, embedsNavigationStack: false)
                .environmentObject(appSettings)
                .environmentObject(bookingStore)
                .environmentObject(projectStore)
                .environmentObject(operativeStore)
                .environmentObject(userStore)
                .environmentObject(holidayStore)
                .environmentObject(managerScheduleStore)
                .environmentObject(firebaseBackend)
                .environmentObject(notificationService)
        }
    }

    @ViewBuilder
    private func dayContent(_ day: CanonicalDailyOverviewDay, documents: RowDocuments) -> some View {
        let mayName = mayNameUnbooked
        if mayName, !day.unbookedNames.isEmpty {
            unbookedLabourRevampCard(day)
                .padding(.top, 20)
        }

        // RULEBOOK 1.60.0 (owner report 17 Nov): the day's "Half-day unbooked" rows, as Warnings.
        if mayName, !day.leaveCoverRows.isEmpty {
            leaveCoverRevampCard(day.leaveCoverRows)
                .padding(.top, 20)
        }

        if !day.leaveRows.isEmpty {
            annualLeaveRevampBlock(day.leaveRows)
        }

        otherScheduleRevampSection(day, documents: documents)

        if !day.siteSurveyRows.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                revampSectionHeader(title: "Site survey", trailing: nil)
                VStack(alignment: .leading, spacing: 0) {
                    otherScheduleInnerHeader(icon: "mappin.and.ellipse", family: .people, title: "Site survey", caption: "Managers / admins")
                    ForEach(Array(day.siteSurveyRows.enumerated()), id: \.element.id) { idx, row in
                        managerBookingRevampRow(row, locationTitle: "Site survey", documents: documents)
                        if idx < day.siteSurveyRows.count - 1 { Divider() }
                    }
                }
                .padding(14)
                .ppDailyOverviewCard()
            }
        }

        liveProjectsRevampSection(day, documents: documents)

        if day.empty {
            noBookingsView
                .padding(.top, 20)
        }
    }

    /// Home-style navy header: day picker (or the fixed date), then the day at a glance.
    private func overviewNavyHeader(_ day: CanonicalDailyOverviewDay?) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if !isHistoric {
                topActionsRow
                    .padding(.bottom, 12)
            }
            if displayDate == nil && !isHistoric {
                dateDayNavigatorCard(day)
            } else if isHistoric {
                historicDateCaption(day)
            }
            if let day {
                todayAtAGlanceHeroCard(day)
                    .padding(.top, 18)
            }
        }
        .padding(.horizontal, PPMetrics.screenGutter)
        .padding(.top, 12)
        .padding(.bottom, PPMetrics.headerBottomPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        // A fixed date sits under other content (date picker, warnings), so its navy must not reach above it.
        .modifier(PPNavyHeaderBackground(bleed: isHistoric ? 0 : 900))
    }

    private var topActionsRow: some View {
        HStack {
            Spacer(minLength: 0)
            Button(action: { showingPastBookings = true }) {
                PPOnNavyPill(text: "View by date", symbol: "calendar")
            }
            .accessibilityIdentifier("dailyOverview.viewByDate")
            .buttonStyle(PPPressableButtonStyle())
        }
    }

    private func historicDateCaption(_ day: CanonicalDailyOverviewDay?) -> some View {
        PPNavyPageTitle(
            eyebrow: day?.isToday == true ? "Today" : "Daily overview",
            title: dayTitle(day)
        )
    }

    private func dateDayNavigatorCard(_ day: CanonicalDailyOverviewDay?) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Button(action: { shiftOverviewDay(-1) }) {
                Image(systemName: "chevron.left")
            }
            .accessibilityLabel("Previous day")
            .accessibilityIdentifier("dailyOverview.back")
            .buttonStyle(PPOnNavyCircleButtonStyle())
            Button(action: { showingPastBookings = true }) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(day?.isToday == true ? "TODAY · TAP TO CHANGE" : "TAP TO CHANGE")
                        .font(.caption2.weight(.semibold))
                        .tracking(1.1)
                        .foregroundStyle(PPColor.onNavySecondary)
                    HStack(spacing: 6) {
                        Text(dayTitle(day))
                            .font(.system(.title2, design: .rounded))
                            .fontWeight(.bold)
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                        Image(systemName: "calendar")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(PPColor.onNavySecondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .accessibilityIdentifier("dailyOverview.calendar")
            .buttonStyle(PPPressableButtonStyle())
            Button(action: { shiftOverviewDay(1) }) {
                Image(systemName: "chevron.right")
            }
            .accessibilityLabel("Next day")
            .accessibilityIdentifier("dailyOverview.chevronRight")
            .buttonStyle(PPOnNavyCircleButtonStyle())
        }
    }

    /// The bar's shares of the rulebook's counts (display only).
    private func teamLocationBarFractions(_ day: CanonicalDailyOverviewDay) -> (office: CGFloat, wfh: CGFloat, onSite: CGFloat, unbooked: CGFloat) {
        let office = CGFloat(day.officeCount)
        let wfh = CGFloat(day.wfhCount)
        let onSite = CGFloat(day.onSiteCount)
        let unbooked = CGFloat(mayNameUnbooked ? day.unbookedCount : 0)
        let total = office + wfh + onSite + unbooked
        guard total > 0 else { return (0, 0, 0, 0) }
        return (office / total, wfh / total, onSite / total, unbooked / total)
    }

    /// RULEBOOK 1.120.0 §6 (owner decision 8 Dec, item 3): "4.5h OT × 1.5 = 6.75h" (`overtimeText`); with several rates
    /// or none, the clock hours ("12h OT", "0h OT").
    static func overtimeStatText(_ day: CanonicalDailyOverviewDay) -> String {
        day.overtimeText ?? (day.overtimeWorkedHours > 0 ? "\(day.overtimeWorkedHoursText)h OT" : "0h OT")
    }

    /// Day at a glance on the navy header (Home overview style) — display only, not tappable.
    private func todayAtAGlanceHeroCard(_ day: CanonicalDailyOverviewDay) -> some View {
        let mayName = mayNameUnbooked
        let unbooked = mayName ? day.unbookedCount : 0
        let jobsCount = day.jobsCount
        let people = day.peopleCount
        let bar = teamLocationBarFractions(day)
        let glanceTitle = day.isToday ? "Today at a glance" : "Day at a glance"

        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top) {
                PPOverviewTitle(
                    eyebrow: glanceTitle,
                    count: "\(day.labourHoursText)h",
                    countLabel: "· \(people) \(people == 1 ? "person" : "people")"
                )
                Spacer(minLength: 8)
                if unbooked > 0 {
                    HStack(spacing: 5) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption2.weight(.semibold))
                        Text("\(unbooked) unbooked")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(PPColor.warningAmber)
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background(Capsule().fill(PPColor.warningAmber.opacity(0.14)))
                    .overlay(Capsule().strokeBorder(PPColor.warningAmber.opacity(0.4), lineWidth: 0.5))
                }
            }

            HStack(alignment: .top, spacing: 12) {
                // RULEBOOK 1.73.0 §6 `dailyOverviewStandardHoursLabel` (owner 23 Nov item 31): "Weekend window hrs" and
                // its hint on a set-window weekend day under the working hours in effect that day. Figure unchanged.
                PPStat(
                    value: day.standardWorkedHoursText,
                    label: standardHoursLabel?.label ?? CanonicalBusinessEngine.dailyOverviewStandardHoursText,
                    hint: standardHoursLabel?.hint
                )
                PPStatDivider()
                PPStat(value: Self.overtimeStatText(day), label: "Overtime")
                PPStatDivider()
                PPStat(value: "\(jobsCount)", label: jobsCount == 1 ? "Job active" : "Jobs active")
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 16)

            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("WHERE THE TEAM IS")
                        .font(.caption2.weight(.semibold))
                        .tracking(1.1)
                        .foregroundStyle(PPColor.onNavySecondary)
                    Spacer()
                    Text("\(day.bookedPeopleCount) booked · \(mayName ? "\(unbooked)" : "…") unbooked")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(PPColor.onNavyCaption)
                }

                teamLocationDistributionBar(office: bar.office, wfh: bar.wfh, onSite: bar.onSite, unbooked: bar.unbooked)

                HStack(spacing: 14) {
                    glanceLocationLegendItem(
                        systemImage: "building.2.fill",
                        count: day.officeCount,
                        label: "Office",
                        dimmed: day.officeCount == 0
                    )
                    glanceLocationLegendItem(
                        systemImage: "house.fill",
                        count: day.wfhCount,
                        label: "WFH",
                        dimmed: day.wfhCount == 0
                    )
                    glanceLocationLegendItem(
                        systemImage: "hammer.fill",
                        count: day.onSiteCount,
                        label: "On site",
                        dimmed: day.onSiteCount == 0
                    )
                    Spacer(minLength: 0)
                    if unbooked > 0 {
                        HStack(spacing: 5) {
                            Image(systemName: "person.fill.questionmark")
                                .font(.caption.weight(.semibold))
                            Text("\(unbooked)")
                                .font(.footnote.weight(.semibold))
                                .monospacedDigit()
                        }
                        .foregroundStyle(PPColor.warningAmber)
                    }
                }
            }
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(PPColor.onNavyFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(PPColor.onNavyStroke, lineWidth: 0.5)
            )
            .padding(.top, 18)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(glanceTitle). \(day.labourHoursText) hours across \(people) people.")
    }
    /// Location colours shared by the bar and its legend (Home icon families).
    private static let officeTint = PPFamily.plan.top
    private static let wfhTint = PPFamily.sites.top
    private static let onSiteTint = PPFamily.trade.top

    private func teamLocationDistributionBar(office: CGFloat, wfh: CGFloat, onSite: CGFloat, unbooked: CGFloat) -> some View {
        GeometryReader { geo in
            let w = geo.size.width
            HStack(spacing: 2) {
                if office > 0 {
                    Capsule()
                        .fill(Self.officeTint)
                        .frame(width: max(4, w * office))
                }
                if wfh > 0 {
                    Capsule()
                        .fill(Self.wfhTint)
                        .frame(width: max(4, w * wfh))
                }
                if onSite > 0 {
                    Capsule()
                        .fill(Self.onSiteTint)
                        .frame(width: max(4, w * onSite))
                }
                if unbooked > 0 {
                    glanceUnbookedStripeFill()
                        .frame(width: max(4, w * unbooked))
                        .clipShape(Capsule())
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
        .frame(height: 10)
        .background(Capsule().fill(Color.black.opacity(0.25)))
        .clipShape(Capsule())
    }

    private struct GlanceUnbookedStripeFill: View {
        var body: some View {
            GeometryReader { geo in
                Path { path in
                    let step: CGFloat = 6
                    var x: CGFloat = -geo.size.height
                    while x < geo.size.width + geo.size.height {
                        path.move(to: CGPoint(x: x, y: geo.size.height))
                        path.addLine(to: CGPoint(x: x + geo.size.height, y: 0))
                        x += step
                    }
                }
                .stroke(PPColor.warningAmber.opacity(0.7), lineWidth: 2)
                .background(PPColor.warningAmber.opacity(0.2))
            }
        }
    }

    private func glanceUnbookedStripeFill() -> some View {
        GlanceUnbookedStripeFill()
    }

    private func glanceLocationLegendItem(systemImage: String, count: Int, label: String, dimmed: Bool) -> some View {
        let tint: Color = {
            switch label {
            case "Office": return Self.officeTint
            case "WFH": return Self.wfhTint
            default: return Self.onSiteTint
            }
        }()
        return HStack(spacing: 5) {
            Image(systemName: systemImage)
                .font(.caption.weight(.semibold))
                .foregroundStyle(tint)
            Text("\(count)")
                .font(.footnote.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(.white)
            Text(label)
                .font(.caption)
                .foregroundStyle(PPColor.onNavyCaption)
        }
        .opacity(dimmed ? 0.5 : 1)
    }


    /// RULEBOOK 1.60.0 (owner report 17 Nov): the day's `leaveCoverageRows` `leave_cover` rows (`dailyOverviewDay`
    /// `leaveCoverRows`: the Warnings rule for this day, in this viewer's Daily Overview scope).
    private func leaveCoverRevampCard(_ rows: [CanonicalLeaveCoverageRow]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 13) {
                PPIconTile(symbol: "sun.max.fill", family: .trade, size: PPMetrics.menuIcon)
                VStack(alignment: .leading, spacing: 1) {
                    // RULEBOOK 1.73.0 `LEAVE_COVER_WARNING_TITLE` ("Half-day unbooked"), the Warnings card's title.
                    Text(CanonicalBusinessEngine.leaveCoverWarningTitle)
                        .font(.headline)
                        .foregroundStyle(.primary)
                    Text("\(rows.count) \(rows.count == 1 ? "person" : "people") with half a day not booked")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if canBookLabour {
                    Button(action: { showingBookLabour = true }) {
                        Text("Book labour")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .frame(height: 32)
                            .background(Capsule().fill(Color.orange))
                    }
                    .accessibilityIdentifier("dailyOverview.leaveCover.bookLabour")
                    .buttonStyle(PPPressableButtonStyle())
                }
            }
            .padding(14)

            ForEach(rows, id: \.id) { row in
                PPRowDivider()
                // Owner 25 Nov: the same person-row size as Annual leave and By project (26pt circle, 13 / 11 pt).
                HStack(spacing: 9) {
                    Text(PlannerUIInitials.from(row.personName))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white)
                        .frame(width: 26, height: 26)
                        .background(PPFamily.trade.gradient, in: Circle())
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.personName)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(ProjectWorksRevampColors.ink)
                            .lineLimit(1)
                        Text("\(row.leaveLabel) annual leave · Not booked: \(Self.missingRangesText(row))")
                            .font(.system(size: 11))
                            .foregroundStyle(ProjectWorksRevampColors.muted)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
            }
        }
        .background(PPColor.card)
        .clipShape(RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.35), lineWidth: 1)
        )
    }

    /// The row's unbooked clock ranges ("12:30–16:00"), each end in the rulebook's clock words (`formatClockMinutes`).
    static func missingRangesText(_ row: CanonicalLeaveCoverageRow) -> String {
        row.missing.map { range in
            let start = CanonicalBusinessEngine.formatClockMinutes(range.start) ?? ""
            let end = CanonicalBusinessEngine.formatClockMinutes(range.end) ?? ""
            return "\(start)–\(end)"
        }.joined(separator: ", ")
    }

    private func unbookedLabourRevampCard(_ day: CanonicalDailyOverviewDay) -> some View {
        let names = day.unbookedNames
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 13) {
                PPIconTile(symbol: "person.fill.questionmark", family: .alert, size: PPMetrics.menuIcon)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Unbooked labour")
                        .font(.headline)
                        .foregroundStyle(.primary)
                    Text("\(names.count) \(names.count == 1 ? "person" : "people") with nothing booked")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if canBookLabour {
                    Button(action: { showingBookLabour = true }) {
                        Text("Book labour")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .frame(height: 32)
                            .background(Capsule().fill(PPColor.danger))
                    }
                    .accessibilityIdentifier("dailyOverview.bookLabour")
                    .buttonStyle(PPPressableButtonStyle())
                }
            }
            .padding(14)

            // The rulebook's rows in its order ("Name (missing 8h)"); two people may share a name, so by position.
            ForEach(Array(names.enumerated()), id: \.offset) { _, name in
                PPRowDivider()
                // Owner 25 Nov: the same person-row size as Annual leave and By project (26pt circle, 13 pt name).
                HStack(spacing: 9) {
                    Text(PlannerUIInitials.from(name))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white)
                        .frame(width: 26, height: 26)
                        .background(PPFamily.people.gradient, in: Circle())
                    Text(name)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(ProjectWorksRevampColors.ink)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
        .background(PPColor.card)
        .clipShape(RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous)
                .strokeBorder(PPColor.danger.opacity(0.35), lineWidth: 1)
        )
    }

    /// RULEBOOK 1.121.3 §6 (P18): the "Annual leave" rows as the rulebook writes them (`leaveRows`: the person's name
    /// and `leaveHalfDayLabel` under the day's working hours), "Annual leave · AM 06:30–10:30".
    private func annualLeaveRevampBlock(_ rows: [CanonicalDailyOverviewDay.LeaveRow]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            revampSectionHeader(title: "Annual leave", trailing: nil)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.element.id) { idx, row in
                    OnHolidayRowView(personName: row.personName, slotLabel: row.slotLabel)
                    if idx < rows.count - 1 {
                        Divider()
                    }
                }
            }
            .padding(14)
            .ppDailyOverviewCard()
        }
    }

    /// The "Other" card: the rulebook's groups (Office, Working from home, then each custom place by name).
    @ViewBuilder
    private func otherScheduleRevampSection(_ day: CanonicalDailyOverviewDay, documents: RowDocuments) -> some View {
        let groups = day.otherGroups
        if !groups.isEmpty {
            // How many different people the card's rows are (the rulebook's `personKey` per row).
            let people = Set(groups.flatMap { $0.rows.map(\.personKey) }).count
            VStack(alignment: .leading, spacing: 0) {
                revampSectionHeader(
                    title: "Other",
                    trailing: "\(people) person\(people == 1 ? "" : "s")"
                )
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(groups.enumerated()), id: \.offset) { idx, group in
                        if idx > 0 {
                            Divider().padding(.vertical, 8)
                        }
                        otherScheduleInnerHeader(
                            icon: Self.otherGroupIcon(group.kind),
                            family: Self.otherGroupFamily(group.kind),
                            title: group.name,
                            caption: "Managers / admins"
                        )
                        ForEach(Array(group.rows.enumerated()), id: \.element.id) { rowIndex, row in
                            managerBookingRevampRow(row, locationTitle: group.name, documents: documents, editable: false)
                            if rowIndex < group.rows.count - 1 { Divider() }
                        }
                    }
                }
                .padding(14)
                .ppDailyOverviewCard()
            }
        }
    }

    private static func otherGroupIcon(_ kind: String) -> String {
        switch kind {
        case "office": return "building.2.fill"
        case "working_from_home": return "house.fill"
        default: return "mappin.and.ellipse"
        }
    }

    private static func otherGroupFamily(_ kind: String) -> PPFamily {
        switch kind {
        case "office": return .plan
        case "working_from_home": return .sites
        default: return .people
        }
    }

    private func otherScheduleInnerHeader(icon: String, family: PPFamily, title: String, caption: String) -> some View {
        HStack {
            HStack(spacing: 13) {
                PPIconTile(symbol: icon, family: family, size: PPMetrics.menuIcon)
                Text(title)
                    .font(.headline)
                    .foregroundStyle(.primary)
            }
            Spacer()
            Text(caption)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.bottom, 10)
    }

    /// "By project": the rulebook's job cards in its order (by site name, then job number), an "Unknown job" card
    /// included (owner decision 8 Dec, item 5).
    @ViewBuilder
    private func liveProjectsRevampSection(_ day: CanonicalDailyOverviewDay, documents: RowDocuments) -> some View {
        if !day.jobCards.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                revampSectionHeader(title: "By project", trailing: nil)
                    .padding(.bottom, -12)
                ForEach(day.jobCards, id: \.key) { card in
                    liveProjectRevampCard(card, project: card.jobId.flatMap { documents.jobs[$0] }, documents: documents)
                }
            }
        }
    }

    @ViewBuilder
    private func liveProjectRevampCard(
        _ card: CanonicalDailyOverviewDay.JobCard,
        project: Project?,
        documents: RowDocuments
    ) -> some View {
        let locationTitle = "\(card.jobNumber) \(card.siteName)"
        VStack(alignment: .leading, spacing: 0) {
            DailyOverviewJobCardView(
                card: card,
                // RULEBOOK 1.10.0 §16: `canWriteBooking` — admins, or a manager of this job. An Unknown job card
                // (no loaded job) is read-only.
                canEditBookings: project.map { canBookLabour && userStore.canWriteBooking(on: $0) } ?? false,
                labourBookings: documents.labour,
                managerBookings: documents.manager,
                onEdit: { row in
                    guard let project else { return }
                    openEditSheet(row, project: project, locationTitle: locationTitle, documents: documents)
                }
            )

            if let project {
                Button {
                    openCataloguePage(for: project)
                } label: {
                    HStack(spacing: 6) {
                        Text(card.isSmallWorks ? "Open small works" : "Open project")
                            .font(.subheadline.weight(.semibold))
                        Image(systemName: "arrow.right")
                            .font(.footnote.weight(.semibold))
                    }
                    .foregroundStyle(PPColor.brand)
                    .frame(maxWidth: .infinity)
                    .frame(height: 40)
                    .background(Capsule().fill(PPColor.brand.opacity(0.1)))
                }
                .accessibilityIdentifier("dailyOverview.row.\(project.id).openSmallWorks")
                .padding(.top, 10)
                .buttonStyle(PPPressableButtonStyle())
            }
        }
        .padding(14)
        .ppDailyOverviewCard()
    }

    /// Opens Edit booking for a job row: the stored booking the row names (`bookingId`, or the subcontractor booking
    /// of `sub-{id}`), with the row's name as the sheet's header.
    private func openEditSheet(
        _ row: CanonicalDailyOverviewDay.PersonRow,
        project: Project,
        locationTitle: String,
        documents: RowDocuments
    ) {
        bookingMoveJob = nil
        switch row.kind {
        case "operative":
            guard let booking = row.bookingId.flatMap({ documents.labour[$0] }) else { return }
            bookingEditTarget = .operative(booking: booking, project: project, personName: row.name)
        case "manager":
            guard let booking = row.bookingId.flatMap({ documents.manager[$0] }) else { return }
            bookingEditTarget = .manager(booking: booking, locationTitle: locationTitle, personName: row.name)
        case "subcontractor":
            guard row.id.hasPrefix("sub-"), let booking = documents.subcontractor[String(row.id.dropFirst(4))] else { return }
            bookingEditTarget = .subcontractor(booking: booking, project: project, personName: row.name)
        default:
            return
        }
    }

    private func revampSectionHeader(title: String, trailing: String?) -> some View {
        PPSectionHeader(title) {
            if let trailing {
                Text(trailing)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// An Other / Site survey row: the rulebook's name, line (`subtitle`), hours pill and Type chip; amber only when
    /// `overtimeColour` (owner decision 8 Dec, item 8).
    @ViewBuilder
    private func managerBookingRevampRow(
        _ row: CanonicalDailyOverviewDay.PersonRow,
        locationTitle: String,
        documents: RowDocuments,
        editable: Bool = true
    ) -> some View {
        let booking = row.bookingId.flatMap { documents.manager[$0] }
        let canEditRow = canBookLabour && editable && booking != nil
        let amber = row.overtimeColour
        let content = HStack(spacing: 10) {
            HStack(spacing: 10) {
                Text(row.initials)
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(Color.white)
                    .frame(width: 30, height: 30)
                    .background(PPFamily.people.gradient, in: Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.name)
                        .font(.body)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(row.subtitle)
                        .font(.footnote)
                        .foregroundStyle(amber ? ProjectWorksRevampColors.upcomingAmber : .secondary)
                        .lineLimit(2)
                    // RULEBOOK §2: queued offline change not yet confirmed by the server.
                    if let booking {
                        PendingSyncIndicator(managerBooking: booking)
                    }
                }
            }
            Spacer(minLength: 0)
            VStack(alignment: .trailing, spacing: 4) {
                Text(row.pillText)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(amber ? ProjectWorksRevampColors.upcomingAmber : PPColor.brand)
                    .padding(.horizontal, 8)
                    .frame(height: 22)
                    .background(Capsule().fill((amber ? ProjectWorksRevampColors.upcomingAmber : PPColor.brand).opacity(0.12)))
                // The Type chip, as on web and the By project rows (owner answer 17 Nov).
                DailyOverviewTypeChip(kind: DailyOverviewTypeChip.kind(for: row.cell))
            }
            .fixedSize()
            if canEditRow {
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())

        if canEditRow, let booking {
            Button {
                bookingMoveJob = nil
                bookingEditTarget = .manager(booking: booking, locationTitle: locationTitle, personName: row.name)
            } label: {
                content
            }
            .accessibilityIdentifier("dailyOverview.managerBookingRevampRow")
            .buttonStyle(.plain)
        } else {
            content
        }
    }

    var body: some View {
        Group {
            if isHistoric {
                overviewContent
            } else {
                NavigationStack {
                    overviewContent
                        .navigationTitle("Daily overview")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .navigationBarTrailing) {
                                Button("Done") { dismiss() }
                                    .fontWeight(.semibold)
                                    .foregroundStyle(.white)
                                    .accessibilityIdentifier("dailyOverview.done")
                            }
                        }
                        .ppNavyNavigationBar()
                }
            }
        }
        .onAppear { coverOverviewDay() }
        .onChange(of: unreadBookingListsOrganizationId, initial: true) { _, _ in startUnreadBookingLists() }
        .onChange(of: selectedCalendarDay) { _, _ in coverOverviewDay() }
        .onChange(of: displayDate) { _, _ in coverOverviewDay() }
        .sheet(isPresented: $showingPastBookings) {
            HistoricDailyOverviewView()
                .environmentObject(bookingStore)
                .environmentObject(projectStore)
                .environmentObject(operativeStore)
                .environmentObject(userStore)
                .environmentObject(holidayStore)
                .environmentObject(managerScheduleStore)
                .environmentObject(subcontractorStore)
                .environmentObject(appSettings)
                .environmentObject(firebaseBackend)
                .environmentObject(taskStore)
                .environmentObject(notificationService)
        }
        .onReceive(NotificationCenter.default.publisher(for: .bookingStoreDidChange)) { _ in
            scheduleCoalescedWarningsRefresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("managerScheduleDidChange"))) { _ in
            scheduleCoalescedWarningsRefresh()
        }
        .sheet(item: $bookingEditTarget) { target in
            dailyOverviewEditSheet(for: target)
        }
        .alert(
            "Booking not deleted",
            isPresented: Binding(
                get: { labourDeleteRefusalMessage != nil },
                set: { if !$0 { labourDeleteRefusalMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) { labourDeleteRefusalMessage = nil }
                .accessibilityIdentifier("dailyOverview.deleteRefused.ok")
        } message: {
            Text(labourDeleteRefusalMessage ?? "")
        }
        .bookingNotSavedAlert($bookingEditRefusalMessage, screenCovered: bookingRefusalCovered)
        .bookingConflictSheet(leaveGate)
    }

    private func openCataloguePage(for project: Project) {
        let isSmallWorks = project.isSmallWorksDocument
        dismiss()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            NotificationCenter.default.post(
                name: .openWorkCatalogueDetail,
                object: nil,
                userInfo: [
                    "projectId": project.id,
                    "isSmallWorks": isSmallWorks
                ]
            )
        }
    }
    
    private var noBookingsView: some View {
        VStack(spacing: 12) {
            PPIconTile(symbol: "calendar", family: .system, size: PPMetrics.quickActionIcon)
            Text("No bookings")
                .font(.headline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
        .padding(.horizontal, 20)
        .ppDailyOverviewCard()
    }
}

private extension DailyOverviewView {
    // A computed formatter so it follows an organisation switch (organisation zone, never the phone's, guardrail 2).
    private static var editDateFormatter: DateFormatter { OrganizationWeekSupport.formatter("EEE d MMM") }

    func editSheetSubtitle(date: Date, locationTitle: String) -> String {
        "\(Self.editDateFormatter.string(from: date)) · \(locationTitle)"
    }

    /// Delete on a labour booking only when the rulebook allows it (`canDeleteBooking` via
    /// `BookingStore.canDeleteBooking`: admins on any job, managers on jobs they manage, never operatives). A refused
    /// delete is reported, not hidden.
    private func labourBookingDeleteAction(_ booking: Booking) -> (() -> Void)? {
        guard bookingStore.canDeleteBooking(booking) else { return nil }
        return {
            bookingEditTarget = nil
            Task {
                if let message = await bookingStore.deleteBookingReportingRefusal(booking) {
                    labourDeleteRefusalMessage = message
                }
                Feedback.play(bookingStore.deleteOutcome(of: booking), success: .bookingDeleted)
            }
        }
    }

    /// RULEBOOK 1.33.0 §2 `offlineAvailability(bookingDeleteOfflineAction("bookings"))`: allowed offline (queued with
    /// its tombstone, "Pending sync"); nil while the action is usable.
    private var labourBookingDeleteDisabledReason: String? {
        OfflinePolicy.isEnabled(OfflinePolicy.deleteAction(collection: "bookings"), isOnline: smartCache.isOnline)
            ? nil : OfflinePolicy.onlineOnlyMessage
    }

    @ViewBuilder
    func dailyOverviewEditSheet(for target: DailyOverviewEditTarget) -> some View {
        switch target {
        case .operative(let booking, let project, let personName):
            // RULEBOOK 1.160.0 §4.3: custom hours and an Evening / Overtime (chip-less) slot saved with the times they
            // opened on stay exactly as stored.
            let labourOpened = ScheduleBookingEditSave.openedTimes(
                storedTimeSlot: booking.timeSlot.rawValue,
                policy: firebaseBackend.payrollPolicy(for: booking.date),
                referenceDay: booking.date,
                initialChoice: OperativeDayBookingChoice(from: booking)
            )
            // Same options as Scheduling (`LabourBookingEditOptions`): every control for everyone, plus the PAYE line.
            let options = LabourBookingEditOptions.forOperative(
                booking: booking,
                operatives: operativeStore.allOperatives,
                users: userStore.organizationUsers
            )
            OperativeCustomHoursSheet(
                policy: firebaseBackend.payrollPolicy(for: booking.date),
                referenceDay: booking.date,
                title: "Edit booking",
                subtitle: editSheetSubtitle(date: booking.date, locationTitle: "\(project.jobNumber) \(project.siteName)"),
                headerName: personName,
                headerInitials: PlannerUIInitials.from(personName),
                allowsOtMultiplierOverride: options.allowsOtMultiplierOverride,
                showsBreakControls: options.showsBreakControls,
                showsBreakdown: options.showsBreakdown,
                showsFooterNote: options.showsFooterNote,
                showsPayeNote: options.showsPayeNote,
                initialChoice: OperativeDayBookingChoice(from: booking),
                onSave: { start, end, breakRemoved, otMult in
                    bookingEditTarget = nil
                    saveOperativeBookingEdit(
                        booking: booking,
                        start: start,
                        end: end,
                        breakRemoved: breakRemoved,
                        otMultiplierOverride: otMult,
                        rateShown: options.allowsOtMultiplierOverride,
                        openedTimes: labourOpened
                    )
                },
                onCancel: { bookingEditTarget = nil },
                onDelete: labourBookingDeleteAction(booking),
                deleteDisabledReason: labourBookingDeleteDisabledReason
            )
            // Owner 23 Nov: Full day / Custom (a stored AM / PM keeps its own) — `slotOffered` on the booking day.
            .withSlotChoice(stored: booking.timeSlot) { slot, breakRemoved, otMult in
                bookingEditTarget = nil
                saveOperativeBookingEdit(
                    booking: booking,
                    start: booking.workStartTime ?? "",
                    end: booking.workEndTime ?? "",
                    breakRemoved: breakRemoved,
                    otMultiplierOverride: otMult,
                    rateShown: options.allowsOtMultiplierOverride,
                    namedSlot: slot
                )
            }
            .withJobMove(jobMoveCard(
                currentTitle: "\(project.jobNumber) \(project.siteName)", currentJobId: booking.projectId, collection: "bookings"
            ))
        case .manager(let booking, let locationTitle, let personName):
            let managerChoice = booking.hoursEditChoice(policy: firebaseBackend.payrollPolicy(for: booking.date))
            let managerOpened = ScheduleBookingEditSave.openedTimes(
                storedTimeSlot: ScheduleBookingEditSave.labourTimeSlot(booking.timeSlot).rawValue,
                policy: firebaseBackend.payrollPolicy(for: booking.date),
                referenceDay: booking.date,
                initialChoice: managerChoice
            )
            OperativeCustomHoursSheet(
                policy: firebaseBackend.payrollPolicy(for: booking.date),
                referenceDay: booking.date,
                title: "Edit booking",
                subtitle: editSheetSubtitle(date: booking.date, locationTitle: locationTitle),
                headerName: personName,
                headerInitials: PlannerUIInitials.from(personName),
                // RULEBOOK 1.29.0 §25: Edit Booking's overtime rate on manager site bookings too (web Daily Overview;
                // CanonicalBusinessEngine.overtimeRateControl in the sheet).
                allowsOtMultiplierOverride: true,
                initialChoice: managerChoice,
                onSave: { start, end, breakRemoved, otMult in
                    bookingEditTarget = nil
                    saveManagerBookingEdit(
                        booking: booking,
                        start: start,
                        end: end,
                        breakRemoved: breakRemoved,
                        otMultiplierOverride: otMult,
                        openedTimes: managerOpened
                    )
                },
                onCancel: { bookingEditTarget = nil },
                // RULEBOOK 1.33.0 §2 `bookingRemoveAction`: Delete only for the people who may delete it.
                onDelete: managerScheduleStore.canDeleteBooking(booking) ? {
                    bookingEditTarget = nil
                    Task {
                        await managerScheduleStore.deleteBooking(booking)
                        Feedback.play(managerScheduleStore.deleteOutcome(of: booking), success: .bookingDeleted)
                    }
                } : nil
            )
            .withSlotChoice(stored: ScheduleBookingEditSave.labourTimeSlot(booking.timeSlot)) { slot, breakRemoved, otMult in
                bookingEditTarget = nil
                saveManagerBookingEdit(
                    booking: booking,
                    start: booking.workStartTime ?? "",
                    end: booking.workEndTime ?? "",
                    breakRemoved: breakRemoved,
                    otMultiplierOverride: otMult,
                    namedSlot: slot
                )
            }
            .withJobMove(jobMoveCard(
                currentTitle: locationTitle, currentJobId: booking.locationId, collection: "managerSiteBookings"
            ))
        case .subcontractor(let booking, _, _):
            SubcontractorBookingEditSheet(
                booking: booking,
                // RULEBOOK 1.33.0 §2: deleting a subcontractor booking is online only (`booking.delete_subcontractor`).
                deleteDisabledReason: OfflinePolicy.isEnabled(.deleteSubcontractorBooking, isOnline: smartCache.isOnline)
                    ? nil : OfflinePolicy.onlineOnlyMessage
            ) {
                bookingEditTarget = nil
            }
            .environmentObject(firebaseBackend)
            .environmentObject(subcontractorStore)
        }
    }

    /// Point 168: "Move to another job" with the jobs this person may book onto (`bookableJobs`), as the website.
    private func jobMoveCard(currentTitle: String, currentJobId: UUID?, collection: String) -> BookingJobMoveCard {
        BookingJobMoveCard(
            currentTitle: currentTitle,
            currentJobId: currentJobId,
            jobs: {
                WorkAccess.bookableWorks(
                    from: projectStore.projects + projectStore.smallWorks,
                    catalogue: .all,
                    userStore: userStore,
                    operativeStore: operativeStore,
                    bookingStore: bookingStore,
                    managerBookings: managerScheduleStore.managerSiteBookings,
                    taskStore: taskStore,
                    bookingCollection: collection
                )
            },
            disabledReason: OfflinePolicy.isEnabled(.moveBookingToJob, isOnline: smartCache.isOnline)
                ? nil : OfflinePolicy.onlineOnlyMessage,
            chosen: $bookingMoveJob
        )
    }

    /// Bookings already live on the observable stores, so the list updates without a new view identity.
    /// Replacing this screen's identity while a finger is down leaves the gesture system with a nil target
    /// ("cannot add handler to 0 from 0") after the app has been idle and Firestore reconnects.
    private func scheduleCoalescedWarningsRefresh() {
        scheduleRefreshTask?.cancel()
        scheduleRefreshTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled, !showingBookLabour else { return }
            await refreshScheduleAfterExternalBooking()
        }
    }

    private func refreshScheduleAfterExternalBooking() async {
        _ = await WarningsRefreshHelper.refreshSharedWarnings(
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

    func saveOperativeBookingEdit(
        booking: Booking,
        start: String,
        end: String,
        breakRemoved: Bool,
        otMultiplierOverride: Double?,
        rateShown: Bool = true,
        namedSlot: TimeSlot? = nil,
        openedTimes: (start: String, end: String)? = nil
    ) {
        let personName = rosterNameForLabourBooking(
            operativeId: booking.operativeId,
            operatives: operativeStore.allOperatives,
            users: userStore.bookingNameUsers
        )
        let moveJob = bookingMoveJob
        bookingMoveJob = nil
        if moveJob != nil, refusedMoveWithoutSignal(person: personName, day: booking.date) { return }
        // RULEBOOK 1.32.0 §25 (review fix r274) `overtimeMultiplierMoveFields`: the rate on screen is kept on every
        // save (a rate equal to the organisation's is removed, never stored); a rate not on screen keeps the stored one.
        let savedRate = CanonicalBusinessEngine.savedOtMultiplierOverride(
            stored: booking.otMultiplierOverride,
            chosen: otMultiplierOverride,
            rateShown: rateShown,
            on: booking.date
        )
        // RULEBOOK 1.160.0 §4.3 `editSlotSave`, as Scheduling: unchanged hours keep the stored slot, times and break.
        var updated: Booking
        if let namedSlot {
            updated = ScheduleBookingEditSave.labourNamedSlot(
                booking,
                slot: namedSlot,
                isBreakRemoved: breakRemoved,
                otMultiplierOverride: savedRate
            )
        } else {
            updated = ScheduleBookingEditSave.labour(
                booking,
                start: start,
                end: end,
                isBreakRemoved: breakRemoved,
                otMultiplierOverride: savedRate,
                openedTimes: openedTimes
            )
        }
        if let moveJob { updated = BookingJobMove.moved(updated, to: moveJob) }
        // RULEBOOK 1.16.0 §5, §9: when the slot, times or job change, leave on that day is ticked or dropped first.
        let asksOnWheels = namedSlot == nil
            && ScheduleBookingEditSave.asksAboutLeave(booking, saved: updated, start: start, end: end)
        let timesChanged = updated.timeSlot != booking.timeSlot
            || updated.workStartTime != booking.workStartTime
            || updated.workEndTime != booking.workEndTime
            || asksOnWheels
            || moveJob != nil
        let rows = timesChanged ? BookingLeaveConflictItems.items(
            for: updated,
            personName: personName,
            holidays: holidayStore.bookings,
            operatives: operativeStore.allOperatives,
            users: userStore.organizationUsers,
            policy: firebaseBackend.payrollPolicy(for: updated.date)
        ) : []
        leaveGate.runSingle(rows: rows, afterDismiss: true) {
            Task {
                let result = await bookingStore.updateBooking(updated, openedAs: booking)
                Feedback.play(result, success: .bookingEdited)
                if case .refused(let message) = result {
                    bookingEditRefusalMessage = BookingNotSavedOnceUncovered.text(message, person: personName, day: booking.date)
                }
            }
        }
    }

    /// True, with "Booking not saved" and why, when the signal went after a job was picked: nothing is written or queued.
    private func refusedMoveWithoutSignal(person: String, day: Date) -> Bool {
        guard !OfflinePolicy.isEnabled(.moveBookingToJob, isOnline: smartCache.isOnline) else { return false }
        bookingEditRefusalMessage = BookingNotSavedOnceUncovered.text(OfflinePolicy.onlineOnlyMessage, person: person, day: day)
        return true
    }

    func saveManagerBookingEdit(
        booking: ManagerSiteBooking,
        start: String,
        end: String,
        breakRemoved: Bool,
        otMultiplierOverride: Double? = nil,
        namedSlot: TimeSlot? = nil,
        openedTimes: (start: String, end: String)? = nil
    ) {
        let personName = userStore.organizationUsers.first { $0.id == booking.userId }?.fullName ?? "This person"
        let moveJob = bookingMoveJob
        bookingMoveJob = nil
        if moveJob != nil, refusedMoveWithoutSignal(person: personName, day: booking.date) { return }
        // RULEBOOK 1.160.0 §4.3 `editSlotSave`, as `saveOperativeBookingEdit`.
        var updated: ManagerSiteBooking
        if let namedSlot {
            updated = ScheduleBookingEditSave.managerSiteNamedSlot(booking, slot: namedSlot, isBreakRemoved: breakRemoved)
        } else {
            updated = ScheduleBookingEditSave.managerSite(
                booking,
                start: start,
                end: end,
                isBreakRemoved: breakRemoved,
                openedTimes: openedTimes
            )
        }
        // RULEBOOK 1.32.0 §25 (review fix r274) `overtimeMultiplierMoveFields`: the manager site booking's rate on
        // screen is kept on every save; a rate equal to the organisation's is removed, never stored.
        updated.otMultiplierOverride = CanonicalBusinessEngine.savedOtMultiplierOverride(
            stored: booking.otMultiplierOverride,
            chosen: otMultiplierOverride,
            rateShown: true,
            on: booking.date
        )
        if let moveJob { updated = BookingJobMove.moved(updated, to: moveJob) }
        let asksOnWheels = namedSlot == nil
            && ScheduleBookingEditSave.asksAboutLeave(booking, saved: updated, start: start, end: end)
        let timesChanged = updated.timeSlot != booking.timeSlot
            || updated.workStartTime != booking.workStartTime
            || updated.workEndTime != booking.workEndTime
            || asksOnWheels
            || moveJob != nil
        let rows = timesChanged ? BookingLeaveConflictItems.items(
            for: updated,
            personName: personName,
            holidays: holidayStore.bookings,
            operatives: operativeStore.allOperatives,
            users: userStore.organizationUsers,
            policy: firebaseBackend.payrollPolicy(for: updated.date)
        ) : []
        leaveGate.runSingle(rows: rows, afterDismiss: true) {
            Task {
                let result = await managerScheduleStore.saveBooking(updated, openedAs: booking)
                Feedback.play(result, success: .bookingEdited)
                if case .refused(let message) = result {
                    bookingEditRefusalMessage = BookingNotSavedOnceUncovered.text(message, person: personName, day: booking.date)
                }
            }
        }
    }
}

/// One "Annual leave" row: the name and slot the rulebook wrote (`dailyOverviewDay` `leaveRows`, RULEBOOK 1.121.3 §6).
struct OnHolidayRowView: View {
    let personName: String
    /// RULEBOOK 1.20.0 §9 `leaveHalfDayLabel`: "Full day", "AM 06:30–10:30", "PM 10:30–14:30". Nil shows only
    /// "Annual leave".
    var slotLabel: String? = nil

    var body: some View {
        HStack(spacing: 10) {
            Text(PlannerUIInitials.from(personName))
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(Color.white)
                .frame(width: 26, height: 26)
                .background(
                    LinearGradient(colors: DailyOverviewInitialsPalette.colors(for: personName), startPoint: .topLeading, endPoint: .bottomTrailing)
                )
                .clipShape(Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(personName)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(ProjectWorksRevampColors.ink)
                Text(slotLabel.map { "Annual leave · \($0)" } ?? "Annual leave")
                    .font(.system(size: 11))
                    .foregroundStyle(ProjectWorksRevampColors.muted)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 6)
    }
}

/// The initials circle's colours on Daily Overview rows (display only), picked from the name.
enum DailyOverviewInitialsPalette {
    static func colors(for name: String) -> [Color] {
        let palettes: [[Color]] = [
            [Color(red: 0.094, green: 0.373, blue: 0.651), Color(red: 0.216, green: 0.541, blue: 0.867)],
            [Color(red: 0.6, green: 0.208, blue: 0.337), Color(red: 0.761, green: 0.333, blue: 0.471)],
            [Color(red: 0.325, green: 0.29, blue: 0.718), Color(red: 0.498, green: 0.467, blue: 0.867)],
            [Color(red: 0.2, green: 0.55, blue: 0.42), Color(red: 0.35, green: 0.72, blue: 0.55)],
        ]
        var hasher = Hasher()
        hasher.combine(name)
        let hash = hasher.finalize()
        let index = ((hash % palettes.count) + palettes.count) % palettes.count
        return palettes[index]
    }
}

/// Date Overview: pick any date (past or future) and see that day's bookings and holidays.
struct HistoricDailyOverviewView: View {
    @State private var selectedDate: Date = {
        let cal = OrganizationRulebookContext.calendar
        return cal.startOfDay(for: Date())
    }()
    @Environment(\.dismiss) private var dismiss
    
    private var minDate: Date {
        OrganizationRulebookContext.calendar.startOfDay(for: OrganizationRulebookContext.calendar.date(byAdding: .year, value: -1, to: Date()) ?? Date())
    }

    private var maxDate: Date {
        OrganizationRulebookContext.calendar.startOfDay(for: OrganizationRulebookContext.calendar.date(byAdding: .year, value: 1, to: Date()) ?? Date())
    }
    
    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Select date")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(ProjectWorksRevampColors.ink)
                    DatePicker("", selection: $selectedDate, in: minDate...maxDate, displayedComponents: .date)
                        .accessibilityIdentifier("historicDailyOverview.datePicker")
                        .environment(\.timeZone, OrganizationRulebookContext.timeZone)
                        .datePickerStyle(.graphical)
                        .tint(ProjectWorksRevampColors.blue)
                }
                .padding(16)
                .appChromeCardContainer()
                .padding(.horizontal, 16)
                .padding(.top, 12)
                
                DailyOverviewView(displayDate: selectedDate)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onOrganizationDayChange { selectedDate = OrganizationDayWatch.shownDay(selectedDate, whenTodayWas: $0) }
            .background(ProjectWorksRevampColors.canvas.ignoresSafeArea())
            .navigationTitle("Date Overview")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("historicDailyOverview.done")
                }
            }
            .appChromeNavigationBarSurface()
        }
    }
}

struct ManagerScheduleRowView: View {
    let booking: ManagerSiteBooking
    @EnvironmentObject var projectStore: ProjectStore
    @EnvironmentObject var userStore: UserStore

    private var locationTitle: String {
        if booking.locationType == .office || booking.locationType == .workingFromHome || booking.locationType == .siteSurvey {
            return booking.locationType.displayName
        }
        guard let id = booking.locationId,
              let p = projectStore.projects.first(where: { $0.id == id }) else { return "Site" }
        return "\(p.jobNumber) \(p.siteName)"
    }

    private var userName: String {
        guard let u = StaffEmailIdentity.account(forUserId: booking.userId, in: userStore.organizationUsers) else {
            return booking.userId
        }
        return u.fullName
    }

    var body: some View {
        HStack {
            Text(booking.scheduleLabel(policy: .default))
                .font(.caption)
                .fontWeight(.semibold)
                .foregroundColor(.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.indigo)
                .cornerRadius(8)
            VStack(alignment: .leading, spacing: 2) {
                Text(userName)
                    .font(.subheadline)
                    .fontWeight(.medium)
                Text(locationTitle)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
        }
        .padding(12)
        .appChromeCardContainer(cornerRadius: 12)
    }
}

/// One "By project" card (RULEBOOK 1.118.0–1.120.0 §6): the rulebook's `jobCards[]` entry — job number and site (or
/// "Unknown job"), "{n} people · {bookedText}", and its person rows in the rulebook's order (labour AM, Full, PM,
/// custom; then managers; then subcontractors; one row per person per job). Layout only.
struct DailyOverviewJobCardView: View {
    let card: CanonicalDailyOverviewDay.JobCard
    var canEditBookings: Bool = false
    /// The stored bookings behind the rows, by id (for "Pending sync").
    var labourBookings: [String: Booking] = [:]
    var managerBookings: [String: ManagerSiteBooking] = [:]
    var onEdit: ((CanonicalDailyOverviewDay.PersonRow) -> Void)?

    var body: some View {
        let smallWorks = card.isSmallWorks
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(smallWorks ? ProjectWorksRevampColors.amberTint : ProjectWorksRevampColors.greenTint)
                        .frame(width: 32, height: 32)
                    Image(systemName: smallWorks ? "hammer.fill" : "folder.fill")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(smallWorks ? ProjectWorksRevampColors.upcomingAmber : ProjectWorksRevampColors.activeGreen)
                }
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(card.jobNumber)
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(smallWorks ? ProjectWorksRevampColors.upcomingAmber : ProjectWorksRevampColors.blue)
                        Text(card.siteName)
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(ProjectWorksRevampColors.ink)
                        if smallWorks {
                            Text("SMALL WORKS")
                                .font(.system(size: 8, weight: .medium))
                                .foregroundStyle(ProjectWorksRevampColors.upcomingAmber)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(ProjectWorksRevampColors.upcomingAmber.opacity(0.18))
                                .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
                        }
                        Spacer(minLength: 0)
                    }
                    // RULEBOOK 1.39.0 `bookedWithOvertimeText`: "60.5h booked (incl. 12h OT × 1.5)".
                    Text("\(card.peopleCount) \(card.peopleCount == 1 ? "person" : "people") · \(card.bookedText)")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(ProjectWorksRevampColors.muted)
                }
            }
            .padding(.bottom, 10)
            Divider().overlay(ProjectWorksRevampColors.border)
                .padding(.bottom, 8)
            ForEach(Array(card.people.enumerated()), id: \.element.id) { idx, row in
                personRowView(row)
                if idx < card.people.count - 1 {
                    Divider().overlay(ProjectWorksRevampColors.border)
                }
            }
        }
    }

    @ViewBuilder
    private func personRowView(_ row: CanonicalDailyOverviewDay.PersonRow) -> some View {
        let isEditable = canEditBookings && onEdit != nil
        // RULEBOOK 1.120.0 §6 (owner decision 8 Dec, item 8): amber only on "OT only" rows (`overtimeColour`).
        let amber = row.overtimeColour
        let content = HStack(alignment: .center, spacing: 9) {
            Text(row.initials)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(Color.white)
                .frame(width: 26, height: 26)
                .background(
                    LinearGradient(colors: DailyOverviewInitialsPalette.colors(for: row.name), startPoint: .topLeading, endPoint: .bottomTrailing)
                )
                .clipShape(Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(row.name)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(ProjectWorksRevampColors.ink)
                    .lineLimit(1)
                // RULEBOOK 1.120.0 §6 (item 2): the row's line in the iPhone's words (`dailyOverviewRowSubtitle`).
                Text(row.subtitle)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(amber ? ProjectWorksRevampColors.upcomingAmber : ProjectWorksRevampColors.activeGreen)
                    .lineLimit(2)
                // RULEBOOK §2: queued offline change not yet confirmed by the server.
                if let id = row.bookingId, row.kind == "operative", let booking = labourBookings[id] {
                    PendingSyncIndicator(booking: booking)
                } else if let id = row.bookingId, row.kind == "manager", let booking = managerBookings[id] {
                    PendingSyncIndicator(managerBooking: booking)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .trailing, spacing: 4) {
                Text(row.pillText)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(amber ? ProjectWorksRevampColors.upcomingAmber : ProjectWorksRevampColors.activeGreen)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(amber ? ProjectWorksRevampColors.upcomingAmber.opacity(0.16) : ProjectWorksRevampColors.greenTint)
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                DailyOverviewTypeChip(kind: DailyOverviewTypeChip.kind(for: row.cell))
            }
            .fixedSize()
            if isEditable {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(ProjectWorksRevampColors.placeholderInk)
            }
        }
        .padding(.vertical, 7)
        .contentShape(Rectangle())

        if isEditable {
            Button {
                onEdit?(row)
            } label: {
                content
            }
            .accessibilityIdentifier("projectBookingCard.projectPersonRow")
            .buttonStyle(.plain)
        } else {
            content
        }
    }
}

/// The Daily Overview Type chip (owner answer 17 Nov: iOS matches web). Its kind is the rulebook's
/// (`scheduleCellHours` → `scheduleCellKind`, RULEBOOK 1.37.0 §21) and its words are `JOB_SCHEDULE_LEGEND`
/// (Standard / Std + OT / OT only / Half day). Display only: the kind comes with each `dailyOverviewDay` row.
struct DailyOverviewTypeChip: View {
    struct Kind: Equatable {
        /// standard, split, otOnly or halfDay (`scheduleCellKind.tone`).
        let tone: String
        let label: String
    }

    let kind: Kind

    /// The chip for a row's tile kind (`dailyOverviewDay` person row `cell`, `scheduleCellKind`).
    static func kind(for cell: CanonicalDailyOverviewDay.Cell) -> Kind {
        Kind(tone: cell.tone, label: label(forTone: cell.tone))
    }

    /// `JOB_SCHEDULE_LEGEND` = Standard, Std + OT, OT only, Ann. leave, Half day (the web chip's words).
    static func label(forTone tone: String) -> String {
        let legend = CanonicalBusinessEngine.constant("JOB_SCHEDULE_LEGEND", as: [String].self)
            ?? ["Standard", "Std + OT", "OT only", "Ann. leave", "Half day"]
        let index: Int
        switch tone {
        case "split": index = 1
        case "otOnly": index = 2
        case "halfDay": index = 4
        default: index = 0
        }
        return legend.indices.contains(index) ? legend[index] : "Standard"
    }

    private var tint: Color {
        switch kind.tone {
        case "otOnly": return ProjectWorksRevampColors.upcomingAmber
        case "halfDay": return ProjectWorksRevampColors.muted
        default: return PPColor.brand
        }
    }

    var body: some View {
        Text(kind.label)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(tint.opacity(0.12)))
            .accessibilityLabel("Type \(kind.label)")
    }
}

private extension View {
    /// White (dark: raised grey) rounded card on the Daily overview's light sheet.
    func ppDailyOverviewCard() -> some View {
        background(PPColor.card, in: RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
    }
}
