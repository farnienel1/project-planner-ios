//
//  BookLabourFlowView.swift
//  Project Planner
//
//  Multi-step flow: pick an unbooked person, then book to Other / Projects / Small works.
//

import SwiftUI
import FirebaseAuth

struct BookLabourCandidate: Identifiable {
    var id: String { user.id }
    let user: AppUser
    let linkedOperative: Operative?
    /// When true, project bookings use `Booking` + operative id; when false, use `ManagerSiteBooking`.
    let usesOperativeProjectBookings: Bool
    /// With no catalogue row: the account itself under its users id, when the rulebook counts it
    /// (`AccountLabourBooking.bookingOperative`, `bookingIdsForAccount`). Nil otherwise.
    var accountBookingOperative: Operative? = nil
    /// RULEBOOK 1.60.0 (owner report 17 Nov): set when this person is listed for "Half-day unbooked"
    /// (`leaveCoverageRows` `leave_cover`), with the uncovered time to prefill custom hours. Nil for an unbooked person.
    var leaveCover: Warning.AnnualLeaveWarningDetails? = nil

    var displayName: String {
        user.fullName.isEmpty ? user.email : user.fullName
    }

    /// The level labels on the person's row (`personRoleChips`): one for an operative, also with the manager switch on.
    var roleChips: [String] {
        if let chips = CanonicalBusinessEngine.personRoleChips(user.permissionSubject) { return chips }
        if user.permissions.operativeMode { return ["Operative"] }
        var chips: [String] = []
        if user.permissions.manager { chips.append("Manager") }
        if user.permissions.adminAccess { chips.append("Admin") }
        if chips.isEmpty { chips.append("User") }
        return chips
    }

    /// Trade line for operative-linked users (matches book-labour HTML chip).
    var tradeDisplayString: String? {
        let userTrade = StaffTradeType.displayLabel(presetRaw: user.tradeTypePreset, custom: user.tradeTypeCustom)
        let normalizedUserTrade = userTrade.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalizedUserTrade != "—", !normalizedUserTrade.isEmpty {
            return normalizedUserTrade
        }
        guard let op = linkedOperative else { return nil }
        let label = StaffTradeType.displayLabel(presetRaw: op.tradeTypePreset, custom: op.tradeTypeCustom)
        let t = label.trimmingCharacters(in: .whitespacesAndNewlines)
        return t == "—" || t.isEmpty ? nil : t
    }

    /// The labour-booking person: the catalogue row the rulebook row names, else (an operative-level account with a
    /// login but no Operatives-list row) the account itself, booked under its users id as web Book labour does (#262;
    /// the rulebook counts it, `bookingIdsForAccount`). Owner decision 4 Nov "Judgement call in #262", kept 6 Nov.
    var bookingOperative: Operative? {
        if let linkedOperative { return linkedOperative }
        guard usesOperativeProjectBookings else { return nil }
        return accountBookingOperative
    }

    /// The catalogue row an `unbookedLabourRowsOnDay` row's `operativeId` names (stored id, compared without case, as
    /// web's `linkedOperativeFor`). A users id names no row. A non-UUID document id is matched too, so a person with a
    /// catalogue row is never booked under their users id instead.
    static func catalogueRow(forRowOperativeId rowOperativeId: String, in operatives: [Operative]) -> Operative? {
        let stored = rowOperativeId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stored.isEmpty else { return nil }
        return operatives.first {
            Booking.operativeMatchKey(for: $0.id).caseInsensitiveCompare(stored) == .orderedSame
                || $0.documentId.caseInsensitiveCompare(stored) == .orderedSame
        }
    }

}

struct BookLabourFlowView: View {
    /// The day this page was opened for, kept for as long as it is open: the page behind it moves on at midnight
    /// (`OrganizationDayWatch`), the booking being made does not.
    @State private var bookDate: Date
    /// User ids from an unbooked-labour warning — always listed first so the flow
    /// opened from Warnings is never empty for the people on that card.
    var focusedUserIds: [String] = []
    /// Daily Overview already has a navigation stack. A second stack inside a cover
    /// crashes when Close is tapped, because both stacks fight over the same gesture.
    var embedsNavigationStack: Bool = true

    init(bookDate: Date, focusedUserIds: [String] = [], embedsNavigationStack: Bool = true) {
        _bookDate = State(initialValue: bookDate)
        self.focusedUserIds = focusedUserIds
        self.embedsNavigationStack = embedsNavigationStack
    }

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var appSettings: AppSettingsStore
    @EnvironmentObject var bookingStore: BookingStore
    @EnvironmentObject var projectStore: ProjectStore
    @EnvironmentObject var operativeStore: OperativeStore
    @EnvironmentObject var userStore: UserStore
    @EnvironmentObject var holidayStore: HolidayStore
    /// RULEBOOK 1.120.0 §5: redraw when the region's bank holidays load (nobody is unbooked on one).
    @ObservedObject private var bankHolidayService = BankHolidayService.shared
    @EnvironmentObject var managerScheduleStore: ManagerScheduleStore
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    @EnvironmentObject var notificationService: NotificationService

    @State private var phase: Phase = .pickPerson
    @State private var errorBanner: String?
    /// Why a new booking was refused. Held until nothing covers the page: a refusal can come while the conflict list of
    /// the same save is still closing (`BookingNotSavedOnceUncovered`).
    @State private var refusedMessage: String?
    /// RULEBOOK 1.16.0 `bookingLeaveConflicts`: annual leave on the day is ticked or dropped before booking.
    @StateObject private var leaveGate = BookingConflictGate()
    @State private var isSaving = false
    @State private var projectListSearchText = ""
    @State private var operativeDraftByProjectId: [UUID: OperativeRectifyDraft] = [:]
    @State private var isMultiSelectMode = false
    @State private var selectedPersonIds: Set<String> = []
    @State private var bookingParty: [BookLabourCandidate] = []
    /// `customHoursBreakWarning` (RULEBOOK 1.13.0 §8): the confirm step before saving custom hours over the unpaid break.
    @State private var breakWarningPrompt: BreakWarningPrompt?
    /// Memo for `candidates` (a reference, so filling it never redraws the view).
    @State private var candidateCache = BookLabourCandidateCache()
    /// Memo for `multiPersonBlocks` (a reference, so filling it never redraws the view).
    @State private var multiPersonBlockCache = MultiPersonBlockCache()

    private struct BreakWarningPrompt {
        let message: String
        let onConfirm: () -> Void
    }

    /// RULEBOOK §1: one business time zone. Booking days are organisation-zone midnights (the day keys every
    /// reader uses), never the phone's midnight (launch data audit #1).
    private let calendar = OrganizationRulebookContext.calendar

    private struct OperativeRectifyDraft {
        var startMinutes: Int
        var endMinutes: Int
        var breakRemoved: Bool
        var timeSlot: TimeSlot = .customHours
    }

    private var day: Date { calendar.startOfDay(for: bookDate) }

    /// RULEBOOK 1.13.1 §4.3 `allowedTimeSlotsOnDay`: FULL DAY / AM / PM on weekdays only; Saturday and Sunday are custom.
    private var offeredSlots: [RulebookBookingSlot] { CanonicalBusinessEngine.allowedTimeSlots(on: day) }

    private func managerSlotOffered(_ slot: ManagerTimeSlot) -> Bool {
        switch slot {
        case .fullDay: return offeredSlots.contains(.fullDay)
        case .morning: return offeredSlots.contains(.am)
        case .afternoon: return offeredSlots.contains(.pm)
        case .customHours: return offeredSlots.contains(.custom)
        }
    }

    /// Runs `save` after the `customHoursBreakWarning` confirm when the hours cover the unpaid break with it on.
    private func confirmingBreakWarning(start: String, end: String, breakRemoved: Bool, _ save: @escaping () -> Void) {
        if let message = CanonicalBusinessEngine.customHoursBreakWarning(
            on: day,
            policy: dayPayrollPolicy,
            workStartTime: start,
            workEndTime: end,
            isBreakRemoved: breakRemoved
        ) {
            // Feedback: the break prompt plays `warningShown`; the conflict list of the same save does not play it again.
            breakWarningPrompt = BreakWarningPrompt(message: message, onConfirm: { [leaveGate] in
                leaveGate.skipsWarningHaptic = true
                save()
                leaveGate.skipsWarningHaptic = false
            })
            Feedback.play(.warningShown)
        } else {
            save()
        }
    }

    private var scheduleOptions: MyScheduleOptions { appSettings.settings.myScheduleOptions }

    private var payrollTimePolicy: OrgPayrollTimePolicy {
        firebaseBackend.currentOrganization?.settings.payrollTimePolicy ?? .default
    }

    private var dayPayrollPolicy: OrgPayrollTimePolicy {
        firebaseBackend.payrollPolicy(for: day)
    }

    private var canBookStandardDayWindow: Bool {
        let p = dayPayrollPolicy
        let timeline = PayrollTimePolicyCatalog.timelinePolicy(for: day, policy: p)
        if timeline.allHoursAtMultiplier { return true }
        guard let s = timeline.standardWindowStartMinutes,
              let e = timeline.standardWindowEndMinutes else { return false }
        return e > s
    }

    private var liveProjects: [Project] {
        // RULEBOOK 1.21.1 §21 `bookableJobs`: visible, not inactive, `canWriteBooking`; job dates never checked.
        WorkAccess.bookableWorks(
            from: projectStore.projects + projectStore.smallWorks,
            catalogue: .projects,
            userStore: userStore,
            operativeStore: operativeStore,
            bookingStore: bookingStore,
            managerBookings: managerScheduleStore.managerSiteBookings,
            taskStore: nil
        )
    }

    private var liveSmallWorks: [Project] {
        // RULEBOOK 1.21.1 §21 `bookableJobs`: visible, not inactive, `canWriteBooking`; job dates never checked.
        WorkAccess.bookableWorks(
            from: projectStore.projects + projectStore.smallWorks,
            catalogue: .smallWorks,
            userStore: userStore,
            operativeStore: operativeStore,
            bookingStore: bookingStore,
            managerBookings: managerScheduleStore.managerSiteBookings,
            taskStore: nil
        )
    }

    enum ManagerSlotReturn: Hashable {
        case other
        case projectList(smallWorks: Bool)
    }

    enum Phase {
        case pickPerson
        case pickDestination(BookLabourCandidate)
        case pickOtherLocation(BookLabourCandidate)
        case pickProject(BookLabourCandidate, smallWorks: Bool)
        case pickSlotManager(
            BookLabourCandidate,
            locationType: ManagerLocationType,
            locationId: UUID?,
            customLocationName: String?,
            returnRoute: ManagerSlotReturn
        )
        case pickSlotOperative(BookLabourCandidate, project: Project)
        case pickCustomManager(
            BookLabourCandidate,
            locationType: ManagerLocationType,
            locationId: UUID?,
            customLocationName: String?,
            returnRoute: ManagerSlotReturn
        )
        case pickCustomOperative(BookLabourCandidate, project: Project)

        /// The same step, standing on another person of the party.
        func standing(on person: BookLabourCandidate) -> Phase {
            switch self {
            case .pickPerson: return .pickPerson
            case .pickDestination: return .pickDestination(person)
            case .pickOtherLocation: return .pickOtherLocation(person)
            case .pickProject(_, let smallWorks): return .pickProject(person, smallWorks: smallWorks)
            case .pickSlotManager(_, let type, let id, let name, let route):
                return .pickSlotManager(person, locationType: type, locationId: id, customLocationName: name, returnRoute: route)
            case .pickSlotOperative(_, let project): return .pickSlotOperative(person, project: project)
            case .pickCustomManager(_, let type, let id, let name, let route):
                return .pickCustomManager(person, locationType: type, locationId: id, customLocationName: name, returnRoute: route)
            case .pickCustomOperative(_, let project): return .pickCustomOperative(person, project: project)
            }
        }
    }

    private enum BookToTab: Hashable {
        case other, projects, smallWorks
    }

    var body: some View {
        // RULEBOOK §2 `canScheduleOperatives`: an operative never gets into Book labour, whatever way in. Until the
        // signed-in user is known, show loading rather than deciding.
        if userStore.displayUser == nil {
            gateScreen { ProgressView() }
        } else if !userStore.canOpenJobScheduling() {
            gateScreen {
                ContentUnavailableView(
                    JobSchedulingAccessCopy.noAccessTitle,
                    systemImage: "lock.fill",
                    description: Text(JobSchedulingAccessCopy.noAccessMessage)
                )
            }
        } else if embedsNavigationStack {
            NavigationStack { bookFlowRoot }
        } else {
            bookFlowRoot
        }
    }

    /// The loading / no-access screen: inside its own navigation stack with a Close button when this view was opened
    /// full screen (`embedsNavigationStack`); otherwise the parent stack's Back button is there already.
    @ViewBuilder
    private func gateScreen<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        if embedsNavigationStack {
            NavigationStack {
                gateScreenPage(content)
                    .navigationTitle("Book labour")
                    .navigationBarTitleDisplayMode(.inline)
                    .ppNavyNavigationBar()
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Close") { dismiss() }
                                .accessibilityIdentifier("bookLabour.noAccess.close")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(.white)
                        }
                    }
            }
        } else {
            gateScreenPage(content)
                .navigationTitle("Book labour")
                .navigationBarTitleDisplayMode(.inline)
                .ppNavyNavigationBar()
        }
    }

    /// The gate's content in the Book labour frame (navy band with the day over the content sheet; UI only).
    private func gateScreenPage<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        bookLabourStatePage(content)
            .background(PPColor.page.ignoresSafeArea())
    }

    private var isAtRootPhase: Bool {
        if case .pickPerson = phase { return true }
        return false
    }

    private var isCustomHoursPhase: Bool {
        switch phase {
        case .pickCustomManager, .pickCustomOperative: return true
        default: return false
        }
    }

    private var bookFlowRoot: some View {
        phaseContent
            .background(PPColor.page.ignoresSafeArea())
            .navigationTitle(isCustomHoursPhase ? "Custom hours" : "Book labour")
            .navigationBarTitleDisplayMode(.inline)
            .ppNavyNavigationBar()
            .toolbar {
                if !isCustomHoursPhase {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(isAtRootPhase ? "Close" : "Back") {
                            if isAtRootPhase {
                                dismiss()
                            } else {
                                goBack()
                            }
                        }
                            .accessibilityIdentifier("bookLabourFlow.close")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.white)
                    }
                }
            }
            .bookingConflictSheet(leaveGate)
            .alert("Could not book", isPresented: Binding(
                get: { errorBanner != nil },
                set: { if !$0 { errorBanner = nil } }
            )) {
                Button("OK") { errorBanner = nil }
                    .accessibilityIdentifier("bookLabourFlow.ok")
            } message: {
                Text(errorBanner ?? "")
            }
            .bookingNotSavedAlert(
                $refusedMessage,
                screenCovered: leaveGate.pending != nil || errorBanner != nil || breakWarningPrompt != nil,
                title: "Could not book"
            )
            .alert("Unpaid break", isPresented: Binding(
                get: { breakWarningPrompt != nil },
                set: { if !$0 { breakWarningPrompt = nil } }
            )) {
                Button("Go back", role: .cancel) { breakWarningPrompt = nil }
                    .accessibilityIdentifier("bookLabourFlow.breakWarning.back")
                Button("Save anyway") {
                    let run = breakWarningPrompt?.onConfirm
                    breakWarningPrompt = nil
                    run?()
                }
                    .accessibilityIdentifier("bookLabourFlow.breakWarning.save")
            } message: {
                Text(breakWarningPrompt?.message ?? "")
            }
    }

    @ViewBuilder
    private var phaseContent: some View {
        switch phase {
        case .pickPerson:
            pickPersonView
        case .pickDestination(let person):
            pickDestinationView(person: person)
        case .pickOtherLocation(let person):
            pickOtherLocationView(person: person)
        case .pickProject(let person, let smallWorks):
            pickProjectListView(person: person, smallWorks: smallWorks)
        case .pickSlotManager(let person, let locType, let locId, let customName, let back):
            pickSlotManagerView(
                person: person,
                locationType: locType,
                locationId: locId,
                customLocationName: customName,
                returnRoute: back
            )
        case .pickSlotOperative(let person, let project):
            pickSlotOperativeView(person: person, project: project)
        case .pickCustomManager(let person, let locType, let locId, let customName, _):
            pickCustomManagerHoursView(
                person: person,
                locationType: locType,
                locationId: locId,
                customLocationName: customName
            )
        case .pickCustomOperative(let person, let project):
            pickCustomOperativeHoursView(person: person, project: project)
        }
    }

    private func goBack() {
        switch phase {
        case .pickPerson:
            break
        case .pickDestination:
            phase = .pickPerson
        case .pickOtherLocation(let p):
            phase = .pickDestination(p)
        case .pickProject(let p, _):
            projectListSearchText = ""
            phase = .pickDestination(p)
        case .pickSlotManager(let p, _, _, _, let back):
            switch back {
            case .other:
                phase = .pickOtherLocation(p)
            case .projectList(let smallWorks):
                phase = .pickProject(p, smallWorks: smallWorks)
            }
        case .pickSlotOperative(let p, let project):
            phase = .pickProject(p, smallWorks: project.isSmallWorksDocument)
        case .pickCustomManager(let p, let locType, let locId, let customName, let back):
            phase = .pickSlotManager(
                p,
                locationType: locType,
                locationId: locId,
                customLocationName: customName,
                returnRoute: back
            )
        case .pickCustomOperative(let p, let project):
            phase = .pickSlotOperative(p, project: project)
        }
    }

    // MARK: - Step 1: People

    /// The unbooked people for the day (`unbookedLabourRowsOnDay`), built once per data version. The list body reads
    /// this for every row; rebuilding it on each read ran the packed script once per row on every tap, so selection
    /// lagged and needed several taps (owner report after 1.16.0).
    private var candidates: [BookLabourCandidate] {
        let detection = firebaseBackend.currentOrganization?.settings.warningDetection ?? .default
        let key = BookLabourCandidateCache.Key(
            day: day,
            policy: dayPayrollPolicy,
            detection: detection,
            focusedUserIds: focusedUserIds,
            users: RulebookRosterSnapshot.revision,
            usersCount: userStore.organizationUsers.count,
            operatives: operativeStore.revision,
            bookings: bookingStore.revision,
            managerBookings: managerScheduleStore.revision,
            holidays: holidayStore.revision,
            bankHolidays: OrganizationBankHolidays.revision,
            timeZone: OrganizationRulebookContext.timeZoneIdentifier
        )
        if let cached = candidateCache.value, candidateCache.key == key { return cached }
        let built = buildCandidates()
        candidateCache.key = key
        candidateCache.value = built
        return built
    }

    private var bookFlowDayLine: String {
        day.formatted(Date.FormatStyle(timeZone: OrganizationRulebookContext.timeZone).weekday(.wide).day().month(.abbreviated))
    }

    private var unbookedCount: Int { candidates.count }

    /// The viewer's warning scope (`warningScopeFor`, the same one Warnings uses) can list unbooked labour.
    private var viewerScopeListsUnbookedLabour: Bool {
        let scope = WarningScopeSupport.scope(
            bookings: bookingStore.bookings,
            managerBookings: managerScheduleStore.managerSiteBookings,
            users: userStore.organizationUsers,
            operatives: operativeStore.allOperatives
        )
        return CanonicalBusinessEngine.warningScopeListsUnbookedLabour(scope)
    }

    private var pickPersonView: some View {
        Group {
            if JobAccessContext.viewerPending {
                // Review of #242: the signed-in person's profile has not loaded, so their team is not known yet — a
                // loading state, never "Everyone is booked" or "no access".
                bookLabourStatePage {
                    if SmartCacheService.lastKnownOnline {
                        ProgressView(JobAccessContext.viewerPendingMessage(isOnline: true))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 40)
                    } else {
                        ContentUnavailableView(
                            JobAccessContext.viewerPendingMessage(isOnline: false),
                            systemImage: "wifi.slash"
                        )
                    }
                }
            } else if candidates.isEmpty && !viewerScopeListsUnbookedLabour {
                // RULEBOOK 1.31.0 §5 (web #262 `bookLabourListPhase` `noAccess`): a viewer whose warning scope cannot
                // list unbooked labour is told so — never "Everyone is booked".
                bookLabourStatePage {
                    ContentUnavailableView(
                        BookLabourCopy.noAccessTitle,
                        systemImage: "eye.slash",
                        description: Text(BookLabourCopy.noAccessMessage)
                    )
                }
            } else if candidates.isEmpty {
                bookLabourStatePage {
                    ContentUnavailableView(
                        "Everyone is booked",
                        systemImage: "checkmark.circle",
                        description: Text("No unbooked team members for this day.")
                    )
                }
            } else {
                bookLabourPage(stats: personBandStats) {
                    personListCard
                    Text(isMultiSelectMode
                         ? "Tick everyone to book, then Continue."
                         : "Tap anywhere on a row to choose where to book them.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                }
                .safeAreaInset(edge: .bottom) {
                    if isMultiSelectMode {
                        personContinueBar
                    }
                }
            }
        }
    }

    // MARK: Step 1 look (UI only, web #489 "Book labour: restyle the page")
    //
    // Display only: the counts come from `candidates`, the list this screen already builds; every tap runs the same
    // code as before (toggle a tick, `beginBooking`, the multi-select toggle), and Continue keeps its conditions.

    /// "N unbooked" and, when anyone is listed for leave cover, "N half-day unbooked" (web band `StatRow`).
    private var personBandStats: [PPStatItem] {
        let coverCount = candidates.filter { $0.leaveCover != nil }.count
        var items = [
            PPStatItem(id: "unbooked", value: "\(unbookedCount)", label: "unbooked", tint: PPFamily.alert.top),
        ]
        if coverCount > 0 {
            items.append(PPStatItem(id: "halfDay", value: "\(coverCount)", label: "half-day unbooked", tint: PPColor.warningAmber))
        }
        return items
    }

    private var candidateIds: [String] { candidates.map(\.id) }

    private var personListCard: some View {
        bookLabourCard {
            personListHeader
            VStack(spacing: 0) {
                ForEach(Array(candidates.enumerated()), id: \.element.id) { idx, person in
                    personRow(person)
                    if idx < candidates.count - 1 {
                        Divider().overlay(ProjectWorksRevampColors.border)
                    }
                }
            }
        }
    }

    private var personListHeader: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(isMultiSelectMode ? "Select people" : "Select a person")
                    .font(.headline)
                    .foregroundStyle(.primary)
                Text("\(bookFlowDayLine) · \(unbookedCount) unbooked")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if isMultiSelectMode {
                selectAllButton
            }
            multiSelectToggleButton
        }
    }

    /// "Select all" ticks exactly the listed people; with everyone ticked it reads "Clear" and clears the ticks.
    private var selectAllButton: some View {
        let allTicked = BookLabourSelection.allSelected(candidateIds: candidateIds, selected: selectedPersonIds)
        return Button {
            selectedPersonIds = BookLabourSelection.afterSelectAll(candidateIds: candidateIds, selected: selectedPersonIds)
        } label: {
            Text(allTicked ? "Clear" : "Select all")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(PPColor.brand)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(PPColor.brand.opacity(0.12), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("bookLabourFlow.selectAll")
    }

    private var multiSelectToggleButton: some View {
        Button {
            isMultiSelectMode.toggle()
            if !isMultiSelectMode {
                selectedPersonIds.removeAll()
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: isMultiSelectMode ? "checkmark.circle.fill" : "checkmark.circle")
                    .font(.footnote.weight(.semibold))
                Text(isMultiSelectMode ? "Multi-select on" : "Multi-select")
                    .font(.footnote.weight(.semibold))
            }
            .foregroundStyle(isMultiSelectMode ? Color.white : PPColor.brand)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(isMultiSelectMode ? AnyShapeStyle(PPBookingColor.primaryGradient) : AnyShapeStyle(PPColor.brand.opacity(0.12)), in: Capsule())
        }
        .accessibilityIdentifier("bookLabourFlow.button")
        .buttonStyle(.plain)
        .accessibilityLabel(isMultiSelectMode ? "Turn off multi-select" : "Multi-select")
    }

    private func personRow(_ person: BookLabourCandidate) -> some View {
        let isTicked = selectedPersonIds.contains(person.id)
        return Button {
            if isMultiSelectMode {
                if selectedPersonIds.contains(person.id) {
                    selectedPersonIds.remove(person.id)
                } else {
                    selectedPersonIds.insert(person.id)
                }
            } else {
                beginBooking(people: [person])
            }
        } label: {
            personRowLabel(person, isTicked: isTicked)
        }
        .accessibilityIdentifier("bookLabourFlow.row.\(person.id)")
        .accessibilityAddTraits(isMultiSelectMode && isTicked ? .isSelected : [])
        .buttonStyle(.plain)
    }

    private func personRowLabel(_ person: BookLabourCandidate, isTicked: Bool) -> some View {
        HStack(spacing: 12) {
            if isMultiSelectMode {
                Image(systemName: isTicked ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isTicked ? PPColor.brand : Color.secondary)
            }
            bookLabourAvatar(initials: PlannerUIInitials.from(person.displayName), isOperative: person.user.permissions.operativeMode)
            VStack(alignment: .leading, spacing: 3) {
                Text(person.displayName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                BookLabourRoleChipRow(person: person)
                if let cover = person.leaveCover {
                    Text("\(cover.leaveLabel ?? "") annual leave · book the \(cover.workingLabel)"
                         + (cover.gapStart.flatMap { s in cover.gapEnd.map { " \(s)–\($0)" } } ?? ""))
                        .font(.caption)
                        .foregroundStyle(PPChipTone.amber.ink)
                }
            }
            Spacer(minLength: 4)
            PPChip(text: person.leaveCover != nil ? "Half-day unbooked" : "Unbooked",
                   tone: person.leaveCover != nil ? .amber : .red)
            if !isMultiSelectMode {
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    /// Pinned to the foot of the list while multi-select is on: who is selected, any multi-person block, and Continue
    /// (disabled exactly as before: nobody ticked, the check did not answer, or someone is already booked that day).
    private var personContinueBar: some View {
        let selectedPeople = candidates.filter { selectedPersonIds.contains($0.id) }
        let blocks = multiPersonBlocks(for: selectedPeople)
        return PPBottomActionBar(
            title: selectedPersonIds.isEmpty ? "Continue" : "Continue · \(selectedPersonIds.count)",
            isEnabled: !(selectedPersonIds.isEmpty || blocks?.isEmpty != true),
            accessibilityIdentifier: "bookLabourFlow.continue",
            action: {
                guard let blocks, blocks.isEmpty else { return }
                beginBooking(people: selectedPeople)
            }
        ) {
            VStack(alignment: .leading, spacing: 8) {
                Text(selectedPersonIds.isEmpty ? "No one selected" : "\(selectedPersonIds.count) selected")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let blocks, !blocks.isEmpty {
                    MultiPersonBookingBlocksView(blocks: blocks) { personKey in
                        selectedPersonIds.remove(personKey)
                    }
                } else if blocks == nil {
                    Text("Couldn't check who is already booked — try again.")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.red)
                }
            }
        }
    }

    // MARK: Page frame (UI only)

    /// Navy band (the day, and figures when given) over the light content sheet, as the other booking screens.
    private func bookLabourPage<Content: View>(
        stats: [PPStatItem] = [],
        @ViewBuilder content: () -> Content
    ) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                bookLabourBand(stats: stats)
                VStack(alignment: .leading, spacing: 16) {
                    content()
                }
                .padding(.top, 14)
                .padding(.bottom, 18)
                .ppContentSheet()
            }
        }
        .scrollIndicators(.hidden)
    }

    /// A loading / empty / no-access state in the same frame as the list: the navy band with the day over the content
    /// sheet, the state centred in a white card (UI only).
    private func bookLabourStatePage<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        bookLabourPage {
            bookLabourCard {
                content()
                    .frame(maxWidth: .infinity, minHeight: 220)
            }
        }
    }

    private func bookLabourBand(stats: [PPStatItem]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            PPNavyPageTitle(title: bookFlowDayLine)
            if !stats.isEmpty {
                PPStatRow(items: stats)
            }
        }
        .padding(.horizontal, PPMetrics.screenGutter)
        .padding(.top, 8)
        .padding(.bottom, PPMetrics.headerBottomPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .ppNavyHeader()
    }

    /// A white card with a hairline border; an optional small title sits inside it.
    private func bookLabourCard<Content: View>(
        title: String? = nil,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let title {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(.primary)
            }
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(PPColor.card, in: RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous)
                .stroke(PPBookingColor.cardBorder, lineWidth: 0.5)
        )
    }

    private func beginBooking(people: [BookLabourCandidate]) {
        guard let first = people.first else { return }
        bookingParty = people
        phase = .pickDestination(first)
    }

    private func activeParty(fallback: BookLabourCandidate) -> [BookLabourCandidate] {
        bookingParty.isEmpty ? [fallback] : bookingParty
    }

    /// After a press that was refused for some of the party: only they stay picked, on the same step and with the hours
    /// chosen. Whoever was booked, or is kept on this phone to be sent later, is off it, so the next press never books
    /// them twice.
    private func keepOnlyInParty(_ refused: [BookLabourCandidate]) {
        guard let first = refused.first, bookingParty.count > 1 else { return }
        // The hours on screen can be the opening ones, worked out for the person the page stood on: they stay too.
        if case .pickSlotOperative(let person, let project) = phase, let op = person.bookingOperative {
            setOperativeDraft(for: project.id, draft: operativeDraft(for: project.id, operativeId: op.id))
        }
        bookingParty = refused
        if isMultiSelectMode { selectedPersonIds = Set(refused.map(\.id)) }
        phase = phase.standing(on: first)
    }

    /// RULEBOOK 1.60.0 (owner report 17 Nov): a party listed for "Half-day unbooked" with one shared gap is
    /// booked straight into custom hours, prefilled with that gap (web `leaveCoverBookingHours`). Nil otherwise.
    private var partyLeaveCoverGap: (start: String, end: String)? {
        guard let first = bookingParty.first?.leaveCover, let start = first.gapStart, let end = first.gapEnd else { return nil }
        let shared = bookingParty.allSatisfy { $0.leaveCover?.gapStart == start && $0.leaveCover?.gapEnd == end }
        return shared ? (start, end) : nil
    }

    /// RULEBOOK 1.60.0 §5 (owner request 17 Nov): with more than one person ticked, everyone who already has hours
    /// booked on this day (`multiPersonBookingBlocks`). Nil when the script did not answer (Continue then refuses).
    private func multiPersonBlocks(for people: [BookLabourCandidate]) -> [RulebookMultiPersonBlock]? {
        guard people.count > 1 else { return [] }
        // Memoised per selection and data version (the body reads this on every redraw).
        let cacheKey = [
            people.map(\.id).sorted().joined(separator: ","),
            CanonicalBusinessEngine.bookingDayKey(day),
            "\(bookingStore.revision)", "\(managerScheduleStore.revision)",
            "\(operativeStore.revision)", "\(userStore.organizationUsers.count)", "\(RulebookRosterSnapshot.revision)",
        ].joined(separator: "|")
        if multiPersonBlockCache.key == cacheKey { return multiPersonBlockCache.value }
        let value = computeMultiPersonBlocks(for: people)
        multiPersonBlockCache.key = cacheKey
        multiPersonBlockCache.value = value
        return value
    }

    private func computeMultiPersonBlocks(for people: [BookLabourCandidate]) -> [RulebookMultiPersonBlock]? {
        let key = CanonicalBusinessEngine.bookingDayKey(day)
        let users = userStore.organizationUsers
        let operatives = operativeStore.allOperatives
        return CanonicalBusinessEngine.multiPersonBookingBlocks(
            people: people.map {
                RulebookMultiPersonSelection(
                    personKey: $0.id,
                    name: $0.displayName,
                    ids: MultiPersonBookingCheck.ids(forUserId: $0.user.id, users: users, operatives: operatives)
                        + ($0.bookingOperative.map { [Booking.operativeMatchKey(for: $0.id)] } ?? [])
                )
            },
            dayKeys: [key],
            bookings: MultiPersonBookingCheck.bookings(
                operativeBookings: bookingStore.bookings,
                managerBookings: managerScheduleStore.managerSiteBookings,
                dayKeys: [key]
            )
        )
    }

    /// RULEBOOK 1.32.0 §2 `canBookOtherLocationsFor(viewer, personUserIds)`: Office / Working from home / Site survey /
    /// the custom items only when the viewer may book every person in the party there (admins anyone, a manager only
    /// themself, operatives never), so a save is never refused after the fact. Jobs stay `bookableJobs`.
    private func viewerMayBookOtherLocations(for people: [BookLabourCandidate]) -> Bool {
        CanonicalBusinessEngine.canBookOtherLocationsFor(
            userStore.displayJobAccessViewer,
            personUserIds: people.map(\.user.id)
        )
    }

    // MARK: - Step 2: Destination type

    private func pickDestinationView(person: BookLabourCandidate) -> some View {
        let people = activeParty(fallback: person)
        let otherAllowed = viewerMayBookOtherLocations(for: people)
        let otherEnabled = otherAllowed && !scheduleOptions.enabledScheduleLocationPicks().isEmpty
        return bookLabourPage {
            bookLabourPersonSummaryCard(people: people)
            bookLabourBookToSelector(
                otherEnabled: otherEnabled,
                selected: nil,
                onOther: {
                    guard otherEnabled else { return }
                    phase = .pickOtherLocation(person)
                },
                onProjects: {
                    projectListSearchText = ""
                    phase = .pickProject(person, smallWorks: false)
                },
                onSmallWorks: {
                    projectListSearchText = ""
                    phase = .pickProject(person, smallWorks: true)
                }
            )
            if otherAllowed && scheduleOptions.enabledScheduleLocationPicks().isEmpty {
                Text("Enable at least one location under App & account → General → My schedule to use Other.")
                    .font(.system(size: 11))
                    .foregroundStyle(ProjectWorksRevampColors.muted)
                    .padding(.horizontal, 4)
            } else if !otherAllowed {
                Text("Other is only available when every selected person can be booked to office / WFH locations.")
                    .font(.system(size: 11))
                    .foregroundStyle(ProjectWorksRevampColors.muted)
                    .padding(.horizontal, 4)
            }
        }
    }

    // MARK: - Other locations

    private func pickOtherLocationView(person: BookLabourCandidate) -> some View {
        // RULEBOOK 1.32.0 §2: no non-job place is listed unless `canBookOtherLocationsFor` allows the whole party.
        let picks = viewerMayBookOtherLocations(for: activeParty(fallback: person))
            ? scheduleOptions.enabledScheduleLocationPicks()
            : []
        return Group {
            if picks.isEmpty {
                ContentUnavailableView(
                    "No locations",
                    systemImage: "slider.horizontal.3",
                    description: Text("Configure My schedule under General in app settings.")
                )
            } else {
                bookLabourPage {
                    bookLabourPersonSummaryCard(people: activeParty(fallback: person))
                    bookLabourBookToSelector(
                        otherEnabled: true,
                        selected: .other,
                        onOther: {},
                        onProjects: {
                            projectListSearchText = ""
                            phase = .pickProject(person, smallWorks: false)
                        },
                        onSmallWorks: {
                            projectListSearchText = ""
                            phase = .pickProject(person, smallWorks: true)
                        }
                    )
                    bookLabourSectionLabel("Select location")
                    VStack(spacing: 0) {
                        ForEach(Array(picks.enumerated()), id: \.offset) { idx, pick in
                            Button {
                                if partyLeaveCoverGap != nil {
                                    phase = .pickCustomManager(
                                        person,
                                        locationType: pick.managerLocationType,
                                        locationId: nil,
                                        customLocationName: pick.customLocationName,
                                        returnRoute: .other
                                    )
                                    return
                                }
                                phase = .pickSlotManager(
                                    person,
                                    locationType: pick.managerLocationType,
                                    locationId: nil,
                                    customLocationName: pick.customLocationName,
                                    returnRoute: .other
                                )
                            } label: {
                                let meta = scheduleLocationPickVisuals(pick)
                                bookLabourLocationRow(
                                    icon: meta.symbol,
                                    title: pick.title,
                                    iconBackground: meta.background,
                                    iconForeground: meta.foreground
                                )
                            }
                            .accessibilityIdentifier("bookLabourFlow.row.\(idx).pickOtherLocation")
                            .buttonStyle(.plain)
                            if idx < picks.count - 1 {
                                Divider().overlay(ProjectWorksRevampColors.border)
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                    .background(PPColor.card)
                    .clipShape(RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous)
                            .stroke(PPBookingColor.cardBorder, lineWidth: 0.5)
                    )
                }
            }
        }
    }

    // MARK: - Project lists

    private func pickProjectListView(person: BookLabourCandidate, smallWorks: Bool) -> some View {
        let rawList = smallWorks ? liveSmallWorks : liveProjects
        let q = projectListSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let list: [Project] = {
            guard !q.isEmpty else { return rawList }
            return rawList.filter { p in
                [p.jobNumber, p.siteName, p.siteAddress, p.townCity, p.postcode]
                    .joined(separator: " ")
                    .lowercased()
                    .contains(q)
            }
        }()
        let otherEnabled = viewerMayBookOtherLocations(for: activeParty(fallback: person))
            && !scheduleOptions.enabledScheduleLocationPicks().isEmpty
        return Group {
            if rawList.isEmpty {
                ContentUnavailableView(
                    "No live \(smallWorks ? "small works" : "projects")",
                    systemImage: smallWorks ? "hammer" : "folder",
                    description: Text("Create or activate work to book here.")
                )
            } else {
                bookLabourPage {
                    bookLabourPersonSummaryCard(people: activeParty(fallback: person))
                    bookLabourBookToSelector(
                        otherEnabled: otherEnabled,
                        selected: smallWorks ? .smallWorks : .projects,
                        onOther: {
                            guard otherEnabled else { return }
                            phase = .pickOtherLocation(person)
                        },
                        onProjects: {
                            if smallWorks {
                                projectListSearchText = ""
                                phase = .pickProject(person, smallWorks: false)
                            }
                        },
                        onSmallWorks: {
                            if !smallWorks {
                                projectListSearchText = ""
                                phase = .pickProject(person, smallWorks: true)
                            }
                        }
                    )
                    WorksListSearchRow(text: $projectListSearchText, placeholder: smallWorks ? "Search small works…" : "Search projects…") {
                        EmptyView()
                    }
                    bookLabourSectionLabel("\(smallWorks ? "Active small works" : "Active projects") · \(list.count)")
                    VStack(spacing: 0) {
                        if list.isEmpty {
                            Text("No matches")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(ProjectWorksRevampColors.muted)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 20)
                        } else {
                            ForEach(Array(list.enumerated()), id: \.element.id) { idx, project in
                                Button {
                                    let party = activeParty(fallback: person)
                                    if party.contains(where: { $0.usesOperativeProjectBookings && $0.bookingOperative == nil }) {
                                        errorBanner = party.count == 1
                                            ? "No operative profile is linked to this user."
                                            : "No operative profile is linked to one of the selected users."
                                        return
                                    }
                                    // Single operative keeps the daily-overview clock UI.
                                    // Multiple people use the same Full Day / AM / PM / Custom buttons for everyone.
                                    if party.count == 1, person.usesOperativeProjectBookings {
                                        phase = partyLeaveCoverGap != nil
                                            ? .pickCustomOperative(person, project: project)
                                            : .pickSlotOperative(person, project: project)
                                    } else if partyLeaveCoverGap != nil {
                                        phase = .pickCustomManager(
                                            person,
                                            locationType: smallWorks ? .smallWork : .project,
                                            locationId: project.id,
                                            customLocationName: nil,
                                            returnRoute: .projectList(smallWorks: smallWorks)
                                        )
                                    } else {
                                        phase = .pickSlotManager(
                                            person,
                                            locationType: smallWorks ? .smallWork : .project,
                                            locationId: project.id,
                                            customLocationName: nil,
                                            returnRoute: .projectList(smallWorks: smallWorks)
                                        )
                                    }
                                } label: {
                                    bookLabourProjectRow(project: project, smallWorks: smallWorks)
                                }
                                .accessibilityIdentifier("bookLabourFlow.row.\(project.id).noOperativeProfileIsLinkedTo")
                                .buttonStyle(.plain)
                                if idx < list.count - 1 {
                                    Divider().overlay(ProjectWorksRevampColors.border)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                    .background(PPColor.card)
                    .clipShape(RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous)
                            .stroke(PPBookingColor.cardBorder, lineWidth: 0.5)
                    )
                }
            }
        }
    }

    // MARK: - Slots

    private func pickSlotManagerView(
        person: BookLabourCandidate,
        locationType: ManagerLocationType,
        locationId: UUID?,
        customLocationName: String?,
        returnRoute: ManagerSlotReturn
    ) -> some View {
        let locationLabel: String = {
            if locationType == .office || locationType == .workingFromHome || locationType == .siteSurvey {
                return locationType.displayName
            }
            if locationType == .custom {
                return customLocationName?.isEmpty == false ? (customLocationName ?? "Custom") : "Custom"
            }
            if let id = locationId,
               let p = projectStore.projects.first(where: { $0.id == id }) {
                return "\(p.jobNumber) \(p.siteName)"
            }
            return "Site"
        }()

        return bookLabourPage {
            bookLabourPersonSummaryCard(people: activeParty(fallback: person))
            Text(locationLabel)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(ProjectWorksRevampColors.ink)
            Text(bookFlowDayLine)
                .font(.system(size: 11))
                .foregroundStyle(ProjectWorksRevampColors.muted)
            WeekendBookingNoteView(day: day, policy: dayPayrollPolicy)
            bookLabourCard(title: "Select slot") {
                HStack(spacing: 10) {
                    ForEach([ManagerTimeSlot.fullDay, .morning, .afternoon].filter(managerSlotOffered), id: \.self) { slot in
                        Button {
                            savePartyBookings(
                                fallbackPerson: person,
                                slot: slot,
                                locationType: locationType,
                                locationId: locationId,
                                customLocationName: customLocationName
                            )
                        } label: {
                            Text(slot.displayName)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(ProjectWorksRevampColors.blue)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(ProjectWorksRevampColors.blueTint)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .stroke(ProjectWorksRevampColors.blue.opacity(0.35), lineWidth: 0.5)
                                )
                        }
                        .accessibilityIdentifier("bookLabourFlow.row.\(slot).pickSlotManager")
                        .buttonStyle(.plain)
                        .disabled(isSaving)
                    }
                }
                Button {
                    phase = .pickCustomManager(
                        person,
                        locationType: locationType,
                        locationId: locationId,
                        customLocationName: customLocationName,
                        returnRoute: returnRoute
                    )
                } label: {
                    Text("Custom")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(ProjectWorksRevampColors.blue)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(ProjectWorksRevampColors.blueTint)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(ProjectWorksRevampColors.blue.opacity(0.35), lineWidth: 0.5)
                        )
                }
                .accessibilityIdentifier("bookLabourFlow.custom")
                .buttonStyle(.plain)
                .disabled(isSaving)
            }
        }
    }

    private func partyHeaderName(fallback: BookLabourCandidate) -> String {
        let people = activeParty(fallback: fallback)
        if people.count <= 1 { return fallback.displayName }
        if people.count <= 3 { return people.map(\.displayName).joined(separator: ", ") }
        return "\(people.count) people"
    }

    private func pickCustomManagerHoursView(
        person: BookLabourCandidate,
        locationType: ManagerLocationType,
        locationId: UUID?,
        customLocationName: String?
    ) -> some View {
        let header = partyHeaderName(fallback: person)
        return OperativeCustomHoursSheet(
            policy: dayPayrollPolicy,
            referenceDay: day,
            title: "Custom hours",
            subtitle: bookFlowDayLine,
            headerName: header,
            headerInitials: PlannerUIInitials.from(header),
            // RULEBOOK 1.32.0 §25 (decision A): every custom-hours create screen shows the rate, pre-filled with the
            // organisation's for the day (`overtimeRateCreateControl`); manager site bookings carry it too, as web.
            allowsOtMultiplierOverride: true,
            createsBooking: true,
            embedsNavigation: false,
            initialChoice: OperativeDayBookingChoice(
                timeSlot: .customHours,
                // RULEBOOK 1.13.1 `weekendCustomHoursDefault`: a weekend day opens on that day's window.
                // RULEBOOK 1.60.0: a leave-cover party opens on the uncovered time the warning names.
                workStartTime: partyLeaveCoverGap?.start ?? CanonicalBusinessEngine.customHoursPrefill(on: day, policy: dayPayrollPolicy).start,
                workEndTime: partyLeaveCoverGap?.end ?? CanonicalBusinessEngine.customHoursPrefill(on: day, policy: dayPayrollPolicy).end,
                isBreakRemoved: false
            ),
            onSave: { start, end, breakRemoved, otMult in
                savePartyBookings(
                    fallbackPerson: person,
                    slot: .customHours,
                    locationType: locationType,
                    locationId: locationId,
                    customLocationName: customLocationName,
                    workStart: start,
                    workEnd: end,
                    breakRemoved: breakRemoved,
                    otMultiplierOverride: otMult
                )
            },
            onCancel: { goBack() }
        )
        .withSaving(isSaving)
    }

    @ViewBuilder
    private func pickCustomOperativeHoursView(person: BookLabourCandidate, project: Project) -> some View {
        Group {
            if let op = person.bookingOperative {
                let draft = operativeDraft(for: project.id, operativeId: op.id)
                let header = partyHeaderName(fallback: person)
                OperativeCustomHoursSheet(
                    policy: dayPayrollPolicy,
                    referenceDay: day,
                    title: "Custom hours",
                    subtitle: bookFlowDayLine,
                    headerName: header,
                    headerInitials: PlannerUIInitials.from(header),
                    allowsOtMultiplierOverride: true,
                    createsBooking: true,
                    embedsNavigation: false,
                    initialChoice: OperativeDayBookingChoice(
                        timeSlot: .customHours,
                        workStartTime: timeText(from: draft.startMinutes),
                        workEndTime: timeText(from: draft.endMinutes),
                        isBreakRemoved: draft.breakRemoved
                    ),
                    onSave: { start, end, breakRemoved, otMult in
                        saveOperativeProjectSlot(
                            person: person,
                            project: project,
                            slot: .customHours,
                            workStart: start,
                            workEnd: end,
                            breakRemoved: breakRemoved,
                            otMultiplierOverride: otMult
                        )
                    },
                    onCancel: { goBack() }
                )
                .withSaving(isSaving)
            } else {
                Text("No operative profile for this user.")
                    .foregroundStyle(ProjectWorksRevampColors.muted)
                    .padding()
            }
        }
    }

    @ViewBuilder
    private func pickSlotOperativeView(person: BookLabourCandidate, project: Project) -> some View {
        if let op = person.bookingOperative {
            let draft = operativeDraft(for: project.id, operativeId: op.id)
            let existingPaidHours = existingPaidHoursForOperative(op.id)
            let newPaidHours = paidHours(startMinutes: draft.startMinutes, endMinutes: draft.endMinutes, breakRemoved: draft.breakRemoved)
            let combinedPaidHours = existingPaidHours + newPaidHours
            // RULEBOOK 1.39.0 `bookingShortfall`: how far the day is from ITS full day ("Short of a full Saturday (8h)"),
            // none on a day paid every hour at a multiplier. Replaces "Missing to standard day".
            // Review (11 Nov): by coverage of the working day (lunch window excluded), never paid hours.
            let shortfall = CanonicalBusinessEngine.bookingShortfall(
                on: day,
                bookings: existingCoverageRowsForOperative(op.id) + [[
                    "timeSlot": TimeSlot.customHours.rawValue,
                    "workStartTime": timeText(from: draft.startMinutes),
                    "workEndTime": timeText(from: draft.endMinutes),
                ]],
                fallbackPolicy: dayPayrollPolicy
            )
            // RULEBOOK 1.62.0 §4.3 `bookingHoursBreakdownDays`: "How the hours add up" for the new booking (Normal hours /
            // Overtime / Total paid hours), weekday or weekend, the same text as web.
            let hoursBreakdown = CanonicalBusinessEngine.hoursBreakdown(
                on: [day],
                start: timeText(from: draft.startMinutes),
                end: timeText(from: draft.endMinutes),
                isBreakRemoved: draft.breakRemoved,
                fallbackPolicy: dayPayrollPolicy
            )
            bookLabourPage {
                bookLabourPersonSummaryCard(people: activeParty(fallback: person))
                HStack(spacing: 8) {
                    Text(project.jobNumber)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(ProjectWorksRevampColors.blue)
                    Text(project.siteName)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(ProjectWorksRevampColors.ink)
                }
                Text(bookFlowDayLine)
                    .font(.system(size: 11))
                    .foregroundStyle(ProjectWorksRevampColors.muted)
                WeekendBookingNoteView(day: day, policy: dayPayrollPolicy)

                if offeredSlots.contains(.fullDay) || offeredSlots.contains(.am) || offeredSlots.contains(.pm) {
                    bookLabourSectionLabel("Quick options")
                    HStack(spacing: 10) {
                        if offeredSlots.contains(.fullDay) {
                            Button {
                                applyQuickTimeSlot(.fullDay, projectId: project.id, currentBreakRemoved: draft.breakRemoved)
                            } label: {
                                quickDraftButtonLabel("FULL DAY")
                            }
                                .accessibilityIdentifier("bookLabourFlow.fullDAY")
                        }
                        if offeredSlots.contains(.am) {
                            Button {
                                applyQuickTimeSlot(.morning, projectId: project.id, currentBreakRemoved: draft.breakRemoved)
                            } label: {
                                quickDraftButtonLabel("AM")
                            }
                                .accessibilityIdentifier("bookLabourFlow.am")
                        }
                        if offeredSlots.contains(.pm) {
                            Button {
                                applyQuickTimeSlot(.afternoon, projectId: project.id, currentBreakRemoved: draft.breakRemoved)
                            } label: {
                                quickDraftButtonLabel("PM")
                            }
                                .accessibilityIdentifier("bookLabourFlow.pm")
                        }
                    }
                }

                bookLabourCard(title: "Custom hours") {
                    HStack(spacing: 8) {
                        draftTimePicker(
                            title: "Start",
                            value: draft.startMinutes,
                            allowedRange: BookLabourClockWheels.startRange(end: draft.endMinutes)
                        ) { value in
                            setOperativeDraft(
                                for: project.id,
                                draft: .init(startMinutes: value, endMinutes: draft.endMinutes, breakRemoved: draft.breakRemoved)
                            )
                        }
                        draftTimePicker(
                            title: "End",
                            value: draft.endMinutes,
                            allowedRange: BookLabourClockWheels.endRange(start: draft.startMinutes, end: draft.endMinutes)
                        ) { value in
                            setOperativeDraft(
                                for: project.id,
                                draft: .init(startMinutes: draft.startMinutes, endMinutes: value, breakRemoved: draft.breakRemoved)
                            )
                        }
                    }

                    // RULEBOOK 1.19.0 `unpaidBreakAppliesOnDay`: only on a day that takes an unpaid break off.
                    if CanonicalBusinessEngine.unpaidBreakAppliesOnDay(
                        policy: dayPayrollPolicy,
                        dayKey: CanonicalBusinessEngine.bookingDayKey(day)
                    ) {
                    Toggle("No break on this booking", isOn: Binding(
                        get: { draft.breakRemoved },
                        set: { value in
                            setOperativeDraft(
                                for: project.id,
                                draft: .init(startMinutes: draft.startMinutes, endMinutes: draft.endMinutes, breakRemoved: value)
                            )
                        }
                    ))
                    .accessibilityIdentifier("bookLabourFlow.noBreakOnThisBooking")
                    .font(.system(size: 12, weight: .medium))
                    .tint(ProjectWorksRevampColors.blue)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Breakdown")
                            .font(.system(size: 12, weight: .semibold))
                        Text("Existing booked: \(ScheduleCoverageFormat.hours(existingPaidHours))h")
                            .font(.system(size: 11))
                            .foregroundStyle(ProjectWorksRevampColors.muted)
                        Text("New booking: \(ScheduleCoverageFormat.hours(newPaidHours))h")
                            .font(.system(size: 11))
                            .foregroundStyle(ProjectWorksRevampColors.activeGreen)
                        Text("Total booked: \(ScheduleCoverageFormat.hours(combinedPaidHours))h")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(ProjectWorksRevampColors.ink)
                        if let hoursBreakdown {
                            HoursBreakdownCardView(breakdown: hoursBreakdown)
                        }
                        if let shortfall {
                            Text("\(shortfall.label): \(shortfall.value)")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(ProjectWorksRevampColors.upcomingAmber)
                                .accessibilityIdentifier("booking.shortfall")
                        }
                    }
                    .padding(10)
                    .background(ProjectWorksRevampColors.surface)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(ProjectWorksRevampColors.border, lineWidth: 0.5)
                    )

                    Button {
                        let start = timeText(from: draft.startMinutes)
                        let end = timeText(from: draft.endMinutes)
                        confirmingBreakWarning(start: start, end: end, breakRemoved: draft.breakRemoved) {
                            saveOperativeBooking(
                                operative: op,
                                project: project,
                                slot: .customHours,
                                workStart: start,
                                workEnd: end,
                                breakRemoved: draft.breakRemoved
                            )
                        }
                    } label: {
                        Text("Save booking")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(ProjectWorksRevampColors.blueFill)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .accessibilityIdentifier("bookLabourFlow.saveBooking")
                    .disabled(isSaving || draft.endMinutes <= draft.startMinutes)
                }

                Button {
                    phase = .pickCustomOperative(person, project: project)
                } label: {
                    Text("Advanced editor")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(ProjectWorksRevampColors.blue)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(ProjectWorksRevampColors.surface)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(ProjectWorksRevampColors.blue.opacity(0.35), lineWidth: 0.5)
                        )
                }
                .accessibilityIdentifier("bookLabourFlow.advancedEditor")
                .buttonStyle(.plain)
                .disabled(isSaving)
            }
        } else {
            Text("No operative profile for this user.")
                .foregroundStyle(ProjectWorksRevampColors.muted)
                .padding()
        }
    }

    private func operativeSlotChipTitle(_ slot: TimeSlot) -> String {
        switch slot {
        case .fullDay: return "FULL DAY"
        case .morning: return "AM"
        case .afternoon: return "PM"
        default: return "CUSTOM"
        }
    }

    private func saveOperativeProjectSlot(
        person: BookLabourCandidate,
        project: Project,
        slot: TimeSlot,
        workStart: String? = nil,
        workEnd: String? = nil,
        breakRemoved: Bool = false,
        otMultiplierOverride: Double? = nil
    ) {
        let locationType: ManagerLocationType = project.isSmallWorksDocument ? .smallWork : .project
        savePartyBookings(
            fallbackPerson: person,
            slot: managerSlot(from: slot),
            locationType: locationType,
            locationId: project.id,
            customLocationName: nil,
            workStart: workStart,
            workEnd: workEnd,
            breakRemoved: breakRemoved,
            otMultiplierOverride: otMultiplierOverride
        )
    }

    private func managerSlot(from slot: TimeSlot) -> ManagerTimeSlot {
        switch slot {
        case .morning: return .morning
        case .afternoon: return .afternoon
        case .customHours: return .customHours
        default: return .fullDay
        }
    }

    private func operativeDraft(for projectId: UUID, operativeId: UUID) -> OperativeRectifyDraft {
        if let existing = operativeDraftByProjectId[projectId] {
            return existing
        }
        // RULEBOOK 1.60.0: a leave-cover party opens on the uncovered time the warning names.
        if let gap = partyLeaveCoverGap,
           let start = ManagerScheduleInterval.parseMinutes(gap.start),
           let end = ManagerScheduleInterval.parseMinutes(gap.end), end > start {
            return OperativeRectifyDraft(startMinutes: start, endMinutes: end, breakRemoved: false)
        }
        return defaultOperativeDraft(operativeId: operativeId)
    }

    private func setOperativeDraft(for projectId: UUID, draft: OperativeRectifyDraft) {
        var adjusted = draft
        let kept = BookLabourClockWheels.kept(start: draft.startMinutes, end: draft.endMinutes)
        adjusted.startMinutes = kept.start
        adjusted.endMinutes = kept.end
        operativeDraftByProjectId[projectId] = adjusted
    }

    /// `bookLabourOperativeDraft`: the page opens after the person's last booking, with the unpaid break left on until
    /// somebody switches it off (point 3). It opened with the break off on a day paid all at overtime.
    private func defaultOperativeDraft(operativeId: UUID) -> OperativeRectifyDraft {
        let opening = CanonicalBusinessEngine.bookLabourOpening(
            dayKey: CanonicalBusinessEngine.bookingDayKey(day),
            bookings: existingBookingsForOpening(operativeId),
            policy: dayPayrollPolicy
        )
        // Kept inside the day: with somebody booked up to midnight or past it, the page opened on times no wheel has.
        let opened = BookLabourClockWheels.kept(start: opening.start, end: opening.end)
        return .init(startMinutes: opened.start, endMinutes: opened.end, breakRemoved: opening.isBreakRemoved)
    }

    /// The picked person's ids (`resolveBookingPerson`, `bookingIdsForAccount`), so a booking under their old catalogue
    /// id or invite id counts as theirs here.
    private func samePersonIds(_ operativeId: UUID) -> Set<UUID> {
        labourBookingIds(sameAs: operativeId, operatives: operativeStore.allOperatives, users: userStore.organizationUsers)
    }

    /// The person's bookings of `day` and the day before it (a night shift runs into the morning).
    private func existingBookingsForOpening(_ operativeId: UUID) -> [Booking] {
        let personIds = samePersonIds(operativeId)
        let dayBefore = calendar.date(byAdding: .day, value: -1, to: day) ?? day
        return bookingStore.bookings.filter {
            personIds.contains($0.operativeId) && $0.occupiesDay &&
            (calendar.isDate($0.date, inSameDayAs: day) || calendar.isDate($0.date, inSameDayAs: dayBefore))
        }
    }

    private func timeText(from minutes: Int) -> String {
        if minutes >= 24 * 60 { return "24:00" }
        let clamped = max(0, min(minutes, 24 * 60 - 1))
        return String(format: "%02d:%02d", clamped / 60, clamped % 60)
    }

    private func quickDraftButtonLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(ProjectWorksRevampColors.blue)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(ProjectWorksRevampColors.blueTint)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(ProjectWorksRevampColors.blue.opacity(0.35), lineWidth: 0.5)
            )
    }

    private func draftTimePicker(
        title: String,
        value: Int,
        allowedRange: ClosedRange<Int>,
        onChange: @escaping (Int) -> Void
    ) -> some View {
        let safeValue = min(max(value, allowedRange.lowerBound), allowedRange.upperBound)
        return VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(ProjectWorksRevampColors.muted)
            Picker(title, selection: Binding(
                // A time off the quarter hour (working hours from 07:20) has no row: the nearest one is shown, and the time
                // is kept while nobody turns the wheel.
                get: { BookLabourClockWheels.nearestRow(safeValue, in: allowedRange) },
                set: { onChange($0) }
            )) {
                // RULEBOOK §37: quarter hours, 00:00 to 23:45 (`BOOKING_TIME_STEP_MINUTES`, `BOOKING_WHEEL_LATEST`), and
                // 24:00 while the finish is 24:00.
                ForEach(BookLabourClockWheels.offered(in: allowedRange), id: \.self) { minute in
                    Text(timeText(from: minute)).tag(minute)
                }
            }
            .accessibilityIdentifier("bookLabourFlow.\(AccessibilityID.token(title))")
            .pickerStyle(.wheel)
            .frame(maxWidth: .infinity)
            .frame(height: 92)
            .clipped()
        }
        .padding(8)
        .background(ProjectWorksRevampColors.surface)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(ProjectWorksRevampColors.border, lineWidth: 0.5)
        )
    }

    /// RULEBOOK 1.39.0 `bookingShortfall`: the same existing bookings as `existingPaidHoursForOperative`, as the
    /// coverage rule reads them. A mapping only.
    private func existingCoverageRowsForOperative(_ operativeId: UUID) -> [[String: Any]] {
        let personIds = samePersonIds(operativeId)
        return bookingStore.bookings
            .filter { personIds.contains($0.operativeId) && calendar.isDate($0.date, inSameDayAs: day) && $0.occupiesDay }
            .map(CanonicalBusinessEngine.shortfallRow)
    }

    private func existingPaidHoursForOperative(_ operativeId: UUID) -> Double {
        let personIds = samePersonIds(operativeId)
        return bookingStore.bookings
            .filter {
                personIds.contains($0.operativeId) &&
                calendar.isDate($0.date, inSameDayAs: day) &&
                $0.occupiesDay
            }
            .reduce(0.0) { $0 + $1.paidBookedHours(policy: dayPayrollPolicy) }
    }

    /// The new booking's paid hours on `day`, priced only by `payrollHoursResult` under that day's working hours
    /// (RULEBOOK 1.19.0: the weekday break, or a weekend day's own unpaid break; never a Swift subtraction).
    private func paidHours(startMinutes: Int, endMinutes: Int, breakRemoved: Bool) -> Double {
        guard endMinutes > startMinutes else { return 0 }
        let choice = OperativeDayBookingChoice(
            timeSlot: .customHours,
            workStartTime: timeText(from: startMinutes),
            workEndTime: timeText(from: endMinutes),
            isBreakRemoved: breakRemoved,
            otMultiplierOverride: nil
        )
        return PayrollHoursEngine.compute(choice: choice, day: day, policy: dayPayrollPolicy).totalPaidHours
    }

    private func applyQuickTimeSlot(_ slot: TimeSlot, projectId: UUID, currentBreakRemoved: Bool) {
        let policy = dayPayrollPolicy
        let timeline = PayrollTimePolicyCatalog.timelinePolicy(for: day, policy: policy)
        guard let ds = timeline.standardWindowStartMinutes,
              let de = timeline.standardWindowEndMinutes,
              de > ds else { return }
        let next: OperativeRectifyDraft
        switch slot {
        case .morning, .afternoon:
            // AM and PM are the canonical halves of the weekday standard day, on every day.
            guard let windows = CanonicalBusinessEngine.halfDayWindows(CanonicalStandardDayInput(policy: policy)) else { return }
            let half = slot == .morning ? windows.am : windows.pm
            next = .init(startMinutes: half.start, endMinutes: half.end, breakRemoved: currentBreakRemoved)
        default:
            next = .init(startMinutes: ds, endMinutes: de, breakRemoved: currentBreakRemoved)
        }
        setOperativeDraft(for: projectId, draft: next)
    }

    // MARK: - Revamp layout (HTML reference)

    private func scheduleLocationPickVisuals(_ pick: ScheduleLocationPick) -> (symbol: String, background: Color, foreground: Color) {
        switch pick {
        case .office:
            return ("building.2.fill", ProjectWorksRevampColors.blueTint, ProjectWorksRevampColors.blue)
        case .workingFromHome:
            return ("house.fill", ProjectWorksRevampColors.greenTint, ProjectWorksRevampColors.activeGreen)
        case .siteSurvey:
            return ("mappin.and.ellipse", ProjectWorksRevampColors.pinRoseBg, ProjectWorksRevampColors.pinRoseFg)
        case .custom:
            return ("mappin.circle.fill", ProjectWorksRevampColors.endDateBg, ProjectWorksRevampColors.upcomingAmber)
        }
    }

    private func bookLabourSectionLabel(_ title: String) -> some View {
        Text(title.uppercased())
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.secondary)
            .tracking(0.8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 4)
    }

    private func bookLabourAvatar(initials: String, isOperative: Bool) -> some View {
        let colors: [Color] = isOperative
            ? [ProjectWorksRevampColors.blue, ProjectWorksRevampColors.blueLight]
            : [Color(red: 0.325, green: 0.290, blue: 0.718), Color(red: 0.498, green: 0.467, blue: 0.867)]
        return Text(initials)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(Color.white)
            .frame(width: 38, height: 38)
            .background(
                LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
            )
            .clipShape(Circle())
    }

    private func bookLabourPersonSummaryCard(people: [BookLabourCandidate]) -> some View {
        let first = people.first
        let title: String
        let subtitle: String
        if people.isEmpty {
            title = "No one selected"
            subtitle = bookFlowDayLine
        } else if people.count == 1 {
            title = people[0].displayName
            subtitle = bookFlowDayLine
        } else if people.count <= 3 {
            title = people.map(\.displayName).joined(separator: ", ")
            subtitle = "\(people.count) people · \(bookFlowDayLine)"
        } else {
            title = "\(people.count) people"
            let extra = people.count - 2
            subtitle = people.prefix(2).map(\.displayName).joined(separator: ", ") + " +\(extra) · \(bookFlowDayLine)"
        }
        return HStack(spacing: 12) {
            bookLabourAvatar(
                initials: PlannerUIInitials.from(first?.displayName ?? "P"),
                isOperative: first?.user.permissions.operativeMode ?? false
            )
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(ProjectWorksRevampColors.ink)
                    .lineLimit(2)
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(ProjectWorksRevampColors.muted)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .padding(.horizontal, 2)
        .background(PPColor.card)
        .clipShape(RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous)
                .stroke(PPBookingColor.cardBorder, lineWidth: 0.5)
        )
    }

    private func bookLabourBookToSelector(
        otherEnabled: Bool,
        selected: BookToTab?,
        onOther: @escaping () -> Void,
        onProjects: @escaping () -> Void,
        onSmallWorks: @escaping () -> Void
    ) -> some View {
        bookLabourCard(title: "Book to") {
            HStack(spacing: 8) {
                bookLabourBookToCell(column: .other, selected: selected, enabled: otherEnabled, action: onOther)
                bookLabourBookToCell(column: .projects, selected: selected, enabled: true, action: onProjects)
                bookLabourBookToCell(column: .smallWorks, selected: selected, enabled: true, action: onSmallWorks)
            }
        }
    }

    private func bookLabourBookToCell(
        column: BookToTab,
        selected: BookToTab?,
        enabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        let accent: Color = {
            switch column {
            case .other: return ProjectWorksRevampColors.blue
            case .projects: return ProjectWorksRevampColors.activeGreen
            case .smallWorks: return ProjectWorksRevampColors.upcomingAmber
            }
        }()
        let isOn = selected == column
        let fill: Color = {
            guard isOn else { return ProjectWorksRevampColors.chipSurface }
            switch column {
            case .other: return ProjectWorksRevampColors.blueTint
            case .projects: return ProjectWorksRevampColors.greenTint
            case .smallWorks: return ProjectWorksRevampColors.amberTint
            }
        }()
        let iconName: String = {
            switch column {
            case .other: return "ellipsis.circle"
            case .projects: return "folder.fill"
            case .smallWorks: return "hammer.fill"
            }
        }()
        let label: String = {
            switch column {
            case .other: return "Other"
            case .projects: return "Projects"
            case .smallWorks: return "Small works"
            }
        }()
        return Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: iconName)
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(isOn ? accent : ProjectWorksRevampColors.ink.opacity(enabled ? 1 : 0.35))
                Text(label)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(isOn ? accent : ProjectWorksRevampColors.ink.opacity(enabled ? 1 : 0.35))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(fill)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(isOn ? accent : ProjectWorksRevampColors.searchBorder, lineWidth: isOn ? 1.5 : 0.5)
            )
        }
        .accessibilityIdentifier("bookLabourFlow.\(AccessibilityID.token(label))")
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.45)
    }

    private func bookLabourLocationRow(icon: String, title: String, iconBackground: Color, iconForeground: Color) -> some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(iconBackground)
                    .frame(width: 32, height: 32)
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(iconForeground)
            }
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(ProjectWorksRevampColors.ink)
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(ProjectWorksRevampColors.placeholderInk)
        }
        .padding(.vertical, 12)
    }

    private func projectLocalitySubtitle(_ project: Project) -> String {
        let town = project.townCity.trimmingCharacters(in: .whitespacesAndNewlines)
        let pc = UKPostcodeText.display(project.postcode)
        let line = [town, pc].filter { !$0.isEmpty }.joined(separator: " ")
        if !line.isEmpty { return line }
        let a = project.displaySiteAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        return a.isEmpty ? " " : a
    }

    private func bookLabourProjectRow(project: Project, smallWorks: Bool) -> some View {
        let iconBg = smallWorks ? ProjectWorksRevampColors.amberTint : ProjectWorksRevampColors.greenTint
        let iconFg = smallWorks ? ProjectWorksRevampColors.upcomingAmber : ProjectWorksRevampColors.activeGreen
        let jobColor = smallWorks ? ProjectWorksRevampColors.upcomingAmber : ProjectWorksRevampColors.blue
        return HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(iconBg)
                    .frame(width: 32, height: 32)
                Image(systemName: smallWorks ? "hammer.fill" : "folder.fill")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(iconFg)
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(project.jobNumber)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(jobColor)
                    Text(project.siteName)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(ProjectWorksRevampColors.ink)
                        .lineLimit(1)
                }
                Text(projectLocalitySubtitle(project))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(ProjectWorksRevampColors.muted)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(ProjectWorksRevampColors.placeholderInk)
        }
        .padding(.vertical, 12)
    }

    // MARK: - Save

    private func managerSlotToTimeSlot(_ slot: ManagerTimeSlot) -> TimeSlot {
        switch slot {
        case .fullDay: return .fullDay
        case .morning: return .morning
        case .afternoon: return .afternoon
        case .customHours: return .customHours
        }
    }

    private func projectForManagerLocation(locationType: ManagerLocationType, locationId: UUID?) -> Project? {
        guard locationType == .project || locationType == .smallWork, let id = locationId else { return nil }
        return projectStore.projects.first(where: { $0.id == id })
            ?? projectStore.smallWorks.first(where: { $0.id == id })
    }

    private func personUsesOperativeProjectPath(_ person: BookLabourCandidate, locationType: ManagerLocationType, project: Project?) -> Bool {
        person.usesOperativeProjectBookings && project != nil && (locationType == .project || locationType == .smallWork)
    }

    private func duplicateOperativeBooking(
        operativeId: UUID,
        projectId: UUID,
        slot: TimeSlot,
        workStart: String?,
        workEnd: String?,
        breakRemoved: Bool,
        otMultiplierOverride: Double?
    ) -> Bool {
        // RULEBOOK 1.20.2 §2 `isSameBookingRequest`: same person, day, slot, job and — for custom hours — the same
        // start, finish and break; and the same overtime rate (1.125.0). Never skipped on person|day|slot|place alone.
        let personIds = samePersonIds(operativeId)
        let person = operativeId.uuidString
        let request = RulebookBookingRequest(
            personId: person,
            dayKey: OrganizationRulebookContext.dayKey(day),
            timeSlot: slot.rawValue,
            locationId: projectId.uuidString,
            workStartTime: workStart,
            workEndTime: workEnd,
            isBreakRemoved: breakRemoved,
            otMultiplierOverride: otMultiplierOverride
        )
        return bookingStore.bookings.contains {
            personIds.contains($0.operativeId) &&
                calendar.isDate($0.date, inSameDayAs: day) &&
                $0.status.occupiesDay &&  // RULEBOOK `bookingOccupiesDay`
                CanonicalBusinessEngine.isSameBookingRequest($0.bookingRequest(personId: person), request)
        }
    }

    /// RULEBOOK 1.32.0 §25 (decision A): `otMultiplierOverride` is stored only when the rate on screen differs from the
    /// organisation's for the day (`overtimeMultiplierCreateFields`), so a booking left at it follows later rate
    /// changes. Only custom hours carry a rate.
    private func storedOvertimeRate(_ chosen: Double?, slot: ManagerTimeSlot) -> Double? {
        slot == .customHours ? CanonicalBusinessEngine.createOtMultiplierOverride(chosen: chosen, on: day) : nil
    }

    /// Books every selected person to the same location and slot (multi-select or single).
    private func savePartyBookings(
        fallbackPerson: BookLabourCandidate,
        slot: ManagerTimeSlot,
        locationType: ManagerLocationType,
        locationId: UUID?,
        customLocationName: String?,
        workStart: String? = nil,
        workEnd: String? = nil,
        breakRemoved: Bool = false,
        otMultiplierOverride: Double? = nil,
        allowOperativeOverlap: Bool = false
    ) {
        let people = activeParty(fallback: fallbackPerson)
        guard !people.isEmpty else { return }
        // RULEBOOK 1.60.0 §5: re-checked at save (a booking may have arrived since Continue).
        if people.count > 1 {
            guard let blocks = multiPersonBlocks(for: people) else {
                errorBanner = "Couldn't check who is already booked — try again."
                return
            }
            if let first = blocks.first {
                errorBanner = "\(blocks.map(\.name).joined(separator: ", ")): \(first.message)"
                return
            }
        }
        let resolvedProject = projectForManagerLocation(locationType: locationType, locationId: locationId)
        let operativeSlot = managerSlotToTimeSlot(slot)

        if people.contains(where: { personUsesOperativeProjectPath($0, locationType: locationType, project: resolvedProject) }),
           firebaseBackend.currentUser?.uid == nil {
            errorBanner = "Not signed in."
            return
        }

        // RULEBOOK 1.16.0 §5, §9 `bookingLeaveConflicts`: each person's leave on the day is ticked (book anyway) or
        // dropped (that person is not booked) first; dropping everyone saves nothing.
        func leavePersonKey(_ person: BookLabourCandidate) -> BookingLeaveConflictInputs.Person {
            if personUsesOperativeProjectPath(person, locationType: locationType, project: resolvedProject),
               let op = person.bookingOperative {
                var leavePerson = BookingLeaveConflictInputs.person(
                    operativeId: op.id,
                    operatives: operativeStore.allOperatives,
                    users: userStore.organizationUsers
                )
                leavePerson.userId = leavePerson.userId ?? person.user.id
                return leavePerson
            }
            return BookingLeaveConflictInputs.person(
                user: person.user, operatives: operativeStore.allOperatives, users: userStore.organizationUsers
            )
        }
        let leavePeople = people.map { (candidate: $0, person: leavePersonKey($0)) }
        // RULEBOOK 1.16.0: a time overlap is an orange row in the same list as the purple leave rows (web
        // `BookingConflictRows`); ✓ books anyway, ✕ drops that person.
        let dayKeyForConflicts = OrganizationRulebookContext.dayKey(day)
        var clashRows: [BookingConflictItem] = []
        let requestedRate = storedOvertimeRate(otMultiplierOverride, slot: slot)
        for entry in leavePeople where !personUsesOperativeProjectPath(entry.candidate, locationType: locationType, project: resolvedProject) {
            let person = entry.candidate
            if duplicateManagerBooking(
                userId: person.user.id,
                slot: slot,
                locationType: locationType,
                locationId: locationId,
                custom: customLocationName,
                workStart: workStart,
                workEnd: workEnd,
                breakRemoved: breakRemoved,
                otMultiplierOverride: requestedRate
            ) { continue }
            if managerWouldClash(
                userId: person.user.id,
                date: day,
                newSlot: slot,
                workStart: workStart,
                workEnd: workEnd
            ) {
                clashRows.append(.doubleBooking(
                    personKey: entry.person.id,
                    dayKey: dayKeyForConflicts,
                    personName: person.displayName,
                    detail: "Already booked · overlaps another booking that day",
                    // RULEBOOK 1.41.0 §5: Replace when the viewer may delete every overlapping booking.
                    replace: CanonicalBusinessEngine.bookingReplaceOffer(
                        labour: [],
                        manager: replaceCandidates(
                            operativeId: nil, userId: person.user.id, slot: slot.rawValue, workStart: workStart, workEnd: workEnd
                        ).manager
                    )
                ))
            }
        }
        if !allowOperativeOverlap {
            for entry in leavePeople {
                let person = entry.candidate
                guard personUsesOperativeProjectPath(person, locationType: locationType, project: resolvedProject),
                      let project = resolvedProject,
                      let op = person.bookingOperative,
                      let lines = operativeClashDetailLines(
                          operativeId: op.id,
                          projectId: project.id,
                          slot: operativeSlot,
                          workStart: workStart,
                          workEnd: workEnd,
                          breakRemoved: breakRemoved
                      ) else { continue }
                clashRows.append(.doubleBooking(
                    personKey: entry.person.id,
                    dayKey: dayKeyForConflicts,
                    personName: person.displayName,
                    detail: (["Already booked"] + lines).joined(separator: " · "),
                    replace: CanonicalBusinessEngine.bookingReplaceOffer(
                        labour: replaceCandidates(
                            operativeId: op.id, userId: nil, slot: operativeSlot.rawValue, workStart: workStart, workEnd: workEnd
                        ).labour,
                        manager: []
                    )
                ))
            }
        }
        let leaveRows = BookingLeaveConflictItems.items(
            booked: leavePeople.map { .init(person: $0.person, name: $0.candidate.displayName) },
            dates: [day],
            holidays: holidayStore.bookings,
            users: userStore.organizationUsers,
            policy: dayPayrollPolicy,
            timeSlot: slot.rawValue,
            workStartTime: workStart,
            workEndTime: workEnd
        )
        leaveGate.runChoices(rows: clashRows + leaveRows) { choices in
            let dayKey = OrganizationRulebookContext.dayKey(day)
            let keptEntries = leavePeople.filter { !choices.dropped.contains("\($0.person.id)|\(dayKey)") }
            let kept = keptEntries.map(\.candidate)
            guard !kept.isEmpty else { return }
            // RULEBOOK 1.41.0 §5: per candidate (users id), the bookings Replace removes with theirs.
            var replaced: [String: [RulebookBookingReplaceRef]] = [:]
            for entry in keptEntries {
                if let refs = choices.replaced["\(entry.person.id)|\(dayKey)"], !refs.isEmpty { replaced[entry.candidate.user.id] = refs }
            }
            commitPartyBookings(
                replacedByUserId: replaced,
                people: kept,
                resolvedProject: resolvedProject,
                operativeSlot: operativeSlot,
                slot: slot,
                locationType: locationType,
                locationId: locationId,
                customLocationName: customLocationName,
                workStart: workStart,
                workEnd: workEnd,
                breakRemoved: breakRemoved,
                otMultiplierOverride: otMultiplierOverride
            )
        }
    }

    /// Saves the party once every leave row is decided (`savePartyBookings`). `replacedByUserId` (RULEBOOK 1.41.0 §5):
    /// the bookings Replace removes with each person's booking, in one batch (online only).
    private func commitPartyBookings(
        replacedByUserId: [String: [RulebookBookingReplaceRef]] = [:],
        people: [BookLabourCandidate],
        resolvedProject: Project?,
        operativeSlot: TimeSlot,
        slot: ManagerTimeSlot,
        locationType: ManagerLocationType,
        locationId: UUID?,
        customLocationName: String?,
        workStart: String?,
        workEnd: String?,
        breakRemoved: Bool,
        otMultiplierOverride: Double?
    ) {
        let storedRate = storedOvertimeRate(otMultiplierOverride, slot: slot)
        let severalPicked = bookingParty.count > 1
        isSaving = true
        Feedback.prepare()
        Task {
            /// Who was not booked, and why. A booking kept on this phone (Pending sync) is not refused.
            var refused: [(person: BookLabourCandidate, reason: String)] = []
            /// Feedback guide §4: each booking's own outcome, so the whole party plays one sound.
            var saveResults: [BookingSaveResult] = []
            let bookedBy = firebaseBackend.currentUser?.uid
            let bookedByName = userStore.currentUser?.fullName ?? userStore.currentUser?.email ?? "Unknown User"
            for person in people {
                if personUsesOperativeProjectPath(person, locationType: locationType, project: resolvedProject) {
                    guard let op = person.bookingOperative, let project = resolvedProject, let bookedBy else {
                        let reason = "No operative profile is linked to \(person.displayName)."
                        refused.append((person, reason))
                        saveResults.append(.refused(reason))
                        continue
                    }
                    if duplicateOperativeBooking(
                        operativeId: op.id,
                        projectId: project.id,
                        slot: operativeSlot,
                        workStart: workStart,
                        workEnd: workEnd,
                        breakRemoved: breakRemoved,
                        otMultiplierOverride: storedRate
                    ) {
                        continue
                    }
                    let bookingId = UUID()
                    if let refs = replacedByUserId[person.user.id], !refs.isEmpty {
                        var booking = Booking(
                            id: bookingId,
                            operativeId: op.id,
                            projectId: project.id,
                            date: day,
                            timeSlot: operativeSlot,
                            bookedBy: bookedBy,
                            workStartTime: workStart,
                            workEndTime: workEnd,
                            isBreakRemoved: breakRemoved,
                            otMultiplierOverride: storedRate
                        )
                        booking.updatedAt = Date()
                        if let problem = await bookingStore.addBookingReplacing(booking, replaces: refs, managerBookings: managerScheduleStore.managerSiteBookings) {
                            refused.append((person, problem))
                            saveResults.append(.refused(problem))
                            continue
                        }
                        saveResults.append(.saved)
                    } else {
                        let result = await bookingStore.bookOperative(
                            op,
                            id: bookingId,
                            on: day,
                            timeSlot: operativeSlot,
                            for: project,
                            bookedBy: bookedBy,
                            workStartTime: workStart,
                            workEndTime: workEnd,
                            isBreakRemoved: breakRemoved,
                            otMultiplierOverride: storedRate
                        )
                        saveResults.append(result)
                        if case .refused(let reason) = result { refused.append((person, reason)) }
                        // RULEBOOK §37: a refused booking tells nobody (as Scheduling); one kept for later does.
                        guard result.keepsBooking else { continue }
                    }
                    // On its own task, as Scheduling: the notice waits for the server, and without a signal it held up
                    // the next person's booking and kept Save turning.
                    let service = notificationService
                    let bookedDay = day
                    let bookedIn = firebaseBackend.currentOrganization?.firestoreDocumentId
                    Task {
                        await service.notifyBookedUsers(
                            projectName: project.siteName,
                            bookedBy: bookedByName,
                            recipients: [.init(operativeId: op.id, dates: [bookedDay], bookingIds: [bookingId])],
                            projectId: project.id,
                            catalogue: project.isSmallWorksDocument ? "smallWorks" : "projects",
                            organizationId: bookedIn
                        )
                    }
                } else {
                    if duplicateManagerBooking(
                        userId: person.user.id,
                        slot: slot,
                        locationType: locationType,
                        locationId: locationId,
                        custom: customLocationName,
                        workStart: workStart,
                        workEnd: workEnd,
                        breakRemoved: breakRemoved,
                        otMultiplierOverride: storedRate
                    ) {
                        continue
                    }
                    let booking = ManagerSiteBooking(
                        userId: person.user.id,
                        date: day,
                        timeSlot: slot,
                        locationType: locationType,
                        locationId: locationId,
                        customLocationName: customLocationName,
                        workStartTime: workStart,
                        workEndTime: workEnd,
                        isBreakRemoved: breakRemoved,
                        otMultiplierOverride: storedRate
                    )
                    if let refs = replacedByUserId[person.user.id], !refs.isEmpty {
                        let problem = await managerScheduleStore.saveBookingReplacing(booking, replaces: refs, labourBookings: bookingStore.bookings)
                        if let problem {
                            refused.append((person, problem))
                            saveResults.append(.refused(problem))
                        } else {
                            saveResults.append(.saved)
                        }
                    } else {
                        let result = await managerScheduleStore.saveBooking(booking)
                        saveResults.append(result)
                        if case .refused(let reason) = result { refused.append((person, reason)) }
                    }
                }
            }
            ScheduleChangeNotifier.postBookingStoreDidChange()
            let notBooked = refused.map { $0.person }
            // Everybody else is booked: saved, kept on this phone, or there already.
            let booked = people.filter { person in !notBooked.contains { $0.id == person.id } }.map(\.displayName)
            let refusal = ScheduleBookingSaveOutcome.partlySavedMessage(
                BookLabourRefusals.message(
                    refused.map { BookLabourRefusals.Row(name: $0.person.displayName, reason: $0.reason) },
                    severalPicked: severalPicked
                ),
                saved: booked
            )
            let partyResults = saveResults
            await MainActor.run {
                isSaving = false
                if notBooked.isEmpty {
                    dismiss()
                } else {
                    keepOnlyInParty(notBooked)
                    refusedMessage = refusal
                }
                // One sound for the party: saved, Pending sync, or (any refused) the error (owner decision 3).
                Feedback.play(results: partyResults, success: .bookingSaved)
            }
        }
    }

    private func saveOperativeBooking(
        operative: Operative,
        project: Project,
        slot: TimeSlot,
        workStart: String? = nil,
        workEnd: String? = nil,
        breakRemoved: Bool = false,
        otMultiplierOverride: Double? = nil,
        allowOverlap: Bool = false
    ) {
        guard let bookedBy = firebaseBackend.currentUser?.uid else {
            errorBanner = "Not signed in."
            return
        }
        let personIds = samePersonIds(operative.id)
        if bookingStore.bookings.contains(where: {
            personIds.contains($0.operativeId) &&
                calendar.isDate($0.date, inSameDayAs: day) &&
                $0.projectId == project.id &&
                $0.timeSlot == slot &&
                $0.workStartTime == workStart &&
                $0.workEndTime == workEnd &&
                $0.isBreakRemoved == breakRemoved &&
                $0.otMultiplierOverride == otMultiplierOverride &&
                $0.status.occupiesDay  // RULEBOOK `bookingOccupiesDay`
        }) {
            errorBanner = "That booking already exists."
            return
        }
        // RULEBOOK 1.16.0 §5, §9 `bookingLeaveConflicts`: leave on the day is ticked or dropped first.
        let leaveRows = BookingLeaveConflictItems.items(
            booked: [.init(
                person: BookingLeaveConflictInputs.person(
                    operativeId: operative.id,
                    operatives: operativeStore.allOperatives,
                    users: userStore.organizationUsers
                ),
                name: operative.name
            )],
            dates: [day],
            holidays: holidayStore.bookings,
            users: userStore.organizationUsers,
            policy: dayPayrollPolicy,
            timeSlot: slot.rawValue,
            workStartTime: workStart,
            workEndTime: workEnd
        )
        // RULEBOOK 1.16.0: a time overlap is an orange row beside the leave rows (web `BookingConflictRows`).
        var clashRows: [BookingConflictItem] = []
        if !allowOverlap,
           let clashLines = operativeClashDetailLines(
                operativeId: operative.id,
                projectId: project.id,
                slot: slot,
                workStart: workStart,
                workEnd: workEnd,
                breakRemoved: breakRemoved
           ) {
            clashRows.append(.doubleBooking(
                personKey: Booking.operativeMatchKey(for: operative.id),
                dayKey: OrganizationRulebookContext.dayKey(day),
                personName: operative.name,
                detail: (["Already booked"] + clashLines).joined(separator: " · "),
                // RULEBOOK 1.41.0 §5: Replace when the viewer may delete every overlapping booking.
                replace: CanonicalBusinessEngine.bookingReplaceOffer(
                    labour: replaceCandidates(
                        operativeId: operative.id, userId: nil, slot: slot.rawValue, workStart: workStart, workEnd: workEnd
                    ).labour,
                    manager: []
                )
            ))
        }
        leaveGate.runSingleReplacing(rows: clashRows + leaveRows) { replaces in
        isSaving = true
        Feedback.prepare()
        Task {
            var saveResult: BookingSaveResult = .saved
            let bookingId = UUID()
            if !replaces.isEmpty {
                var booking = Booking(
                    id: bookingId,
                    operativeId: operative.id,
                    projectId: project.id,
                    date: day,
                    timeSlot: slot,
                    bookedBy: bookedBy,
                    workStartTime: workStart,
                    workEndTime: workEnd,
                    isBreakRemoved: breakRemoved,
                    otMultiplierOverride: otMultiplierOverride
                )
                booking.updatedAt = Date()
                if let problem = await bookingStore.addBookingReplacing(booking, replaces: replaces, managerBookings: managerScheduleStore.managerSiteBookings) {
                    await MainActor.run {
                        isSaving = false
                        refusedMessage = problem
                        Feedback.play(.actionRefused)
                    }
                    return
                }
            } else {
                saveResult = await bookingStore.bookOperative(
                    operative,
                    id: bookingId,
                    on: day,
                    timeSlot: slot,
                    for: project,
                    bookedBy: bookedBy,
                    workStartTime: workStart,
                    workEndTime: workEnd,
                    isBreakRemoved: breakRemoved,
                    otMultiplierOverride: otMultiplierOverride
                )
            }
            // RULEBOOK §37: a refused booking tells nobody (as Scheduling); one kept for later does.
            if saveResult.keepsBooking {
                // On its own task, as Scheduling: the page never waits for the notice.
                let service = notificationService
                let bookedDay = day
                let bookedIn = firebaseBackend.currentOrganization?.firestoreDocumentId
                let bookedByName = userStore.currentUser?.fullName ?? userStore.currentUser?.email ?? "Unknown User"
                Task {
                    await service.notifyBookedUsers(
                        projectName: project.siteName,
                        bookedBy: bookedByName,
                        recipients: [.init(operativeId: operative.id, dates: [bookedDay], bookingIds: [bookingId])],
                        projectId: project.id,
                        catalogue: project.isSmallWorksDocument ? "smallWorks" : "projects",
                        organizationId: bookedIn
                    )
                }
            }
            ScheduleChangeNotifier.postBookingStoreDidChange()
            // Refused: said, and the page stays open with what was chosen (as for Replace). Kept on this phone is booked.
            let finalResult = saveResult
            await MainActor.run {
                isSaving = false
                if case .refused(let reason) = finalResult { refusedMessage = reason } else { dismiss() }
                Feedback.play(finalResult, success: .bookingSaved)
            }
        }
        }
    }

    /// RULEBOOK 1.41.0 §5 Replace (review 1.41 #8, #9): the person's bookings the booking being made overlaps, from
    /// `CanonicalBusinessEngine.bookingReplaceCandidates` (`bookingRequestClashIds` under the booked day's working
    /// hours) over their bookings that day and the day before, so an overnight booking reaching this morning is
    /// replaced too. Labour bookings under every id of the person (`samePersonIds`), manager schedule bookings under
    /// `userId`. Fails closed: when the script does not answer, nothing is offered.
    private func replaceCandidates(
        operativeId: UUID?,
        userId: String?,
        slot: String,
        workStart: String?,
        workEnd: String?
    ) -> (labour: [Booking], manager: [ManagerSiteBooking]) {
        let dayKey = OrganizationRulebookContext.dayKey(day)
        let dayBeforeKey = OrganizationRulebookContext.dayKey(day.addingTimeInterval(-12 * 3600))
        let keys: Set<String> = [dayKey, dayBeforeKey]
        let personIds = operativeId.map(samePersonIds) ?? []
        let labour = personIds.isEmpty ? [] : bookingStore.bookings.filter {
            personIds.contains($0.operativeId) && keys.contains(OrganizationRulebookContext.dayKey($0.date))
        }
        let manager: [ManagerSiteBooking] = userId.map { id in
            managerScheduleStore.managerSiteBookings.filter {
                $0.userId.lowercased() == id.lowercased() && keys.contains(OrganizationRulebookContext.dayKey($0.date))
            }
        } ?? []
        let request = RulebookClashBooking(
            id: "request", dayKey: dayKey, timeSlot: slot, workStartTime: workStart, workEndTime: workEnd
        )
        return CanonicalBusinessEngine.bookingReplaceCandidates(
            request: request, labour: labour, manager: manager, policy: payrollTimePolicy
        )
    }

    private func operativeClashDetailLines(
        operativeId: UUID,
        projectId: UUID,
        slot: TimeSlot,
        workStart: String?,
        workEnd: String?,
        breakRemoved: Bool
    ) -> [String]? {
        let personIds = samePersonIds(operativeId)
        let existing = bookingStore.bookings.filter {
            personIds.contains($0.operativeId) &&
                calendar.isDate($0.date, inSameDayAs: day) &&
                $0.occupiesDay
        }
        guard !existing.isEmpty else { return nil }
        let policy = payrollTimePolicy
        let probe = Booking(
            operativeId: operativeId,
            projectId: projectId,
            date: day,
            timeSlot: slot,
            bookedBy: "",
            workStartTime: workStart,
            workEndTime: workEnd,
            isBreakRemoved: breakRemoved
        )
        let overlapping = existing.filter { OperativeBookingInterval.bookingsOverlap(probe, $0, policy: policy) }
        guard !overlapping.isEmpty else { return nil }
        return overlapping.map { booking in
            let p = projectStore.projects.first(where: { $0.id == booking.projectId })
                ?? projectStore.smallWorks.first(where: { $0.id == booking.projectId })
            let label = p.map { "\($0.jobNumber) \($0.siteName)" } ?? "Another job"
            return "\(booking.scheduleLabel(policy: policy)) · \(label)"
        }
    }

    /// RULEBOOK 1.20.2 §2 `isSameBookingRequest`: the same booking already saved — same person, day, slot, place AND,
    /// for custom hours, the same start, finish and break; and the same overtime rate (1.125.0). Two custom-hours
    /// bookings at one place on one day (e.g. a weekend morning and afternoon) are different bookings; before, the
    /// second was skipped and never saved.
    private func duplicateManagerBooking(
        userId: String,
        slot: ManagerTimeSlot,
        locationType: ManagerLocationType,
        locationId: UUID?,
        custom: String?,
        workStart: String?,
        workEnd: String?,
        breakRemoved: Bool,
        otMultiplierOverride: Double?
    ) -> Bool {
        let request = RulebookBookingRequest(
            personId: userId,
            dayKey: OrganizationRulebookContext.dayKey(day),
            timeSlot: slot.rawValue,
            locationType: locationType.rawValue,
            locationId: locationId?.uuidString,
            customLocationName: custom,
            workStartTime: workStart,
            workEndTime: workEnd,
            isBreakRemoved: breakRemoved,
            otMultiplierOverride: otMultiplierOverride
        )
        return managerScheduleStore.bookings(for: userId, on: day).contains { existing in
            var stored = existing.bookingRequest
            stored.personId = userId // `bookings(for:on:)` already matched the person under every id.
            return CanonicalBusinessEngine.isSameBookingRequest(stored, request)
        }
    }

    private func managerWouldClash(
        userId: String,
        date: Date,
        newSlot: ManagerTimeSlot,
        workStart: String? = nil,
        workEnd: String? = nil
    ) -> Bool {
        // RULEBOOK 1.53.0 §5: the day before, the day and the day after (overnight bookings either way).
        let keys = BookingClashWindow.dayKeys(around: date)
        // The booking's `userId` without case (`normalizeDocumentId`, review of #235).
        let personKey = userId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let existing = managerScheduleStore.managerSiteBookings.filter {
            $0.userId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == personKey
                && keys.contains(OrganizationRulebookContext.dayKey($0.date))
        }
        if existing.isEmpty { return false }
        let probe = ManagerSiteBooking(
            userId: userId,
            date: date,
            timeSlot: newSlot,
            locationType: .office,
            locationId: nil,
            workStartTime: workStart,
            workEndTime: workEnd
        )
        return BookingClashWindow.clashes(
            request: probe.rulebookClashBooking,
            existing: existing.map(\.rulebookClashBooking),
            policy: payrollTimePolicy
        )
    }

    private func operativeWouldClash(
        operativeId: UUID,
        projectId: UUID,
        slot: TimeSlot,
        workStart: String? = nil,
        workEnd: String? = nil,
        breakRemoved: Bool = false
    ) -> Bool {
        let personIds = samePersonIds(operativeId)
        // RULEBOOK 1.53.0 §5: the day before, the day and the day after (overnight bookings either way).
        let keys = BookingClashWindow.dayKeys(around: day)
        let existing = bookingStore.bookings.filter {
            personIds.contains($0.operativeId) &&
                keys.contains(OrganizationRulebookContext.dayKey($0.date)) &&
                $0.occupiesDay
        }
        if existing.isEmpty { return false }
        let probe = Booking(
            operativeId: operativeId,
            projectId: projectId,
            date: day,
            timeSlot: slot,
            bookedBy: "",
            workStartTime: workStart,
            workEndTime: workEnd,
            isBreakRemoved: breakRemoved
        )
        return BookingClashWindow.clashes(
            request: probe.rulebookClashBooking,
            existing: existing.map(\.rulebookClashBooking),
            policy: payrollTimePolicy
        )
    }

    // MARK: - Candidate building

    /// The same `unbookedLabourRowsOnDay` rows as the Daily Overview card.
    private func buildCandidates() -> [BookLabourCandidate] {
        let detection = firebaseBackend.currentOrganization?.settings.warningDetection ?? .default
        let rows = WarningsComputation.unbookedLabourRowsOnDay(
            day: day,
            users: userStore.organizationUsers,
            operatives: operativeStore.allOperatives,
            operativeBookings: bookingStore.bookings,
            managerBookings: managerScheduleStore.managerSiteBookings,
            holidays: holidayStore.bookings,
            policy: dayPayrollPolicy,
            includeWeekends: detection.includeWeekendsForUnbookedLabour,
            excludedUserIds: detection.excludedUserIdsFromUnbookedWarnings,
            weekendCoverage: detection.weekendCoverage
        )
        let focused = Set(focusedUserIds)
        var listed: [(candidate: BookLabourCandidate, focused: Bool)] = []
        var seen = Set<String>()
        for row in rows {
            let userId = row.userId?.trimmingCharacters(in: .whitespacesAndNewlines)
            let personKey = row.personKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let user = user(forUnbookedRowUserId: userId, personKey: personKey) else { continue }
            guard seen.insert(user.id).inserted else { continue }
            let linked = BookLabourCandidate.catalogueRow(forRowOperativeId: row.operativeId, in: operativeStore.allOperatives)
            let operativeOnly = isOperativeOnly(user)
            let candidate = BookLabourCandidate(
                user: user,
                linkedOperative: linked,
                usesOperativeProjectBookings: operativeOnly,
                accountBookingOperative: linked == nil && operativeOnly
                    ? AccountLabourBooking.bookingOperative(for: user, operatives: operativeStore.allOperatives)
                    : nil
            )
            listed.append((candidate, isFocused(user, operative: linked, personKey: personKey, userId: userId, focused: focused)))
        }
        // RULEBOOK 1.60.0 (owner report 17 Nov): the Warnings "Half-day unbooked" card links here with "Book the
        // PM / AM". `unbookedLabourRowsOnDay` leaves half-leave days out (they are `leaveCoverageRows`), so the day's
        // leave_cover rows are listed too, in the same warning scope, with the uncovered time to prefill.
        let leaveRows = WarningsComputation.leaveCoverRowsOnDay(
            day: day,
            users: userStore.organizationUsers,
            operatives: operativeStore.allOperatives,
            operativeBookings: bookingStore.bookings,
            managerBookings: managerScheduleStore.managerSiteBookings,
            holidays: holidayStore.bookings,
            policy: dayPayrollPolicy,
            warningDetection: detection
        )
        for warning in leaveRows {
            guard let cover = warning.annualLeave else { continue }
            let userId = cover.userId?.trimmingCharacters(in: .whitespacesAndNewlines)
            let personKey = (cover.personKey ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard let user = user(forUnbookedRowUserId: userId, personKey: personKey) else { continue }
            guard seen.insert(user.id).inserted else { continue }
            let linked = cover.operativeId.flatMap {
                BookLabourCandidate.catalogueRow(forRowOperativeId: $0, in: operativeStore.allOperatives)
            }
            let operativeOnly = isOperativeOnly(user)
            let candidate = BookLabourCandidate(
                user: user,
                linkedOperative: linked,
                usesOperativeProjectBookings: operativeOnly,
                accountBookingOperative: linked == nil && operativeOnly
                    ? AccountLabourBooking.bookingOperative(for: user, operatives: operativeStore.allOperatives)
                    : nil,
                leaveCover: cover
            )
            listed.append((candidate, isFocused(user, operative: linked, personKey: personKey, userId: userId, focused: focused)))
        }
        return listed.sorted { lhs, rhs in
            if lhs.focused != rhs.focused { return lhs.focused && !rhs.focused }
            return lhs.candidate.displayName.localizedCaseInsensitiveCompare(rhs.candidate.displayName) == .orderedAscending
        }.map(\.candidate)
    }

    /// RULEBOOK `labourBookingKind`: an operative-only account is booked onto jobs through `bookings`. The same call
    /// Select Operatives / the Scheduling wizard make (`ScheduleBookablePersonBuilder.labourKind`), so both booking
    /// screens agree on who takes the operative path.
    private func isOperativeOnly(_ user: AppUser) -> Bool {
        ScheduleBookablePersonBuilder.labourKind(user) == "operative"
    }

    /// The account a rulebook row names. RULEBOOK 1.102.0 §11 (owner decision 2 Dec, (a)): a kept pending invite
    /// placeholder gives way to the person's live signed-up account (web `preferBookableAccount`), and an account that is
    /// still not `isBookablePerson` (pending, inactive, deleted) is never offered — nil.
    private func user(forUnbookedRowUserId userId: String?, personKey: String) -> AppUser? {
        let users = userStore.organizationUsers
        let ids = [userId, personKey].compactMap { $0 }.filter { !$0.isEmpty }
        // Web `bookLabourUserForRow`: the id, a same-email id or a former id (`formerUserIds`), without case.
        let found = BookablePeople.accountForRow(users, ids: ids)
        guard let account = BookablePeople.preferBookableAccount(users, found),
              BookablePeople.isBookable(account) else { return nil }
        return account
    }

    private func isFocused(
        _ user: AppUser,
        operative: Operative?,
        personKey: String,
        userId: String?,
        focused: Set<String>
    ) -> Bool {
        if focused.contains(user.id) || focused.contains(personKey) { return true }
        if let userId, focused.contains(userId) { return true }
        if let operative, focused.contains(operative.id.uuidString) { return true }
        let email = StaffEmailIdentity.emailKey(user.email)
        guard !email.isEmpty, !focused.isEmpty else { return false }
        if userStore.organizationUsers.contains(where: {
            StaffEmailIdentity.emailKey($0.email) == email && focused.contains($0.id)
        }) {
            return true
        }
        return operativeStore.allOperatives.contains {
            StaffEmailIdentity.emailKey($0.email) == email && focused.contains($0.id.uuidString)
        }
    }
}

private struct BookLabourOperativeHoursSheet: View {
    let policy: OrgPayrollTimePolicy
    let onSave: (String, String, Bool) -> Void
    let onCancel: () -> Void

    @State private var startText: String
    @State private var endText: String
    @State private var breakRemoved = false
    @State private var errorMessage: String?

    init(policy: OrgPayrollTimePolicy, onSave: @escaping (String, String, Bool) -> Void, onCancel: @escaping () -> Void) {
        self.policy = policy
        self.onSave = onSave
        self.onCancel = onCancel
        _startText = State(initialValue: policy.standardDayStart)
        _endText = State(initialValue: policy.standardDayEnd)
    }

    var body: some View {
        NavigationView {
            Form {
                Section {
                    TextField("Start (HH:mm)", text: $startText)
                        .accessibilityIdentifier("bookLabourOperativeHours.startHHMm")
                        .keyboardType(.numbersAndPunctuation)
                    TextField("End (HH:mm)", text: $endText)
                        .accessibilityIdentifier("bookLabourOperativeHours.endHHMm")
                        .keyboardType(.numbersAndPunctuation)
                    Toggle("No break (on this booking)", isOn: $breakRemoved)
                        .accessibilityIdentifier("bookLabourOperativeHours.noBreakOnThisBooking")
                }
                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(PPColor.danger)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(PPColor.page.ignoresSafeArea())
            .navigationTitle("Custom hours")
            .navigationBarTitleDisplayMode(.inline)
            .ppNavyNavigationBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel)
                        .accessibilityIdentifier("bookLabourOperativeHours.cancel")
                        .foregroundStyle(.white)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { validateAndSave() }
                        .accessibilityIdentifier("bookLabourOperativeHours.save")
                        .fontWeight(.semibold)
                        .foregroundStyle(.white)
                }
            }
        }
    }

    private func validateAndSave() {
        errorMessage = nil
        let s = startText.trimmingCharacters(in: .whitespacesAndNewlines)
        let e = endText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let sm = ManagerScheduleInterval.parseMinutes(s),
              let em = ManagerScheduleInterval.parseMinutes(e),
              em > sm else {
            errorMessage = "Enter valid times (HH:mm) with end after start."
            return
        }
        onSave(s, e, breakRemoved)
    }
}

private struct BookLabourRoleChipRow: View {
    let person: BookLabourCandidate

    var body: some View {
        HStack(spacing: 4) {
            ForEach(person.roleChips, id: \.self) { label in
                chip(label, bg: chipBackground(label), fg: chipInk(label))
            }
            if let trade = person.tradeDisplayString {
                chip(trade, bg: ProjectWorksRevampColors.pinRoseBg, fg: ProjectWorksRevampColors.pinRoseFg)
            }
        }
    }

    private func chipBackground(_ label: String) -> Color {
        switch label {
        case "Operative": return ProjectWorksRevampColors.blueTint
        case "User": return ProjectWorksRevampColors.grayTint
        default: return ProjectWorksRevampColors.jobTypePillBg
        }
    }

    private func chipInk(_ label: String) -> Color {
        switch label {
        case "Operative": return ProjectWorksRevampColors.blue
        case "User": return ProjectWorksRevampColors.muted
        default: return ProjectWorksRevampColors.jobTypePillInk
        }
    }

    private func chip(_ text: String, bg: Color, fg: Color) -> some View {
        Text(text)
            .font(.system(size: 9, weight: .medium))
            .foregroundStyle(fg)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(bg)
            .clipShape(Capsule())
    }
}

private struct BookLabourRectifyTimeline: View {
    let day: Date
    let policy: OrgPayrollTimePolicy
    let existingIntervals: [(Int, Int)]
    let proposedStart: Int
    let proposedEnd: Int

    private var timeline: PayrollTimePolicyCatalog.DayTimelinePolicy {
        PayrollTimePolicyCatalog.timelinePolicy(for: day, policy: policy)
    }

    private var standardStart: Int {
        timeline.standardWindowStartMinutes ?? 450
    }

    private var standardEnd: Int {
        timeline.standardWindowEndMinutes ?? 960
    }

    var body: some View {
        VStack(spacing: 6) {
            GeometryReader { geo in
                let width = geo.size.width
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(ProjectWorksRevampColors.grayTint)

                    if !timeline.allHoursAtMultiplier {
                        segment(
                            color: Color.white.opacity(0.55),
                            start: standardStart,
                            end: standardEnd,
                            totalWidth: width
                        )
                    }

                    ForEach(Array(existingIntervals.enumerated()), id: \.offset) { _, iv in
                        segment(
                            color: ProjectWorksRevampColors.blue,
                            start: iv.0,
                            end: iv.1,
                            totalWidth: width
                        )
                    }

                    if proposedEnd > proposedStart {
                        if timeline.allHoursAtMultiplier {
                            segment(
                                color: ProjectWorksRevampColors.upcomingAmber,
                                start: proposedStart,
                                end: proposedEnd,
                                totalWidth: width
                            )
                        } else {
                            let standardCapEnd = min(proposedEnd, standardEnd)
                            if standardCapEnd > proposedStart {
                                segment(
                                    color: ProjectWorksRevampColors.activeGreen,
                                    start: proposedStart,
                                    end: standardCapEnd,
                                    totalWidth: width
                                )
                            }
                            if proposedStart < standardStart {
                                segment(
                                    color: ProjectWorksRevampColors.upcomingAmber,
                                    start: proposedStart,
                                    end: min(proposedEnd, standardStart),
                                    totalWidth: width
                                )
                            }
                            if proposedEnd > standardEnd {
                                segment(
                                    color: ProjectWorksRevampColors.upcomingAmber,
                                    start: max(standardEnd, proposedStart),
                                    end: proposedEnd,
                                    totalWidth: width
                                )
                            }
                        }
                    }
                }
            }
            .frame(height: 24)
            HStack {
                ForEach([0, 6, 12, 18, 24], id: \.self) { hour in
                    Text(hour == 24 ? "24" : String(format: "%02d", hour))
                        .font(.system(size: 9))
                        .foregroundStyle(ProjectWorksRevampColors.muted)
                    if hour != 24 { Spacer(minLength: 0) }
                }
            }
        }
        .padding(10)
        .background(ProjectWorksRevampColors.surface)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(ProjectWorksRevampColors.border, lineWidth: 0.5)
        )
    }

    @ViewBuilder
    private func segment(color: Color, start: Int, end: Int, totalWidth: CGFloat) -> some View {
        let clampedStart = CGFloat(max(0, min(start, 24 * 60)))
        let clampedEnd = CGFloat(max(0, min(end, 24 * 60)))
        let left = (clampedStart / CGFloat(24 * 60)) * totalWidth
        let width = max(2, ((clampedEnd - clampedStart) / CGFloat(24 * 60)) * totalWidth)
        RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(color)
            .frame(width: width, height: 24)
            .offset(x: left)
    }
}

/// The Book Labour people list for one data version (see `BookLabourFlowView.candidates`).
final class BookLabourCandidateCache {
    struct Key: Equatable {
        let day: Date
        let policy: OrgPayrollTimePolicy
        let detection: OrgWarningDetectionSettings
        let focusedUserIds: [String]
        let users: Int
        let usersCount: Int
        let operatives: Int
        let bookings: Int
        let managerBookings: Int
        let holidays: Int
        let bankHolidays: Int
        let timeZone: String
    }

    var key: Key?
    var value: [BookLabourCandidate]?
}

/// The multi-person check for one selection and data version (see `BookLabourFlowView.multiPersonBlocks`).
final class MultiPersonBlockCache {
    var key: String?
    var value: [RulebookMultiPersonBlock]?

    /// The cached answer for `key`, else `compute()` stored under it.
    func value(for key: String, compute: () -> [RulebookMultiPersonBlock]?) -> [RulebookMultiPersonBlock]? {
        if self.key == key { return value }
        let next = compute()
        self.key = key
        value = next
        return next
    }
}

/// Book labour copy shared with web `components/book-labour/BookLabourFlowScreen.tsx` (#262).
enum BookLabourCopy {
    static let noAccessTitle = "You can't see unbooked labour for the whole company"
    static let noAccessMessage = "Unbooked labour is listed for people who can see every booking. Ask an admin to book this day."
}

/// Book labour: what is said when some of the people could not be booked.
enum BookLabourRefusals {
    struct Row: Equatable {
        let name: String
        let reason: String
    }

    /// One person was picked: the reason alone. Several: who, then why; people with the same reason together. Somebody
    /// whose name is not known: the reason alone.
    static func message(_ refused: [Row], severalPicked: Bool) -> String {
        guard severalPicked else { return refused.first?.reason ?? "" }
        var reasons: [String] = []
        for row in refused where !reasons.contains(row.reason) { reasons.append(row.reason) }
        return reasons.map { reason in
            let names = refused.filter { $0.reason == reason && !$0.name.isEmpty }.map(\.name).joined(separator: ", ")
            return names.isEmpty ? reason : "\(names): \(reason)"
        }.joined(separator: "\n")
    }
}

/// "Select all" / "Clear" on Book labour's multi-select (UI only, web #489 `onSelectAll`): ticks exactly the listed
/// people; with every listed person already ticked it clears the ticks.
enum BookLabourSelection {
    static func allSelected(candidateIds: [String], selected: Set<String>) -> Bool {
        candidateIds.allSatisfy { selected.contains($0) }
    }

    static func afterSelectAll(candidateIds: [String], selected: Set<String>) -> Set<String> {
        allSelected(candidateIds: candidateIds, selected: selected) ? [] : Set(candidateIds)
    }
}
