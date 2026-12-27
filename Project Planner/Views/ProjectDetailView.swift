//
//  ProjectDetailView.swift
//  Project Planner
//
//  Created by Assistant on 22/10/2025.
//

import SwiftUI
import MapKit
import UniformTypeIdentifiers
import PhotosUI
import FirebaseAuth
import UIKit

fileprivate enum ProjectTaskListScope: String, Identifiable, Hashable {
    case assignedToMe = "Assigned to me"
    case active = "Active"
    case overdue = "Overdue"
    case completed = "Completed"
    var id: String { rawValue }
    static let orderedScopes: [ProjectTaskListScope] = [.assignedToMe, .active, .overdue, .completed]
}

struct ProjectDetailView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var bookingStore: BookingStore
    @EnvironmentObject var managerScheduleStore: ManagerScheduleStore
    @EnvironmentObject var operativeStore: OperativeStore
    @EnvironmentObject var projectStore: ProjectStore
    @EnvironmentObject var userStore: UserStore
    @EnvironmentObject var holidayStore: HolidayStore
    @EnvironmentObject var subcontractorStore: SubcontractorStore
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    @EnvironmentObject var notificationService: NotificationService
    @EnvironmentObject var appSettings: AppSettingsStore

    private let projectId: UUID
    private let fallbackProject: Project
    
    /// Latest row from the store so Save on Edit Project / Small Works refreshes this screen.
    private var project: Project {
        projectStore.projects.first(where: { $0.id == projectId }) ?? fallbackProject
    }

    /// Admins and managers with project/small-works management access can configure View visibility and see all tasks on the job.
    private var canConfigureProjectVisibility: Bool {
        let catalogue: WorkAccess.JobCatalogue = project.isSmallWorksDocument ? .smallWorks : .projects
        return userStore.canManageWorkCatalogue(catalogue)
    }

    /// RULEBOOK 1.89.0 §34 `taskAccess`: admins and managers outside operative mode see every task on the job (before
    /// 1.89.0 a manager without the job's add/edit toggle saw only their own here, unlike web).
    private var canViewAllTasksOnThisJob: Bool {
        TaskRulebook.access(role: TaskRulebook.viewerRole(userStore.displayUser)).seesEveryone
    }

    /// RULEBOOK 1.91.0 §34 `visibleTasksForViewer` (decision A): of `tasks`, the ones this viewer may see — admins all,
    /// a manager every task on a job they manage plus tasks assigned to or created by them, operatives their own.
    /// Review of #305: one memoised answer for the whole store (`TaskStoreAnswers`), shared with the Tasks hub and
    /// Home; loading and failed are shown as such, never as "No tasks".
    private var jobTaskVisibility: TaskVisibilityState {
        TaskStoreAnswers.visibility(
            taskStore: taskStore, projectStore: projectStore, operativeStore: operativeStore, userStore: userStore,
            organizationId: firebaseBackend.currentOrganization?.firestoreDocumentId ?? ""
        )
    }

    private func visibleJobTasks(_ tasks: [ProjectTask]) -> [ProjectTask] {
        let visible = Set(jobTaskVisibility.tasks.map(\.id))
        return tasks.filter { visible.contains($0.id) }
    }

    private var canAccessVariations: Bool {
        WorkAccess.canAccessVariations(project: project, userStore: userStore, operativeStore: operativeStore)
    }

    private var payrollTimePolicy: OrgPayrollTimePolicy {
        firebaseBackend.currentOrganization?.settings.payrollTimePolicy ?? .default
    }
    
    @State private var selectedWeek: Date = Date()
    /// RULEBOOK 1.37.0: leave is marked on the Scheduling grid only once the region's bank holidays have loaded.
    @State private var scheduleBankHolidaysReady = false
    @State private var showingScheduleOperative = false
    @State private var scheduleOperativeGroupId: String? = nil
    @State private var bookingEditTarget: DailyOverviewEditTarget?
    /// 1.33.1: the save Edit booking asked for, run once its sheet has gone, so the leave check (when there is one) is
    /// never presented while that sheet is still closing.
    @State private var afterBookingEditDismiss: (() -> Void)?
    /// The booking whose Edit booking was opened from inside its group: it leaves the group when that edit is saved.
    @State private var groupMemberEditId: UUID?
    /// Why a labour booking delete did not happen (refused or offline), shown once the edit sheet has closed.
    @State private var labourDeleteRefusalMessage: String?
    /// 1.33.1 review item 2: the outcome of an Edit booking save (saved, Pending sync, or not saved with why), shown
    /// once the sheet has closed.
    @State private var bookingEditSaveAlert: ScheduleBookingSaveAlert?
    /// 1.33.1 review NIT 6: an Edit booking outcome that arrived while another sheet or alert of this screen was up.
    /// It is held here and shown as soon as nothing else is presented, so it is never lost behind that sheet.
    @State private var pendingBookingEditSaveAlert: ScheduleBookingSaveAlert?
    @EnvironmentObject private var smartCache: SmartCacheService
    @State private var lastSchedulingDataRefreshAt: Date?
    @State private var subcontractorEditBooking: SubcontractorBooking?
    @State private var expandedSchedulingDayKeys: Set<TimeInterval> = []
    @State private var showingScheduleSubcontractor = false
    @State private var quickAddRequest: QuickAddRequest?
    /// RULEBOOK 1.41.0 §21: a person-day tile with several bookings asks which one to open.
    @State private var schedulingDayChooser: SchedulingDayChooser?
    /// The booking picked in the chooser, opened once the chooser sheet has closed.
    @State private var schedulingDayPick: SchedulingDayChooser?
    /// RULEBOOK 1.16.0 `bookingLeaveConflicts`: annual leave on an edited booking's day is ticked or dropped first.
    @StateObject private var leaveGate = BookingConflictGate()
    @State private var showingEditProject = false
    @State private var showingMapOptions = false
    @State private var region: MKCoordinateRegion
    @State private var mapItem: MKMapItem?
    @available(iOS 17.0, *)
    @State private var cameraPosition: MapCameraPosition = .automatic
    @EnvironmentObject var taskStore: ProjectTaskStore
    
    private enum DetailTile: String, CaseIterable, Identifiable, Hashable {
        case scheduling = "Scheduling"
        case visibility = "View"
        case tasks = "My Tasks"
        case materials = "Materials"
        case healthSafety = "H&S"
        case deadlines = "Deadlines"
        case siteAudit = "Site Audit"
        case variations = "Variations"
        case location = "Location"
        case activeUsers = "Active users"

        var id: String { rawValue }
        var icon: String {
            switch self {
            case .scheduling: return "calendar"
            case .visibility: return "eye"
            case .tasks: return "checklist"
            case .materials: return "shippingbox"
            case .healthSafety: return "cross.case.fill"
            case .deadlines: return "calendar.badge.clock"
            case .siteAudit: return "clipboard.fill"
            case .variations: return "plus.rectangle.on.folder"
            case .location: return "mappin.and.ellipse"
            case .activeUsers: return "person.3.fill"
            }
        }
    }
    
    
    // Initialize region from project address
    init(project: Project) {
        self.projectId = project.id
        self.fallbackProject = project
        // Default to London coordinates - will be updated if address is geocoded
        let defaultRegion = MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: 51.5074, longitude: -0.1278),
            span: MKCoordinateSpan(latitudeDelta: 0.01, longitudeDelta: 0.01)
        )
        _region = State(initialValue: defaultRegion)
        if #available(iOS 17.0, *) {
            _cameraPosition = State(initialValue: .region(defaultRegion))
        }
    }
    
    @Environment(\.navigationDepth) private var navigationDepth
    @State private var isCompactWeekView = false
    @State private var showingAddTask = false
    @State private var showingTaskFilter = false
    /// RULEBOOK 1.89.0 §34 bug B9: the list opens on Active (it opened on "Assigned to me", empty for most managers).
    @State private var selectedProjectTaskScope: ProjectTaskListScope = .active
    @State private var projectTasksSearchText = ""
    /// RULEBOOK 1.91.0 §34 (decision B, web `TaskList` mode `location`): the job's Tasks tab has the main screen's
    /// filters and sort (no project / small works filter: the job is fixed), remembered per organisation under the
    /// "location" scope, apart from the main Tasks screen.
    @State private var jobTaskFilters: TaskFilterSet = .none
    @State private var jobTaskSort: TaskSortChoice = .overdueFirst
    @State private var jobTaskFiltersLoadedFor: String? = nil
    @State private var openVariationCount = 0
    /// The organisation's former people, so one deleted person counts once on the Active users tile.
    @State private var formerPeople: [[String: Any]] = []
    @State private var openedManageTile: DetailTile?
    @State private var showingLocationPage = false
    
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                detailHeroCard
                VStack(alignment: .leading, spacing: 0) {
                    PPSectionHeader("Manage")
                    overviewTiles
                    PPSectionHeader("Details")
                    detailSummaryCard
                }
                .padding(.bottom, 28)
                .ppContentSheet()
            }
        }
        .background(PPColor.page.ignoresSafeArea())
        .navigationTitle(detailRootTitle)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .background(SwipeBackEnabler())
        .ppNavyNavigationBar()
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                Button(action: { dismiss() }) {
                    Image(systemName: "chevron.left")
                }
                .buttonStyle(PPOnNavyCircleButtonStyle(size: 36))
                .accessibilityLabel("Back")
                .accessibilityIdentifier("projectDetail.back")
            }
            if canEditCurrentWorkItem {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        showingEditProject = true
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .buttonStyle(PPOnNavyCircleButtonStyle(size: 36))
                    .accessibilityIdentifier("projectDetail.edit")
                    .accessibilityLabel("Edit project details")
                }
            }
        }
        .preference(key: HideBottomMenuKey.self, value: true)
        .background(
            // Use background to ensure preference propagates through NavigationStack
            Color.clear
                .preference(key: HideBottomMenuKey.self, value: true)
        )
        .sheet(isPresented: $showingScheduleOperative, onDismiss: {
            scheduleOperativeGroupId = nil
        }) {
            ScheduleOperativeView(
                project: project,
                // 1.39.0: the seed booking state was never set (dead code removed); editing goes through
                // `scheduleOperativeGroupId` or the booking edit sheet.
                editingBooking: nil,
                editingGroupId: scheduleOperativeGroupId,
                onBooked: { days in
                    if let week = OrganizationWeekSupport.returnWeekStart(forBookedDays: days) { selectedWeek = week }
                }
            )
                .environmentObject(bookingStore)
                .environmentObject(operativeStore)
                .environmentObject(projectStore)
                .environmentObject(holidayStore)
                .environmentObject(userStore)
                .environmentObject(firebaseBackend)
                .environmentObject(managerScheduleStore)
                .environmentObject(notificationService)
                .environmentObject(smartCache)
                .preference(key: HideBottomMenuKey.self, value: true)
        }
        .sheet(item: $bookingEditTarget, onDismiss: {
            groupMemberEditId = nil
            let pending = afterBookingEditDismiss
            afterBookingEditDismiss = nil
            pending?()
        }) { target in
            projectDetailBookingEditSheet(for: target)
                .preference(key: HideBottomMenuKey.self, value: true)
        }
        .alert(
            "Booking not deleted",
            isPresented: Binding(
                get: { labourDeleteRefusalMessage != nil },
                set: { if !$0 { labourDeleteRefusalMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) { labourDeleteRefusalMessage = nil }
                .accessibilityIdentifier("projectDetail.deleteRefused.ok")
        } message: {
            Text(labourDeleteRefusalMessage ?? "")
        }
        .alert(item: $bookingEditSaveAlert) { alert in
            Alert(
                title: Text(alert.title),
                message: Text(alert.message),
                dismissButton: .default(Text("OK"))
            )
        }
        .sheet(isPresented: $showingScheduleSubcontractor) {
            ScheduleSubcontractorView(project: project, onBooked: { days in
                if let week = OrganizationWeekSupport.returnWeekStart(forBookedDays: days) { selectedWeek = week }
            })
                .environmentObject(subcontractorStore)
                .preference(key: HideBottomMenuKey.self, value: true)
        }
        .bookingConflictSheet(leaveGate)
        .sheet(item: $quickAddRequest) { request in
            let policy = firebaseBackend.payrollPolicy(for: request.day)
            ScheduleQuickAddSheet(
                personName: request.person.name,
                day: request.day,
                policy: policy,
                clocks: ScheduleWeekGrid.slotClocks(policy: policy),
                existingPaidHours: ScheduleWeekGrid.paidHours(
                    operativeIds: request.person.operativeIds,
                    userIds: request.person.userIds,
                    day: request.day,
                    operativeBookings: bookingStore.bookings,
                    managerBookings: managerScheduleStore.managerSiteBookings,
                    policy: policy
                ),
                existingCoverageRows: ScheduleWeekGrid.coverageRows(
                    operativeIds: request.person.operativeIds,
                    userIds: request.person.userIds,
                    day: request.day,
                    operativeBookings: bookingStore.bookings,
                    managerBookings: managerScheduleStore.managerSiteBookings
                ),
                showsNotes: request.person.savesAsOperativeBooking,
                onSave: { draft, replaces in
                    await commitQuickAdd(request, draft: draft, policy: policy, replaces: replaces)
                },
                onCancel: { quickAddRequest = nil },
                leaveConflicts: { draft in
                    // RULEBOOK 1.41.0 §5: an overlap is an orange row (✓ book both, ✕ drop, Replace when the viewer may
                    // delete every overlapping booking), like every other booking flow; before 1.41.0 Quick Add refused it.
                    quickAddClashRows(request, draft: draft, policy: policy) +
                    // RULEBOOK 1.16.0 `bookingLeaveConflicts`: leave on this day for this person and slot.
                    BookingLeaveConflictItems.items(
                        booked: [.init(
                            // RULEBOOK 1.133.0 (P76): `leaveCheckPersonForBooking` laid over the row's ids.
                            person: BookingLeaveConflictInputs.withLeaveCheckPerson(
                                BookingLeaveConflictItems.person(
                                    operativeIds: request.person.operativeIds,
                                    userIds: request.person.userIds,
                                    // RULEBOOK 1.104.0: leave stored under the person's email is matched too.
                                    email: BookingLeaveConflictItems.email(
                                        operativeIds: request.person.operativeIds,
                                        userIds: request.person.userIds,
                                        operatives: operativeStore.allOperatives,
                                        users: userStore.organizationUsers
                                    )
                                ),
                                operatives: operativeStore.allOperatives,
                                users: userStore.organizationUsers
                            ),
                            name: request.person.name
                        )],
                        dates: [request.day],
                        holidays: holidayStore.bookings,
                        users: userStore.organizationUsers,
                        policy: policy,
                        timeSlot: draft.timeSlot.rawValue,
                        workStartTime: draft.workStart,
                        workEndTime: draft.workEnd
                    )
                }
            )
            .environmentObject(bookingStore)
            .environmentObject(managerScheduleStore)
            .environmentObject(operativeStore)
            .environmentObject(userStore)
            .environmentObject(firebaseBackend)
            .environmentObject(notificationService)
        }
        .sheet(item: $subcontractorEditBooking) { booking in
            SubcontractorBookingEditSheet(
                booking: booking,
                // RULEBOOK 1.33.0 §2: deleting a subcontractor booking is online only (`booking.delete_subcontractor`).
                deleteDisabledReason: OfflinePolicy.isEnabled(.deleteSubcontractorBooking, isOnline: smartCache.isOnline)
                    ? nil : OfflinePolicy.onlineOnlyMessage
            ) {
                subcontractorEditBooking = nil
            }
            .environmentObject(firebaseBackend)
            .environmentObject(subcontractorStore)
            .preference(key: HideBottomMenuKey.self, value: true)
        }
        .sheet(isPresented: $showingEditProject) {
            EditProjectView(project: project)
                .environmentObject(projectStore)
                .environmentObject(operativeStore)
                .environmentObject(userStore)
                .preference(key: HideBottomMenuKey.self, value: true)
        }
        .onAppear {
            applyCatalogueDeepLinkFocus()
            geocodeAddress()
            if firebaseBackend.noteScheduleNeedsFullHistory() {
                managerScheduleStore.loadData(force: true)
            }
            loadWeekBookings(force: true)
            loadWeekViewPreference()
            Task {
                await taskStore.loadData()
                await refreshOpenVariationCount()
            }
            Task {
                guard canViewActiveOperatives, formerPeople.isEmpty,
                      let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId else { return }
                formerPeople = await firebaseBackend.loadFormerPeople(organizationId: organizationId)
            }
        }
        .onChange(of: navigationDepth) { _, _ in
            Task { await refreshOpenVariationCount() }
        }
        .onChange(of: bookingEditAlertBlocked) { _, blocked in
            // 1.33.1 review NIT 6: the sheet or alert that held an Edit booking outcome back has closed.
            if !blocked { deliverPendingBookingEditSaveAlert() }
        }
        .onChange(of: showingAddTask) { _, isOpen in
            if !isOpen {
                Task {
                    await taskStore.loadData()
                }
            }
        }
        .onChange(of: project.updatedAt) { _, _ in
            geocodeAddress()
        }
        .onChange(of: selectedWeek) { _, _ in
            // Week navigation uses in-memory data; avoid reloading network on every tap.
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("managerScheduleDidChange"))) { _ in
            // Store state is already updated by save/delete paths; avoid immediate refetch storms.
        }
        .onDisappear {
            // When leaving, the preference will automatically reset
            // because the view is removed from the hierarchy
        }
    }
    
    // MARK: - Detail layout (revamp)

    private var detailRootTitle: String {
        project.isSmallWorksDocument ? "Small work" : "Project"
    }

    /// Home-style navy header: job number, type, status, site, and timeline progress.
    private var detailHeroCard: some View {
        // RULEBOOK 1.122.0 §21 `worksCardProgress(job, now, timeZone)`: the same percent as the job's list card.
        let percent = min(max(CanonicalBusinessEngine.worksCardProgress(project) ?? 0, 0), 100)
        let pct = Double(percent) / 100
        let daysLeft = heroDaysLeftStat
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 8) {
                PPNavyPageTitle(
                    eyebrow: project.client.name,
                    title: project.jobNumber,
                    subtitle: project.siteName
                )
                Spacer(minLength: 8)
                heroStatusPill
            }
            if let pill = heroJobTypePillText {
                PPOnNavyPill(text: pill)
                    .padding(.top, 10)
            }

            PPOnNavyProgressBar(fraction: pct)
                .padding(.top, 18)

            HStack(alignment: .top, spacing: 12) {
                PPStat(value: "\(percent)%", label: "Complete")
                PPStatDivider()
                PPStat(value: daysLeft.value, label: daysLeft.label)
                PPStatDivider()
                PPStat(value: "\(openTasksCount)", label: openTasksCount == 1 ? "Open task" : "Open tasks")
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 16)
        }
        .padding(.horizontal, PPMetrics.screenGutter)
        .padding(.top, 12)
        .padding(.bottom, PPMetrics.headerBottomPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .ppNavyHeader()
    }

    /// RULEBOOK 1.122.0 §21 `worksCardDeadline(job, now, timeZone)` split into a big number and a label for the header
    /// stats: days left as the number ("Day left" / "Days left"); any other answer ("Ends today", "Completed",
    /// "Inactive") as the label under "—".
    private var heroDaysLeftStat: (value: String, label: String) {
        guard let deadline = CanonicalBusinessEngine.worksCardDeadline(project) else { return ("—", "Days left") }
        if deadline.kind == .remaining, deadline.days > 0 {
            return ("\(deadline.days)", deadline.days == 1 ? "Day left" : "Days left")
        }
        return ("—", deadline.label.isEmpty ? "Days left" : deadline.label)
    }

    /// RULEBOOK 1.122.0 §21 `jobTypeDisplay(job)`: the stored type's words, in capitals as styling. A small works
    /// document shows no type pill in its header (unchanged); nil when the job has no type.
    private var heroJobTypePillText: String? {
        if project.isSmallWorksDocument { return nil }
        let label = jobTypeLabel
        return label.isEmpty ? nil : label.uppercased()
    }

    /// `jobTypeDisplay(job).label` as stored (case kept).
    private var jobTypeLabel: String {
        CanonicalBusinessEngine.jobTypeDisplay(project)?.label ?? ""
    }

    private var heroStatusPill: some View {
        PPOnNavyPill(text: project.status.rawValue, showsDot: true)
    }

    /// RULEBOOK 1.23.0 §21 `CanonicalBusinessEngine.jobTileBadges`: Scheduling (Tentative bookings), Tasks (not
    /// completed) and Active users (people booked on the job, each once under all their ids, plus subcontractor firms
    /// with an open booking). Memoised by its input.
    private var tileBadges: RulebookJobTileBadges {
        let jobId = project.id.uuidString
        // RULEBOOK 1.160.0 (owner 23 Dec: "list and tile agree"): the people the Active users list matches bookings to.
        let people = JobActiveUsersPeople(
            users: userStore.bookingNameUsers,
            operatives: operativeStore.allOperatives,
            managers: operativeStore.allManagers,
            formerPeople: formerPeople
        )
        let input: [String: Any] = [
            "jobId": jobId,
            "bookings": bookingStore.bookings.filter { $0.projectId == project.id }.map { booking -> [String: Any] in
                ["projectId": jobId, "operativeId": Booking.operativeMatchKey(for: booking.operativeId), "status": booking.status.rawValue]
            },
            "managerSiteBookings": managerScheduleStore.managerSiteBookings.filter { $0.locationId == project.id }.map { booking -> [String: Any] in
                ["userId": booking.userId, "locationId": jobId, "locationType": booking.locationType.rawValue]
            },
            "subcontractorBookings": subcontractorStore.bookings.filter { $0.projectId == project.id }.map { booking -> [String: Any] in
                ["projectId": jobId, "subcontractorId": booking.subcontractorId.uuidString, "status": booking.status.rawValue]
            },
            // RULEBOOK 1.91.0 §34: the Tasks badge counts the tasks this viewer may see (`visibleTasksForViewer`).
            "tasks": visibleJobTasks(taskStore.tasks.filter { $0.projectId == project.id }).map { ["projectId": jobId, "status": $0.status.rawValue] as [String: Any] },
            "people": people.foldRows,
            "formerPeople": people.formerPeople,
        ]
        return CanonicalBusinessEngine.jobTileBadges(input) ?? RulebookJobTileBadges(tentativeBookings: 0, openTasks: 0, activeUsers: 0)
    }

    private var schedulingAttentionCount: Int { tileBadges.tentativeBookings }

    private var openTasksCount: Int { tileBadges.openTasks }

    private func refreshOpenVariationCount() async {
        guard canAccessVariations,
              let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId else {
            await MainActor.run { openVariationCount = 0 }
            return
        }
        let count = await firebaseBackend.countOpenVariations(organizationId: orgId, parentId: project.documentId)
        await MainActor.run { openVariationCount = count }
    }

    private var detailSummaryCard: some View {
        let desc = project.description?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return PPGroupedCard {
            PPDetailRowLabel(title: "Client", value: project.client.name, symbol: "building.2.fill", family: .plan)
            PPRowDivider()
            if !managerDisplayName.isEmpty {
                PPDetailRowLabel(title: "Manager", value: managerDisplayName, symbol: "person.fill.checkmark", family: .people)
                PPRowDivider()
            }
            PPDetailRowLabel(title: "Timeline", value: timelineDetailSummary, symbol: "calendar", family: .trade)
            PPRowDivider()
            PPDetailRowLabel(
                title: "Description",
                value: desc.isEmpty ? "No description added" : desc,
                symbol: "text.alignleft",
                family: .system,
                valueColor: desc.isEmpty ? Color.secondary : Color.primary,
                multiline: true
            )
            PPRowDivider()
            detailsLocationButton
        }
    }

    /// Tappable Location control inside Details — opens the existing map / Apple Maps / Google Maps page.
    private var detailsLocationButton: some View {
        Button {
            showingLocationPage = true
        } label: {
            PPDetailRowLabel(
                title: "Location",
                value: locationDisplayText.isEmpty ? "Address, map and directions" : locationDisplayText,
                symbol: "mappin.and.ellipse",
                family: .sites,
                valueColor: PPColor.brand,
                showsChevron: true
            )
        }
        .accessibilityIdentifier("projectDetail.location")
        .buttonStyle(PPMenuRowButtonStyle())
        .accessibilityLabel("Location")
        .accessibilityHint("Opens the site location page with map and directions")
        .navigationDestination(isPresented: $showingLocationPage) {
            ScrollView {
                siteLocationSection
                    .padding()
            }
            .background(ProjectWorksRevampColors.canvas.ignoresSafeArea())
            .navigationTitle("Location")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private var timelineDetailSummary: String {
        let f = OrganizationWeekSupport.formatter("dd MMM yy")
        return "\(f.string(from: project.startDate)) – \(f.string(from: project.endDate))"
    }

    private var overviewTiles: some View {
        let availableTiles: [DetailTile] = {
            if userStore.isOperativeMode() {
                if userStore.canViewMaterials() {
                    return userStore.canViewSiteAudit() ? [.tasks, .materials, .healthSafety, .deadlines, .siteAudit] : [.tasks, .materials, .healthSafety, .deadlines]
                }
                return userStore.canViewSiteAudit() ? [.tasks, .healthSafety, .deadlines, .siteAudit] : [.tasks, .healthSafety, .deadlines]
            }
            // RULEBOOK §2 `canScheduleOperatives`: the Scheduling tile only for someone who may schedule.
            var tiles: [DetailTile] = userStore.canOpenJobScheduling() ? [.scheduling] : []
            if canConfigureProjectVisibility {
                tiles.append(.visibility)
            }
            tiles.append(contentsOf: [.tasks, .materials, .healthSafety, .deadlines, .siteAudit])
            if canAccessVariations {
                tiles.append(.variations)
            }
            if canViewActiveOperatives {
                tiles.append(.activeUsers)
            }
            return tiles
        }()

        return LazyVGrid(columns: PPQuickActionGrid.columns, spacing: PPQuickActionGrid.rowSpacing) {
            ForEach(availableTiles) { tile in
                Button {
                    openedManageTile = tile
                } label: {
                    manageTileContents(for: tile)
                }
                .accessibilityIdentifier("projectDetail.row.\(tile.id)")
                .buttonStyle(PPPressableButtonStyle())
            }
        }
        .navigationDestination(item: $openedManageTile) { tile in
            tileDestination(for: tile)
        }
    }

    private func manageTileContents(for tile: DetailTile) -> some View {
        PPManageTileLabel(
            title: tile.rawValue,
            symbol: tile.icon,
            family: tileFamily(for: tile),
            badge: manageTileBadgeCount(for: tile),
            badgeColor: manageTileBadgeColor(for: tile)
        )
    }

    private func manageTileBadgeCount(for tile: DetailTile) -> Int? {
        switch tile {
        case .scheduling: return schedulingAttentionCount
        case .tasks: return openTasksCount
        case .variations: return openVariationCount > 0 ? openVariationCount : nil
        case .activeUsers: return activeBookedPeopleCount > 0 ? activeBookedPeopleCount : nil
        default: return nil
        }
    }

    private var activeBookedPeopleCount: Int { tileBadges.activeUsers }

    private func manageTileBadgeColor(for tile: DetailTile) -> Color {
        switch tile {
        case .scheduling: return PPColor.danger
        default: return PPColor.brand
        }
    }

    /// Icon colour family for each Manage tile (Home's quick-action families).
    private func tileFamily(for tile: DetailTile) -> PPFamily {
        switch tile {
        case .scheduling, .deadlines: return .plan
        case .tasks, .healthSafety, .location: return .sites
        case .visibility, .activeUsers: return .people
        case .materials, .variations: return .trade
        case .siteAudit: return .system
        }
    }

    @ViewBuilder
    private func tileDestination(for tile: DetailTile) -> some View {
        switch tile {
        case .visibility:
            ProjectVisibilitySettingsView(projectId: project.id)
                .environmentObject(projectStore)
                .environmentObject(userStore)
        case .siteAudit:
            SiteAuditProjectHubView(project: project)
                .environmentObject(firebaseBackend)
                .environmentObject(userStore)
                .environmentObject(projectStore)
                .environmentObject(bookingStore)
                .environmentObject(operativeStore)
        case .variations:
            VariationsListView(project: project)
                .environmentObject(firebaseBackend)
                .environmentObject(userStore)
                .environmentObject(operativeStore)
                .environmentObject(notificationService)
        case .materials:
            // Materials contains its own `List` and expandable layout; nesting it inside `ScrollView` gives the
            // list an unbounded height and often collapses the rows to zero (looks like “nothing saved”).
            MaterialsView(project: project)
                .environmentObject(userStore)
                .environmentObject(firebaseBackend)
                .navigationTitle(tile.rawValue)
                .navigationBarTitleDisplayMode(.inline)
        case .healthSafety:
            ProjectHealthSafetyView(project: project)
                .environmentObject(userStore)
                .environmentObject(smartCache)
        case .deadlines:
            ProjectDeadlinesView(project: project)
        case .activeUsers:
            ProjectActiveOperativesView(project: project)
                .environmentObject(bookingStore)
                .environmentObject(operativeStore)
                .environmentObject(managerScheduleStore)
                .environmentObject(subcontractorStore)
                .environmentObject(userStore)
                .environmentObject(firebaseBackend)
        case .scheduling:
            if userStore.canOpenJobScheduling() {
                schedulingContent
                    .navigationTitle(tile.rawValue)
                    .navigationBarTitleDisplayMode(.inline)
                    .ppNavyNavigationBar()
            } else {
                // RULEBOOK §2 `canScheduleOperatives`: never shown to an operative, whatever way they got here.
                ContentUnavailableView(
                    JobSchedulingAccessCopy.noAccessTitle,
                    systemImage: "lock.fill",
                    description: Text(JobSchedulingAccessCopy.noAccessMessage)
                )
                .navigationTitle(tile.rawValue)
                .navigationBarTitleDisplayMode(.inline)
                .ppNavyNavigationBar()
            }
        case .tasks, .location:
            ScrollView {
                VStack(spacing: 20) {
                    switch tile {
                    case .tasks:
                        tasksContent
                    case .location:
                        siteLocationSection
                    default:
                        EmptyView()
                    }
                }
                .padding()
            }
            .navigationTitle(tile == .tasks ? "Tasks" : tile.rawValue)
            .navigationBarTitleDisplayMode(.inline)
        }
    }
    
    /// Scheduling (docs/design/booking-ui 3.1): navy header with the job, week switcher and counts, then the light
    /// sheet with the two booking cards, the week card and the legend.
    private var schedulingContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                schedulingNavyHeader
                VStack(alignment: .leading, spacing: 14) {
                    // RULEBOOK §2 `canWriteBooking`: one answer per render for both cards.
                    schedulingDualActions(
                        mayBookPeople: schedulingTapAction(.scheduleDay(subcontractor: false)) == .openScheduler,
                        mayBookSub: schedulingTapAction(.scheduleDay(subcontractor: true)) == .openScheduler
                    )
                        .padding(.top, 16)
                    schedulingWeekOverviewSection
                }
                .padding(.bottom, 28)
                .ppContentSheet()
            }
        }
        .background(PPColor.page.ignoresSafeArea())
        // RULEBOOK 1.41.0 §21: a person-day tile with several bookings asks which one to open. Presented from this
        // pushed screen (a dialog on the detail page root never showed while Scheduling was pushed on top). The pick
        // opens once the chooser has closed, so its edit sheet is never presented over a closing sheet.
        .sheet(item: $schedulingDayChooser, onDismiss: {
            guard let pick = schedulingDayPick else { return }
            schedulingDayPick = nil
            openSchedulingBooking(row: pick.row, day: pick.day)
        }) { chooser in
            schedulingDayChooserSheet(chooser)
        }
        .onDisappear {
            schedulingDayChooser = nil
            schedulingDayPick = nil
        }
    }

    /// The list of a person-day's bookings (times, place and hours); tapping one opens its editor.
    private func schedulingDayChooserSheet(_ chooser: SchedulingDayChooser) -> some View {
        NavigationStack {
            List {
                Section {
                    ForEach(chooser.day.allBookings) { choice in
                        Button {
                            schedulingDayPick = SchedulingDayChooser(
                                row: chooser.row,
                                day: SchedulingGridDayCell(
                                    id: chooser.day.id,
                                    date: chooser.day.date,
                                    kind: chooser.day.kind,
                                    operativeBooking: choice.operativeBooking,
                                    managerBooking: choice.managerBooking,
                                    subcontractorBooking: choice.subcontractorBooking
                                )
                            )
                            schedulingDayChooser = nil
                        } label: {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(choice.label)
                                        .font(.body.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Text(schedulingChoicePlace(choice))
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 8)
                                Image(systemName: "chevron.right")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("projectDetail.dayChooser.\(choice.id)")
                    }
                } header: {
                    if let headline = chooser.day.dayLabel?.headline {
                        Text(headline)
                    }
                } footer: {
                    Text("Pick the booking to open.")
                }
            }
            .navigationTitle(chooser.row.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        schedulingDayPick = nil
                        schedulingDayChooser = nil
                    }
                }
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 0) {
                        Text(chooser.row.name).font(.headline)
                        Text(chooser.day.date.formatted(Date.FormatStyle(date: .complete, time: .omitted, timeZone: OrganizationRulebookContext.timeZone)))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    /// Where a chooser booking is: this job for labour and job manager bookings, the firm's booking otherwise.
    private func schedulingChoicePlace(_ choice: SchedulingGridBookingChoice) -> String {
        let job = "\(project.jobNumber) \(project.siteName)"
        if choice.operativeBooking != nil { return "Labour · \(job)" }
        if choice.managerBooking != nil { return "Manager schedule · \(job)" }
        return "Sub contractor · \(job)"
    }

    private func applyCatalogueDeepLinkFocus() {
        guard WorkCatalogueDeepLink.focusProjectId == project.id else { return }
        if let key = WorkCatalogueDeepLink.pendingDayKey,
           let date = CanonicalBusinessEngine.date(fromDayKey: key) {
            selectedWeek = date
            expandedSchedulingDayKeys = [OrganizationRulebookContext.calendar.startOfDay(for: date).timeIntervalSince1970]
        }
        if WorkCatalogueDeepLink.pendingSection == "healthSafety" {
            openedManageTile = .healthSafety
        } else if WorkCatalogueDeepLink.pendingSection == "variations", canAccessVariations {
            // A variation notice (`notificationDestination` → `variations` / `variationDetail`).
            openedManageTile = .variations
        } else if WorkCatalogueDeepLink.pendingSection == "materials",
                  !userStore.isOperativeMode() || userStore.canViewMaterials() {
            // RULEBOOK 1.79.0: a material line notice (`notificationDestination` → `jobMaterials`), with the same gate
            // as the Materials tile.
            openedManageTile = .materials
        }
        WorkCatalogueDeepLink.focusProjectId = nil
        WorkCatalogueDeepLink.pendingDayKey = nil
        WorkCatalogueDeepLink.pendingSection = nil
    }

    private func ensureTodaySchedulingDayExpanded() {
        let todayKey = OrganizationRulebookContext.calendar.startOfDay(for: Date()).timeIntervalSince1970
        if expandedSchedulingDayKeys.isEmpty {
            expandedSchedulingDayKeys = [todayKey]
        } else if !expandedSchedulingDayKeys.contains(todayKey) {
            expandedSchedulingDayKeys.insert(todayKey)
        }
    }

    private func isSchedulingDayExpanded(_ date: Date) -> Bool {
        expandedSchedulingDayKeys.contains(OrganizationRulebookContext.calendar.startOfDay(for: date).timeIntervalSince1970)
    }

    private func toggleSchedulingDayExpanded(_ date: Date) {
        let key = OrganizationRulebookContext.calendar.startOfDay(for: date).timeIntervalSince1970
        if expandedSchedulingDayKeys.contains(key) {
            expandedSchedulingDayKeys.remove(key)
        } else {
            expandedSchedulingDayKeys.insert(key)
        }
    }

    /// Header: client · location label, job type pill, large code, name, week switcher and the week's counts.
    private var schedulingNavyHeader: some View {
        let counts = schedulingWeekOperativeAndSubCounts
        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 8) {
                Text(schedulingClientSubtitle.uppercased())
                    .font(.caption.weight(.semibold))
                    .tracking(0.8)
                    .foregroundStyle(PPColor.onNavySecondary)
                    .lineLimit(2)
                Spacer(minLength: 8)
                if !schedulingCategoryBadgeText.isEmpty {
                    PPOnNavyPill(text: schedulingCategoryBadgeText)
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(project.jobNumber)
                    .font(.system(.largeTitle, design: .rounded))
                    .fontWeight(.bold)
                    .foregroundStyle(PPBookingColor.headerTint)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                Text(project.siteName)
                    .font(.system(.title3, design: .rounded))
                    .fontWeight(.semibold)
                    .foregroundStyle(.white)
                    .lineLimit(2)
            }
            .accessibilityElement(children: .combine)
            schedulingWeekPickerCard
            PPStatRow(items: [
                PPStatItem(id: "ops", value: "\(counts.ops)", label: "Operatives & managers"),
                PPStatItem(id: "subs", value: "\(counts.subs)", label: "Subcontractors"),
            ])
        }
        .padding(.horizontal, PPMetrics.screenGutter)
        .padding(.top, 12)
        .padding(.bottom, PPMetrics.headerBottomPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .ppNavyHeader()
    }

    /// RULEBOOK 1.122.0 §21 `jobTypeDisplay(job)`, in capitals as styling: the stored type, also on a small works
    /// document (owner decision 8 Dec, P19 Q5: a small works document stored as CAT A shows CAT A, as its list card).
    private var schedulingCategoryBadgeText: String {
        jobTypeLabel.uppercased()
    }

    private var schedulingClientSubtitle: String {
        let loc = [project.townCity, UKPostcodeText.display(project.postcode)].filter { !$0.isEmpty }.joined(separator: " ")
        if loc.isEmpty { return project.client.name }
        return "\(project.client.name) · \(loc)"
    }

    private var schedulingWeekPickerCard: some View {
        HStack(alignment: .center, spacing: 10) {
            Button(action: { changeWeek(by: -1) }) {
                Image(systemName: "chevron.left")
            }
            .buttonStyle(PPOnNavyCircleButtonStyle(size: 36))
            .accessibilityIdentifier("projectDetail.back2")
            .accessibilityLabel("Previous week")
            VStack(spacing: 2) {
                PPOnNavyEyebrow(text: "Week of")
                Text(schedulingWeekDateText)
                    .font(.headline)
                    .monospacedDigit()
                    .foregroundStyle(.white)
            }
            .frame(maxWidth: .infinity)
            .accessibilityElement(children: .combine)
            Button(action: { changeWeek(by: 1) }) {
                Image(systemName: "chevron.right")
            }
            .buttonStyle(PPOnNavyCircleButtonStyle(size: 36))
            .accessibilityIdentifier("projectDetail.chevronRight")
            .accessibilityLabel("Next week")
        }
        .padding(10)
        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(PPColor.onNavyStroke, lineWidth: 0.5)
        )
    }

    private var schedulingWeekDateText: String {
        let f = DateFormatter()
        f.timeZone = OrganizationRulebookContext.timeZone
        f.dateFormat = "d MMM yyyy"
        return f.string(from: weekStartDate)
    }

    private var schedulingWeekOfTitle: String {
        let f = DateFormatter()
        f.timeZone = OrganizationRulebookContext.timeZone
        f.dateFormat = "d MMM yyyy"
        return "Week of \(f.string(from: weekStartDate))"
    }

    /// Unique people booked this week (ops + managers vs subcontractors).
    private var schedulingWeekOperativeAndSubCounts: (ops: Int, subs: Int) {
        var opIds = Set<UUID>()
        var mgrIds = Set<String>()
        var subIds = Set<UUID>()
        for day in weekDays {
            for b in bookingsForDate(day) { opIds.insert(b.operativeId) }
            for b in managerBookingsForDate(day) { mgrIds.insert(b.userId) }
            for b in subcontractorBookingsForDate(day) { subIds.insert(b.subcontractorId) }
        }
        return (opIds.count + mgrIds.count, subIds.count)
    }

    private func schedulingDualActions(mayBookPeople: Bool, mayBookSub: Bool) -> some View {
        // Both cards share PPBookingActionCardLabel + PPBookingActionCardButtonStyle; the vertical fixedSize lets
        // each card fill the taller card's height so "Book people" and "Book a sub" always match.
        // RULEBOOK §2 `canWriteBooking`: the cards open the booking screens only where the save would be allowed.
        HStack(alignment: .top, spacing: 10) {
            Button(action: {
                guard mayBookPeople else { return }
                scheduleOperativeGroupId = nil
                showingScheduleOperative = true
            }) {
                PPBookingActionCardLabel(title: "Book people", subtitle: "Operatives & managers", symbol: "person.2.fill", family: .plan)
            }
            .accessibilityIdentifier("projectDetail.person2Fill")
            .buttonStyle(PPBookingActionCardButtonStyle())
            .disabled(!mayBookPeople)
            .opacity(mayBookPeople ? 1 : 0.4)
            Button(action: {
                guard mayBookSub else { return }
                showingScheduleSubcontractor = true
            }) {
                PPBookingActionCardLabel(title: "Book a sub", subtitle: "Subcontractors", symbol: "building.2.fill", family: .people)
            }
            .accessibilityIdentifier("projectDetail.building2Fill")
            .buttonStyle(PPBookingActionCardButtonStyle())
            .disabled(!mayBookSub)
            .opacity(mayBookSub ? 1 : 0.4)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var schedulingOperativeGradient: LinearGradient {
        LinearGradient(
            colors: [ProjectWorksRevampColors.blue, ProjectWorksRevampColors.blueLight],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    private var schedulingSubcontractorGradient: LinearGradient {
        LinearGradient(
            colors: [Color(red: 0.325, green: 0.290, blue: 0.718), Color(red: 0.498, green: 0.467, blue: 0.867)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    private var schedulingWeekOverviewSection: some View {
        let staffRows = schedulingOpsAndManagersRows
        let subRows = schedulingSubcontractorRows
        return VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 0) {
                // The rows are built once per render and shared with the day counts.
                schedulingGridHeader(counts: schedulingDayHeadcounts(staffRows: staffRows, subRows: subRows))
                schedulingSectionLabel(
                    "Operatives & managers",
                    count: staffRows.isEmpty ? nil : "\(staffRows.count) \(staffRows.count == 1 ? "person" : "people")"
                )
                if staffRows.isEmpty && schedulingRosterStillLoading {
                    // Review 1.41 #5: a booking whose person the phone cannot name yet is left off the grid, so while
                    // the roster loads the week says so rather than flashing "No operatives or managers booked".
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("Loading people…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 12)
                    .padding(.horizontal, 12)
                } else if staffRows.isEmpty {
                    schedulingEmptyRow("No operatives or managers booked this week")
                } else {
                    ForEach(staffRows) { row in
                        schedulingPersonGridRow(row)
                    }
                }
                // Owner 11 Nov: no Subcontractors section on a week with no subcontractor booked; the "Book a sub"
                // card above is the way in. A week with one shows the section as before.
                if ScheduleWeekGrid.showsSubcontractorSection(subRows.map(\.person)) {
                    schedulingSectionLabel("Subcontractors", count: "\(subRows.count)")
                        .padding(.top, 8)
                    ForEach(subRows) { row in
                        schedulingPersonGridRow(row)
                    }
                }
            }
            .ppBookingCard(padding: 12)
            SchedulingV2Legend()
                .padding(.horizontal, 4)
        }
        .task(id: OrganizationRulebookContext.dayKey(weekStartDate)) {
            await loadSchedulingBankHolidays()
        }
    }

    /// Loads the region's bank holidays for the visible week (the years around it), then lets the grid mark leave.
    /// A failed load still finishes (the cached list, or none), as web's `loaded` does.
    /// Not ready again for each new week until its load finishes, or for at most
    /// `ScheduleLeaveMarksGate.bankHolidayWaitCapSeconds` (then the cached bank holidays are used).
    private func loadSchedulingBankHolidays() async {
        let region = CanonicalBusinessEngine.resolvedBankHolidayRegion(for: firebaseBackend.currentOrganization)
        let week = weekStartDate
        await ScheduleLeaveMarksGate.waitForBankHolidays(setReady: { scheduleBankHolidaysReady = $0 }) {
            if let region {
                await BankHolidayService.shared.ensureLoaded(region: region, referenceDate: week)
            }
        }
    }

    // MARK: - Scheduling v2 person × day grid

    private enum SchedulingGridPersonKind {
        case operative(UUID)
        case manager(String)
        case subcontractor(UUID)
    }

    private struct SchedulingGridDayCell: Identifiable {
        let id: TimeInterval
        let date: Date
        let kind: SchedulingV2CellKind
        let operativeBooking: Booking?
        let managerBooking: ManagerSiteBooking?
        let subcontractorBooking: SubcontractorBooking?
        /// RULEBOOK 1.37.0 `jobScheduleLeaveMarks`: this day's annual leave for the person (nil when none).
        var leave: RulebookScheduleLeaveMark? = nil
        /// RULEBOOK 1.41.0 `scheduleDayCell`: the tile's text ("26h · 2 bookings").
        var dayLabel: RulebookScheduleDayCell? = nil
        /// Every booking on the tile; a tap with more than one opens a chooser (1.41.0), so each stays editable.
        var allBookings: [SchedulingGridBookingChoice] = []
    }

    /// One booking of a person-day tile, for the chooser (RULEBOOK 1.41.0 §21).
    private struct SchedulingGridBookingChoice: Identifiable {
        let id: String
        let label: String
        let operativeBooking: Booking?
        let managerBooking: ManagerSiteBooking?
        let subcontractorBooking: SubcontractorBooking?
    }

    /// The day being chosen from (more than one booking on a person-day tile).
    private struct SchedulingDayChooser: Identifiable {
        let id = UUID()
        let row: SchedulingGridPersonRow
        let day: SchedulingGridDayCell
    }

    private struct QuickAddRequest: Identifiable {
        let id = UUID()
        var person: ScheduleWeekPerson
        var day: Date
    }

    private struct SchedulingGridPersonRow: Identifiable {
        let id: String
        let name: String
        let initials: String
        let role: ScheduleWeekAccountRole
        let person: ScheduleWeekPerson
        let personKind: SchedulingGridPersonKind
        let days: [SchedulingGridDayCell]
    }

    private var schedulingPersonColumnWidth: CGFloat { 92 }

    private func schedulingDayHeadcounts(staffRows: [SchedulingGridPersonRow], subRows: [SchedulingGridPersonRow]) -> [Int] {
        let rows = staffRows + subRows
        return (0..<weekDays.count).map { index in
            rows.filter { row in
                guard index < row.days.count else { return false }
                switch row.days[index].kind {
                case .empty, .annualLeave:
                    return false
                default:
                    return true
                }
            }.count
        }
    }

    /// The week has bookings but the roster that names their people is still loading (or not loaded yet).
    private var schedulingRosterStillLoading: Bool {
        let hasBookings = weekDays.contains { !bookingsForDate($0).isEmpty || !managerBookingsForDate($0).isEmpty }
        guard hasBookings else { return false }
        return userStore.isLoading || operativeStore.isLoading
            || (userStore.organizationUsers.isEmpty && operativeStore.allOperatives.isEmpty)
    }

    private var schedulingOpsAndManagersRows: [SchedulingGridPersonRow] {
        var opIds = Set<UUID>()
        var mgrIds = Set<String>()
        for day in weekDays {
            for b in bookingsForDate(day) { opIds.insert(b.operativeId) }
            for b in managerBookingsForDate(day) { mgrIds.insert(b.userId) }
        }
        let people = ScheduleWeekGrid.staffRows(
            operativeIds: opIds,
            userIds: mgrIds,
            operatives: operativeStore.allOperatives,
            // RULEBOOK §6 / §11: rows are named and grouped from every users document (`bookingNameUsers`), as web's
            // week grid reads its whole roster; the listed roster alone left booked people as "Unknown person".
            users: userStore.bookingNameUsers
        ).map { person -> (ScheduleWeekPerson, SchedulingGridPersonKind) in
            let kind: SchedulingGridPersonKind = person.role == .operative || (person.role == .unknown && !person.operativeIds.isEmpty)
                ? .operative(person.saveOperativeId ?? person.operativeIds.first ?? UUID())
                : .manager(person.saveUserId ?? person.id)
            return (person, kind)
        }
        // RULEBOOK 1.37.0: one `jobScheduleLeaveMarks` call for every person and day on the grid (review #211, 4).
        let leave = schedulingLeaveMarks(people: people)
        return people.map { person, kind in
            makeSchedulingPersonRow(person: person, kind: kind, leaveMarks: leave[person.id] ?? [])
        }
    }

    private var schedulingSubcontractorRows: [SchedulingGridPersonRow] {
        var subIds = Set<UUID>()
        for day in weekDays {
            for b in subcontractorBookingsForDate(day) { subIds.insert(b.subcontractorId) }
        }
        return ScheduleWeekGrid.subcontractorRows(ids: subIds) { id in
            subcontractorStore.subcontractors.first(where: { $0.id == id })?.name ?? "Subcontractor"
        }.map { person in
            makeSchedulingPersonRow(
                person: person,
                kind: .subcontractor(person.subcontractorId ?? UUID()),
                leaveMarks: []
            )
        }
    }

    private func schedulingCombinedDayCell(
        day: Date,
        dayId: TimeInterval,
        operativeIds: [UUID],
        userIds: [String],
        leave: RulebookScheduleLeaveMark?
    ) -> SchedulingGridDayCell {
        // RULEBOOK 1.41.0 §21 (owner option a): one tile per person-day — every booking's pay-rule figures go to
        // `scheduleDayCell`, and every booking stays reachable (a chooser when there is more than one).
        var figures: [RulebookScheduleDayBooking] = []
        var choices: [SchedulingGridBookingChoice] = []
        var operativeBooking: Booking?
        var managerBooking: ManagerSiteBooking?
        for booking in bookingsForDate(day) where operativeIds.contains(booking.operativeId) {
            let policy = firebaseBackend.payrollPolicy(for: booking.date)
            let result = booking.payrollHoursResult(policy: policy)
            figures.append(.from(result, timeSlot: booking.timeSlot.rawValue))
            choices.append(SchedulingGridBookingChoice(
                id: "o:\(booking.id.uuidString)",
                label: "\(booking.scheduleLabel(policy: policy)) · \(SchedulingV2CellKindBuilder.hoursLabel(result.totalPaidHours))",
                operativeBooking: booking, managerBooking: nil, subcontractorBooking: nil
            ))
            if operativeBooking == nil { operativeBooking = booking }
        }
        for booking in managerBookingsForDate(day) where userIds.contains(booking.userId) {
            let policy = firebaseBackend.payrollPolicy(for: booking.date)
            let result = booking.payrollHoursResult(policy: policy)
            let slot: TimeSlot = {
                switch booking.timeSlot {
                case .morning: return .morning
                case .afternoon: return .afternoon
                case .fullDay: return .fullDay
                case .customHours: return .customHours
                }
            }()
            figures.append(.from(result, timeSlot: slot.rawValue))
            let clock = booking.workStartTime.flatMap { s in booking.workEndTime.map { "\(s)–\($0)" } } ?? booking.timeSlot.displayName
            choices.append(SchedulingGridBookingChoice(
                id: "m:\(booking.id.uuidString)",
                label: "\(clock) · \(SchedulingV2CellKindBuilder.hoursLabel(result.totalPaidHours))",
                operativeBooking: nil, managerBooking: booking, subcontractorBooking: nil
            ))
            if managerBooking == nil { managerBooking = booking }
        }
        if !figures.isEmpty {
            let dayCell = CanonicalBusinessEngine.scheduleDayCell(bookings: figures, onLeave: leave != nil)
            let kind = dayCell.map(SchedulingV2CellKindBuilder.fromDayCell) ?? SchedulingV2CellKindBuilder.fromBooking(
                paidHours: figures.reduce(0) { $0 + $1.paidHours },
                overtimeHours: figures.reduce(0) { $0 + $1.overtimeHours },
                timeSlot: nil
            )
            return SchedulingGridDayCell(
                id: dayId,
                date: day,
                kind: kind,
                operativeBooking: operativeBooking,
                managerBooking: operativeBooking == nil ? managerBooking : nil,
                subcontractorBooking: nil,
                leave: leave,
                dayLabel: dayCell,
                allBookings: choices
            )
        }
        if let leave {
            return SchedulingGridDayCell(
                id: dayId, date: day, kind: .annualLeave(leave),
                operativeBooking: nil, managerBooking: nil, subcontractorBooking: nil,
                leave: leave
            )
        }
        return SchedulingGridDayCell(
            id: dayId, date: day, kind: .empty,
            operativeBooking: nil, managerBooking: nil, subcontractorBooking: nil
        )
    }

    private func makeSchedulingPersonRow(
        person: ScheduleWeekPerson,
        kind: SchedulingGridPersonKind,
        leaveMarks: [RulebookScheduleLeaveMark?]
    ) -> SchedulingGridPersonRow {
        let resolvedOperativeIds = person.operativeIds
        let resolvedUserIds = person.userIds
        let days: [SchedulingGridDayCell] = weekDays.enumerated().map { index, day in
            let dayId = OrganizationRulebookContext.calendar.startOfDay(for: day).timeIntervalSince1970
            let leave = index < leaveMarks.count ? leaveMarks[index] : nil
            if !resolvedOperativeIds.isEmpty || !resolvedUserIds.isEmpty {
                return schedulingCombinedDayCell(
                    day: day,
                    dayId: dayId,
                    operativeIds: resolvedOperativeIds,
                    userIds: resolvedUserIds,
                    leave: leave
                )
            }
            switch kind {
            case .operative(let opId):
                let booking = bookingsForDate(day).first(where: { $0.operativeId == opId })
                if let booking {
                    let p = firebaseBackend.payrollPolicy(for: booking.date)
                    let cell = SchedulingV2CellKindBuilder.fromBooking(
                        paidHours: booking.paidBookedHours(policy: p),
                        overtimeHours: CanonicalBusinessEngine.scheduleCellHours(booking.payrollHoursResult(policy: p).scheduleCellHoursInput)?.overtimeHours ?? 0,
                        timeSlot: booking.timeSlot
                    )
                    return SchedulingGridDayCell(
                        id: dayId,
                        date: day,
                        kind: cell,
                        operativeBooking: booking,
                        managerBooking: nil,
                        subcontractorBooking: nil,
                        leave: leave
                    )
                }
                if let leave {
                    return SchedulingGridDayCell(
                        id: dayId, date: day, kind: .annualLeave(leave),
                        operativeBooking: nil, managerBooking: nil, subcontractorBooking: nil,
                        leave: leave
                    )
                }
            case .manager(let userId):
                let booking = managerBookingsForDate(day).first(where: { $0.userId == userId })
                if let booking {
                    let p = firebaseBackend.payrollPolicy(for: booking.date)
                    let mappedSlot: TimeSlot = {
                        switch booking.timeSlot {
                        case .morning: return .morning
                        case .afternoon: return .afternoon
                        case .fullDay: return .fullDay
                        case .customHours: return .customHours
                        }
                    }()
                    let cell = SchedulingV2CellKindBuilder.fromBooking(
                        paidHours: booking.paidBookedHours(policy: p),
                        overtimeHours: CanonicalBusinessEngine.scheduleCellHours(booking.payrollHoursResult(policy: p).scheduleCellHoursInput)?.overtimeHours ?? 0,
                        timeSlot: mappedSlot
                    )
                    return SchedulingGridDayCell(
                        id: dayId,
                        date: day,
                        kind: cell,
                        operativeBooking: nil,
                        managerBooking: booking,
                        subcontractorBooking: nil,
                        leave: leave
                    )
                }
                if let leave {
                    return SchedulingGridDayCell(
                        id: dayId, date: day, kind: .annualLeave(leave),
                        operativeBooking: nil, managerBooking: nil, subcontractorBooking: nil,
                        leave: leave
                    )
                }
            case .subcontractor(let subId):
                // RULEBOOK 1.41.0 §21: every booking of the firm that day on one tile (iOS showed only the first).
                let firmBookings = subcontractorBookingsForDate(day).filter { $0.subcontractorId == subId }
                if let booking = firmBookings.first {
                    // RULEBOOK 1.43.0 §21 `subcontractorScheduleCell` (owner rule, 14 Nov): a firm's day shows only its
                    // working window(s), start to finish, and the number of bookings — never paid hours, Std / OT or
                    // overtime lines (a firm's booking is not priced by the organisation's working hours). One plain
                    // colour. The chooser lists each booking's times only.
                    let p = firebaseBackend.payrollPolicy(for: booking.date)
                    let dayKey = CanonicalBusinessEngine.bookingDayKey(day)
                    func times(_ entry: SubcontractorBooking) -> (timeSlot: String?, workStartTime: String?, workEndTime: String?) {
                        (entry.timeSlot.rawValue, entry.workStartTime, entry.workEndTime)
                    }
                    let subCell = CanonicalBusinessEngine.subcontractorScheduleCell(
                        bookings: firmBookings.map(times),
                        policy: p,
                        dayKey: dayKey
                    )
                    // When the script does not answer: the stored start–finish (or the slot's name), never "0h".
                    func storedTimes(_ entry: SubcontractorBooking) -> String {
                        let start = entry.workStartTime?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        let end = entry.workEndTime?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        return start.isEmpty || end.isEmpty ? entry.timeSlot.displayName : "\(start)–\(end)"
                    }
                    let choices: [SchedulingGridBookingChoice] = firmBookings.map { entry in
                        let single = CanonicalBusinessEngine.subcontractorScheduleCell(bookings: [times(entry)], policy: p, dayKey: dayKey)
                        return SchedulingGridBookingChoice(
                            id: "s:\(entry.id.uuidString)",
                            label: single?.timesText.isEmpty == false ? (single?.timesText ?? "") : storedTimes(entry),
                            operativeBooking: nil, managerBooking: nil, subcontractorBooking: entry
                        )
                    }
                    let dayCell = subCell?.dayCell
                        ?? RulebookSubcontractorScheduleCell.fallbackDayCell(storedTimes: firmBookings.map(storedTimes))
                    return SchedulingGridDayCell(
                        id: dayId,
                        date: day,
                        kind: .standard(hours: 0),
                        operativeBooking: nil,
                        managerBooking: nil,
                        subcontractorBooking: booking,
                        dayLabel: dayCell,
                        allBookings: choices
                    )
                }
            }
            return SchedulingGridDayCell(
                id: dayId, date: day, kind: .empty,
                operativeBooking: nil, managerBooking: nil, subcontractorBooking: nil
            )
        }
        return SchedulingGridPersonRow(
            id: person.id,
            name: person.name,
            initials: PlannerUIInitials.from(person.name),
            role: person.role,
            person: person,
            personKind: kind,
            days: days
        )
    }

    /// RULEBOOK 1.37.0 §21 `jobScheduleLeaveMarks`: the person's annual leave on each visible day (aligned with
    /// `weekDays`; nil when none). Matched under every id they go by, without case, on the organisation day; pending
    /// leave included, rejected never. Subcontractors have none. Only people already on the grid are asked — leave
    /// never adds a row.
    private func schedulingLeaveMarks(
        people: [(ScheduleWeekPerson, SchedulingGridPersonKind)]
    ) -> [String: [RulebookScheduleLeaveMark?]] {
        let rows: [ScheduleLeaveMarksInput.Person] = people.compactMap { person, kind in
            var operativeIds = person.operativeIds
            var userIds = person.userIds
            switch kind {
            case .operative(let id): if operativeIds.isEmpty { operativeIds = [id] }
            case .manager(let id): if userIds.isEmpty { userIds = [id] }
            case .subcontractor: return nil
            }
            guard !operativeIds.isEmpty || !userIds.isEmpty else { return nil }
            return ScheduleLeaveMarksInput.Person(key: person.id, operativeIds: operativeIds, userIds: userIds)
        }
        guard !rows.isEmpty else { return [:] }
        return ScheduleLeaveMarksGate.marks(bankHolidaysReady: scheduleBankHolidaysReady) {
            let input = ScheduleLeaveMarksInput.build(
                people: rows,
                days: weekDays,
                holidays: holidayStore.bookings,
                users: userStore.bookingNameUsers,
                operatives: operativeStore.allOperatives
            )
            return CanonicalBusinessEngine.jobScheduleLeaveMarks(input)
        }
    }

    /// Day strip: weekday, date and a count pill per day ("–" when none). Today filled navy, weekends muted.
    private func schedulingGridHeader(counts: [Int]) -> some View {
        let dow = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
        return HStack(spacing: 4) {
            ForEach(Array(weekDays.enumerated()), id: \.offset) { index, day in
                let isToday = OrganizationWeekSupport.isToday(day)
                let isWeekend = index >= 5
                let count = index < counts.count ? counts[index] : 0
                VStack(spacing: 3) {
                    Text(index < dow.count ? dow[index] : "")
                        .font(.caption2.weight(.bold))
                        .textCase(.uppercase)
                        .foregroundStyle(isToday ? Color.white.opacity(0.8) : (isWeekend ? Color.secondary.opacity(0.6) : Color.secondary))
                    Text("\(OrganizationRulebookContext.calendar.component(.day, from: day))")
                        .font(.headline)
                        .monospacedDigit()
                        .foregroundStyle(isToday ? Color.white : (isWeekend ? Color.secondary : Color.primary))
                    Text(count > 0 ? "\(count)" : "–")
                        .font(.caption2.weight(.bold))
                        .monospacedDigit()
                        .foregroundStyle(isToday ? PPBookingColor.selected : (count > 0 ? PPColor.brand : Color.secondary))
                        .padding(.horizontal, 6)
                        .frame(minWidth: 18, minHeight: 16)
                        .background(
                            isToday ? Color.white : (count > 0 ? PPColor.brand.opacity(0.12) : Color.clear),
                            in: Capsule()
                        )
                }
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity)
                .background(
                    isToday ? PPBookingColor.selected : (isWeekend ? PPBookingColor.field.opacity(0.5) : PPBookingColor.field),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(day.formatted(Date.FormatStyle(date: .complete, time: .omitted, timeZone: OrganizationRulebookContext.timeZone))), \(count) booked\(isToday ? ", today" : "")")
            }
        }
        .padding(.bottom, 6)
    }

    private func schedulingSectionLabel(_ title: String, count: String? = nil) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.caption.weight(.bold))
                .tracking(0.6)
                .textCase(.uppercase)
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
            if let count {
                Text(count)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            Rectangle()
                .fill(Color(.separator).opacity(0.6))
                .frame(height: 0.5)
        }
        .padding(.vertical, 8)
    }

    /// Dashed empty card with the original text; the subcontractor one also offers a Book link (same action as
    /// "Book a sub").
    private func schedulingEmptyRow(_ message: String) -> some View {
        HStack(spacing: 8) {
            Text(message)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color(.separator), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
        )
    }

    /// Name row (not tappable, as before) above seven day chips aligned to the strip. Chip taps are unchanged.
    private func schedulingPersonGridRow(_ row: SchedulingGridPersonRow) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(row.initials)
                    .font(.caption2.weight(.heavy))
                    .foregroundStyle(.white)
                    .frame(width: 26, height: 26)
                    .background(schedulingRoleColor(row.role), in: Circle())
                    .accessibilityHidden(true)
                Text(row.name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if row.role == .unknown {
                    // RULEBOOK 1.44.0 §21: a booking not linked to a person shows the amber chip in place of the role
                    // pill (`UNRESOLVED_BOOKING_PERSON_CHIP`); an admin links it from web Settings → Data health.
                    Text(CanonicalBusinessEngine.unresolvedBookingPersonChip)
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(Color.orange)
                        .lineLimit(1)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.16), in: Capsule())
                        .accessibilityIdentifier("scheduling.badge.unresolved")
                } else {
                    Text(row.role.badge)
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(schedulingRoleColor(row.role))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(schedulingRoleColor(row.role).opacity(0.14), in: Capsule())
                        .accessibilityIdentifier("scheduling.badge.\(row.role.badge)")
                }
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("scheduling.person.\(row.id)")

            HStack(spacing: 4) {
                ForEach(Array(row.days.enumerated()), id: \.element.id) { index, day in
                    SchedulingV2BookingCell(
                        kind: day.kind,
                        leaveBand: day.leave,
                        dayLabel: day.dayLabel,
                        isToday: OrganizationWeekSupport.isToday(day.date),
                        isWeekend: index >= 5,
                        accessibilityDay: day.date.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, timeZone: OrganizationRulebookContext.timeZone)),
                        accessibilityPerson: row.name
                    ) {
                        handleSchedulingCellTap(row: row, day: day)
                    }
                }
            }
        }
        .padding(.vertical, 6)
    }

    /// RULEBOOK 1.10.0 §2, §16 `canWriteBooking` for the signed-in account on this job (`ScheduleGridTapGate`): a tap
    /// opens an editor or quick add only when the save would be allowed; an unknown viewer may do nothing.
    private func schedulingTapAction(_ tapped: ScheduleGridTapGate.Tapped) -> ScheduleGridTapGate.Action {
        ScheduleGridTapGate.action(
            tapped,
            viewer: userStore.displayJobAccessViewer,
            job: project,
            managers: JobAccessContext.managers
        )
    }

    private func schedulingManagerTapped(_ booking: ManagerSiteBooking) -> ScheduleGridTapGate.Tapped {
        .managerBooking(userId: booking.userId, locationType: booking.locationType.rawValue)
    }

    private func handleSchedulingCellTap(row: SchedulingGridPersonRow, day: SchedulingGridDayCell) {
        // RULEBOOK 1.41.0 §21: a tile with several bookings asks which one to open (every booking stays editable).
        if day.allBookings.count > 1 {
            schedulingDayChooser = SchedulingDayChooser(row: row, day: day)
            return
        }
        openSchedulingBooking(row: row, day: day)
    }

    /// Opens the tile's booking (its editor, gated by `canWriteBooking`), or the quick add / scheduler for an empty day.
    private func openSchedulingBooking(row: SchedulingGridPersonRow, day: SchedulingGridDayCell) {
        if let booking = day.operativeBooking {
            guard schedulingTapAction(.labourBooking) == .edit else { return }
            // 1.33.1 (owner): tapping a person's booking always opens Edit booking for that booking — times on the
            // wheels, Save on the same sheet — even when it was booked with others. Before, a group booking opened the
            // whole Schedule booking screen. The day list's "Edit group" still edits the group.
            bookingEditTarget = .operative(
                booking: booking,
                project: project,
                personName: row.name
            )
            return
        }
        if let booking = day.managerBooking {
            guard schedulingTapAction(schedulingManagerTapped(booking)) == .edit else { return }
            bookingEditTarget = .manager(
                booking: booking,
                locationTitle: "\(project.jobNumber) \(project.siteName)",
                personName: row.name
            )
            return
        }
        if let booking = day.subcontractorBooking {
            guard schedulingTapAction(.subcontractorBooking) == .edit else { return }
            subcontractorEditBooking = booking
            return
        }
        if day.kind == .empty, row.role != .subcontractor {
            let person = ScheduleWeekGrid.filed(
                row.person,
                by: CanonicalBusinessEngine.scheduleQuickAddTarget(
                    personIds: row.person.operativeIds.map { Booking.operativeMatchKey(for: $0) } + row.person.userIds,
                    smallWorks: project.isSmallWorksDocument,
                    organizationId: firebaseBackend.currentOrganization?.firestoreDocumentId,
                    users: userStore.organizationUsers,
                    operatives: operativeStore.allOperatives
                )
            )
            let target = ScheduleWeekGrid.saveTarget(for: person, jobType: project.isSmallWorksDocument ? .smallWorks : .catA)
            guard schedulingTapAction(.emptyDay(saveTarget: target)) == .quickAdd else { return }
            quickAddRequest = QuickAddRequest(person: person, day: day.date)
            return
        }
        guard schedulingTapAction(.scheduleDay(subcontractor: row.role == .subcontractor)) == .openScheduler else { return }
        switch row.personKind {
        case .operative, .manager:
            scheduleOperativeGroupId = nil
            showingScheduleOperative = true
        case .subcontractor:
            showingScheduleSubcontractor = true
        }
    }

    private func schedulingRoleColor(_ role: ScheduleWeekAccountRole) -> Color {
        switch role.tone {
        case .blue: return ProjectWorksRevampColors.blue
        case .green: return ProjectWorksRevampColors.activeGreen
        case .purple: return SchedulingV2Palette.subsBtn
        case .grey: return ProjectWorksRevampColors.muted
        }
    }

    /// RULEBOOK 1.41.0 §5: the orange row for a Quick Add that overlaps the person's other bookings that day
    /// (`overlappingBookings`), with Replace when `bookingReplaceOffer` allows it.
    private func quickAddClashRows(
        _ request: QuickAddRequest,
        draft: ScheduleQuickAddDraft,
        policy: OrgPayrollTimePolicy
    ) -> [BookingConflictItem] {
        let hits = ScheduleWeekGrid.overlappingBookings(
            operativeIds: request.person.operativeIds,
            userIds: request.person.userIds,
            day: request.day,
            timeSlot: draft.timeSlot,
            workStart: draft.workStart,
            workEnd: draft.workEnd,
            operativeBookings: bookingStore.bookings,
            managerBookings: managerScheduleStore.managerSiteBookings,
            policy: policy
        )
        let replace = quickAddReplaceCandidates(request, draft: draft, policy: policy)
        guard !hits.labour.isEmpty || !hits.manager.isEmpty || !replace.labour.isEmpty || !replace.manager.isEmpty else { return [] }
        let person = BookingLeaveConflictItems.person(operativeIds: request.person.operativeIds, userIds: request.person.userIds)
        return [.doubleBooking(
            personKey: person.id,
            dayKey: OrganizationRulebookContext.dayKey(request.day),
            personName: request.person.name,
            detail: "Already booked · " + ScheduleWeekGrid.overlapRowDetail,
            // Review 1.41 #8, #9: the bookings Replace removes come from the rulebook (`bookingReplaceCandidates`) over
            // that day and the day before, so a night booking reaching this morning is replaced too; none when the
            // script does not answer.
            replace: CanonicalBusinessEngine.bookingReplaceOffer(labour: replace.labour, manager: replace.manager)
        )]
    }

    /// `CanonicalBusinessEngine.bookingReplaceCandidates` for a Quick Add: the person's bookings that day and the day
    /// before (labour under every id of the row, manager schedule under its user ids).
    private func quickAddReplaceCandidates(
        _ request: QuickAddRequest,
        draft: ScheduleQuickAddDraft,
        policy: OrgPayrollTimePolicy
    ) -> (labour: [Booking], manager: [ManagerSiteBooking]) {
        let dayKey = OrganizationRulebookContext.dayKey(request.day)
        let keys: Set<String> = [dayKey, OrganizationRulebookContext.dayKey(request.day.addingTimeInterval(-12 * 3600))]
        // RULEBOOK 1.101.0 §11: labour bookings under the row ids or the person's login account.
        let operativeIds = ScheduleWeekGrid.labourBookingIdSet(operativeIds: request.person.operativeIds, userIds: request.person.userIds)
        let userIds = Set(request.person.userIds.map { $0.lowercased() })
        let labour = bookingStore.bookings.filter {
            operativeIds.contains($0.operativeId) && keys.contains(OrganizationRulebookContext.dayKey($0.date))
        }
        let manager = managerScheduleStore.managerSiteBookings.filter {
            userIds.contains($0.userId.lowercased()) && keys.contains(OrganizationRulebookContext.dayKey($0.date))
        }
        return CanonicalBusinessEngine.bookingReplaceCandidates(
            request: RulebookClashBooking(
                id: "request", dayKey: dayKey, timeSlot: draft.timeSlot.rawValue,
                workStartTime: draft.workStart, workEndTime: draft.workEnd
            ),
            labour: labour,
            manager: manager,
            policy: policy
        )
    }

    private func commitQuickAdd(
        _ request: QuickAddRequest,
        draft: ScheduleQuickAddDraft,
        policy: OrgPayrollTimePolicy,
        replaces: [RulebookBookingReplaceRef] = []
    ) async -> String? {
        guard let target = ScheduleWeekGrid.saveTarget(for: request.person, jobType: project.isSmallWorksDocument ? .smallWorks : .catA) else {
            Feedback.play(.actionRefused)
            return "This person cannot be booked from here."
        }
        Feedback.prepare()
        /// Feedback guide §4: this Quick Add's own outcome (saved, Pending sync, or refused).
        var saveResult: BookingSaveResult = .saved
        switch target {
        case .operativeBookings(let operativeId):
            // A catalogue row, else the operative-level account itself (booked under its users id, web #262), when
            // the rulebook counts that id as the account's (`bookingIdsForAccount`).
            let accounts: [AppUser?] = [
                request.person.saveUserId.flatMap { id in userStore.organizationUsers.first { $0.id == id } },
                AccountLabourBooking.account(forOperativeId: operativeId, users: userStore.organizationUsers),
            ]
            let accountRow: Operative? = accounts
                .compactMap { $0 }
                .compactMap { AccountLabourBooking.bookingOperative(for: $0, operatives: operativeStore.allOperatives) }
                .first { $0.id == operativeId }
            guard let operative = operativeStore.allOperatives.first(where: { $0.id == operativeId }) ?? accountRow else {
                Feedback.play(.actionRefused)
                return "No operative profile is linked to this person."
            }
            guard let bookedBy = firebaseBackend.currentUser?.uid else {
                Feedback.play(.actionRefused)
                return "Not signed in."
            }
            let bookingId = UUID()
            if replaces.isEmpty {
                saveResult = await bookingStore.bookOperative(
                    operative,
                    id: bookingId,
                    on: request.day,
                    timeSlot: draft.timeSlot,
                    for: project,
                    bookedBy: bookedBy,
                    notes: draft.notes,
                    workStartTime: draft.workStart,
                    workEndTime: draft.workEnd
                )
            } else {
                // RULEBOOK 1.41.0 §5: the booking and the replaced deletes + tombstones in one batch (online only).
                var booking = Booking(
                    id: bookingId,
                    operativeId: operative.id,
                    projectId: project.id,
                    date: request.day,
                    timeSlot: draft.timeSlot,
                    bookedBy: bookedBy,
                    notes: draft.notes,
                    workStartTime: draft.workStart,
                    workEndTime: draft.workEnd
                )
                booking.updatedAt = Date()
                if let problem = await bookingStore.addBookingReplacing(booking, replaces: replaces, managerBookings: managerScheduleStore.managerSiteBookings) {
                    Feedback.play(.actionRefused)
                    return problem
                }
            }
            let bookedByName = userStore.currentUser?.fullName ?? userStore.currentUser?.email ?? "Unknown User"
            // 1.33.1: the notice follows on its own task, so "Saving…" ends when the booking is saved, not when every
            // notice has been confirmed by the server.
            let service = notificationService
            let projectName = project.siteName
            let projectId = project.id
            let catalogue = project.isSmallWorksDocument ? "smallWorks" : "projects"
            let recipients: [NotificationService.BookedUserRecipient] = [.init(operativeId: operative.id, dates: [request.day], bookingIds: [bookingId])]
            let bookedIn = firebaseBackend.currentOrganization?.firestoreDocumentId
            // RULEBOOK §37: a refused booking tells nobody (as Scheduling); one kept for later does.
            if saveResult.keepsBooking {
                Task {
                    await service.notifyBookedUsers(
                        projectName: projectName,
                        bookedBy: bookedByName,
                        recipients: recipients,
                        projectId: projectId,
                        catalogue: catalogue,
                        organizationId: bookedIn
                    )
                }
            }
        case .managerSiteBookings(let userId, let locationType):
            let booking = ManagerSiteBooking(
                userId: userId,
                date: request.day,
                timeSlot: draft.managerTimeSlot,
                locationType: locationType,
                locationId: project.id,
                workStartTime: draft.workStart,
                workEndTime: draft.workEnd
            )
            if replaces.isEmpty {
                saveResult = await managerScheduleStore.saveBooking(booking)
            } else if let problem = await managerScheduleStore.saveBookingReplacing(booking, replaces: replaces, labourBookings: bookingStore.bookings) {
                Feedback.play(.actionRefused)
                return problem
            }
        }
        ScheduleChangeNotifier.postBookingStoreDidChange()
        // Refused: said on the sheet, which stays open with what was chosen (as for Replace). Kept on this phone is booked.
        if case .refused(let reason) = saveResult {
            Feedback.play(.actionRefused)
            return reason
        }
        quickAddRequest = nil
        Feedback.play(saveResult, success: .bookingSaved)
        return nil
    }

    private var schedulingListWeekOverview: some View {
        VStack(spacing: 6) {
            ForEach(weekDays, id: \.self) { day in
                schedulingDayCard(for: day, isExpanded: isSchedulingDayExpanded(day))
            }
        }
    }

    private var schedulingCompactWeekGrid: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                ForEach(weekDays.prefix(5), id: \.self) { day in
                    schedulingCompactDayCell(for: day)
                }
            }
            HStack(spacing: 8) {
                ForEach(weekDays.suffix(2), id: \.self) { day in
                    schedulingCompactDayCell(for: day)
                }
                Spacer()
            }
        }
    }

    private func schedulingShortDayTitle(_ date: Date) -> String {
        let df = DateFormatter()
        df.timeZone = OrganizationRulebookContext.timeZone
        df.locale = Locale.current
        df.dateFormat = "EEE · d MMM"
        var s = df.string(from: date)
        if OrganizationWeekSupport.isToday(date) {
            s += " · Today"
        }
        return s
    }

    private func schedulingDayBookedCount(_ date: Date) -> Int {
        bookingsForDate(date).count
            + managerBookingsForDate(date).count
            + subcontractorBookingsForDate(date).count
    }

    private func schedulingDayOvertimeTotal(_ date: Date) -> Double {
        JobScheduleDayOvertime.hours(
            bookings: bookingsForDate(date),
            managerBookings: managerBookingsForDate(date),
            policy: firebaseBackend.payrollPolicy(for: date)
        )
    }

    private func formatSchedulingOTHours(_ hours: Double) -> String {
        let rounded = (hours * 2).rounded() / 2
        if abs(rounded - rounded.rounded(.towardZero)) < 0.01 {
            return String(format: "%.0f", rounded)
        }
        return String(format: "%.1f", rounded)
    }

    private func otMultiplierBadgeLabel(for date: Date) -> String {
        let policy = firebaseBackend.payrollPolicy(for: date)
        let mult = PayrollTimePolicyCatalog.timelinePolicy(for: date, policy: policy).outsideMultiplier
        if abs(mult - mult.rounded()) < 0.01 {
            return "x\(Int(mult.rounded()))"
        }
        return String(format: "x%.1f", mult)
    }

    /// RULEBOOK 1.20.2 §10: the row's hours are `bookingHoursLabel` (the pay rule's hours for that day with the
    /// multiplier sum, e.g. "13h (6.5h × 2)"), never the clock duration.
    private func schedulingHoursPill(label text: String, hasOvertime: Bool) -> some View {
        let bg = hasOvertime ? ProjectWorksRevampColors.amberTint : ProjectWorksRevampColors.greenTint
        let fg = hasOvertime ? ProjectWorksRevampColors.upcomingAmber : ProjectWorksRevampColors.activeGreen
        return Text(text)
            .font(.system(size: 8, weight: .medium))
            .foregroundStyle(fg)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(bg)
            .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
    }

    private func schedulingAvatar(initials: String, accent: LinearGradient) -> some View {
        Text(initials)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(.white)
            .frame(width: 22, height: 22)
            .background(accent)
            .clipShape(Circle())
    }

    private static var bookingEditDateFormatter: DateFormatter { OrganizationWeekSupport.formatter("EEE d MMM") }

    private func bookingEditSubtitle(date: Date) -> String {
        "\(Self.bookingEditDateFormatter.string(from: date)) · \(project.jobNumber) \(project.siteName)"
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

    /// Edit booking (Scheduling) Save for a labour booking: leave is checked only when the slot or times change
    /// (RULEBOOK 1.16.0 §5, §9), then the write runs once the sheet has closed.
    /// `wheels`: the start and finish on Save when it came from them rather than a slot chip.
    private func saveScheduleLabourEdit(
        original booking: Booking,
        updated edited: Booking,
        personName: String,
        wheels: (start: String, end: String)? = nil
    ) {
        // RULEBOOK 1.160.0 §21 (owner 23 Dec): out of its group only with the saved edit, in the same update.
        let updated = groupMemberEditId == booking.id ? Self.withoutGroup(edited) : edited
        let asksOnWheels = wheels.map {
            ScheduleBookingEditSave.asksAboutLeave(booking, saved: updated, start: $0.start, end: $0.end)
        } ?? false
        let timesChanged = updated.timeSlot != booking.timeSlot
            || updated.workStartTime != booking.workStartTime
            || updated.workEndTime != booking.workEndTime
            || asksOnWheels
        let rows = timesChanged ? BookingLeaveConflictItems.items(
            for: updated,
            personName: personName,
            holidays: holidayStore.bookings,
            operatives: operativeStore.allOperatives,
            users: userStore.organizationUsers,
            policy: firebaseBackend.payrollPolicy(for: updated.date)
        ) : []
        // 1.33.1 review item 2: the organisation open when Save was pressed; the write goes there or not at
        // all, and its own outcome is shown once the sheet has closed.
        let savingOrganizationId = firebaseBackend.resolvedOrganizationIdForOfflineWrites()
        afterBookingEditDismiss = {
            leaveGate.runSingle(rows: rows, afterDismiss: true) {
                Task {
                    let result = await bookingStore.updateBookingReportingProblem(
                        updated,
                        openedAs: booking,
                        organizationId: savingOrganizationId,
                        session: BookingWriteSession(organizationId: savingOrganizationId)
                    )
                    queueBookingEditSaveAlert(ScheduleBookingSaveAlert.forEdit(result))
                    Feedback.play(result, success: .bookingEdited)
                }
            }
        }
        bookingEditTarget = nil
    }

    static func withoutGroup(_ booking: Booking) -> Booking {
        guard CanonicalBusinessEngine.bookingLeavesGroupOnSave(bookingGroupId: booking.bookingGroupId) else { return booking }
        var updated = booking
        updated.bookingGroupId = nil
        return updated
    }

    /// Edit booking (Scheduling) Save for a manager schedule booking, as `saveScheduleLabourEdit`.
    private func saveScheduleManagerEdit(
        original booking: ManagerSiteBooking,
        updated: ManagerSiteBooking,
        personName: String,
        wheels: (start: String, end: String)? = nil
    ) {
        let asksOnWheels = wheels.map {
            ScheduleBookingEditSave.asksAboutLeave(booking, saved: updated, start: $0.start, end: $0.end)
        } ?? false
        let timesChanged = updated.timeSlot != booking.timeSlot
            || updated.workStartTime != booking.workStartTime
            || updated.workEndTime != booking.workEndTime
            || asksOnWheels
        let rows = timesChanged ? BookingLeaveConflictItems.items(
            for: updated,
            personName: personName,
            holidays: holidayStore.bookings,
            operatives: operativeStore.allOperatives,
            users: userStore.organizationUsers,
            policy: firebaseBackend.payrollPolicy(for: updated.date)
        ) : []
        let savingOrganizationId = firebaseBackend.resolvedOrganizationIdForOfflineWrites()
        afterBookingEditDismiss = {
            leaveGate.runSingle(rows: rows, afterDismiss: true) {
                Task {
                    let result = await managerScheduleStore.saveBookingReportingProblem(
                        updated,
                        openedAs: booking,
                        organizationId: savingOrganizationId,
                        session: BookingWriteSession(organizationId: savingOrganizationId)
                    )
                    queueBookingEditSaveAlert(ScheduleBookingSaveAlert.forEdit(result))
                    Feedback.play(result, success: .bookingEdited)
                }
            }
        }
        bookingEditTarget = nil
    }

    @ViewBuilder
    private func projectDetailBookingEditSheet(for target: DailyOverviewEditTarget) -> some View {
        switch target {
        case .operative(let booking, _, let personName):
            // Same controls as Daily Overview for every person; PAYE only adds its note. The sheet opens on the
            // booking's stored break (`OperativeCustomHoursSheet.initialBreakIncluded`), so Save keeps it.
            let options = LabourBookingEditOptions.forOperative(isPaye: isPayeOperativeBooking(booking))
            let labourChoice = OperativeDayBookingChoice(from: booking)
            // RULEBOOK 1.160.0 §4.3: custom hours, an Evening / Overtime (chip-less) slot — or any named slot when the
            // rulebook script does not answer — saved with the times it opened on stay exactly as stored.
            let labourOpened = ScheduleBookingEditSave.openedTimes(
                storedTimeSlot: booking.timeSlot.rawValue,
                policy: firebaseBackend.payrollPolicy(for: booking.date),
                referenceDay: booking.date,
                initialChoice: labourChoice
            )
            OperativeCustomHoursSheet(
                policy: firebaseBackend.payrollPolicy(for: booking.date),
                referenceDay: booking.date,
                title: "Edit booking",
                subtitle: bookingEditSubtitle(date: booking.date),
                headerName: personName,
                headerInitials: PlannerUIInitials.from(personName),
                // RULEBOOK 1.29.0 §25: Edit Booking's overtime rate applies to every person's booking, PAYE included
                // (CanonicalBusinessEngine.overtimeRateControl).
                allowsOtMultiplierOverride: options.allowsOtMultiplierOverride,
                showsBreakControls: options.showsBreakControls,
                showsBreakdown: options.showsBreakdown,
                showsFooterNote: options.showsFooterNote,
                showsPayeNote: options.showsPayeNote,
                showsInlineWheels: true,
                initialChoice: labourChoice,
                // Owner 23 Nov: with the slot chips, Save reaches here only for Custom (picked, or the times changed);
                // a Full day saved unchanged goes through `withSlotChoice` below and keeps its slot.
                onSave: { start, end, isBreakRemoved, otMult in
                    let updated = ScheduleBookingEditSave.labour(
                        booking,
                        start: start,
                        end: end,
                        isBreakRemoved: isBreakRemoved,
                        otMultiplierOverride: otMult,
                        openedTimes: labourOpened
                    )
                    saveScheduleLabourEdit(original: booking, updated: updated, personName: personName, wheels: (start: start, end: end))
                },
                onCancel: { bookingEditTarget = nil },
                onDelete: labourBookingDeleteAction(booking),
                deleteDisabledReason: labourBookingDeleteDisabledReason
            )
            // Owner 23 Nov: Full day / Custom (a stored AM / PM keeps its own) — `slotOffered` on the booking day.
            .withSlotChoice(stored: booking.timeSlot) { slot, isBreakRemoved, otMult in
                let updated = ScheduleBookingEditSave.labourNamedSlot(
                    booking,
                    slot: slot,
                    isBreakRemoved: isBreakRemoved,
                    otMultiplierOverride: otMult
                )
                saveScheduleLabourEdit(original: booking, updated: updated, personName: personName)
            }
        case .manager(let booking, _, let personName):
            let managerChoice = booking.hoursEditChoice(policy: firebaseBackend.payrollPolicy(for: booking.date))
            // As the labour booking above: an unchanged save keeps the stored slot and times.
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
                subtitle: bookingEditSubtitle(date: booking.date),
                headerName: personName,
                headerInitials: PlannerUIInitials.from(personName),
                allowsOtMultiplierOverride: false,
                showsInlineWheels: true,
                initialChoice: managerChoice,
                onSave: { start, end, isBreakRemoved, _ in
                    let updated = ScheduleBookingEditSave.managerSite(
                        booking,
                        start: start,
                        end: end,
                        isBreakRemoved: isBreakRemoved,
                        openedTimes: managerOpened
                    )
                    saveScheduleManagerEdit(original: booking, updated: updated, personName: personName, wheels: (start: start, end: end))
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
            .withSlotChoice(stored: ScheduleBookingEditSave.labourTimeSlot(booking.timeSlot)) { slot, isBreakRemoved, _ in
                let updated = ScheduleBookingEditSave.managerSiteNamedSlot(
                    booking,
                    slot: slot,
                    isBreakRemoved: isBreakRemoved
                )
                saveScheduleManagerEdit(original: booking, updated: updated, personName: personName)
            }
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

    /// 1.33.1 review NIT 6: true while this screen presents something an alert cannot go on top of (SwiftUI defers or
    /// drops an alert asked for while a sheet is up). An Edit booking outcome waits in `pendingBookingEditSaveAlert`.
    private var bookingEditAlertBlocked: Bool {
        bookingEditTarget != nil
            || showingScheduleOperative
            || showingScheduleSubcontractor
            || leaveGate.pending != nil
            || quickAddRequest != nil
            || subcontractorEditBooking != nil
            || schedulingDayChooser != nil
            || showingEditProject
            || labourDeleteRefusalMessage != nil
            || bookingEditSaveAlert != nil
    }

    /// An Edit booking outcome to show: now when nothing else is presented, else once it has closed. Nil (a double tap
    /// whose first save reports for it, review NIT 5) changes nothing, so it never dismisses an alert already up.
    private func queueBookingEditSaveAlert(_ alert: ScheduleBookingSaveAlert?) {
        guard let alert else { return }
        pendingBookingEditSaveAlert = alert
        deliverPendingBookingEditSaveAlert()
    }

    private func deliverPendingBookingEditSaveAlert() {
        guard !bookingEditAlertBlocked, let alert = pendingBookingEditSaveAlert else { return }
        pendingBookingEditSaveAlert = nil
        bookingEditSaveAlert = alert
    }

    private func schedulingDayCard(for date: Date, isExpanded: Bool) -> some View {
        let isToday = OrganizationWeekSupport.isToday(date)
        let count = schedulingDayBookedCount(date)
        let dayOT = schedulingDayOvertimeTotal(date)
        let opBookings = bookingsForDate(date)
        let mgrBookings = managerBookingsForDate(date)
        let subBookings = subcontractorBookingsForDate(date)
        let hasRows = count > 0

        return VStack(alignment: .leading, spacing: 7) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    toggleSchedulingDayExpanded(date)
                }
            } label: {
                HStack(alignment: .firstTextBaseline) {
                    Text(schedulingShortDayTitle(date))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(isToday ? ProjectWorksRevampColors.blue : ProjectWorksRevampColors.ink)
                    Spacer()
                    VStack(alignment: .trailing, spacing: 2) {
                        if dayOT > 0.05 {
                            Text("+\(formatSchedulingOTHours(dayOT))h OT (\(otMultiplierBadgeLabel(for: date)))")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(ProjectWorksRevampColors.upcomingAmber)
                        }
                        if count > 0 {
                            Text("\(count) booked")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(ProjectWorksRevampColors.blue)
                        } else {
                            Text("No bookings")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(ProjectWorksRevampColors.muted)
                        }
                    }
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(ProjectWorksRevampColors.muted)
                }
            }
            .accessibilityIdentifier("projectDetail.hOT")
            .buttonStyle(.plain)

            if isExpanded, hasRows {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(mgrBookings, id: \.id) { booking in
                        schedulingManagerBookingRow(booking: booking)
                    }
                    schedulingGroupedOperativeRows(opBookings, date: date)
                    ForEach(subBookings, id: \.id) { booking in
                        schedulingSubcontractorBookingRow(booking: booking)
                    }
                }
            }
        }
        .padding(EdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ProjectWorksRevampColors.surface)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(isToday ? ProjectWorksRevampColors.blue : ProjectWorksRevampColors.border, lineWidth: 0.5)
        )
    }

    @ViewBuilder
    private func schedulingGroupedOperativeRows(_ opBookings: [Booking], date: Date) -> some View {
        let grouped = Dictionary(grouping: opBookings) { booking in
            booking.bookingGroupId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                ? booking.bookingGroupId!
                : "single-\(booking.id.uuidString)"
        }
        ForEach(grouped.keys.sorted(), id: \.self) { key in
            let rows = grouped[key] ?? []
            let isGroup = rows.count > 1 && !key.hasPrefix("single-")
            if isGroup, let groupId = rows.first?.bookingGroupId {
                VStack(alignment: .leading, spacing: 4) {
                    Button {
                        guard schedulingTapAction(.labourBooking) == .edit else { return }
                        scheduleOperativeGroupId = groupId
                        showingScheduleOperative = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "person.2.fill")
                                .font(.system(size: 11, weight: .medium))
                            Text("Group booking · \(rows.count) people")
                                .font(.system(size: 11, weight: .semibold))
                            Spacer()
                            Text("Edit group")
                                .font(.system(size: 10, weight: .medium))
                        }
                        .foregroundStyle(ProjectWorksRevampColors.blue)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(ProjectWorksRevampColors.blue.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .accessibilityIdentifier("projectDetail.row.\(key).person2Fill")
                    .buttonStyle(.plain)
                    ForEach(rows, id: \.id) { booking in
                        schedulingOperativeBookingRow(booking: booking) {
                            guard schedulingTapAction(.labourBooking) == .edit else { return }
                            editGroupMember(booking)
                        }
                    }
                }
            } else {
                ForEach(rows, id: \.id) { booking in
                    schedulingOperativeBookingRow(booking: booking) {
                        guard schedulingTapAction(.labourBooking) == .edit else { return }
                        let name = rosterNameForLabourBooking(
                            operativeId: booking.operativeId,
                            operatives: operativeStore.allOperatives,
                            users: userStore.bookingNameUsers
                        )
                        bookingEditTarget = .operative(
                            booking: booking,
                            project: project,
                            personName: name
                        )
                    }
                }
            }
        }
    }

    /// Edit booking for one person of a group. Opening or cancelling it writes nothing.
    private func editGroupMember(_ booking: Booking) {
        let name = rosterNameForLabourBooking(
            operativeId: booking.operativeId,
            operatives: operativeStore.allOperatives,
            users: userStore.bookingNameUsers
        )
        groupMemberEditId = booking.id
        bookingEditTarget = .operative(booking: booking, project: project, personName: name)
    }

    private func schedulingOperativeBookingRow(booking: Booking, onTap: @escaping () -> Void) -> some View {
        let name = rosterNameForLabourBooking(
            operativeId: booking.operativeId,
            operatives: operativeStore.allOperatives,
            users: userStore.bookingNameUsers
        )
        let initials = PlannerUIInitials.from(name)
        let p = firebaseBackend.payrollPolicy(for: booking.date)
        let ot = booking.overtimeHoursBeyondPaidStandard(policy: p)
        return Button(action: onTap) {
            HStack(spacing: 8) {
                schedulingAvatar(initials: initials, accent: schedulingOperativeGradient)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(ProjectWorksRevampColors.ink)
                        .lineLimit(1)
                    // RULEBOOK §2: queued offline change not yet confirmed by the server.
                    PendingSyncIndicator(booking: booking)
                }
                Spacer(minLength: 4)
                Text(booking.scheduleLabel(policy: p))
                    .font(.system(size: 11))
                    .foregroundStyle(ProjectWorksRevampColors.muted)
                schedulingHoursPill(label: booking.payrollHoursResult(policy: p).paidHoursLabel, hasOvertime: ot > 0.05)
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(ProjectWorksRevampColors.muted.opacity(0.7))
            }
            .padding(EdgeInsets(top: 10, leading: 10, bottom: 10, trailing: 10))
            .frame(minHeight: 44)
            .background(ProjectWorksRevampColors.canvas)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .accessibilityIdentifier("projectDetail.row.\(booking.id).chevronRight")
        .buttonStyle(.plain)
    }

    private func schedulingManagerBookingRow(booking: ManagerSiteBooking) -> some View {
        let managerName = userStore.organizationUsers.first(where: { $0.id == booking.userId })?.fullName ?? "Manager"
        let initials = PlannerUIInitials.from(managerName)
        let p = firebaseBackend.payrollPolicy(for: booking.date)
        let ot = booking.overtimeHoursBeyondPaidStandard(policy: p)
        return Button {
            guard schedulingTapAction(schedulingManagerTapped(booking)) == .edit else { return }
            bookingEditTarget = .manager(
                booking: booking,
                locationTitle: "\(project.jobNumber) \(project.siteName)",
                personName: managerName
            )
        } label: {
            HStack(spacing: 8) {
                schedulingAvatar(initials: initials, accent: schedulingSubcontractorGradient)
                VStack(alignment: .leading, spacing: 2) {
                    Text(managerName)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(ProjectWorksRevampColors.ink)
                        .lineLimit(1)
                    // RULEBOOK §2: queued offline change not yet confirmed by the server.
                    PendingSyncIndicator(managerBooking: booking)
                }
                Spacer(minLength: 4)
                Text(booking.scheduleLabel(policy: p))
                    .font(.system(size: 11))
                    .foregroundStyle(ProjectWorksRevampColors.muted)
                schedulingHoursPill(label: booking.payrollHoursResult(policy: p).paidHoursLabel, hasOvertime: ot > 0.05)
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(ProjectWorksRevampColors.muted.opacity(0.7))
            }
            .padding(EdgeInsets(top: 10, leading: 10, bottom: 10, trailing: 10))
            .frame(minHeight: 44)
            .background(ProjectWorksRevampColors.canvas)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .accessibilityIdentifier("projectDetail.\(AccessibilityID.token(managerName))")
        .buttonStyle(.plain)
    }

    private func schedulingSubcontractorBookingRow(booking: SubcontractorBooking) -> some View {
        let sub = subcontractorStore.subcontractors.first { $0.id == booking.subcontractorId }
        let name = sub?.name ?? "Subcontractor"
        let operativeNames = booking.bookedOperativeNames(subcontractor: sub)
        let initials = PlannerUIInitials.from(name)
        return Button {
            guard schedulingTapAction(.subcontractorBooking) == .edit else { return }
            subcontractorEditBooking = booking
        } label: {
            HStack(spacing: 8) {
                schedulingAvatar(initials: initials, accent: schedulingSubcontractorGradient)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(ProjectWorksRevampColors.ink)
                        .lineLimit(1)
                    if !operativeNames.isEmpty {
                        ForEach(operativeNames, id: \.self) { opName in
                            Text(opName)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(ProjectWorksRevampColors.muted)
                                .lineLimit(1)
                        }
                    }
                }
                Spacer(minLength: 4)
                // Owner 23 Dec: a firm shows start to finish only, as on the week grid.
                Text(JobScheduleDayFirm.timesText(booking, policy: firebaseBackend.payrollPolicy(for: booking.date)))
                    .font(.system(size: 11))
                    .foregroundStyle(ProjectWorksRevampColors.muted)
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(ProjectWorksRevampColors.muted.opacity(0.7))
            }
            .padding(EdgeInsets(top: 10, leading: 10, bottom: 10, trailing: 10))
            .frame(minHeight: 44)
            .background(ProjectWorksRevampColors.canvas)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .accessibilityIdentifier("projectDetail.chevronRight2")
        .buttonStyle(.plain)
    }

    private func schedulingCompactDayCell(for date: Date) -> some View {
        let isToday = OrganizationWeekSupport.isToday(date)
        let count = schedulingDayBookedCount(date)
        let df = DateFormatter()
        df.timeZone = OrganizationRulebookContext.timeZone
        df.dateFormat = "EEE d"
        return VStack(alignment: .leading, spacing: 4) {
            Text(df.string(from: date))
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(isToday ? ProjectWorksRevampColors.blue : ProjectWorksRevampColors.ink)
                .lineLimit(1)
            if count == 0 {
                Text("—")
                    .font(.system(size: 9))
                    .foregroundStyle(ProjectWorksRevampColors.muted)
            } else {
                Text("\(count)")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(ProjectWorksRevampColors.blue)
                Text("booked")
                    .font(.system(size: 8))
                    .foregroundStyle(ProjectWorksRevampColors.muted)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ProjectWorksRevampColors.surface)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(isToday ? ProjectWorksRevampColors.blue : ProjectWorksRevampColors.border, lineWidth: 0.5)
        )
    }
    
    // MARK: - Site Location Section

    private var canViewActiveOperatives: Bool {
        guard let user = userStore.displayUser else { return false }
        return JobActiveUsersAccess.mayOpen(
            user, project: project, managers: operativeStore.allManagers, users: userStore.organizationUsers
        )
    }

    private func isPayeOperativeBooking(_ booking: Booking) -> Bool {
        LabourBookingEditOptions.isPaye(booking, operatives: operativeStore.allOperatives, users: userStore.organizationUsers)
    }
    
    private var siteLocationSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "paperplane.fill")
                    .foregroundColor(Color.theme.primary)
                Text("Site Location")
                    .font(.headline)
                    .foregroundColor(.primary)
                Spacer()
                if canViewActiveOperatives {
                    NavigationLink {
                        ProjectActiveOperativesView(project: project)
                            .environmentObject(bookingStore)
                            .environmentObject(operativeStore)
                            .environmentObject(managerScheduleStore)
                            .environmentObject(subcontractorStore)
                            .environmentObject(userStore)
                            .environmentObject(firebaseBackend)
                    } label: {
                        Label("Active users", systemImage: "person.3.fill")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color.theme.primary.opacity(0.12))
                            .foregroundStyle(Color.theme.primary)
                            .clipShape(Capsule())
                    }
                    .accessibilityIdentifier("projectDetail.activeUsers")
                    .buttonStyle(.plain)
                }
            }
            
            if hasValidLocation {
                VStack(alignment: .leading, spacing: 8) {
                    Text(locationDisplayText)
                        .font(.subheadline)
                        .foregroundColor(.primary)
                    
                    HStack(spacing: 10) {
                        Button(action: openInAppleMaps) {
                            Label("Apple Maps", systemImage: "map.fill")
                                .font(.subheadline.weight(.semibold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(Color.theme.primary)
                                .cornerRadius(8)
                        }
                        .accessibilityIdentifier("projectDetail.appleMaps")
                        .buttonStyle(.plain)

                        Button(action: openInGoogleMaps) {
                            Label("Google Maps", systemImage: "globe")
                                .font(.subheadline.weight(.semibold))
                                .foregroundColor(Color.theme.primary)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(Color(.systemGray6))
                                .cornerRadius(8)
                        }
                        .accessibilityIdentifier("projectDetail.googleMaps")
                        .buttonStyle(.plain)
                    }
                    
                    // Map view
                    if #available(iOS 17.0, *) {
                        Map(position: $cameraPosition, interactionModes: []) {
                            if let coordinate = currentCoordinate {
                                Marker(project.siteName, coordinate: coordinate)
                            }
                        }
                        .frame(height: 200)
                        .cornerRadius(12)
                    } else {
                        Map(coordinateRegion: $region, interactionModes: [])
                            .frame(height: 200)
                            .cornerRadius(12)
                    }
                }
            } else {
                Text("Site Location not available")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .padding()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(.systemGray6))
                    .cornerRadius(8)
            }
        }
        .padding()
        .background(ProjectWorksRevampColors.surface)
        .cornerRadius(12)
        .shadow(color: .black.opacity(0.1), radius: 2, x: 0, y: 1)
    }
    
    private var hasValidAddress: Bool {
        !project.siteAddress.isEmpty && project.siteAddress != "Site Location not available"
    }

    /// Any stored WGS84 coordinates (map pin mode or optional pin alongside address).
    private var hasStoredMapCoordinate: Bool {
        project.latitude != nil && project.longitude != nil
    }

    private var hasValidLocation: Bool {
        hasValidAddress || hasStoredMapCoordinate
    }

    private var locationDisplayText: String {
        if hasValidAddress { return project.displaySiteAddress }
        if hasStoredMapCoordinate, let la = project.latitude, let lo = project.longitude {
            return String(format: "%.5f, %.5f", la, lo)
        }
        return ""
    }
    
    /// RULEBOOK §1 / §21 `organizationWeekDayKeys`: the organisation's Monday (organisation-zone midnight) of the
    /// week shown, never the phone's calendar (guardrail 2).
    private var weekStartDate: Date {
        OrganizationWeekSupport.weekStart(containing: selectedWeek)
    }

    /// The grid's columns: organisation-zone midnight of each day key of the organisation week, Monday to Sunday.
    private var weekDays: [Date] {
        OrganizationWeekSupport.weekDays(containing: selectedWeek)
    }
    
    /// The job's tasks this viewer may see (RULEBOOK 1.91.0 §34 `visibleTasksForViewer`, decision A), before the
    /// filters: the filter options and pruning read these.
    private func jobVisibleTasks() -> [ProjectTask] {
        visibleJobTasks(taskStore.tasks(for: project.id, includeCompleted: true))
    }

    /// The job's visible tasks with the filters on (`filterTasks`); tab counts follow the filters, as on the main
    /// Tasks screen and web.
    private func myProjectTasksAfterFilters() -> [ProjectTask] {
        TaskViewingRulebook.filter(
            jobVisibleTasks(),
            filters: jobTaskEffectiveFilters,
            jobs: TaskViewingRulebook.allJobs(projectStore),
            personKeys: jobTaskPersonKeys
        )
    }

    /// The job is fixed on its own tab: a remembered project / small works value never applies here (web
    /// `effectiveFilters` in location mode).
    private var jobTaskEffectiveFilters: TaskFilterSet {
        var next = jobTaskFilters
        next.projectId = ""
        next.smallWorksId = ""
        return next
    }

    private var jobTaskPersonKeys: [String: String] {
        TaskStoreAnswers.personKeys(operativeStore: operativeStore, userStore: userStore)
    }

    private var jobTaskVisibilityReady: Bool {
        if case .ready = jobTaskVisibility { return true }
        return false
    }

    private var jobTaskFilterOptions: (projects: [TaskFilterChoice], smallWorks: [TaskFilterChoice], creators: [TaskFilterChoice]) {
        TaskViewingRulebook.filterOptions(
            tasks: jobVisibleTasks(),
            jobs: TaskViewingRulebook.allJobs(projectStore),
            personKeys: jobTaskPersonKeys,
            users: userStore.unfoldedOrganizationUsers
        )
    }

    private var jobTaskAssigneeChoices: [TaskFilterChoice] {
        TaskAssigneeFilterChoices.build(jobVisibleTasks(), keys: jobTaskPersonKeys, index: taskPersonIndex)
    }

    private static let jobTaskFilterScope = "location"

    private var jobTaskOrganizationId: String { firebaseBackend.currentOrganization?.firestoreDocumentId ?? "" }

    private func loadJobRememberedFilters() {
        let organizationId = jobTaskOrganizationId
        guard !organizationId.isEmpty, jobTaskFiltersLoadedFor != organizationId else { return }
        jobTaskFiltersLoadedFor = organizationId
        jobTaskFilters = TaskViewingRulebook.rememberedFilters(scope: Self.jobTaskFilterScope, organizationId: organizationId)
        jobTaskSort = TaskViewingRulebook.rememberedSort(scope: Self.jobTaskFilterScope, organizationId: organizationId)
        if jobTaskVisibilityReady { pruneJobRememberedFilters() }
    }

    private var jobTaskPruneInputs: [Int] {
        TaskViewingRulebook.pruneInputs(
            ready: jobTaskVisibilityReady, taskStore: taskStore, projectStore: projectStore,
            operativeStore: operativeStore, userStore: userStore
        )
    }

    /// Drop values no longer offered, at every change — only once every store has loaded (web review of #459). Judged on
    /// every task the person can see: the filters are shared by the task lists of all jobs.
    private func pruneJobRememberedFilters() {
        guard jobTaskVisibilityReady, jobTaskFiltersLoadedFor == jobTaskOrganizationId else { return }
        let next = TaskViewingRulebook.pruned(
            jobTaskFilters,
            tasks: jobTaskVisibility.tasks,
            jobs: TaskViewingRulebook.allJobs(projectStore),
            personKeys: jobTaskPersonKeys,
            users: userStore.unfoldedOrganizationUsers
        )
        if next != jobTaskFilters { jobTaskFilters = next }
    }

    private var jobTaskTab: TaskTab {
        switch selectedProjectTaskScope {
        case .completed: return .completed
        case .overdue: return .overdue
        case .active, .assignedToMe: return .active
        }
    }
    
    private func filteredTasks(for scope: ProjectTaskListScope) -> [ProjectTask] {
        var tasks = myProjectTasksAfterFilters()
        
        switch scope {
        case .active:
            tasks = tasks.filter { !$0.isCompleted }
        case .completed:
            tasks = tasks.filter { $0.isCompleted }
        case .assignedToMe:
            tasks = tasks.filter { !$0.isCompleted }
            tasks = TaskAssignmentRulebook.assignedTasks(
                tasks,
                viewer: userStore.currentUser,
                organizationUsers: userStore.organizationUsers,
                operatives: operativeStore.allOperatives,
                managers: operativeStore.allManagers
            )
        case .overdue:
            // RULEBOOK 1.89.0 §34 `taskTabKeys`: due before today on the organisation day (never the phone's).
            tasks = tasks.filter { TaskRulebook.tabs(for: $0).contains(.overdue) }
        }
        
        tasks = TaskViewingRulebook.search(tasks, query: projectTasksSearchText, index: taskPersonIndex) { _ in project }
        
        // RULEBOOK 1.91.0 §34 `sortTasks`: overdue first (the 1.89.0 tab order) or by due date.
        let tab: TaskTab
        switch scope {
        case .completed: tab = .completed
        case .overdue: tab = .overdue
        case .active, .assignedToMe: tab = .active
        }
        return TaskViewingRulebook.sort(tasks, sort: jobTaskSort, tab: tab)
    }
    
    private var projectTasksListForCurrentScope: [ProjectTask] {
        filteredTasks(for: selectedProjectTaskScope)
    }
    
    private var emptyTitleForProjectTaskScope: String {
        switch selectedProjectTaskScope {
        case .active: return "No active tasks"
        case .completed: return "No completed tasks"
        case .assignedToMe: return "Nothing assigned to you"
        case .overdue: return "No overdue tasks"
        }
    }
    
    private var emptySubtitleForProjectTaskScope: String {
        switch selectedProjectTaskScope {
        case .active:
            return "Create your first task to get started. Break it into checklist items, assign it to your team, and set a deadline."
        case .completed:
            return "Completed tasks for this project will appear here."
        case .assignedToMe:
            return "When someone assigns you on a task, it will show here."
        case .overdue:
            return "Overdue tasks still appear under Active. This filter shows only tasks past their due date."
        }
    }
    
    private func projectStatChip(value: Int, label: String, valueColor: Color) -> some View {
        VStack(spacing: 2) {
            Text("\(value)")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(valueColor)
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(ProjectMyTasksPalette.muted)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
        .padding(.horizontal, 6)
        .background(ProjectWorksRevampColors.surface)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(ProjectMyTasksPalette.border, lineWidth: 0.5))
    }
    
    private func projectScopePill(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(isSelected ? Color.white : ProjectMyTasksPalette.muted)
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(isSelected ? ProjectWorksRevampColors.blueFill : ProjectWorksRevampColors.chipSurface)
                .clipShape(Capsule())
                .overlay(
                    Capsule()
                        .stroke(ProjectWorksRevampColors.searchBorder, lineWidth: isSelected ? 0 : 0.5)
                )
        }
        .accessibilityIdentifier("projectDetail.\(AccessibilityID.token(title))")
        .buttonStyle(.plain)
    }

    private func projectScopePillTitle(_ scope: ProjectTaskListScope, activeCount: Int, overdueCount: Int, completedCount: Int) -> String {
        switch scope {
        case .assignedToMe: return "Assigned to me"
        case .active: return "Active · \(activeCount)"
        case .overdue: return overdueCount > 0 ? "Overdue · \(overdueCount)" : "Overdue"
        case .completed: return completedCount > 0 ? "Completed · \(completedCount)" : "Completed"
        }
    }
    
    /// Owner decision 17 Nov (web #364): one entry per person over every row, old and inactive ones included.
    private var taskPersonIndex: TaskPersonIndex {
        TaskPersonIndex.current(operativeStore: operativeStore, userStore: userStore)
    }

    /// A task's assignee names, one per person (two stored ids of one person show one name), managers first.
    private func taskAssigneeNames(_ task: ProjectTask) -> (managers: [String], operatives: [String]) {
        let names = TaskPeopleRulebook.assigneeNames(
            managerIds: task.allAssignedManagerIds,
            operativeIds: task.allAssignedOperativeIds,
            index: taskPersonIndex
        )
        return (names.filter { $0.kind == .manager }.map(\.name), names.filter { $0.kind == .operative }.map(\.name))
    }
    
    /// RULEBOOK 1.122.0 §21 `jobManagerDisplayName(job, roster)`: every current manager joined by ", ", over the
    /// managers list and the open organisation's users documents; '' hides the row.
    private var managerDisplayName: String {
        let roster = RulebookJobManagerRoster.current(
            managers: operativeStore.allManagers,
            users: userStore.unfoldedOrganizationUsers
        )
        return CanonicalBusinessEngine.jobManagerDisplayName(project, roster: roster) ?? ""
    }
    
    @ViewBuilder
    private func infoRow(title: String, value: String, emphasis: Color? = nil) -> some View {
        HStack {
            Text(title)
                .font(.subheadline)
                .foregroundColor(.secondary)
            Spacer()
            Text(value)
                .font(.body)
                .foregroundColor(emphasis ?? .primary)
        }
    }
    
    private func bookingsForDate(_ date: Date) -> [Booking] {
        let policy = firebaseBackend.payrollPolicy(for: date)
        return bookingStore.bookings.filter { booking in
            OrganizationRulebookContext.calendar.isDate(booking.date, inSameDayAs: date) &&
            booking.projectId == project.id &&
            (booking.status.occupiesDay)
        }.sorted { $0.minutesSortKey(policy: policy) < $1.minutesSortKey(policy: policy) }
    }
    
    private func subcontractorBookingsForDate(_ date: Date) -> [SubcontractorBooking] {
        subcontractorStore.bookings.filter { booking in
            OrganizationRulebookContext.calendar.isDate(booking.date, inSameDayAs: date) &&
            booking.projectId == project.id &&
            (booking.status.occupiesDay)
        }.sorted { $0.timeSlot.rawValue < $1.timeSlot.rawValue }
    }
    
    private func managerBookingsForDate(_ date: Date) -> [ManagerSiteBooking] {
        let policy = firebaseBackend.payrollPolicy(for: date)
        return managerScheduleStore.managerSiteBookings.filter { booking in
            OrganizationRulebookContext.calendar.isDate(booking.date, inSameDayAs: date) &&
            booking.locationId == project.id &&
            (booking.locationType == .project || booking.locationType == .smallWork)
        }.sorted { $0.minutesSortKey(policy: policy) < $1.minutesSortKey(policy: policy) }
    }
    
    // MARK: - Helper Methods
    
    private func changeWeek(by weeks: Int) {
        selectedWeek = OrganizationWeekSupport.shiftedWeekStart(from: selectedWeek, by: weeks)
    }
    
    private func loadWeekBookings(force: Bool = false) {
        if !force, let last = lastSchedulingDataRefreshAt, Date().timeIntervalSince(last) < 8 {
            return
        }
        lastSchedulingDataRefreshAt = Date()
        bookingStore.loadData()
        managerScheduleStore.loadData()
        Task { await subcontractorStore.loadData() }
    }
    
    private var weekViewPreferenceKey: String {
        "compactWeekView_\(project.id.uuidString)"
    }
    
    private func toggleWeekViewMode() {
        isCompactWeekView.toggle()
        UserDefaults.standard.set(isCompactWeekView, forKey: weekViewPreferenceKey)
    }
    
    private func loadWeekViewPreference() {
        isCompactWeekView = UserDefaults.standard.bool(forKey: weekViewPreferenceKey)
    }
    
    private func geocodeAddress() {
        if hasStoredMapCoordinate, let la = project.latitude, let lo = project.longitude {
            let coord = CLLocationCoordinate2D(latitude: la, longitude: lo)
            Task { @MainActor in
                let placemark = MKPlacemark(coordinate: coord)
                mapItem = MKMapItem(placemark: placemark)
                updateRegion(with: coord)
            }
            return
        }
        guard hasValidAddress else { return }

        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = project.displaySiteAddress
        let search = MKLocalSearch(request: request)

        Task {
            do {
                let response = try await search.start()
                if let firstItem = response.mapItems.first {
                    await MainActor.run {
                        mapItem = firstItem
                        if let coordinate = coordinate(from: firstItem) {
                            updateRegion(with: coordinate)
                        }
                    }
                }
            } catch {
                print("🔥🔥🔥 DEBUG: Geocoding failed: \(error.localizedDescription)")
            }
        }
    }
    
    @MainActor
    private func updateRegion(with coordinate: CLLocationCoordinate2D) {
        let newRegion = MKCoordinateRegion(
            center: coordinate,
            span: MKCoordinateSpan(latitudeDelta: 0.01, longitudeDelta: 0.01)
        )
        region = newRegion
        if #available(iOS 17.0, *) {
            cameraPosition = .region(newRegion)
        }
    }
    
    private func openInGoogleMaps() {
        if hasStoredMapCoordinate, let la = project.latitude, let lo = project.longitude {
            let ll = "\(la),\(lo)".addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
            if let url = URL(string: "comgooglemaps://?q=\(ll)&center=\(ll)&zoom=17") {
                if UIApplication.shared.canOpenURL(url) {
                    UIApplication.shared.open(url)
                    return
                }
            }
            if let webUrl = URL(string: "https://www.google.com/maps/search/?api=1&query=\(ll)") {
                UIApplication.shared.open(webUrl)
            }
            return
        }
        let address = project.displaySiteAddress.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        if let url = URL(string: "comgooglemaps://?q=\(address)") {
            if UIApplication.shared.canOpenURL(url) {
                UIApplication.shared.open(url)
            } else if let webUrl = URL(string: "https://www.google.com/maps/search/?api=1&query=\(address)") {
                UIApplication.shared.open(webUrl)
            }
        }
    }

    private func openInAppleMaps() {
        if let mapItem = mapItem {
            mapItem.openInMaps()
            return
        }
        if hasStoredMapCoordinate, let la = project.latitude, let lo = project.longitude {
            let name = project.siteName.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
            if let url = URL(string: "http://maps.apple.com/?ll=\(la),\(lo)&q=\(name)") {
                UIApplication.shared.open(url)
            }
            return
        }

        let address = project.displaySiteAddress.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        if let url = URL(string: "http://maps.apple.com/?q=\(address)") {
            UIApplication.shared.open(url)
        }
    }
    
    private func coordinate(from item: MKMapItem) -> CLLocationCoordinate2D? {
        item.placemark.coordinate
    }
    
    private var currentCoordinate: CLLocationCoordinate2D? {
        if let item = mapItem {
            return coordinate(from: item)
        }
        if hasStoredMapCoordinate, let la = project.latitude, let lo = project.longitude {
            return CLLocationCoordinate2D(latitude: la, longitude: lo)
        }
        return nil
    }
    
    // MARK: - Tasks (project “My tasks” — aligned with my-tasks redesign)
    
    private enum ProjectMyTasksPalette {
        static let canvas = ProjectWorksRevampColors.canvas
        static let ink = ProjectWorksRevampColors.ink
        static let muted = ProjectWorksRevampColors.muted
        static let border = ProjectWorksRevampColors.border
        static let blue = ProjectWorksRevampColors.blue
        static let todoCount = ProjectWorksRevampColors.muted
        static let inProgressCount = ProjectWorksRevampColors.upcomingAmber
        static let overdueCount = ProjectWorksRevampColors.requiredPillFg
        static let doneCount = ProjectWorksRevampColors.activeGreen
    }
    
    private var tasksContent: some View {
        // RULEBOOK 1.89.0 §34 `taskTabCounts` (bug B13): one count per tab, the definitions Home and the job tile use.
        let counts = TaskRulebook.tabCounts(myProjectTasksAfterFilters())
        let activeCount = counts[.active] ?? 0
        let overdueCount = counts[.overdue] ?? 0
        let completedCount = counts[.completed] ?? 0
        
        return VStack(alignment: .leading, spacing: 16) {
            HStack {
                Spacer(minLength: 0)
                Button(action: { showingAddTask = true }) {
                    Image(systemName: "plus")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(ProjectMyTasksPalette.blue)
                        .clipShape(Circle())
                }
                .accessibilityLabel("Add task")
                .accessibilityIdentifier("projectDetail.add")
                .buttonStyle(.plain)
            }
            
            HStack(spacing: 8) {
                projectStatChip(value: activeCount, label: TaskTab.active.label, valueColor: ProjectMyTasksPalette.inProgressCount)
                projectStatChip(value: overdueCount, label: TaskTab.overdue.label, valueColor: ProjectMyTasksPalette.overdueCount)
                projectStatChip(value: completedCount, label: TaskTab.completed.label, valueColor: ProjectMyTasksPalette.doneCount)
            }
            
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14))
                    .foregroundStyle(ProjectMyTasksPalette.muted)
                TextField("Search tasks…", text: $projectTasksSearchText)
                    .accessibilityIdentifier("projectDetail.searchTasks")
                    .font(.system(size: 12))
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(ProjectWorksRevampColors.surface)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(ProjectWorksRevampColors.searchBorder, lineWidth: 0.5))
            
            TaskFilterSortBar(
                filters: $jobTaskFilters,
                sort: $jobTaskSort,
                tab: jobTaskTab,
                ready: jobTaskVisibilityReady,
                options: jobTaskFilterOptions,
                assignees: jobTaskAssigneeChoices,
                identifierPrefix: "projectDetail",
                onShowFilters: { showingTaskFilter = true }
            )
            
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(ProjectTaskListScope.orderedScopes, id: \.self) { scope in
                        projectScopePill(
                            title: projectScopePillTitle(scope, activeCount: activeCount, overdueCount: overdueCount, completedCount: completedCount),
                            isSelected: selectedProjectTaskScope == scope
                        ) { selectedProjectTaskScope = scope }
                    }
                }
            }
            
            if case .failed(let message) = jobTaskVisibility {
                VStack(spacing: 12) {
                    Text(message)
                        .font(.system(size: 13))
                        .foregroundStyle(ProjectMyTasksPalette.muted)
                        .multilineTextAlignment(.center)
                    Button("Retry") {
                        Task {
                            await TaskStoreAnswers.retry(
                                taskStore: taskStore, projectStore: projectStore, operativeStore: operativeStore, userStore: userStore
                            )
                        }
                    }
                    .accessibilityIdentifier("projectDetail.tasksRetry")
                    .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity)
                .padding(32)
            } else if jobTaskVisibility == .loading {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(32)
            } else if projectTasksListForCurrentScope.isEmpty {
                VStack(spacing: 14) {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(ProjectWorksRevampColors.blueTint)
                        .frame(width: 56, height: 56)
                        .overlay(
                            Image(systemName: "clipboard.fill")
                                .font(.system(size: 26))
                                .foregroundStyle(ProjectMyTasksPalette.blue)
                        )
                    Text(emptyTitleForProjectTaskScope)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(ProjectMyTasksPalette.ink)
                    Text(emptySubtitleForProjectTaskScope)
                        .font(.system(size: 12))
                        .foregroundStyle(ProjectMyTasksPalette.muted)
                        .multilineTextAlignment(.center)
                    if selectedProjectTaskScope == .active {
                        Button { showingAddTask = true } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "plus")
                                Text("Create a task")
                            }
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 10)
                            .background(ProjectMyTasksPalette.blue)
                            .clipShape(Capsule())
                        }
                        .accessibilityIdentifier("projectDetail.add2")
                        .buttonStyle(.plain)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(32)
                .background(ProjectWorksRevampColors.surface)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(ProjectMyTasksPalette.border, lineWidth: 0.5))
            } else {
                VStack(spacing: 10) {
                    ForEach(projectTasksListForCurrentScope) { task in
                        let names = taskAssigneeNames(task)
                        ProjectTaskRow(
                            task: task,
                            project: project,
                            operativeNames: names.operatives,
                            managerNames: names.managers
                        )
                        .environmentObject(taskStore)
                        .environmentObject(userStore)
                        .environmentObject(firebaseBackend)
                        .environmentObject(operativeStore)
                        .environmentObject(projectStore)
                        .environmentObject(notificationService)
                    }
                }
            }
        }
        .sheet(isPresented: $showingAddTask) {
            AddProjectTaskView(
                project: project,
                isPresented: $showingAddTask
            )
            .environmentObject(taskStore)
            .environmentObject(operativeStore)
            .environmentObject(userStore)
            .environmentObject(notificationService)
            .environmentObject(firebaseBackend)
        }
        .sheet(isPresented: $showingTaskFilter) {
            TaskFilterSheet(
                filters: $jobTaskFilters,
                options: jobTaskFilterOptions,
                showsJobFilters: false,
                assignees: jobTaskAssigneeChoices
            )
        }
        .onAppear { loadJobRememberedFilters() }
        .onChange(of: jobTaskOrganizationId) { _, _ in loadJobRememberedFilters() }
        .onChange(of: jobTaskFilters) { _, next in
            TaskViewingRulebook.rememberFilters(next, scope: Self.jobTaskFilterScope, organizationId: jobTaskOrganizationId)
        }
        .onChange(of: jobTaskSort) { _, next in
            TaskViewingRulebook.rememberSort(next, scope: Self.jobTaskFilterScope, organizationId: jobTaskOrganizationId)
        }
        .onChange(of: jobTaskPruneInputs) { _, _ in pruneJobRememberedFilters() }
    }
    
    // MARK: - Materials Content
    
    private var settingsContent: some View {
        VStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                infoRow(title: "Job Number", value: project.jobNumber)
                infoRow(title: "Type", value: jobTypeLabel)
                if !managerDisplayName.isEmpty {
                    infoRow(title: "Manager", value: managerDisplayName)
                }
                if !userStore.isOperativeMode() {
                    infoRow(title: "Client", value: project.client.name)
                }
                infoRow(title: "Status", value: project.isLive ? "Live" : "Inactive", emphasis: project.isLive ? .green : .orange)
            }
            .padding()
            .background(Color(.systemBackground))
            .cornerRadius(12)
            .shadow(color: .black.opacity(0.05), radius: 3, x: 0, y: 2)
            
            if canEditCurrentWorkItem {
                Button(action: { showingEditProject = true }) {
                    HStack {
                        Image(systemName: "square.and.pencil")
                        Text("Edit Project Details")
                    }
                    .font(.headline)
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding()
                    .background(Color.theme.primary)
                    .cornerRadius(12)
                }
                    .accessibilityIdentifier("projectDetail.edit2")
            }
            
            if let notes = project.notes, !notes.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Notes")
                        .font(.headline)
                    Text(notes)
                        .font(.body)
                        .foregroundColor(.secondary)
                }
                .padding()
                .background(Color(.systemBackground))
                .cornerRadius(12)
            }
        }
    }
    
    /// RULEBOOK 1.10.0 §16: `canEditJob` — anyone who may change the job's managers, and a manager on a job they
    /// manage (details only; the manager list stays as stored).
    private var canEditCurrentWorkItem: Bool {
        userStore.canEditJob(project)
    }
}

private struct ProjectVisibilitySettingsView: View {
    @EnvironmentObject var projectStore: ProjectStore
    @EnvironmentObject var userStore: UserStore
    
    let projectId: UUID
    @State private var searchText = ""
    @State private var filterMode: VisibilityFilterMode = .active
    @State private var showSearch = false
    
    private enum VisibilityFilterMode: String, CaseIterable, Identifiable {
        case all = "All"
        case active = "Active"
        case inactive = "Inactive"
        case pending = "Pending"
        var id: String { rawValue }
    }
    
    private var project: Project? {
        projectStore.projects.first(where: { $0.id == projectId })
    }
    
    private var operatives: [AppUser] {
        filteredUsers(base: userStore.organizationUsers.filter { $0.permissions.operativeMode })
    }
    
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // RULEBOOK 1.33.0 §17, §21 (owner decisions 6 Nov): every manager sees every job, so the managers' hide list
            // is gone (never read or written). Only the operatives' list stays: `visibleJobs` hides the job from an
            // operative named in `hiddenOperativeUserIds`, even when they are booked on it.
            Text("Hide this job from these operatives")
                .font(.title2.bold())
            Text("Untick an operative to hide this job from them, even when they are booked on it. Admins and managers always see every job.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            
            HStack(spacing: 12) {
                Menu {
                    ForEach(VisibilityFilterMode.allCases) { mode in
                        Button(mode.rawValue) { filterMode = mode }
                            .accessibilityIdentifier("projectVisibilitySettings.row.\(mode.id)")
                    }
                } label: {
                    Label("Filter: \(filterMode.rawValue)", systemImage: "line.3.horizontal.decrease.circle")
                }
                .accessibilityIdentifier("projectVisibilitySettings.filter")
                .buttonStyle(.bordered)
                
                Button {
                    withAnimation { showSearch.toggle() }
                    if !showSearch { searchText = "" }
                } label: {
                    Label("Search", systemImage: "magnifyingglass")
                }
                .accessibilityIdentifier("projectVisibilitySettings.button")
                .buttonStyle(.bordered)
            }
            
            if showSearch {
                TextField("Search user", text: $searchText)
                    .accessibilityIdentifier("projectVisibilitySettings.searchUser")
                    .textFieldStyle(.roundedBorder)
            }
            
            List {
                ForEach(operatives) { user in
                    Button {
                        toggleVisibility(for: user)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(user.fullName.isEmpty ? user.email : user.fullName)
                                    .foregroundColor(.primary)
                                Text(user.email)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Image(systemName: isVisible(user) ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(isVisible(user) ? .blue : .gray)
                        }
                        // 1.39.0 (owner request 11 Nov, UI only): the whole row, gaps included, toggles.
                        .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("projectVisibilitySettings.row.\(user.id)")
                    .accessibilityAddTraits(isVisible(user) ? .isSelected : [])
                    .buttonStyle(.plain)
                }
            }
            .listStyle(.plain)
        }
        .padding()
        .navigationTitle("View")
        .navigationBarTitleDisplayMode(.inline)
    }
    
    private func filteredUsers(base: [AppUser]) -> [AppUser] {
        let listed = GhostRulebook.listed(
            base,
            claimedEmails: userStore.organizationUserEmailClaims
        ) ?? []
        return listed.filter { user in
            switch filterMode {
            case .all:
                return true
            case .active:
                return GhostRulebook.segment(user) == UserRosterSegment.active.canonicalSegment
            case .inactive:
                return GhostRulebook.segment(user) == UserRosterSegment.inactive.canonicalSegment
            case .pending:
                return GhostRulebook.segment(user) == UserRosterSegment.pending.canonicalSegment
            }
        }
        .filter { user in
            searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
            user.fullName.localizedCaseInsensitiveContains(searchText) ||
            user.email.localizedCaseInsensitiveContains(searchText)
        }
        .sorted { ($0.fullName.isEmpty ? $0.email : $0.fullName) < ($1.fullName.isEmpty ? $1.email : $1.fullName) }
    }
    
    /// Rulebook 1.132.0 (P31): the tick and the toggle read the rulebook's id test (no case, no `user:` prefix), the same
    /// test `visibleJobs` uses, so the tick always matches what is hidden. Exact ids only when the script did not answer.
    /// Every id the person goes by (own id first), as `visibleJobs` reads them (review of web #574).
    private func personIds(_ user: AppUser) -> [String] {
        var ids = [user.id]
        for id in user.sameEmailUserIds + user.formerUserIds where !ids.contains(id) { ids.append(id) }
        return ids
    }

    private func isHidden(_ user: AppUser, in project: Project) -> Bool {
        let list = Array(project.hiddenOperativeUserIds)
        return CanonicalBusinessEngine.jobHiddenFromPerson(list, personIds: personIds(user))
            ?? project.hiddenOperativeUserIds.contains(user.id)
    }

    private func isVisible(_ user: AppUser) -> Bool {
        guard let project else { return false }
        return !isHidden(user, in: project)
    }
    
    private func toggleVisibility(for user: AppUser) {
        guard var project else { return }
        let opened = project
        let hide = !isHidden(user, in: project)
        if let next = CanonicalBusinessEngine.hiddenOperativeIdsAfterToggle(
            Array(project.hiddenOperativeUserIds), personIds: personIds(user), hide: hide
        ) {
            project.hiddenOperativeUserIds = Set(next)
        } else if hide {
            project.hiddenOperativeUserIds.insert(user.id)
        } else {
            project.hiddenOperativeUserIds.remove(user.id)
        }
        Task {
            let saved = await projectStore.updateProject(project, editedFrom: opened)
            Feedback.saved(saved)
        }
    }
}

#Preview {
    NavigationView {
        ProjectDetailView(project: Project(
            jobNumber: "C646",
            siteName: "Lancelot Place",
            siteAddress: "8 Lancelot Place, SW7 1DR, London",
            client: Client(name: "Test Client"),
            startDate: Date(),
            endDate: Date(),
            jobType: .catA,
            manager: .na
        ))
        .environmentObject(BookingStore())
        .environmentObject(ManagerScheduleStore())
        .environmentObject(OperativeStore())
        .environmentObject(ProjectStore())
        .environmentObject(UserStore())
        .environmentObject(HolidayStore())
        .environmentObject(SubcontractorStore())
        .environmentObject(FirebaseBackend())
        .environmentObject(NotificationService())
        .environmentObject(AppSettingsStore())
        .environmentObject(ProjectTaskStore())
        .environmentObject(SmartCacheService())
    }
}

// MARK: - Supporting Views

private struct ProjectTaskRow: View {
    let task: ProjectTask
    let project: Project
    let operativeNames: [String]
    let managerNames: [String]
    
    @EnvironmentObject var taskStore: ProjectTaskStore
    @EnvironmentObject var userStore: UserStore
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    @EnvironmentObject var operativeStore: OperativeStore
    @EnvironmentObject var notificationService: NotificationService
    @EnvironmentObject var projectStore: ProjectStore
    
    @State private var showingTaskDetail = false
    @State private var showingEditTask = false
    
    /// RULEBOOK 1.89.0 §34 `taskAccess.canEdit`: the edit button for admins and managers outside operative mode.
    private var canShowSettingsCog: Bool {
        TaskRulebook.access(role: TaskRulebook.viewerRole(userStore.displayUser)).canEdit
    }
    
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(task.title)
                    .font(.headline)
                priorityBadge
                Spacer()
                HStack(spacing: 8) {
                    if canShowSettingsCog {
                        Button(action: {
                            showingEditTask = true
                        }) {
                            Image(systemName: "pencil")
                                .font(.caption)
                                .foregroundColor(.blue)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                            .accessibilityLabel("Edit task")
                            .accessibilityIdentifier("projectTask.settings")
                    }
                    statusBadge
                }
            }
            
            if let details = task.details, !details.isEmpty {
                Text(details)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
            
            VStack(alignment: .leading, spacing: 8) {
                if !operativeNames.isEmpty {
                    HStack(spacing: 4) {
                        Image(systemName: "person.fill")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Text(operativeNames.joined(separator: ", "))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                
                if !managerNames.isEmpty {
                    HStack(spacing: 4) {
                        Image(systemName: "person.text.rectangle")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Text(managerNames.joined(separator: ", "))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                
                // RULEBOOK 1.89.0 §34 `taskDueLabel`: words first, "No due date" when none (bug B10).
                Label {
                    Text(TaskRulebook.dueText(task).label)
                } icon: {
                    Image(systemName: "calendar")
                }
                .font(.caption)
                .foregroundColor(TaskRulebook.dueText(task).overdue ? .red : .secondary)
            }
            
            Divider()
            
            Text("Created by \(task.createdBy)")
                .font(.caption)
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(Rectangle())
        
        .accessibilityIdentifier("projectTask.createdBy").onTapGesture {
            showingTaskDetail = true
        }
        .padding()
        .background(Color(.secondarySystemBackground))
        .cornerRadius(12)
        .sheet(isPresented: $showingTaskDetail) {
            CompletedTaskDetailView(task: task)
                .environmentObject(taskStore)
                .environmentObject(operativeStore)
                .environmentObject(userStore)
                .environmentObject(projectStore)
                .environmentObject(firebaseBackend)
                .environmentObject(notificationService)
        }
        .sheet(isPresented: $showingEditTask) {
            EditProjectTaskView(
                task: task,
                project: project,
                isPresented: $showingEditTask
            )
            .environmentObject(taskStore)
            .environmentObject(operativeStore)
            .environmentObject(userStore)
        }
    }
    
    private var statusBadge: some View {
        Text(TaskRulebook.statusLabel(task.status))
            .font(.caption)
            .fontWeight(.medium)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(statusColor.opacity(0.1))
            .foregroundColor(statusColor)
            .cornerRadius(8)
    }

    private var priorityBadge: some View {
        Text(TaskRulebook.priorityLabel(task.priority).uppercased())
            .font(.system(size: 9, weight: .bold))
            .tracking(0.3)
            .foregroundColor(.white)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(priorityBackgroundColor)
            .clipShape(Capsule())
    }

    private var priorityBackgroundColor: Color {
        switch task.priority {
        case .low: return Color(.systemGray)
        case .normal: return Color(red: 0.2, green: 0.45, blue: 0.95)
        case .high: return Color.orange
        case .urgent: return Color.red
        }
    }
    
    private var statusColor: Color {
        switch task.status {
        case .todo: return .orange
        case .inProgress: return .blue
        case .completed: return .green
        }
    }
}

private struct TaskItemForm: Identifiable {
    var id: UUID = UUID()
    var title: String = ""
    var description: String = ""
}

private enum TaskPeoplePickRoute: String, Identifiable {
    case managers
    case operatives
    case combined
    var id: String { rawValue }
}

/// Colours aligned with `project_planner_new_task_redesign.html`.
private enum NewTaskScreenPalette {
    static let canvas = ProjectWorksRevampColors.canvas
    static let ink = ProjectWorksRevampColors.ink
    static let muted = ProjectWorksRevampColors.muted
    static let placeholder = ProjectWorksRevampColors.placeholderInk
    static let border = ProjectWorksRevampColors.border
    static let requiredBg = ProjectWorksRevampColors.requiredPillBg
    static let requiredFg = ProjectWorksRevampColors.requiredPillFg
    static let blue = ProjectWorksRevampColors.blue
    static let blueLight = ProjectWorksRevampColors.blueLight
    static let managerIconBg = ProjectWorksRevampColors.pinRoseBg
    static let managerIconFg = ProjectWorksRevampColors.pinRoseFg
    static let operativeSelectedFill = AppAdaptiveColor.dynamic(
        light: AppAdaptiveColor.rgb(230 / 255, 241 / 255, 251 / 255),
        dark: AppAdaptiveColor.rgb(0.110, 0.173, 0.247)
    )
    static let scheduleIconBg = ProjectWorksRevampColors.endDateBg
    static let scheduleIconFg = ProjectWorksRevampColors.endDateFg
    static let photoIconBg = AppAdaptiveColor.dynamic(
        light: AppAdaptiveColor.rgb(225 / 255, 245 / 255, 238 / 255),
        dark: AppAdaptiveColor.rgb(0.090, 0.220, 0.165)
    )
    static let photoIconFg = ProjectWorksRevampColors.activeGreen
    static let cameraIconBg = ProjectWorksRevampColors.jobTypePillBg
    static let cameraIconFg = ProjectWorksRevampColors.jobTypePillInk
    static let fileIconBg = AppAdaptiveColor.dynamic(
        light: AppAdaptiveColor.rgb(230 / 255, 241 / 255, 251 / 255),
        dark: AppAdaptiveColor.rgb(0.110, 0.173, 0.247)
    )
    static let priorityMediumBg = AppAdaptiveColor.dynamic(
        light: AppAdaptiveColor.rgb(250 / 255, 238 / 255, 218 / 255),
        dark: AppAdaptiveColor.rgb(0.239, 0.180, 0.090)
    )
    static let priorityMediumInk = ProjectWorksRevampColors.upcomingAmber
    static let disabledButton = ProjectWorksRevampColors.placeholderInk
}


private struct TaskPeoplePickerSheet: View {
    let route: TaskPeoplePickRoute
    @Binding var selectedManagers: Set<UUID>
    @Binding var selectedOperatives: Set<UUID>
    /// Rows offered for a new assignment (active).
    let managers: [Manager]
    let operatives: [Operative]
    /// Every record of the organisation (inactive and old rows, every users document), so a task already assigned to
    /// a person's old row id shows them ticked (`TaskPersonIndex.current`).
    let index: TaskPersonIndex

    @Environment(\.dismiss) private var dismiss
    @State private var searchText = ""
    @State private var tradeFilter: String? = nil

    private var rulebookRoute: TaskPeopleRulebook.Route {
        switch route {
        case .managers: return .managers
        case .operatives: return .operatives
        case .combined: return .combined
        }
    }

    private var showsManagers: Bool { route != .operatives }
    private var showsOperatives: Bool { route != .managers }

    private func people(_ index: TaskPersonIndex) -> (managers: [Manager], operatives: [Operative]) {
        TaskPeopleRulebook.pickerPeople(managers: managers, operatives: operatives, route: rulebookRoute, index: index)
    }

    /// Guardrail 3: ids already assigned whose person no row shows (old, inactive or ghost rows, rows since deleted).
    private func extras(_ index: TaskPersonIndex, _ people: (managers: [Manager], operatives: [Operative])) -> [TaskPickerExtra] {
        var shown: [(kind: TaskPersonKind, id: UUID)] = []
        for row in people.managers { shown.append((kind: .manager, id: row.id)) }
        for row in people.operatives { shown.append((kind: .operative, id: row.id)) }
        return TaskPeopleRulebook.extras(
            shown: shown,
            managers: showsManagers ? Array(selectedManagers).sorted { $0.uuidString < $1.uuidString } : [],
            operatives: showsOperatives ? Array(selectedOperatives).sorted { $0.uuidString < $1.uuidString } : [],
            index: index
        )
    }

    private func isOn(_ kind: TaskPersonKind, _ id: UUID, _ index: TaskPersonIndex) -> Bool {
        TaskPeopleRulebook.isSelected(kind, id, managers: selectedManagers, operatives: selectedOperatives, index: index)
    }

    /// Unticking removes every id of the person (both kinds); ticking adds the row's own id.
    private func toggle(_ kind: TaskPersonKind, _ id: UUID, _ index: TaskPersonIndex) {
        let next = TaskPeopleRulebook.toggle(kind, id, managers: selectedManagers, operatives: selectedOperatives, index: index)
        selectedManagers = next.managers
        selectedOperatives = next.operatives
    }

    private var navigationTitle: String {
        switch route {
        case .managers: return "Select managers"
        case .operatives: return "Select operatives"
        case .combined: return "Managers & operatives"
        }
    }

    private func managerTradeLabel(_ m: Manager) -> String {
        let custom = m.tradeTypeCustom?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !custom.isEmpty { return custom }
        return (m.tradeTypePreset ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func operativeTradeLabel(_ o: Operative) -> String {
        let custom = o.tradeTypeCustom?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !custom.isEmpty { return custom }
        return (o.tradeTypePreset ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func tradeChoices(_ people: (managers: [Manager], operatives: [Operative])) -> [String] {
        var set = Set<String>()
        for m in people.managers {
            let t = managerTradeLabel(m)
            if !t.isEmpty { set.insert(t) }
        }
        for o in people.operatives {
            let t = operativeTradeLabel(o)
            if !t.isEmpty { set.insert(t) }
        }
        return set.sorted()
    }

    private func filteredManagers(_ people: (managers: [Manager], operatives: [Operative])) -> [Manager] {
        var list = people.managers
        if let t = tradeFilter?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
            list = list.filter { managerTradeLabel($0) == t }
        }
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !q.isEmpty {
            list = list.filter {
                $0.fullName.localizedCaseInsensitiveContains(q)
                    || $0.email.localizedCaseInsensitiveContains(q)
                    || managerTradeLabel($0).localizedCaseInsensitiveContains(q)
            }
        }
        return list.sorted { $0.fullName.localizedCaseInsensitiveCompare($1.fullName) == .orderedAscending }
    }

    private func filteredOperatives(_ people: (managers: [Manager], operatives: [Operative])) -> [Operative] {
        var list = people.operatives
        if let t = tradeFilter?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
            list = list.filter { operativeTradeLabel($0) == t }
        }
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !q.isEmpty {
            list = list.filter {
                $0.name.localizedCaseInsensitiveContains(q)
                    || $0.email.localizedCaseInsensitiveContains(q)
                    || operativeTradeLabel($0).localizedCaseInsensitiveContains(q)
            }
        }
        return list.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        // Owner decision 17 Nov (web #364): one row per person; ghosts and no-email `operatives` rows are not offered.
        let people = self.people(index)
        let extras = self.extras(index, people)
        let shownManagers = filteredManagers(people)
        let shownOperatives = filteredOperatives(people)
        return NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    selectedChipsSection(index: index, people: people, extras: extras)
                    searchFieldCard
                    tradeFilterCard(tradeChoices(people))
                    if route == .managers || route == .combined {
                        pickerSectionHeader("Managers", count: shownManagers.count)
                        LazyVStack(spacing: 0) {
                            ForEach(shownManagers) { manager in
                                managerRow(manager, index: index)
                            }
                        }
                        .background(ProjectWorksRevampColors.surface)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(NewTaskScreenPalette.border, lineWidth: 0.5))
                    }
                    if route == .operatives || route == .combined {
                        pickerSectionHeader("Operatives", count: shownOperatives.count)
                        LazyVStack(spacing: 0) {
                            ForEach(shownOperatives) { operative in
                                operativeRow(operative, index: index)
                            }
                        }
                        .background(ProjectWorksRevampColors.surface)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(NewTaskScreenPalette.border, lineWidth: 0.5))
                    }
                    if !extras.isEmpty {
                        pickerSectionHeader("Already assigned", count: extras.count)
                        LazyVStack(spacing: 0) {
                            ForEach(extras) { extra in
                                extraRow(extra, index: index)
                            }
                        }
                        .background(ProjectWorksRevampColors.surface)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(NewTaskScreenPalette.border, lineWidth: 0.5))
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
            }
            .background(NewTaskScreenPalette.canvas.ignoresSafeArea())
            .navigationTitle(navigationTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("taskPeoplePicker.done")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(NewTaskScreenPalette.blue)
                }
            }
        }
    }

    private func pickerSectionHeader(_ title: String, count: Int) -> some View {
        HStack {
            Text(title.uppercased())
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(NewTaskScreenPalette.muted)
                .tracking(0.4)
            Spacer()
            Text("\(count)")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(NewTaskScreenPalette.placeholder)
        }
        .padding(.leading, 4)
    }

    @ViewBuilder
    private func selectedChipsSection(
        index: TaskPersonIndex,
        people: (managers: [Manager], operatives: [Operative]),
        extras: [TaskPickerExtra]
    ) -> some View {
        let mgrSelections = people.managers.filter { isOn(.manager, $0.id, index) }.sorted { $0.fullName < $1.fullName }
        let opSelections = people.operatives.filter { isOn(.operative, $0.id, index) }.sorted { $0.name < $1.name }
        if mgrSelections.isEmpty && opSelections.isEmpty && extras.isEmpty {
            Text("Tick people below — selected names appear here and you can remove them.")
                .font(.system(size: 12))
                .foregroundStyle(NewTaskScreenPalette.muted)
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(ProjectWorksRevampColors.surface)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(NewTaskScreenPalette.border, lineWidth: 0.5))
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(mgrSelections) { m in
                        selectionChip(label: m.fullName, systemImage: "person.fill.star") {
                            toggle(.manager, m.id, index)
                        }
                    }
                    ForEach(opSelections) { o in
                        selectionChip(label: o.name, systemImage: "person.fill") {
                            toggle(.operative, o.id, index)
                        }
                    }
                    ForEach(extras) { extra in
                        selectionChip(label: extra.label, systemImage: extra.kind == .manager ? "person.fill.star" : "person.fill") {
                            toggle(extra.kind, extra.id, index)
                        }
                    }
                }
            }
            .padding(12)
            .background(ProjectWorksRevampColors.surface)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(NewTaskScreenPalette.border, lineWidth: 0.5))
        }
    }

    private func selectionChip(label: String, systemImage: String, onRemove: @escaping () -> Void) -> some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(NewTaskScreenPalette.blue)
            Text(label)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(NewTaskScreenPalette.ink)
                .lineLimit(1)
            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(NewTaskScreenPalette.placeholder)
            }
            .accessibilityLabel("Remove \(label)")
            .accessibilityIdentifier("taskPeoplePicker.clear")
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(NewTaskScreenPalette.operativeSelectedFill)
        .clipShape(Capsule())
        .overlay(Capsule().stroke(NewTaskScreenPalette.border, lineWidth: 0.5))
    }

    private var searchFieldCard: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(NewTaskScreenPalette.placeholder)
            TextField("Search name, email, or trade…", text: $searchText)
                .accessibilityIdentifier("taskPeoplePicker.searchNameEmailOrTrade")
                .font(.system(size: 15))
                .foregroundStyle(NewTaskScreenPalette.ink)
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(NewTaskScreenPalette.placeholder)
                }
                .accessibilityLabel("Clear search")
                .accessibilityIdentifier("taskPeoplePicker.clear2")
                .buttonStyle(.plain)
            }
        }
        .padding(14)
        .background(ProjectWorksRevampColors.surface)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(NewTaskScreenPalette.border, lineWidth: 0.5))
    }

    private func tradeFilterCard(_ tradeChoices: [String]) -> some View {
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(NewTaskScreenPalette.fileIconBg)
                .frame(width: 34, height: 34)
                .overlay(
                    Image(systemName: "line.3.horizontal.decrease.circle")
                        .font(.system(size: 15))
                        .foregroundStyle(NewTaskScreenPalette.blue)
                )
            VStack(alignment: .leading, spacing: 2) {
                Text("Trade")
                    .font(.system(size: 11))
                    .foregroundStyle(NewTaskScreenPalette.muted)
                Menu {
                    Button("All trades") {
                        tradeFilter = nil
                    }
                        .accessibilityIdentifier("taskPeoplePicker.allTrades2")
                    ForEach(tradeChoices, id: \.self) { t in
                        Button(t) {
                            tradeFilter = t
                        }
                            .accessibilityIdentifier("taskPeoplePicker.row.\(t).\(AccessibilityID.token(t))")
                    }
                } label: {
                    HStack {
                        Text(tradeFilter ?? "All trades")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(NewTaskScreenPalette.ink)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(NewTaskScreenPalette.placeholder)
                    }
                }
                    .accessibilityIdentifier("taskPeoplePicker.allTrades")
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(ProjectWorksRevampColors.surface)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(NewTaskScreenPalette.border, lineWidth: 0.5))
    }

    private func managerRow(_ manager: Manager, index: TaskPersonIndex) -> some View {
        let on = isOn(.manager, manager.id, index)
        let trade = managerTradeLabel(manager)
        return Button {
            toggle(.manager, manager.id, index)
        } label: {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: on ? "checkmark.square.fill" : "square")
                    .font(.system(size: 22))
                    .foregroundStyle(on ? NewTaskScreenPalette.blue : NewTaskScreenPalette.placeholder)
                VStack(alignment: .leading, spacing: 2) {
                    Text(manager.fullName)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(NewTaskScreenPalette.ink)
                    Text(trade.isEmpty ? manager.email : "\(trade) · \(manager.email)")
                        .font(.system(size: 11))
                        .foregroundStyle(NewTaskScreenPalette.muted)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
        }
        .accessibilityIdentifier("taskPeoplePicker.checkmarkSquareFill")
        .buttonStyle(.plain)
    }

    private func operativeRow(_ operative: Operative, index: TaskPersonIndex) -> some View {
        let on = isOn(.operative, operative.id, index)
        let trade = operativeTradeLabel(operative)
        return Button {
            toggle(.operative, operative.id, index)
        } label: {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: on ? "checkmark.square.fill" : "square")
                    .font(.system(size: 22))
                    .foregroundStyle(on ? NewTaskScreenPalette.blue : NewTaskScreenPalette.placeholder)
                VStack(alignment: .leading, spacing: 2) {
                    Text(operative.name)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(NewTaskScreenPalette.ink)
                    Text(trade.isEmpty ? operative.email : "\(trade) · \(operative.email)")
                        .font(.system(size: 11))
                        .foregroundStyle(NewTaskScreenPalette.muted)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
        }
        .accessibilityIdentifier("taskPeoplePicker.row.\(operative.id).checkmarkSquareFill")
        .buttonStyle(.plain)
    }

    /// An assignment no row above shows: ticked, tapping removes every id of that person.
    private func extraRow(_ extra: TaskPickerExtra, index: TaskPersonIndex) -> some View {
        Button {
            toggle(extra.kind, extra.id, index)
        } label: {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: "checkmark.square.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(NewTaskScreenPalette.blue)
                VStack(alignment: .leading, spacing: 2) {
                    Text(extra.label)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(NewTaskScreenPalette.ink)
                    Text("Already assigned · tap to remove")
                        .font(.system(size: 11))
                        .foregroundStyle(NewTaskScreenPalette.muted)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
        }
        .accessibilityIdentifier("taskPeoplePicker.extra.\(extra.id)")
        .buttonStyle(.plain)
    }
}

/// New task: on a job's own Tasks tab, and (owner list point 169) from the Tasks page, where the job is chosen here.
struct AddProjectTaskView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var taskStore: ProjectTaskStore
    @EnvironmentObject var operativeStore: OperativeStore
    @EnvironmentObject var userStore: UserStore
    @EnvironmentObject var notificationService: NotificationService
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    
    /// The job this screen was opened on. Nil from the Tasks page: one of `jobs` is chosen.
    let project: Project?
    @Binding var isPresented: Bool
    var jobs: [NewTaskJobChoice] = []
    
    @State private var chosenJobId = ""
    @State private var taskTitle = ""
    @State private var taskDescription = ""
    @State private var checklistRows: [TaskItemForm] = []
    @State private var selectedOperatives: Set<UUID> = []
    @State private var selectedManagers: Set<UUID> = []
    @State private var includeSelf = true
    @State private var includeManagers = false
    @State private var includeOperatives = false
    @State private var peoplePickRoute: TaskPeoplePickRoute? = nil
    @State private var dueDate = Date()
    @State private var priority: ProjectTask.Priority = .normal
    @State private var creatorLocalChecklistTicks: Set<UUID> = []
    @State private var isSaving = false
    @State private var selectedFile: URL?
    @State private var selectedFileName: String?
    @State private var selectedImages: [UIImage] = []
    @State private var isUploadingImages = false
    @State private var uploadProgress: Double = 0
    /// Review of #305: one task id across retries, and the photos already uploaded for it — a retry uploads only the
    /// photos that failed, and every uploaded photo is linked when the task is written.
    @State private var pendingTaskId = UUID()
    @State private var uploadedImageURLs: [ObjectIdentifier: String] = [:]
    @State private var showingFilePicker = false
    @State private var showingImagePicker = false
    @State private var showingCameraPicker = false
    @State private var errorMessage: String?
    @State private var showingError = false

    /// RULEBOOK 1.50.0 §24 (review of #235): a picked photo the rulebook refused is shown, not only logged.
    private func showPhotoRefusal(_ message: String) {
        errorMessage = message
        showingError = true
    }
    var body: some View {
        NavigationStack {
            ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        heroCard
                        newTaskSectionHeader("Task", required: true)
                        taskFieldsCard
                        Text("Tip: Keep titles short and action-led — \"Replace fuse board\" not \"Some work to do\".")
                            .font(.system(size: 10))
                            .foregroundStyle(NewTaskScreenPalette.muted)
                            .padding(.leading, 4)
                        if project == nil {
                            newTaskSectionHeader(
                                TaskRulebook.copy("form", "locationLabel", fallback: "Project or small works"), required: true
                            )
                            jobCard
                        }
                        newTaskSectionHeader("Checklist", subtitle: "Optional")
                        checklistCard
                        Text("Assignees must tick all items to complete the task.")
                            .font(.system(size: 10))
                            .foregroundStyle(NewTaskScreenPalette.muted)
                            .padding(.leading, 4)
                        newTaskSectionHeader("Assign to", required: true)
                        assignToThreeButtonRow
                        assigneePickerRow
                        Text(assignToFooterHint)
                            .font(.system(size: 10))
                            .foregroundStyle(NewTaskScreenPalette.muted)
                            .padding(.leading, 4)
                        newTaskSectionHeader("Priority")
                        priorityGrid
                        newTaskSectionHeader(TaskRulebook.copy("form", "dueDateLabel", fallback: "Due date"), subtitle: "Required")
                        scheduleCard
                        Text("Every task must have a due date.")
                            .font(.system(size: 10))
                            .foregroundStyle(NewTaskScreenPalette.muted)
                            .padding(.leading, 4)
                        newTaskSectionHeader("Attachments", subtitle: "Optional")
                        attachmentActionRow
                        Text("Files up to 10MB. Photos, PDFs, drawings supported.")
                            .font(.system(size: 10))
                            .foregroundStyle(NewTaskScreenPalette.muted)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity)
                        if !selectedImages.isEmpty {
                            selectedImagesPreview
                        }
                        if selectedFileName != nil {
                            selectedFileCard
                        }
                        if isUploadingImages {
                            VStack(alignment: .leading, spacing: 6) {
                                ProgressView(value: uploadProgress)
                                Text("Uploading images…")
                                    .font(.system(size: 11))
                                    .foregroundStyle(NewTaskScreenPalette.muted)
                            }
                            .padding(14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(ProjectWorksRevampColors.surface)
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(NewTaskScreenPalette.border, lineWidth: 0.5))
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 8)
                    .padding(.bottom, 24)
            }
            .background(NewTaskScreenPalette.canvas.ignoresSafeArea())
            .safeAreaInset(edge: .bottom, spacing: 0) {
                bottomCreateBar
            }
            .navigationTitle("New task")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        isPresented = false
                    }
                    .accessibilityIdentifier("addProjectTask.cancel")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(NewTaskScreenPalette.ink)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(ProjectWorksRevampColors.surface)
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(NewTaskScreenPalette.border, lineWidth: 0.5))
                }
            }
            .fileImporter(
                isPresented: $showingFilePicker,
                allowedContentTypes: StorageUploadPolicy.workFileContentTypes,
                allowsMultipleSelection: false
            ) { result in
                handleFileSelection(result)
            }
            .sheet(isPresented: $showingImagePicker) {
                ImagePicker(images: $selectedImages, onRefused: showPhotoRefusal)
            }
            .sheet(isPresented: $showingCameraPicker) {
                TaskCameraImagePicker(images: $selectedImages, onRefused: showPhotoRefusal)
            }
            // RULEBOOK 1.89.0 §34 (review of #299): at most `TASK_ATTACHMENT_RULES.maxFiles` files a task, as web.
            .onChange(of: selectedImages.count) { _, count in
                let limit = TaskRulebook.photosAllowed(count, existingFiles: selectedFile == nil ? 0 : 1, existingDocuments: selectedFile == nil ? 0 : 1)
                if limit.allowed < count {
                    selectedImages = Array(selectedImages.prefix(limit.allowed))
                    errorMessage = limit.refusal ?? TaskRulebook.rulesNotLoadedMessage
                    showingError = true
                }
            }
            .sheet(item: $peoplePickRoute) { route in
                TaskPeoplePickerSheet(
                    route: route,
                    selectedManagers: $selectedManagers,
                    selectedOperatives: $selectedOperatives,
                    managers: operativeStore.activeManagers,
                    operatives: operativeStore.activeOperatives,
                    index: TaskPersonIndex.current(operativeStore: operativeStore, userStore: userStore)
                )
            }
            .onChange(of: includeManagers) { _, on in
                if !on { selectedManagers.removeAll() }
            }
            .onChange(of: includeOperatives) { _, on in
                if !on { selectedOperatives.removeAll() }
            }
            .alert("Error", isPresented: $showingError) {
                Button("OK") {
                    showingError = false
                }
                    .accessibilityIdentifier("addProjectTask.ok")
            } message: {
                if let errorMessage = errorMessage {
                    Text(errorMessage)
                }
            }
        }
    }

    private var heroCard: some View {
        HStack(alignment: .center, spacing: 14) {
            ZStack(alignment: .bottomTrailing) {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [NewTaskScreenPalette.blue, NewTaskScreenPalette.blueLight],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 52, height: 52)
                Image(systemName: "checklist")
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(.white)
                ZStack {
                    Circle()
                        .fill(ProjectWorksRevampColors.chipSurface)
                        .frame(width: 22, height: 22)
                        .overlay(Circle().stroke(NewTaskScreenPalette.canvas, lineWidth: 2))
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(NewTaskScreenPalette.blue)
                }
                .offset(x: 4, y: 4)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("Create a new task")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(NewTaskScreenPalette.ink)
                    .tracking(-0.2)
                Text("Assign to a manager or operative")
                    .font(.system(size: 12))
                    .foregroundStyle(NewTaskScreenPalette.muted)
            }
            Spacer(minLength: 0)
        }
        .padding(EdgeInsets(top: 16, leading: 18, bottom: 16, trailing: 18))
        .background(ProjectWorksRevampColors.surface)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(NewTaskScreenPalette.border, lineWidth: 0.5))
    }

    private func newTaskSectionHeader(_ title: String, required: Bool = false, subtitle: String? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title.uppercased())
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(NewTaskScreenPalette.muted)
                .tracking(0.4)
            if required {
                Text("REQUIRED")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(NewTaskScreenPalette.requiredFg)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(NewTaskScreenPalette.requiredBg)
                    .clipShape(Capsule())
            }
            if let subtitle {
                Text("· \(subtitle)")
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(NewTaskScreenPalette.placeholder)
            }
            Spacer(minLength: 0)
        }
        .padding(.leading, 4)
    }

    private var taskFieldsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("Task title…", text: $taskTitle)
                .accessibilityIdentifier("addProjectTask.taskTitle")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(NewTaskScreenPalette.ink)
            TextField("Add a description (optional)", text: $taskDescription, axis: .vertical)
                .accessibilityIdentifier("addProjectTask.addADescriptionOptional")
                .font(.system(size: 12))
                .lineLimit(3...8)
                .foregroundStyle(NewTaskScreenPalette.ink)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ProjectWorksRevampColors.surface)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(NewTaskScreenPalette.border, lineWidth: 0.5))
    }

    private var chosenJob: NewTaskJobChoice? { jobs.first { $0.id == chosenJobId } }

    private var jobCard: some View {
        Menu {
            Picker(TaskRulebook.copy("form", "locationLabel", fallback: "Project or small works"), selection: $chosenJobId) {
                ForEach(jobs) { choice in
                    Text(choice.label).tag(choice.id)
                }
            }
        } label: {
            HStack(spacing: 12) {
                Text(chosenJob?.label ?? "Choose a project or small works")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(chosenJob == nil ? NewTaskScreenPalette.muted : NewTaskScreenPalette.ink)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(NewTaskScreenPalette.placeholder)
            }
            .padding(14)
            .background(ProjectWorksRevampColors.surface)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(NewTaskScreenPalette.border, lineWidth: 0.5))
        }
        .accessibilityIdentifier("addProjectTask.job")
    }

    private var checklistCard: some View {
        VStack(spacing: 0) {
            ForEach($checklistRows) { $item in
                HStack(alignment: .center, spacing: 12) {
                    Button {
                        if creatorLocalChecklistTicks.contains(item.id) {
                            creatorLocalChecklistTicks.remove(item.id)
                        } else {
                            creatorLocalChecklistTicks.insert(item.id)
                        }
                    } label: {
                        ZStack {
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .stroke(NewTaskScreenPalette.placeholder, lineWidth: 1.5)
                                .frame(width: 18, height: 18)
                            if creatorLocalChecklistTicks.contains(item.id) {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(NewTaskScreenPalette.blue)
                            }
                        }
                    }
                    .accessibilityIdentifier("addProjectTask.checkmark")
                    .buttonStyle(.plain)
                    TextField("Checklist item", text: $item.title)
                        .accessibilityIdentifier("addProjectTask.checklistItem")
                        .font(.system(size: 13))
                        .foregroundStyle(NewTaskScreenPalette.ink)
                    Image(systemName: "line.3.horizontal")
                        .font(.system(size: 14))
                        .foregroundStyle(NewTaskScreenPalette.placeholder)
                    Button {
                        let rid = item.id
                        creatorLocalChecklistTicks.remove(rid)
                        checklistRows.removeAll { $0.id == rid }
                    } label: {
                        Image(systemName: "minus.circle.fill")
                            .font(.system(size: 18))
                            .foregroundStyle(NewTaskScreenPalette.placeholder.opacity(0.85))
                    }
                    .accessibilityLabel("Remove checklist item")
                    .accessibilityIdentifier("addProjectTask.minusCircleFill")
                    .buttonStyle(.plain)
                }
                .padding(.vertical, 11)
                Divider()
                    .overlay(NewTaskScreenPalette.border)
            }
            Button {
                checklistRows.append(TaskItemForm())
            } label: {
                HStack(spacing: 12) {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .stroke(NewTaskScreenPalette.placeholder, style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                        .frame(width: 18, height: 18)
                        .overlay(
                            Image(systemName: "plus")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(NewTaskScreenPalette.placeholder)
                        )
                    Text("Add checklist item")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(NewTaskScreenPalette.blue)
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 11)
            }
            .accessibilityIdentifier("addProjectTask.add")
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
        .background(ProjectWorksRevampColors.surface)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(NewTaskScreenPalette.border, lineWidth: 0.5))
    }

    private var assignToThreeButtonRow: some View {
        HStack(spacing: 8) {
            assignModePill(title: "Myself", isOn: $includeSelf) {
                Image(systemName: "person.crop.circle")
                    .font(.system(size: 15, weight: .medium))
            }
            assignModePill(title: "Manager", isOn: $includeManagers) {
                Image(systemName: "person.fill")
                    .font(.system(size: 15, weight: .medium))
            }
            assignModePill(title: "Operatives", isOn: $includeOperatives) {
                assignOperativesClusterIcon(isOn: includeOperatives)
            }
        }
    }

    private func assignOperativesClusterIcon(isOn: Bool) -> some View {
        let c = isOn ? NewTaskScreenPalette.blue : NewTaskScreenPalette.muted
        return ZStack {
            Image(systemName: "person.fill")
                .font(.system(size: 9, weight: .medium))
                .offset(x: -5, y: 2)
                .foregroundStyle(c)
            Image(systemName: "person.fill")
                .font(.system(size: 9, weight: .medium))
                .offset(x: 5, y: 2)
                .foregroundStyle(c)
            Image(systemName: "person.fill")
                .font(.system(size: 8, weight: .medium))
                .offset(y: -4)
                .foregroundStyle(c.opacity(0.92))
        }
        .frame(width: 28, height: 20)
    }

    private func assignModePill<Icon: View>(title: String, isOn: Binding<Bool>, @ViewBuilder icon: () -> Icon) -> some View {
        Button {
            isOn.wrappedValue.toggle()
        } label: {
            VStack(spacing: 4) {
                icon()
                    .foregroundStyle(isOn.wrappedValue ? NewTaskScreenPalette.blue : NewTaskScreenPalette.muted)
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .multilineTextAlignment(.center)
                    .foregroundStyle(isOn.wrappedValue ? NewTaskScreenPalette.blue : NewTaskScreenPalette.ink)
            }
            .frame(maxWidth: .infinity, minHeight: 64, alignment: .center)
            .padding(.vertical, 10)
            .background(isOn.wrappedValue ? NewTaskScreenPalette.operativeSelectedFill : ProjectWorksRevampColors.chipSurface)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(isOn.wrappedValue ? NewTaskScreenPalette.blue : NewTaskScreenPalette.border, lineWidth: isOn.wrappedValue ? 1.5 : 0.5)
            )
        }
        .accessibilityIdentifier("addProjectTask.\(AccessibilityID.token(title))")
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var assigneePickerRow: some View {
        if includeManagers || includeOperatives {
            Button {
                openPeoplePicker()
            } label: {
                HStack(spacing: 12) {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(NewTaskScreenPalette.fileIconBg)
                        .frame(width: 34, height: 34)
                        .overlay(
                            Image(systemName: "person.2.badge.plus")
                                .font(.system(size: 15))
                                .foregroundStyle(NewTaskScreenPalette.blue)
                        )
                    VStack(alignment: .leading, spacing: 2) {
                        Text(assigneePickerTitle)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(NewTaskScreenPalette.ink)
                        Text(assigneePickerSubtitle)
                            .font(.system(size: 12))
                            .foregroundStyle(NewTaskScreenPalette.muted)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(NewTaskScreenPalette.placeholder)
                }
                .padding(14)
                .background(ProjectWorksRevampColors.surface)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(NewTaskScreenPalette.border, lineWidth: 0.5))
            }
            .accessibilityIdentifier("addProjectTask.person2BadgePlus")
            .buttonStyle(.plain)
        }
    }

    private var assigneePickerTitle: String {
        switch (includeManagers, includeOperatives) {
        case (true, true): return "Managers & operatives"
        case (true, false): return "Select managers"
        case (false, true): return "Select operatives"
        default: return ""
        }
    }

    private var assigneePickerSubtitle: String {
        let m = selectedManagers.count
        let o = selectedOperatives.count
        if includeManagers && includeOperatives {
            return m == 0 && o == 0 ? "Tap to choose people — search and trade filters inside" : "\(m) manager(s), \(o) operative(s)"
        }
        if includeManagers {
            return m == 0 ? "Tap to choose — tick names to build your list" : "\(m) manager(s) selected"
        }
        return o == 0 ? "Tap to choose — tick names to build your list" : "\(o) operative(s) selected"
    }

    private var assignToFooterHint: String {
        let sets = mergedAssignmentSets()
        if sets.managers.isEmpty && sets.operatives.isEmpty {
            return "Use Myself if you have a manager or operative profile, or enable Manager / Operative and pick people."
        }
        return "You can assign managers and operatives together. Open the picker to search, filter by trade, and tick people."
    }

    private func openPeoplePicker() {
        if includeManagers && includeOperatives {
            peoplePickRoute = .combined
        } else if includeManagers {
            peoplePickRoute = .managers
        } else if includeOperatives {
            peoplePickRoute = .operatives
        }
    }

    private func managerIdForCurrentUserEmail() -> UUID? {
        guard let em = userStore.currentUser?.email else { return nil }
        let n = em.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return operativeStore.allManagers.first(where: {
            $0.email.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) == n
        })?.id
    }

    private func operativeIdForCurrentUserEmail() -> UUID? {
        guard let user = userStore.currentUser else { return nil }
        return operativeStore.operativeRow(for: user)?.id
    }

    /// "Myself": `newTaskAssignees`, else the row found as before (an inactive one, or one not on their email).
    private var ownAssigneeRow: (kind: TaskPersonKind, id: UUID)? {
        if let own = TaskPeopleRulebook.ownRow(
            email: userStore.currentUser?.email, managers: operativeStore.allManagers, operatives: operativeStore.allOperatives
        ) { return own }
        if let id = managerIdForCurrentUserEmail() { return (kind: .manager, id: id) }
        if let id = operativeIdForCurrentUserEmail() { return (kind: .operative, id: id) }
        return nil
    }

    private func mergedAssignmentSets() -> (managers: Set<UUID>, operatives: Set<UUID>) {
        var mgr = Set<UUID>()
        var op = Set<UUID>()
        if includeManagers { mgr.formUnion(selectedManagers) }
        if includeOperatives { op.formUnion(selectedOperatives) }
        // Point 98: somebody on both the Managers and the Operatives list is stored once.
        if includeSelf, let own = ownAssigneeRow {
            return TaskPeopleRulebook.adding(
                own, managers: mgr, operatives: op,
                index: TaskPersonIndex.current(operativeStore: operativeStore, userStore: userStore)
            )
        }
        return (mgr, op)
    }

    private var priorityGrid: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                priorityChip(.low)
                priorityChip(.normal)
            }
            HStack(spacing: 8) {
                priorityChip(.high)
                priorityChip(.urgent)
            }
        }
    }

    private func priorityChip(_ level: ProjectTask.Priority) -> some View {
        let selected = priority == level
        return Button {
            priority = level
        } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(priorityDotColor(level))
                    .frame(width: 8, height: 8)
                Text(priorityShortLabel(level))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(priorityLabelColor(level, selected: selected))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(priorityBackground(level, selected: selected))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(priorityBorder(level, selected: selected), lineWidth: selected && level == .normal ? 1.5 : 0.5)
            )
        }
        .accessibilityIdentifier("addProjectTask.priorityChip")
        .buttonStyle(.plain)
    }

    /// RULEBOOK 1.89.0 §34 `taskPriorityLabel`: Low / Normal / High / Urgent — never "Medium" (bug B5).
    private func priorityShortLabel(_ level: ProjectTask.Priority) -> String {
        TaskRulebook.priorityLabel(level)
    }

    private func priorityDotColor(_ level: ProjectTask.Priority) -> Color {
        switch level {
        case .low: return NewTaskScreenPalette.muted
        case .normal: return NewTaskScreenPalette.priorityMediumInk
        case .high: return NewTaskScreenPalette.requiredFg
        case .urgent: return Color(red: 120 / 255, green: 20 / 255, blue: 20 / 255)
        }
    }

    private func priorityLabelColor(_ level: ProjectTask.Priority, selected: Bool) -> Color {
        switch level {
        case .normal:
            return selected ? NewTaskScreenPalette.priorityMediumInk : NewTaskScreenPalette.muted
        default:
            return selected ? NewTaskScreenPalette.ink : NewTaskScreenPalette.muted
        }
    }

    private func priorityBackground(_ level: ProjectTask.Priority, selected: Bool) -> Color {
        if level == .normal, selected {
            return NewTaskScreenPalette.priorityMediumBg
        }
        return ProjectWorksRevampColors.chipSurface
    }

    private func priorityBorder(_ level: ProjectTask.Priority, selected: Bool) -> Color {
        if level == .normal, selected {
            return NewTaskScreenPalette.priorityMediumInk
        }
        if level == .urgent, selected {
            return NewTaskScreenPalette.requiredFg
        }
        if selected {
            return NewTaskScreenPalette.blue
        }
        return NewTaskScreenPalette.border
    }

    private var scheduleCard: some View {
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(NewTaskScreenPalette.scheduleIconBg)
                .frame(width: 30, height: 30)
                .overlay(
                    Image(systemName: "flag.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(NewTaskScreenPalette.scheduleIconFg)
                )
            VStack(alignment: .leading, spacing: 2) {
                Text("Due date")
                    .font(.system(size: 11))
                    .foregroundStyle(NewTaskScreenPalette.muted)
                DatePicker("", selection: $dueDate, displayedComponents: .date)
                    .closesCalendarOnDayPick(dueDate)
                    .environment(\.timeZone, OrganizationRulebookContext.timeZone)
                    .accessibilityIdentifier("addProjectTask.datePicker")
                    .labelsHidden()
                    .tint(NewTaskScreenPalette.blue)
            }
            Spacer()
            Image(systemName: "chevron.right")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(NewTaskScreenPalette.placeholder)
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 14)
        .background(ProjectWorksRevampColors.surface)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(NewTaskScreenPalette.border, lineWidth: 0.5))
    }

    private var attachmentActionRow: some View {
        HStack(spacing: 8) {
            attachmentShortcutButton(
                title: "Photo",
                systemImage: "photo",
                iconBg: NewTaskScreenPalette.photoIconBg,
                iconFg: NewTaskScreenPalette.photoIconFg
            ) {
                showingImagePicker = true
            }
            attachmentShortcutButton(
                title: "Camera",
                systemImage: "camera.fill",
                iconBg: NewTaskScreenPalette.cameraIconBg,
                iconFg: NewTaskScreenPalette.cameraIconFg
            ) {
                if UIImagePickerController.isSourceTypeAvailable(.camera) {
                    showingCameraPicker = true
                }
            }
            .disabled(!UIImagePickerController.isSourceTypeAvailable(.camera))
            .opacity(UIImagePickerController.isSourceTypeAvailable(.camera) ? 1 : 0.45)
            attachmentShortcutButton(
                title: "File",
                systemImage: "paperclip",
                iconBg: NewTaskScreenPalette.fileIconBg,
                iconFg: NewTaskScreenPalette.blue
            ) {
                showingFilePicker = true
            }
        }
    }

    private func attachmentShortcutButton(
        title: String,
        systemImage: String,
        iconBg: Color,
        iconFg: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(iconBg)
                    .frame(width: 30, height: 30)
                    .overlay(
                        Image(systemName: systemImage)
                            .font(.system(size: 15))
                            .foregroundStyle(iconFg)
                    )
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(NewTaskScreenPalette.ink)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .padding(.horizontal, 8)
            .background(ProjectWorksRevampColors.surface)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
                    .foregroundStyle(NewTaskScreenPalette.placeholder)
            )
        }
        .accessibilityIdentifier("addProjectTask.\(AccessibilityID.token(title))2")
        .buttonStyle(.plain)
    }

    private var selectedImagesPreview: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                ForEach(Array(selectedImages.enumerated()), id: \.offset) { index, image in
                    ZStack(alignment: .topTrailing) {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 100, height: 100)
                            .clipped()
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        Button {
                            selectedImages.remove(at: index)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.white)
                                .shadow(radius: 2)
                        }
                        .accessibilityLabel("Remove photo")
                        .accessibilityIdentifier("addProjectTask.row.\(index).clear")
                        .padding(4)
                    }
                }
            }
        }
    }

    private var selectedFileCard: some View {
        Group {
            if let fileName = selectedFileName {
                HStack {
                    Image(systemName: "doc.fill")
                        .foregroundStyle(NewTaskScreenPalette.blue)
                    Text(fileName)
                        .font(.system(size: 13))
                        .foregroundStyle(NewTaskScreenPalette.ink)
                    Spacer()
                    Button("Remove") {
                        selectedFile = nil
                        selectedFileName = nil
                    }
                    .accessibilityIdentifier("addProjectTask.remove")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(NewTaskScreenPalette.requiredFg)
                }
                .padding(14)
                .background(ProjectWorksRevampColors.surface)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(NewTaskScreenPalette.border, lineWidth: 0.5))
            }
        }
    }

    private var bottomCreateBar: some View {
        VStack(spacing: 8) {
            Button {
                saveTask()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "rectangle.stack.badge.plus")
                        .font(.system(size: 17, weight: .medium))
                    Text("Create task")
                        .font(.system(size: 14, weight: .medium))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
                .background(canSaveTask && !isSaving ? NewTaskScreenPalette.blue : NewTaskScreenPalette.disabledButton)
                .foregroundStyle(Color.white)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .accessibilityIdentifier("addProjectTask.rectangleStackBadgePlus")
            .disabled(!canSaveTask || isSaving)
            if isSaving {
                Text("Saving…")
                    .font(.system(size: 10))
                    .foregroundStyle(NewTaskScreenPalette.muted)
                    .frame(maxWidth: .infinity)
            } else if !canSaveTask {
                Text(titleAndPeopleReady ? TaskRulebook.jobMissingMessage : "Add a title and assignee to continue")
                    .font(.system(size: 10))
                    .foregroundStyle(NewTaskScreenPalette.muted)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 12)
        .padding(.bottom, 8)
        .background(
            // Owner 25 Nov: the page colour in light and dark mode (it was fixed white, a white band in dark mode).
            ProjectWorksRevampColors.canvas
                .shadow(color: .black.opacity(0.06), radius: 10, y: -2)
        )
    }
    
    private func handleFileSelection(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            
            // File importer URLs are security-scoped; copy to temp so we can read when saving (upload happens in saveTask with real task ID)
            let didStartAccessing = url.startAccessingSecurityScopedResource()
            defer { if didStartAccessing { url.stopAccessingSecurityScopedResource() } }
            
            if let fileSize = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64,
               let message = StorageUploadPolicy.refusal(
                family: .workFile,
                fileExtension: url.pathExtension,
                contentType: nil,
                byteCount: Int(fileSize)
               ) {
                errorMessage = message
                showingError = true
                return
            }
            // RULEBOOK 1.89.0 §34 (review of #299): the task limits — 10 files, one PDF — as web (`taskAttachmentCheck`).
            let pickedSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
            if let refusal = TaskRulebook.attachmentRefusal(
                name: url.lastPathComponent,
                mime: TaskRulebook.attachmentMime(fileName: url.lastPathComponent),
                sizeBytes: Int(pickedSize),
                existingFiles: selectedImages.count,
                existingDocuments: 0
            ) {
                errorMessage = refusal
                showingError = true
                return
            }
            
            let fileName = url.lastPathComponent
            let tempDir = FileManager.default.temporaryDirectory
            let tempURL = tempDir.appendingPathComponent(UUID().uuidString + "_" + fileName)
            do {
                if FileManager.default.fileExists(atPath: tempURL.path) {
                    try FileManager.default.removeItem(at: tempURL)
                }
                try FileManager.default.copyItem(at: url, to: tempURL)
                selectedFile = tempURL
                selectedFileName = fileName
            } catch {
                print("🔥🔥🔥 DEBUG: Error copying selected file: \(error.localizedDescription)")
            }
        case .failure(let error):
            print("File selection error: \(error.localizedDescription)")
        }
    }
    
    private var titleAndPeopleReady: Bool {
        let titleOk = !taskTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let sets = mergedAssignmentSets()
        let assignmentOk = !sets.managers.isEmpty || !sets.operatives.isEmpty
        return titleOk && assignmentOk
    }

    private var taskJob: Project? { project ?? chosenJob?.job }

    private var canSaveTask: Bool { titleAndPeopleReady && taskJob != nil && !isSaving }
    
    private func saveTask() {
        guard canSaveTask, let job = taskJob else { return }
        isSaving = true
        let creatorName = userStore.currentUser?.fullName ?? userStore.currentUser?.email ?? "Unknown User"
        let sets = mergedAssignmentSets()
        let assignedManagerIds = Array(sets.managers)
        let assignedOperativeIds = Array(sets.operatives)
        
        let trimmedTitle = taskTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let descTrimmed = taskDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        let detailsValue: String? = descTrimmed.isEmpty ? nil : descTrimmed
        
        let items: [ProjectTaskItem] = checklistRows
            .filter { !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map { item in
                ProjectTaskItem(
                    id: item.id,
                    title: item.title.trimmingCharacters(in: .whitespacesAndNewlines),
                    description: item.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : item.description.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            }
        
            Task {
                var task = ProjectTask(
                    id: pendingTaskId,
                    projectId: job.id,
                    title: trimmedTitle,
                    details: detailsValue,
                    createdBy: creatorName,
                    assignedOperativeId: assignedOperativeIds.first,
                    assignedManagerId: assignedManagerIds.first,
                    assignedOperativeIds: assignedOperativeIds,
                    assignedManagerIds: assignedManagerIds,
                    dueDate: OrganizationRulebookContext.pickedDay(dueDate, stored: nil),
                    priority: priority,
                    status: .todo,
                    attachedFileURL: nil,
                    attachedFileName: selectedFileName,
                    attachedImageURLs: [],
                    items: items,
                    completedItemIds: []
                )
                
                do {
                    var imageURLs: [String] = []
                    if !selectedImages.isEmpty {
                        isUploadingImages = true
                        let totalImages = selectedImages.count
                        // RULEBOOK 1.91.0 §34 (hand-off v1.91.0, as web): photos upload 3 at a time, in order; the
                        // task document is written once, after every upload (below). Review of #305: one failed photo
                        // never cancels the others — the uploaded ones are kept for the retry, which sends only the
                        // failed photos (each with the 1.89 stall cancel and retry), and the task is not written until
                        // every photo is in.
                        let images = selectedImages
                        let taskId = task.id
                        let backend = firebaseBackend
                        guard let organizationId = backend.currentOrganization?.firestoreDocumentId else {
                            throw NSError(domain: "ProjectDetail", code: 400, userInfo: [NSLocalizedDescriptionKey: "No organization loaded."])
                        }
                        var failed: [Int] = []
                        var firstError: Error?
                        for start in stride(from: 0, to: images.count, by: 3) {
                            let chunk = (start..<min(start + 3, images.count)).filter { uploadedImageURLs[ObjectIdentifier(images[$0])] == nil }
                            let results = await withTaskGroup(of: (Int, Result<String, Error>).self) { group in
                                for index in chunk {
                                    let image = images[index]
                                    group.addTask {
                                        do {
                                            return (index, .success(try await backend.uploadTaskImage(image, taskId: taskId, organizationId: organizationId)))
                                        } catch {
                                            return (index, .failure(error))
                                        }
                                    }
                                }
                                var out: [(Int, Result<String, Error>)] = []
                                for await row in group { out.append(row) }
                                return out
                            }
                            for (index, result) in results {
                                switch result {
                                case .success(let url): uploadedImageURLs[ObjectIdentifier(images[index])] = url
                                case .failure(let error):
                                    failed.append(index)
                                    if firstError == nil { firstError = error }
                                }
                            }
                            let done = images.filter { uploadedImageURLs[ObjectIdentifier($0)] != nil }.count
                            uploadProgress = Double(done) / Double(totalImages) * 0.5
                        }
                        if let firstError {
                            let names = failed.sorted().map { "photo \($0 + 1)" }.joined(separator: ", ")
                            throw NSError(domain: "ProjectDetail", code: 502, userInfo: [
                                NSLocalizedDescriptionKey: "Couldn't upload \(names): \(firstError.localizedDescription) Tap Save again to retry — the photos already uploaded are kept.",
                            ])
                        }
                        imageURLs = images.compactMap { uploadedImageURLs[ObjectIdentifier($0)] }
                        isUploadingImages = false
                        task.attachedImageURLs = imageURLs
                    }
                    if let selectedFile = selectedFile {
                        task.attachedFileURL = try await uploadFileForTask(selectedFile, taskId: task.id)
                        // A HEIC / HEIF photo picked as a file is stored as a JPEG (`uploadTaskFile`): name it so.
                        let ext = selectedFile.pathExtension.lowercased()
                        if ext == "heic" || ext == "heif", let name = task.attachedFileName {
                            task.attachedFileName = ((name as NSString).deletingPathExtension) + ".jpg"
                        }
                    }
                    try await taskStore.addTask(task)
                    
                    // Send notification for task creation
                    await notificationService.notifyTaskCreated(
                        taskId: task.id,
                        taskTitle: task.title,
                        createdBy: creatorName,
                        assignedOperativeIds: assignedOperativeIds,
                        assignedManagerIds: assignedManagerIds
                    )
                    
                    await MainActor.run {
                        isSaving = false
                        isPresented = false
                        Feedback.saved(true)
                    }
                } catch {
                    await MainActor.run {
                        isSaving = false
                        isUploadingImages = false
                        errorMessage = error.localizedDescription
                        showingError = true
                        Feedback.saved(false)
                    }
                }
            }
    }
    
    private func uploadFileForTask(_ fileURL: URL, taskId: UUID) async throws -> String {
        guard let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId else {
            throw NSError(domain: "ProjectDetail", code: 400, userInfo: [NSLocalizedDescriptionKey: "No organization loaded."])
        }
        let fileName = fileURL.lastPathComponent
        return try await firebaseBackend.uploadTaskFile(fileURL, taskId: taskId, organizationId: organizationId, fileName: fileName)
    }
    
    private func uploadImage(_ image: UIImage) async -> String? {
        // TODO: Implement Firebase Storage upload for images
        // For now, return placeholder
        return nil
    }
}

// MARK: - Edit Project Task View

private struct EditProjectTaskView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var taskStore: ProjectTaskStore
    @EnvironmentObject var operativeStore: OperativeStore
    @EnvironmentObject var userStore: UserStore
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    
    /// The task as it was when this form opened, kept while a colleague saves it: only what this person changed since is
    /// written (`taskEditFields`).
    @State private var task: ProjectTask
    let project: Project
    @Binding var isPresented: Bool
    
    @State private var taskTitle: String
    @State private var taskDescription: String
    @State private var checklistRows: [TaskItemForm]
    @State private var selectedOperatives: Set<UUID>
    @State private var selectedManagers: Set<UUID>
    @State private var assignmentTradePreset: String?
    @State private var dueDate: Date
    @State private var status: ProjectTask.Status
    @State private var priority: ProjectTask.Priority
    @State private var isSaving = false
    @State private var showingOperativeSelection = false
    @State private var showingManagerSelection = false
    @State private var saveError: String?
    @State private var showingDeleteConfirm = false
    @State private var isDeleting = false
    
    /// Owner decision 17 Nov (web #364): one entry per person over every row (old and inactive ones too).
    private var taskPersonIndex: TaskPersonIndex {
        TaskPersonIndex.current(operativeStore: operativeStore, userStore: userStore)
    }

    /// RULEBOOK 1.89.0 §34 `taskAccess.canDelete`: only admins delete (the security rules refuse anyone else).
    private var canDeleteTask: Bool {
        TaskRulebook.access(role: TaskRulebook.viewerRole(userStore.displayUser)).canDelete
    }

    /// The assigned people of one kind, one per person (sorted by id so the list is stable), with the ids each one stands for removed
    /// together. An id whose row is gone or inactive stays listed (guardrail 3).
    private func assignedPeople(_ kind: TaskPersonKind) -> [TaskPickerExtra] {
        let index = taskPersonIndex
        let ids = (kind == .manager ? Array(selectedManagers) : Array(selectedOperatives)).sorted { $0.uuidString < $1.uuidString }
        return TaskPeopleRulebook.extras(
            shown: [],
            managers: kind == .manager ? ids : [],
            operatives: kind == .operative ? ids : [],
            index: index
        )
    }

    private func removeAssignedPerson(_ person: TaskPickerExtra) {
        let next = TaskPeopleRulebook.toggle(
            person.kind,
            person.id,
            managers: selectedManagers,
            operatives: selectedOperatives,
            index: taskPersonIndex
        )
        selectedManagers = next.managers
        selectedOperatives = next.operatives
    }
    
    init(task: ProjectTask, project: Project, isPresented: Binding<Bool>) {
        _task = State(initialValue: task)
        self.project = project
        self._isPresented = isPresented
        
        _taskTitle = State(initialValue: task.title)
        _taskDescription = State(initialValue: task.details ?? "")
        let rows = task.items.map { TaskItemForm(id: $0.id, title: $0.title, description: $0.description ?? "") }
        _checklistRows = State(initialValue: rows)
        
        _selectedOperatives = State(initialValue: Set(task.allAssignedOperativeIds))
        _selectedManagers = State(initialValue: Set(task.allAssignedManagerIds))
        _assignmentTradePreset = State(initialValue: nil)
        _dueDate = State(initialValue: task.dueDate ?? Date())
        _status = State(initialValue: task.status)
        _priority = State(initialValue: task.priority)
    }
    
    var body: some View {
        NavigationView {
            Form {
                Section {
                    TextField("Task title", text: $taskTitle)
                        .accessibilityIdentifier("editProjectTask.taskTitle")
                    TextField("Description", text: $taskDescription, axis: .vertical)
                        .accessibilityIdentifier("editProjectTask.description")
                        .lineLimit(3...10)
                } header: {
                    Text("Task")
                }
                
                Section {
                    Picker("Priority", selection: $priority) {
                        ForEach(ProjectTask.Priority.allCases, id: \.self) { level in
                            Text(TaskRulebook.priorityLabel(level)).tag(level)
                        }
                    }
                    .accessibilityIdentifier("editProjectTask.priority")
                    .pickerStyle(.segmented)
                } header: {
                    Text("Priority")
                }
                
                Section {
                    if checklistRows.isEmpty {
                        Text("No checklist lines yet.")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    } else {
                        ForEach($checklistRows) { $item in
                            VStack(alignment: .leading, spacing: 8) {
                                TextField("Checklist item", text: $item.title)
                                    .accessibilityIdentifier("editProjectTask.checklistItem")
                                TextField("Note (optional)", text: $item.description, axis: .vertical)
                                    .accessibilityIdentifier("editProjectTask.noteOptional")
                                    .lineLimit(2...4)
                            }
                            .padding(.vertical, 4)
                        }
                    }
                    Button(action: {
                        checklistRows.append(TaskItemForm())
                    }) {
                        HStack {
                            Image(systemName: "plus.circle.fill")
                                .foregroundColor(.green)
                                .font(.title2)
                            Text("Add checklist item")
                                .foregroundColor(.green)
                        }
                    }
                        .accessibilityIdentifier("editProjectTask.plusCircleFill")
                } header: {
                    Text("Checklist")
                }
                
                Section {
                    Picker("Trade filter", selection: $assignmentTradePreset) {
                        Text("All trades").tag(Optional<String>.none)
                        ForEach(StaffTradeType.pickerCases) { trade in
                            Text(trade.rawValue).tag(Optional<String>.some(trade.rawValue))
                        }
                    }
                        .accessibilityIdentifier("editProjectTask.tradeFilter")
                    
                    Button(action: {
                        showingManagerSelection = true
                    }) {
                        HStack {
                            Text("Managers")
                            Spacer()
                            if selectedManagers.isEmpty {
                                Text("Tap to select")
                                    .foregroundColor(.secondary)
                            } else {
                                Text("\(assignedPeople(.manager).count) selected")
                                    .foregroundColor(.blue)
                            }
                            Image(systemName: "chevron.right")
                                .foregroundColor(.secondary)
                                .font(.caption)
                        }
                    }
                    .accessibilityIdentifier("editProjectTask.managers")
                    .sheet(isPresented: $showingManagerSelection) {
                        TaskPersonMultiSelectView(
                            kind: .manager,
                            selectedManagers: $selectedManagers,
                            selectedOperatives: $selectedOperatives,
                            managers: operativeStore.activeManagers,
                            operatives: [],
                            index: taskPersonIndex,
                            tradePresetFilter: assignmentTradePreset
                        )
                    }
                    
                    if !selectedManagers.isEmpty {
                        ForEach(assignedPeople(.manager)) { person in
                            HStack {
                                Text(person.label)
                                Spacer()
                                Button(action: {
                                    removeAssignedPerson(person)
                                }) {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundColor(.red)
                                }
                                    .accessibilityLabel("Remove \(person.label)")
                                    .accessibilityIdentifier("editProjectTask.row.\(person.id).clear")
                            }
                        }
                    }
                    
                    Button(action: {
                        showingOperativeSelection = true
                    }) {
                        HStack {
                            Text("Operatives")
                            Spacer()
                            if selectedOperatives.isEmpty {
                                Text("Tap to select")
                                    .foregroundColor(.secondary)
                            } else {
                                Text("\(assignedPeople(.operative).count) selected")
                                    .foregroundColor(.blue)
                            }
                            Image(systemName: "chevron.right")
                                .foregroundColor(.secondary)
                                .font(.caption)
                        }
                    }
                    .accessibilityIdentifier("editProjectTask.operatives")
                    .sheet(isPresented: $showingOperativeSelection) {
                        TaskPersonMultiSelectView(
                            kind: .operative,
                            selectedManagers: $selectedManagers,
                            selectedOperatives: $selectedOperatives,
                            managers: [],
                            operatives: operativeStore.activeOperatives,
                            index: taskPersonIndex,
                            tradePresetFilter: assignmentTradePreset
                        )
                    }
                    
                    if !selectedOperatives.isEmpty {
                        ForEach(assignedPeople(.operative)) { person in
                            HStack {
                                Text(person.label)
                                Spacer()
                                Button(action: {
                                    removeAssignedPerson(person)
                                }) {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundColor(.red)
                                }
                                    .accessibilityLabel("Remove \(person.label)")
                                    .accessibilityIdentifier("editProjectTask.row.\(person.id).clear")
                            }
                        }
                    }
                } header: {
                    Text("Assignments")
                }
                
                Section {
                    DatePicker(TaskRulebook.copy("form", "dueDateLabel", fallback: "Due date"), selection: $dueDate, displayedComponents: .date)
                        .closesCalendarOnDayPick(dueDate)
                        .environment(\.timeZone, OrganizationRulebookContext.timeZone)
                        .accessibilityIdentifier("editProjectTask.schedule")
                } header: {
                    Text(TaskRulebook.copy("form", "dueDateLabel", fallback: "Due date"))
                }
                
                // RULEBOOK 1.89.0 §34 bug B7: Edit switches To do / In progress only; completing goes through Complete
                // (checklist and proof of work), and a completed task stays completed here (Reopen it instead).
                Section {
                    if task.status == .completed {
                        LabeledContent("Status", value: TaskRulebook.statusLabel(.completed))
                    } else {
                        Picker("Status", selection: $status) {
                            ForEach(TaskRulebook.editStatusOptions, id: \.rawValue) { st in
                                Text(TaskRulebook.statusLabel(st)).tag(st)
                            }
                        }
                        .pickerStyle(.segmented)
                        .accessibilityIdentifier("editProjectTask.status")
                    }
                } header: {
                    Text(TaskRulebook.copy("form", "statusLabel", fallback: "Status"))
                } footer: {
                    Text(TaskRulebook.copy("form", "statusCompletedHint", fallback: "To complete a task, use Complete so the checklist and proof of work are captured."))
                }

                if let saveError {
                    Section {
                        Text(saveError)
                            .foregroundColor(.red)
                            .font(.footnote)
                    }
                }

                if canDeleteTask {
                    Section {
                        Button(role: .destructive) {
                            showingDeleteConfirm = true
                        } label: {
                            Text(isDeleting ? "Deleting…" : TaskRulebook.copy("detail", "delete", fallback: "Delete task"))
                        }
                        .disabled(isDeleting || isSaving)
                        .accessibilityIdentifier("editProjectTask.delete")
                    }
                }
            }
            .alert(
                TaskRulebook.copy("delete", "title", values: ["title": task.title], fallback: "Delete \(task.title)?"),
                isPresented: $showingDeleteConfirm
            ) {
                Button(TaskRulebook.copy("form", "cancel", fallback: "Cancel"), role: .cancel) {}
                Button(TaskRulebook.copy("delete", "confirm", fallback: "Delete"), role: .destructive) { deleteTask() }
            } message: {
                Text(TaskRulebook.copy("delete", "body", fallback: "This removes the task and its checklist for everyone on iOS and web. Its files are kept for recovery for 30 days."))
            }
            .navigationTitle("Edit Task")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Cancel") {
                        isPresented = false
                    }
                        .accessibilityIdentifier("editProjectTask.cancel")
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Save") {
                        saveTask()
                    }
                    .accessibilityIdentifier("editProjectTask.save")
                    .disabled(!canSaveTask || isSaving)
                }
            }
        }
    }
    
    private var canSaveTask: Bool {
        let titleOk = !taskTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let assignmentOk = !selectedOperatives.isEmpty || !selectedManagers.isEmpty
        return titleOk && assignmentOk && !isSaving
    }
    
    private func saveTask() {
        guard canSaveTask else { return }
        isSaving = true
        
        let trimmedTitle = taskTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let descTrimmed = taskDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        let detailsValue: String? = descTrimmed.isEmpty ? nil : descTrimmed
        
        let items: [ProjectTaskItem] = checklistRows
            .filter { !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map { item in
                ProjectTaskItem(
                    id: item.id,
                    title: item.title.trimmingCharacters(in: .whitespacesAndNewlines),
                    description: item.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : item.description.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            }
        
        saveError = nil
        Task {
            var updatedTask = task
            updatedTask.title = trimmedTitle
            updatedTask.details = detailsValue
            updatedTask.items = items
            // RULEBOOK 1.89.0 §34 bug B4: an edit never resets ticks; only ticks on removed items go.
            updatedTask.completedItemIds = TaskRulebook.checklistAfterEdit(items: items, completedItemIds: task.completedItemIds)
            // The day is the organisation's, as every list reads it; a day not changed here keeps its stored value.
            updatedTask.dueDate = OrganizationRulebookContext.pickedDay(dueDate, stored: task.dueDate)
            updatedTask.priority = priority
            // Bug B7: To do / In progress only; a completed task keeps Completed and its who / when.
            let nextStatus = TaskRulebook.editStatus(stored: task.status, chosen: status)
            if nextStatus != task.status {
                guard let changed = TaskRulebook.applyingStatus(nextStatus, to: updatedTask, by: userStore.currentUser?.fullName ?? "") else {
                    isSaving = false
                    saveError = "Couldn't save. The app's rules did not load — close and reopen the app, then try again."
                    Feedback.saved(false)
                    return
                }
                updatedTask = changed
            }
            updatedTask.updatedAt = Date()
            
            updatedTask.assignedOperativeIds = Array(selectedOperatives)
            updatedTask.assignedOperativeId = selectedOperatives.first
            updatedTask.assignedManagerIds = Array(selectedManagers)
            updatedTask.assignedManagerId = selectedManagers.first
            
            let ok = await taskStore.updateTaskReportingError(updatedTask, opened: task)
            isSaving = false
            if ok {
                isPresented = false
            } else {
                saveError = taskStore.lastWriteError ?? TaskRulebook.copy("errors", "saveFailed", fallback: "The task wasn't saved. Check your connection and try again.")
            }
            Feedback.saved(ok)
        }
    }

    private func deleteTask() {
        isDeleting = true
        saveError = nil
        Task {
            let ok = await taskStore.deleteTaskReportingError(task)
            isDeleting = false
            if ok {
                isPresented = false
            } else {
                saveError = taskStore.lastWriteError ?? TaskRulebook.copy("errors", "deleteRefused", fallback: "Only an admin can delete a task.")
            }
            Feedback.saved(ok)
        }
    }
}

// MARK: - Task Completion Popup

private enum CompleteTaskUXPalette {
    static let canvas = ProjectWorksRevampColors.canvas
    static let ink = ProjectWorksRevampColors.ink
    static let muted = ProjectWorksRevampColors.muted
    static let border = ProjectWorksRevampColors.border
    static let blue = ProjectWorksRevampColors.blue
    static let blueLight = ProjectWorksRevampColors.blueLight
    static let green = ProjectWorksRevampColors.activeGreen
    static let greenLight = Color(red: 45 / 255, green: 163 / 255, blue: 125 / 255)
    static let requiredBg = ProjectWorksRevampColors.requiredPillBg
    static let requiredFg = ProjectWorksRevampColors.requiredPillFg
    static let photoIconBg = ProjectWorksRevampColors.jobTypePillBg
    static let photoIconFg = ProjectWorksRevampColors.jobTypePillInk
    static let libraryIconBg = AppAdaptiveColor.dynamic(
        light: AppAdaptiveColor.rgb(225 / 255, 245 / 255, 238 / 255),
        dark: AppAdaptiveColor.rgb(0.090, 0.220, 0.165)
    )
    static let disabledBar = ProjectWorksRevampColors.placeholderInk
}

struct TaskCompletionPopupView: View {
    let task: ProjectTask
    @Binding var isPresented: Bool
    /// The task as this step opened, then who completed it, photos, files and notes. completionNotes may be nil or empty
    /// when the user leaves notes blank. Nil when it was saved, else why not: this step then stays open.
    let onComplete: (ProjectTask, String, [String], [String], String?) async -> String?
    
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    @EnvironmentObject var userStore: UserStore
    @EnvironmentObject var taskStore: ProjectTaskStore
    @EnvironmentObject var projectStore: ProjectStore
    
    @State private var selectedImages: [TaskCapturedImage] = []
    @State private var selectedFiles: [URL] = []
    @State private var completionNotes: String = ""
    @State private var draftCompletedItemIds: Set<UUID> = []
    @State private var showingCameraPicker = false
    @State private var showingImagePicker = false
    @State private var showingFilePicker = false
    @State private var isUploading = false
    @State private var uploadProgress: Double = 0
    @State private var validationMessage: String?
    /// RULEBOOK 1.50.0 §24 (review of #235): a picked photo the rulebook refused (over 40 MB / 50 MP).
    @State private var photoRefusal: String?
    
    /// The task as it was when this step opened, kept while a colleague saves it: only what differs from it is this
    /// person's change (RULEBOOK 1.174.0 §34 `taskEditFields`), so a photo added meanwhile is never read as taken off.
    @State private var displayTask: ProjectTask
    /// Photos and files already sent up by a press whose save was refused: the next press uses them, never sends them twice.
    @State private var uploadedImages: [UUID: String] = [:]
    @State private var uploadedFiles: [URL: String] = [:]
    /// After a refused save this step follows the task as it is now (`takeTaskAsItIsNow`).
    @State private var followsTask = false

    init(
        task: ProjectTask,
        isPresented: Binding<Bool>,
        onComplete: @escaping (ProjectTask, String, [String], [String], String?) async -> String?
    ) {
        self.task = task
        self._isPresented = isPresented
        self.onComplete = onComplete
        _displayTask = State(initialValue: task)
    }
    
    /// RULEBOOK 1.89.0 §34 `taskCompleteStep` (F2, F25): Complete needs every real item ticked; no row is made from
    /// the title.
    private var completeStep: TaskCompleteStepInfo {
        TaskRulebook.completeStep(items: displayTask.items, completedItemIds: Array(draftCompletedItemIds))
    }

    private var markCompleteEnabled: Bool { completeStep.completeEnabled }

    /// Proof files already there and picked (the count `taskAttachmentCheck` reads).
    private var proofFileCount: Int {
        displayTask.completionImages.count + displayTask.completionFiles.count + selectedImages.count + selectedFiles.count
    }

    private var hasUnsavedChanges: Bool {
        let existing = Set(displayTask.completedItemIds)
        let existingNotes = (displayTask.completionNotes ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let draftNotes = completionNotes.trimmingCharacters(in: .whitespacesAndNewlines)
        return draftCompletedItemIds != existing ||
            !selectedImages.isEmpty ||
            !selectedFiles.isEmpty ||
            draftNotes != existingNotes
    }
    
    private var checklistProgress: CGFloat {
        let items = displayTask.effectiveItems
        guard !items.isEmpty else { return 0 }
        let ids = Set(items.map(\.id))
        let done = draftCompletedItemIds.intersection(ids).count
        return CGFloat(done) / CGFloat(items.count)
    }
    
    private var checklistDoneLabel: String {
        let items = displayTask.effectiveItems
        let ids = Set(items.map(\.id))
        let done = draftCompletedItemIds.intersection(ids).count
        return "\(done) of \(items.count)"
    }
    
    private var tickRemainingHint: String { completeStep.hint ?? "" }
    
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    completeHeroCard
                    completeChecklistBlock
                    proofOfWorkBlock
                    notesBlock
                    if isUploading {
                        ProgressView(value: uploadProgress)
                            .tint(CompleteTaskUXPalette.blue)
                        Text("Uploading…")
                            .font(.system(size: 11))
                            .foregroundStyle(CompleteTaskUXPalette.muted)
                    }
                }
                .padding(.horizontal, 22)
                .padding(.top, 8)
                .padding(.bottom, 120)
            }
            .background(CompleteTaskUXPalette.canvas.ignoresSafeArea())
            .navigationTitle("Complete task")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Cancel") {
                        isPresented = false
                    }
                    .accessibilityIdentifier("taskCompletionPopup.cancel")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(CompleteTaskUXPalette.ink)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(ProjectWorksRevampColors.surface)
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(ProjectWorksRevampColors.searchBorder, lineWidth: 0.5))
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                // RULEBOOK 1.89.0 §34 F2: two clear choices. Save progress keeps ticks, files and notes and never
                // changes the status; Complete task needs every item ticked and records who and when.
                VStack(spacing: 9) {
                    HStack(spacing: 10) {
                        Button {
                            save(complete: false)
                        } label: {
                            Text(TaskRulebook.copy("complete", "saveProgress", fallback: "Save progress"))
                                .font(.system(size: 15, weight: .medium))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 15)
                                .foregroundStyle(hasUnsavedChanges && !isUploading ? CompleteTaskUXPalette.blue : CompleteTaskUXPalette.muted)
                                .background(ProjectWorksRevampColors.surface)
                                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(CompleteTaskUXPalette.border, lineWidth: 1))
                        }
                        .accessibilityIdentifier("taskCompletionPopup.saveProgress")
                        .disabled(!hasUnsavedChanges || isUploading)

                        Button {
                            save(complete: true)
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 18, weight: .medium))
                                Text(TaskRulebook.copy("complete", "confirm", fallback: "Complete task"))
                                    .font(.system(size: 15, weight: .medium))
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 15)
                            .foregroundStyle(Color.white)
                            .background(markCompleteEnabled && !isUploading ? CompleteTaskUXPalette.blue : CompleteTaskUXPalette.disabledBar)
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        }
                        .accessibilityIdentifier("taskCompletionPopup.button")
                        .disabled(!markCompleteEnabled || isUploading)
                    }
                    if !markCompleteEnabled {
                        Text(tickRemainingHint)
                            .font(.system(size: 11))
                            .foregroundStyle(CompleteTaskUXPalette.muted)
                            .frame(maxWidth: .infinity)
                    }
                }
                .padding(.horizontal, 22)
                .padding(.top, 14)
                .padding(.bottom, 18)
                .background(ProjectWorksRevampColors.surface)
                .overlay(Rectangle().frame(height: 0.5).foregroundStyle(CompleteTaskUXPalette.border), alignment: .top)
            }
            .sheet(isPresented: $showingCameraPicker) {
                TaskCameraPicker(onCapture: { image in
                    selectedImages.append(TaskCapturedImage(image: image, capturedAt: Date()))
                }, onRefused: { photoRefusal = $0 })
            }
            .sheet(isPresented: $showingImagePicker) {
                CompletionImagePicker(images: $selectedImages, onRefused: { photoRefusal = $0 })
            }
            // RULEBOOK 1.89.0 §34 (review of #299): at most `TASK_ATTACHMENT_RULES.maxFiles` files, as web.
            .onChange(of: selectedImages.count) { _, count in
                let before = displayTask.completionImages.count + displayTask.completionFiles.count + selectedFiles.count
                let limit = TaskRulebook.photosAllowed(count, existingFiles: before, existingDocuments: 0)
                if limit.allowed < count {
                    selectedImages = Array(selectedImages.prefix(limit.allowed))
                    photoRefusal = limit.refusal ?? TaskRulebook.rulesNotLoadedMessage
                }
            }
            .alert("Photo not added", isPresented: Binding(
                get: { photoRefusal != nil },
                set: { if !$0 { photoRefusal = nil } }
            )) {
                Button("OK", role: .cancel) { photoRefusal = nil }
            } message: {
                Text(photoRefusal ?? "")
            }
            .fileImporter(
                isPresented: $showingFilePicker,
                allowedContentTypes: StorageUploadPolicy.workFileContentTypes,
                allowsMultipleSelection: true
            ) { result in
                handleFileSelection(result)
            }
            .alert("Cannot complete task", isPresented: Binding(
                get: { validationMessage != nil },
                set: { isPresented in if !isPresented { validationMessage = nil } }
            )) {
                Button("OK", role: .cancel) {}
                    .accessibilityIdentifier("taskCompletionPopup.ok")
            } message: {
                Text(validationMessage ?? "")
            }
            .onAppear {
                draftCompletedItemIds = Set(displayTask.completedItemIds)
                completionNotes = displayTask.completionNotes ?? ""
            }
            .onChange(of: taskInTheList) { _, _ in
                if followsTask, !isUploading { takeTaskAsItIsNow() }
            }
        }
    }
    
    private var completeHeroCard: some View {
        HStack(alignment: .center, spacing: 16) {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [CompleteTaskUXPalette.green, CompleteTaskUXPalette.greenLight],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .frame(width: 58, height: 58)
                .overlay(
                    Image(systemName: "checklist")
                        .font(.system(size: 28, weight: .medium))
                        .foregroundStyle(.white)
                )
            VStack(alignment: .leading, spacing: 3) {
                Text(displayTask.title)
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(CompleteTaskUXPalette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Text(heroSubtitle)
                    .font(.system(size: 13))
                    .foregroundStyle(CompleteTaskUXPalette.muted)
            }
            Spacer(minLength: 0)
        }
        .padding(18)
        .background(ProjectWorksRevampColors.surface)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(CompleteTaskUXPalette.border, lineWidth: 0.5))
    }
    
    private var heroSubtitle: String {
        if let p = projectStore.projects.first(where: { $0.id == displayTask.projectId }) {
            return "\(p.jobNumber) \(p.siteName)"
        }
        if let sw = projectStore.smallWorks.first(where: { $0.id == displayTask.projectId }) {
            return "\(sw.jobNumber) \(sw.siteName)"
        }
        return ""
    }
    
    @ViewBuilder
    private var completeChecklistBlock: some View {
        // F25: no Checklist section when the task has none.
        if completeStep.showChecklist {
            checklistBlockContent
        }
    }

    private var checklistBlockContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                Text("CHECKLIST")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(CompleteTaskUXPalette.muted)
                    .tracking(0.5)
                if displayTask.isMultiItemTask {
                    Text("REQUIRED")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(CompleteTaskUXPalette.requiredFg)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(CompleteTaskUXPalette.requiredBg)
                        .clipShape(Capsule())
                }
                Spacer()
                Text(checklistDoneLabel)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(CompleteTaskUXPalette.muted)
            }
            .padding(.leading, 4)
            
            VStack(spacing: 0) {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(CompleteTaskUXPalette.border)
                            .frame(height: 5)
                        Capsule()
                            .fill(
                                LinearGradient(
                                    colors: [CompleteTaskUXPalette.blue, CompleteTaskUXPalette.blueLight],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                            )
                            .frame(width: max(8, geo.size.width * checklistProgress), height: 5)
                    }
                }
                .frame(height: 5)
                .padding(.bottom, 16)
                
                ForEach(Array(displayTask.effectiveItems.enumerated()), id: \.element.id) { index, item in
                    let ticked = draftCompletedItemIds.contains(item.id)
                    Button {
                        toggleItemTicked(itemId: item.id)
                    } label: {
                        HStack(alignment: .center, spacing: 14) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(ticked ? CompleteTaskUXPalette.green : Color.clear)
                                    .frame(width: 24, height: 24)
                                if !ticked {
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .stroke(Color(red: 197 / 255, green: 201 / 255, blue: 210 / 255), lineWidth: 1.5)
                                        .frame(width: 24, height: 24)
                                } else {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 12, weight: .bold))
                                        .foregroundStyle(.white)
                                }
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title)
                                    .font(.system(size: 14, weight: ticked ? .regular : .medium))
                                    .foregroundStyle(ticked ? CompleteTaskUXPalette.muted : CompleteTaskUXPalette.ink)
                                    .strikethrough(ticked, color: CompleteTaskUXPalette.muted)
                                if let desc = item.description, !desc.isEmpty {
                                    Text(desc)
                                        .font(.system(size: 12))
                                        .foregroundStyle(CompleteTaskUXPalette.muted)
                                        .lineLimit(2)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, 9)
                    }
                    .accessibilityIdentifier("taskCompletionPopup.row.\(item.id).checkmark")
                    .buttonStyle(.plain)
                    if index < displayTask.effectiveItems.count - 1 {
                        Divider().overlay(CompleteTaskUXPalette.border)
                    }
                }
            }
            .padding(16)
            .background(ProjectWorksRevampColors.surface)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(CompleteTaskUXPalette.border, lineWidth: 0.5))
            
            Text(TaskRulebook.copy("form", "checklistHelper", fallback: "Assignees tick every item before they can complete the task."))
                .font(.system(size: 11))
                .foregroundStyle(CompleteTaskUXPalette.muted)
                .padding(.leading, 4)
        }
    }
    
    private var proofOfWorkBlock: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("PROOF OF WORK")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(CompleteTaskUXPalette.muted)
                    .tracking(0.5)
                Text("· Optional")
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(Color(red: 197 / 255, green: 201 / 255, blue: 210 / 255))
            }
            .padding(.leading, 4)
            
            HStack(spacing: 10) {
                proofShortcut(title: "Take photo", systemImage: "camera.fill", iconBg: CompleteTaskUXPalette.photoIconBg, iconFg: CompleteTaskUXPalette.photoIconFg) {
                    showingCameraPicker = true
                }
                proofShortcut(title: "From library", systemImage: "photo.on.rectangle", iconBg: CompleteTaskUXPalette.libraryIconBg, iconFg: CompleteTaskUXPalette.green) {
                    showingImagePicker = true
                }
                proofShortcut(title: "Add file", systemImage: "paperclip", iconBg: ProjectWorksRevampColors.blueTint, iconFg: CompleteTaskUXPalette.blue) {
                    showingFilePicker = true
                }
            }
            
            if !selectedImages.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(Array(selectedImages.enumerated()), id: \.element.id) { index, captured in
                            ZStack(alignment: .topTrailing) {
                                Image(uiImage: captured.image)
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: 78, height: 78)
                                    .clipped()
                                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                Button {
                                    selectedImages.remove(at: index)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(.white)
                                        .frame(width: 22, height: 22)
                                        .background(CompleteTaskUXPalette.ink)
                                        .clipShape(Circle())
                                        .overlay(Circle().stroke(Color.white, lineWidth: 2))
                                }
                                .accessibilityLabel("Remove photo")
                                .accessibilityIdentifier("taskCompletionPopup.row.\(captured.id).close")
                                .offset(x: 5, y: -5)
                            }
                        }
                    }
                }
            }
        }
    }
    
    private func proofShortcut(title: String, systemImage: String, iconBg: Color, iconFg: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(iconBg)
                    .frame(width: 34, height: 34)
                    .overlay(
                        Image(systemName: systemImage)
                            .font(.system(size: 17))
                            .foregroundStyle(iconFg)
                    )
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(CompleteTaskUXPalette.ink)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
            .padding(.horizontal, 8)
            .background(ProjectWorksRevampColors.surface)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [6, 4]))
                    .foregroundStyle(Color(red: 197 / 255, green: 201 / 255, blue: 210 / 255))
            )
        }
        .accessibilityIdentifier("taskCompletionPopup.\(AccessibilityID.token(title))")
        .buttonStyle(.plain)
    }
    
    private var notesBlock: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("NOTES")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(CompleteTaskUXPalette.muted)
                    .tracking(0.5)
                Text("· Optional")
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(Color(red: 197 / 255, green: 201 / 255, blue: 210 / 255))
            }
            .padding(.leading, 4)
            TextField("", text: $completionNotes, prompt: Text("Anything the manager should know about how the job went…").foregroundStyle(CompleteTaskUXPalette.muted), axis: .vertical)
                .accessibilityIdentifier("taskCompletionPopup.textField")
                .font(.system(size: 13))
                .lineLimit(4...8)
                .padding(16)
                .background(ProjectWorksRevampColors.surface)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(CompleteTaskUXPalette.border, lineWidth: 0.5))
        }
    }
    
    private func toggleItemTicked(itemId: UUID) {
        if draftCompletedItemIds.contains(itemId) {
            draftCompletedItemIds.remove(itemId)
        } else {
            draftCompletedItemIds.insert(itemId)
        }
    }
    
    private func handleFileSelection(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            for url in urls {
                // Copy to temp so we can read when uploading (file importer URLs are security-scoped)
                let didStart = url.startAccessingSecurityScopedResource()
                defer { if didStart { url.stopAccessingSecurityScopedResource() } }
                if let fileSize = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64,
                   let message = StorageUploadPolicy.refusal(
                    family: .workFile,
                    fileExtension: url.pathExtension,
                    contentType: nil,
                    byteCount: Int(fileSize)
                   ) {
                    validationMessage = message
                    continue
                }
                // RULEBOOK 1.89.0 §34 (review of #299): the task limits, as web proof of work (`taskAttachmentCheck`).
                let pickedSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
                let newDocuments = selectedFiles.filter { TaskRulebook.attachmentMime(fileName: $0.lastPathComponent) == "application/pdf" }.count
                if let refusal = TaskRulebook.attachmentRefusal(
                    name: url.lastPathComponent,
                    mime: TaskRulebook.attachmentMime(fileName: url.lastPathComponent),
                    sizeBytes: Int(pickedSize),
                    existingFiles: proofFileCount,
                    existingDocuments: newDocuments
                ) {
                    validationMessage = refusal
                    continue
                }
                let tempDir = FileManager.default.temporaryDirectory
                let tempURL = tempDir.appendingPathComponent(UUID().uuidString + "_" + url.lastPathComponent)
                do {
                    if FileManager.default.fileExists(atPath: tempURL.path) {
                        try FileManager.default.removeItem(at: tempURL)
                    }
                    try FileManager.default.copyItem(at: url, to: tempURL)
                    selectedFiles.append(tempURL)
                } catch {
                    print("🔥🔥🔥 DEBUG: Error copying file for completion: \(error.localizedDescription)")
                }
            }
        case .failure(let error):
            print("File selection error: \(error.localizedDescription)")
        }
    }
    
    private var taskInTheList: ProjectTask? { taskStore.tasks.first(where: { $0.id == task.id }) }

    /// After a refused save: the task as it is now, with this person's own ticks and notes still on it (`taskEditFields`,
    /// as the save itself does), so a checklist line somebody added meanwhile is here to tick.
    private func takeTaskAsItIsNow() {
        guard let now = taskInTheList else { return }
        var draft = displayTask
        draft.completedItemIds = Array(draftCompletedItemIds)
        draft.completionNotes = completionNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : completionNotes
        guard let merged = FirebaseBackend.projectTask(draft, openedAs: displayTask, over: now) else { return }
        draftCompletedItemIds = Set(merged.completedItemIds)
        completionNotes = merged.completionNotes ?? ""
        displayTask = now
    }

    private func save(complete: Bool) {
        if complete && !markCompleteEnabled { return }
        isUploading = true
        uploadProgress = 0
        validationMessage = nil
        
        Task {
            let completedBy = userStore.currentUser?.fullName ?? userStore.currentUser?.email ?? "Unknown User"
            var imageURLs: [String] = displayTask.completionImages
            var fileURLs: [String] = displayTask.completionFiles
            let totalUploads = max(selectedImages.count + selectedFiles.count, 1)
            
            do {
                for captured in selectedImages {
                    if uploadedImages[captured.id] == nil {
                        let stamped = StorageUploadPolicy.stampedProofPhoto(captured.image, takenAt: captured.capturedAt)
                        uploadedImages[captured.id] = try await uploadImage(stamped)
                    }
                    if let url = uploadedImages[captured.id] { imageURLs.append(url) }
                    uploadProgress += 1.0 / Double(totalUploads)
                }
                for file in selectedFiles {
                    if uploadedFiles[file] == nil { uploadedFiles[file] = try await uploadFile(file) }
                    if let url = uploadedFiles[file] { fileURLs.append(url) }
                    uploadProgress += 1.0 / Double(totalUploads)
                }
            } catch {
                await MainActor.run {
                    isUploading = false
                    validationMessage = error.localizedDescription
                    Feedback.saved(false)
                }
                return
            }
            
            uploadProgress = 1.0
            
            let notesTrim = completionNotes.trimmingCharacters(in: .whitespacesAndNewlines)
            let notesOut: String? = notesTrim.isEmpty ? nil : notesTrim
            if complete {
                // Owner, 26 Dec, point 1: this step closes once the task is saved. A refused save keeps it open with the
                // reason, the notes and the photos.
                let refusal = await onComplete(displayTask, completedBy, imageURLs, fileURLs, notesOut)
                isUploading = false
                if let refusal {
                    followsTask = true
                    takeTaskAsItIsNow()
                    validationMessage = refusal
                } else {
                    isPresented = false
                }
                return
            }

            // F2: Save progress keeps the status as it is (it set To do / In progress from the ticks before 1.89.0).
            var updatedTask = displayTask
            updatedTask.completedItemIds = Array(draftCompletedItemIds)
            updatedTask.completionImages = imageURLs
            updatedTask.completionFiles = fileURLs
            updatedTask.completionNotes = notesOut
            updatedTask.updatedAt = Date()
            let ok = await taskStore.updateTaskReportingError(updatedTask, opened: displayTask, listWaits: true)
            
            await MainActor.run {
                isUploading = false
                if ok {
                    selectedImages.removeAll()
                    selectedFiles.removeAll()
                    isPresented = false
                } else {
                    let refusal = taskStore.lastWriteError
                    followsTask = true
                    takeTaskAsItIsNow()
                    validationMessage = refusal
                }
                Feedback.saved(ok)
            }
        }
    }
    
    private func uploadImage(_ image: UIImage) async throws -> String {
        guard let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId else {
            throw NSError(domain: "ProjectDetail", code: 400, userInfo: [NSLocalizedDescriptionKey: "No organization loaded."])
        }
        return try await firebaseBackend.uploadTaskImage(image, taskId: task.id, organizationId: organizationId)
    }
    
    private func uploadFile(_ file: URL) async throws -> String {
        guard let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId else {
            throw NSError(domain: "ProjectDetail", code: 400, userInfo: [NSLocalizedDescriptionKey: "No organization loaded."])
        }
        return try await firebaseBackend.uploadTaskFile(
            file,
            taskId: task.id,
            organizationId: organizationId,
            fileName: file.lastPathComponent
        )
    }
}

// MARK: - Task camera (new task attachments)

private struct TaskCameraImagePicker: UIViewControllerRepresentable {
    @Binding var images: [UIImage]
    /// RULEBOOK 1.50.0 §24 (review of #235): the refusal message, shown by the screen.
    var onRefused: (String) -> Void = { _ in }
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        picker.allowsEditing = false
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: TaskCameraImagePicker

        init(_ parent: TaskCameraImagePicker) {
            self.parent = parent
        }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            picker.dismiss(animated: true)
            // RULEBOOK 1.50.0 §24: the 40 MB / 50 MP check before the photo is used.
            let refusal = StorageUploadPolicy.pickerPhotoRefusal(info)
            if let refusal {
                DispatchQueue.main.async { self.parent.onRefused(refusal) }
            }
            if refusal == nil, let img = info[.originalImage] as? UIImage {
                DispatchQueue.main.async {
                    self.parent.images.append(img)
                    self.parent.dismiss()
                }
            } else {
                DispatchQueue.main.async {
                    self.parent.dismiss()
                }
            }
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            picker.dismiss(animated: true)
            DispatchQueue.main.async {
                self.parent.dismiss()
            }
        }
    }
}

// MARK: - Image Picker

private struct ImagePicker: UIViewControllerRepresentable {
    @Binding var images: [UIImage]
    /// RULEBOOK 1.50.0 §24 (review of #235): the refusal message of a photo over 40 MB / 50 MP, shown by the screen.
    var onRefused: (String) -> Void = { _ in }
    @Environment(\.dismiss) private var dismiss
    
    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration()
        config.filter = .images
        config.selectionLimit = 10
        
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }
    
    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}
    
    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }
    
    class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let parent: ImagePicker
        
        init(_ parent: ImagePicker) {
            self.parent = parent
        }
        
        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            picker.dismiss(animated: true)
            
            // RULEBOOK 1.50.0 §24: refused before decoding (40 MB / 50 MP), decoded downsampled.
            for result in results {
                StorageUploadPolicy.loadPreparablePhoto(result.itemProvider) { outcome in
                    if case .success(let image) = outcome {
                        self.parent.images.append(image)
                    } else if case .failure(let error) = outcome {
                        self.parent.onRefused(error.localizedDescription)
                    }
                }
            }
        }
    }
}

private struct CompletionImagePicker: UIViewControllerRepresentable {
    @Binding var images: [TaskCapturedImage]
    /// RULEBOOK 1.50.0 §24 (review of #235): the refusal message, shown by the screen.
    var onRefused: (String) -> Void = { _ in }
    @Environment(\.dismiss) private var dismiss
    
    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration()
        config.filter = .images
        config.selectionLimit = 10
        
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }
    
    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}
    
    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }
    
    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let parent: CompletionImagePicker
        
        init(_ parent: CompletionImagePicker) {
            self.parent = parent
        }
        
        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            picker.dismiss(animated: true)
            
            // RULEBOOK 1.50.0 §24: refused before decoding (40 MB / 50 MP), decoded downsampled.
            for result in results {
                StorageUploadPolicy.loadPreparablePhoto(result.itemProvider) { outcome in
                    if case .success(let image) = outcome {
                        self.parent.images.append(TaskCapturedImage(image: image, capturedAt: Date()))
                    } else if case .failure(let error) = outcome {
                        self.parent.onRefused(error.localizedDescription)
                    }
                }
            }
        }
    }
}

private struct TaskCapturedImage: Identifiable {
    let id = UUID()
    let image: UIImage
    let capturedAt: Date
}

private struct TaskCameraPicker: UIViewControllerRepresentable {
    let onCapture: (UIImage) -> Void
    /// RULEBOOK 1.50.0 §24 (review of #235): the refusal message, shown by the screen.
    var onRefused: (String) -> Void = { _ in }
    @Environment(\.dismiss) private var dismiss
    
    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        if UIImagePickerController.isSourceTypeAvailable(.camera) {
            picker.sourceType = .camera
            picker.cameraCaptureMode = .photo
        } else {
            // Simulator fallback: keep flow usable by selecting from library.
            picker.sourceType = .photoLibrary
        }
        picker.delegate = context.coordinator
        picker.allowsEditing = false
        return picker
    }
    
    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}
    
    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }
    
    final class Coordinator: NSObject, UINavigationControllerDelegate, UIImagePickerControllerDelegate {
        let parent: TaskCameraPicker
        
        init(_ parent: TaskCameraPicker) {
            self.parent = parent
        }
        
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            parent.dismiss()
        }
        
        func imagePickerController(
            _ picker: UIImagePickerController,
            didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
        ) {
            // RULEBOOK 1.50.0 §24: the 40 MB / 50 MP check before the photo is used.
            if let refusal = StorageUploadPolicy.pickerPhotoRefusal(info) {
                parent.onRefused(refusal)
            } else if let image = info[.originalImage] as? UIImage {
                parent.onCapture(image)
            }
            parent.dismiss()
        }
    }
}

// MARK: - Task file row (opens Firebase Storage URL in browser / system handler)

private struct TaskCompletionFileRow: View {
    let urlString: String
    let label: String
    /// RULEBOOK 1.89.0 §34 bug B8: opens the in-app viewer when given; otherwise the old behaviour (Safari).
    let onOpen: (() -> Void)?
    
    init(urlString: String, label: String? = nil, onOpen: (() -> Void)? = nil) {
        self.urlString = urlString
        self.label = label ?? (URL(string: urlString)?.lastPathComponent ?? "File")
        self.onOpen = onOpen
    }
    
    var body: some View {
        Button(action: {
            if let onOpen {
                onOpen()
                return
            }
            // RULEBOOK 1.50.0 §24: a stored link opens only when `safeExternalUrl` allows it (https).
            if let url = CanonicalBusinessEngine.safeExternalURL(urlString) {
                UIApplication.shared.open(url)
            }
        }) {
            HStack(spacing: 12) {
                Image(systemName: "doc.fill")
                    .foregroundColor(.blue)
                    .font(.title3)
                Text(label)
                    .font(.body)
                    .foregroundColor(.primary)
                    .lineLimit(1)
                Spacer()
                Image(systemName: "arrow.down.circle")
                    .foregroundColor(.blue)
                    .font(.caption)
            }
            .padding(.vertical, 4)
        }
            .accessibilityIdentifier("taskCompletionFile.docFill")
    }
}

// MARK: - Task completion image loader (loads from Firebase Storage URLs via URLSession)

private struct TaskCompletionImageView: View {
    let urlString: String
    @State private var image: UIImage?
    @State private var failed = false
    
    var body: some View {
        Group {
            if let image = image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else if failed {
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color(.systemGray5))
                    .overlay(
                        VStack(spacing: 8) {
                            Image(systemName: "photo")
                                .font(.title2)
                                .foregroundColor(.secondary)
                            Text("Failed to load")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    )
            } else {
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color(.systemGray5))
                    .overlay(ProgressView())
            }
        }
        .task(id: urlString) {
            guard let url = CanonicalBusinessEngine.safeExternalURL(urlString), image == nil else { return }
            do {
                let (data, _) = try await URLSession.shared.data(from: url)
                if let uiImage = UIImage(data: data) {
                    await MainActor.run { image = uiImage }
                } else {
                    await MainActor.run { failed = true }
                }
            } catch {
                await MainActor.run { failed = true }
            }
        }
    }
}

// MARK: - Completed Task Detail View (read-only + Carry out tasks)

struct CompletedTaskDetailView: View {
    let task: ProjectTask

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var taskStore: ProjectTaskStore
    @EnvironmentObject var operativeStore: OperativeStore
    @EnvironmentObject var userStore: UserStore
    @EnvironmentObject var projectStore: ProjectStore
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    @EnvironmentObject var notificationService: NotificationService

    @State private var showingCarryOut = false
    @State private var reportTarget: FileReportTarget?
    @State private var showingEditTask = false
    @State private var showingDeleteConfirm = false
    @State private var actionBusy = false
    @State private var actionError: String?
    /// RULEBOOK 1.89.0 §34 bug B8: the attachment open in the in-app viewer.
    @State private var viewing: TaskAttachmentViewerItem?

    private var displayTask: ProjectTask {
        taskStore.tasks.first(where: { $0.id == task.id }) ?? task
    }

    private var viewerRole: CanonicalBusinessEngine.CanonicalStaffAccountRole? {
        TaskRulebook.viewerRole(userStore.displayUser)
    }

    /// RULEBOOK 1.89.0 §34 `taskAccess`: staff edit; admins delete; staff and assignees act.
    private var access: TaskRulebookAccess {
        let isAssignee = TaskAssignmentRulebook.isAssigned(
            displayTask,
            viewer: userStore.currentUser,
            organizationUsers: userStore.organizationUsers,
            operatives: operativeStore.allOperatives,
            managers: operativeStore.allManagers
        )
        return TaskRulebook.access(role: viewerRole, isAssignee: isAssignee)
    }

    /// The task's project or small works (before 1.89.0 Edit looked in projects only, so small works tasks could not
    /// be edited here).
    private var taskLocation: Project? {
        projectStore.projects.first(where: { $0.id == displayTask.projectId })
            ?? projectStore.smallWorks.first(where: { $0.id == displayTask.projectId })
    }

    private var canEditTaskHere: Bool {
        access.canEdit && taskLocation != nil
    }

    /// Start / Complete / Reopen (`taskActions`); "Carry out" is gone.
    private var canCarryOut: Bool { access.canAct && primaryAction != nil }

    /// Nil when the rules did not answer (no action is offered).
    private var primaryAction: TaskActionKind? { TaskRulebook.actions(displayTask.status)?.primary }

    private func runPrimaryAction() {
        guard let action = primaryAction else { return }
        switch action {
        case .complete:
            showingCarryOut = true
        case .start, .reopen:
            let opened = displayTask
            guard let status = TaskRulebook.actionStatus(action),
                  let updated = TaskRulebook.applyingStatus(status, to: opened, by: userStore.currentUser?.fullName ?? "") else {
                actionError = "Couldn't save. The app's rules did not load — close and reopen the app, then try again."
                Feedback.saved(false)
                return
            }
            actionBusy = true
            actionError = nil
            Task {
                let ok = await taskStore.updateTaskReportingError(updated, opened: opened)
                actionBusy = false
                if !ok { actionError = taskStore.lastWriteError }
                Feedback.saved(ok)
            }
        }
    }

    private func deleteTask() {
        actionBusy = true
        actionError = nil
        Task {
            let ok = await taskStore.deleteTaskReportingError(displayTask)
            actionBusy = false
            if ok { dismiss() } else { actionError = taskStore.lastWriteError }
            Feedback.saved(ok)
        }
    }

    private var jobLine: String {
        if let p = projectStore.projects.first(where: { $0.id == displayTask.projectId }) {
            return "\(p.jobNumber) \(p.siteName)"
        }
        if let sw = projectStore.smallWorks.first(where: { $0.id == displayTask.projectId }) {
            return "\(sw.jobNumber) \(sw.siteName)"
        }
        return "Unknown job"
    }

    /// Owner decision 17 Nov (web #364): one entry per person over every row, old and inactive ones included.
    private var taskPersonIndex: TaskPersonIndex {
        TaskPersonIndex.current(operativeStore: operativeStore, userStore: userStore)
    }

    /// Bug B11: a removed person reads "Removed user" (`taskAssigneeDisplay`).
    private var assigneeNames: [(kind: TaskPersonKind, name: String, removed: Bool)] {
        TaskPeopleRulebook.assigneeEntries(
            managerIds: displayTask.allAssignedManagerIds,
            operativeIds: displayTask.allAssignedOperativeIds,
            index: taskPersonIndex,
            allManagerRows: operativeStore.managers,
            loaded: operativeStore.rosterLoaded
        )
    }

    private var hasRemovedAssignee: Bool { assigneeNames.contains { $0.removed } }

    private var assignedSummary: String {
        // One per person (two stored ids of one person count once); an id whose row is gone still counts.
        let total = TaskPeopleRulebook.extras(
            shown: [],
            managers: displayTask.allAssignedManagerIds,
            operatives: displayTask.allAssignedOperativeIds,
            index: taskPersonIndex
        ).count
        let me = TaskAssignmentRulebook.isAssigned(
            displayTask,
            viewer: userStore.currentUser,
            organizationUsers: userStore.organizationUsers,
            operatives: operativeStore.allOperatives,
            managers: operativeStore.allManagers
        )
        if me && total > 1 {
            let others = max(0, total - 1)
            return others == 1 ? "You + 1 other" : "You + \(others) others"
        }
        if me { return "You" }
        let parts = assigneeNames.map(\.name)
        let joined = parts.filter { !$0.isEmpty }.joined(separator: ", ")
        return joined.isEmpty ? "—" : joined
    }

    private var checklistStep: TaskCompleteStepInfo {
        TaskRulebook.completeStep(items: displayTask.items, completedItemIds: displayTask.completedItemIds)
    }

    private var checklistDoneLabel: String {
        "\(checklistStep.done) of \(checklistStep.total) done"
    }

    private var checklistProgress: CGFloat {
        let items = displayTask.effectiveItems
        guard !items.isEmpty else { return 0 }
        let ids = Set(items.map(\.id))
        let done = Set(displayTask.completedItemIds).intersection(ids).count
        return CGFloat(done) / CGFloat(items.count)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    summaryHeroCard
                    sectionLabel("Details")
                    detailsCard
                    // Review of #299: only people who can edit (and so reassign) see the note.
                    if hasRemovedAssignee && access.canEdit {
                        Text(TaskRulebook.copy("detail", "reassign", fallback: "Someone on this task was removed. Edit the task to assign someone else."))
                            .font(.footnote)
                            .foregroundStyle(ProjectWorksRevampColors.upcomingAmber)
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(ProjectWorksRevampColors.amberTint, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    // F25: no Checklist section when the task has none.
                    if checklistStep.showChecklist {
                        checklistHeader
                        checklistCarryOutButton
                    }
                    attachmentsSection
                    if displayTask.isCompleted {
                        completionSummarySection
                    }
                    sectionLabel("Activity")
                    activityCard
                }
                .padding(.horizontal, 18)
                .padding(.top, 8)
                .padding(.bottom, 100)
            }
            .background(CompleteTaskUXPalette.canvas.ignoresSafeArea())
            .navigationTitle("Task")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(CompleteTaskUXPalette.ink)
                            .frame(width: 36, height: 36)
                            .background(ProjectWorksRevampColors.surface)
                            .clipShape(Circle())
                            .overlay(Circle().stroke(ProjectWorksRevampColors.searchBorder, lineWidth: 0.5))
                    }
                        .accessibilityLabel("Back")
                        .accessibilityIdentifier("completedTaskDetail.back")
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    if canEditTaskHere || access.canDelete {
                        Menu {
                            if canEditTaskHere {
                                Button(TaskRulebook.copy("detail", "edit", fallback: "Edit")) { showingEditTask = true }
                                    .accessibilityIdentifier("completedTaskDetail.editTask2")
                            }
                            // Only admins delete (the security rules refuse anyone else).
                            if access.canDelete {
                                Button(TaskRulebook.copy("detail", "delete", fallback: "Delete task"), role: .destructive) {
                                    showingDeleteConfirm = true
                                }
                                .accessibilityIdentifier("completedTaskDetail.deleteTask")
                            }
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 17, weight: .medium))
                                .foregroundStyle(CompleteTaskUXPalette.ink)
                                .frame(width: 36, height: 36)
                                .background(ProjectWorksRevampColors.surface)
                                .clipShape(Circle())
                                .overlay(Circle().stroke(ProjectWorksRevampColors.searchBorder, lineWidth: 0.5))
                        }
                            .accessibilityLabel("More actions")
                            .accessibilityIdentifier("completedTaskDetail.editTask")
                    }
                }
            }
            .alert(
                TaskRulebook.copy("delete", "title", values: ["title": displayTask.title], fallback: "Delete \(displayTask.title)?"),
                isPresented: $showingDeleteConfirm
            ) {
                Button(TaskRulebook.copy("form", "cancel", fallback: "Cancel"), role: .cancel) {}
                Button(TaskRulebook.copy("delete", "confirm", fallback: "Delete"), role: .destructive) { deleteTask() }
            } message: {
                Text(TaskRulebook.copy("delete", "body", fallback: "This removes the task and its checklist for everyone on iOS and web. Its files are kept for recovery for 30 days."))
            }
            .alert("Couldn't save", isPresented: Binding(
                get: { actionError != nil },
                set: { if !$0 { actionError = nil } }
            )) {
                Button("OK", role: .cancel) { actionError = nil }
            } message: {
                Text(actionError ?? "")
            }
            .sheet(item: $viewing) { item in
                TaskAttachmentViewerSheet(item: item)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if canCarryOut {
                    carryOutLabelButton
                        .padding(.horizontal, 18)
                        .padding(.vertical, 12)
                        .background(ProjectWorksRevampColors.surface)
                        .overlay(Rectangle().frame(height: 0.5).foregroundStyle(CompleteTaskUXPalette.border), alignment: .top)
                }
            }
            .sheet(isPresented: $showingCarryOut) {
                TaskCompletionPopupView(
                    task: displayTask,
                    isPresented: $showingCarryOut,
                    onComplete: { opened, completedBy, images, files, notes in
                        await applyCompletion(of: opened, completedBy: completedBy, images: images, files: files, notes: notes)
                    }
                )
                .environmentObject(firebaseBackend)
                .environmentObject(userStore)
                .environmentObject(taskStore)
                .environmentObject(projectStore)
            }
            .sheet(isPresented: $showingEditTask) {
                if let proj = taskLocation {
                    EditProjectTaskView(
                        task: displayTask,
                        project: proj,
                        isPresented: $showingEditTask
                    )
                    .environmentObject(taskStore)
                    .environmentObject(operativeStore)
                    .environmentObject(userStore)
                    .environmentObject(firebaseBackend)
                }
            }
            .fileReportSheet($reportTarget)
        }
    }

    private var summaryHeroCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Text(displayTask.title)
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(CompleteTaskUXPalette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                statusCapsule
            }
            if let d = displayTask.details, !d.isEmpty {
                Text(d)
                    .font(.system(size: 13))
                    .foregroundStyle(CompleteTaskUXPalette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 6) {
                priorityPill
                HStack(spacing: 4) {
                    Image(systemName: "folder.fill")
                        .font(.system(size: 11))
                    Text(jobLine)
                        .font(.system(size: 10, weight: .medium))
                }
                .foregroundStyle(CompleteTaskUXPalette.blue)
                .padding(.horizontal, 9)
                .padding(.vertical, 3)
                .background(ProjectWorksRevampColors.blueTint)
                .clipShape(Capsule())
            }
        }
        .padding(16)
        .background(ProjectWorksRevampColors.surface)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(CompleteTaskUXPalette.border, lineWidth: 0.5))
    }

    private var statusCapsule: some View {
        let (text, fg, bg, icon) = statusCapsuleParts
        return HStack(spacing: 3) {
            Image(systemName: icon)
                .font(.system(size: 12))
            Text(text)
                .font(.system(size: 10, weight: .medium))
        }
        .foregroundStyle(fg)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(bg)
        .clipShape(Capsule())
    }

    private var statusCapsuleParts: (String, Color, Color, String) {
        switch displayTask.status {
        case .todo:
            return (TaskRulebook.statusLabel(.todo), CompleteTaskUXPalette.muted, ProjectWorksRevampColors.grayTint, "circle.dashed")
        case .inProgress:
            return (TaskRulebook.statusLabel(.inProgress), ProjectWorksRevampColors.upcomingAmber, ProjectWorksRevampColors.amberTint, "chart.line.uptrend.xyaxis")
        case .completed:
            return (TaskRulebook.statusLabel(.completed), CompleteTaskUXPalette.green, ProjectWorksRevampColors.greenTint, "checkmark.circle.fill")
        }
    }

    private var priorityPill: some View {
        let (fg, bg, dot): (Color, Color, Color) = {
            switch displayTask.priority {
            case .low: return (CompleteTaskUXPalette.muted, ProjectWorksRevampColors.grayTint, CompleteTaskUXPalette.muted)
            case .normal: return (ProjectWorksRevampColors.upcomingAmber, ProjectWorksRevampColors.amberTint, ProjectWorksRevampColors.upcomingAmber)
            case .high, .urgent: return (CompleteTaskUXPalette.requiredFg, CompleteTaskUXPalette.requiredBg, CompleteTaskUXPalette.requiredFg)
            }
        }()
        return HStack(spacing: 4) {
            Circle().fill(dot).frame(width: 6, height: 6)
            Text(TaskRulebook.priorityLabel(displayTask.priority))
                .font(.system(size: 10, weight: .medium))
        }
        .foregroundStyle(fg)
        .padding(.horizontal, 9)
        .padding(.vertical, 3)
        .background(bg)
        .clipShape(Capsule())
    }

    private func sectionLabel(_ title: String) -> some View {
        Text(title.uppercased())
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(CompleteTaskUXPalette.muted)
            .tracking(0.4)
            .padding(.leading, 4)
    }

    private var detailsCard: some View {
        VStack(spacing: 0) {
            detailRow(icon: "person.fill", iconBg: ProjectWorksRevampColors.jobTypePillBg, iconFg: ProjectWorksRevampColors.jobTypePillInk, title: "Created by", value: createdByLine, showDivider: true)
            // RULEBOOK 1.89.0 §34 `taskDueLabel`: words first ("3 days overdue"), "No due date" when none (bug B10).
            detailRow(icon: "flag.fill", iconBg: ProjectWorksRevampColors.endDateBg, iconFg: ProjectWorksRevampColors.endDateFg, title: "Due", value: dueLine, showDivider: true)
            assignedRow
        }
        .padding(.horizontal, 14)
        .background(ProjectWorksRevampColors.surface)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(CompleteTaskUXPalette.border, lineWidth: 0.5))
    }

    private var createdByLine: String {
        let df = OrganizationWeekSupport.formatter("d MMM")
        return "\(displayTask.createdBy) · \(df.string(from: displayTask.createdAt))"
    }

    private var dueLine: String {
        let due = TaskRulebook.dueText(displayTask)
        return [due.label, due.secondary].compactMap { $0 }.joined(separator: " · ")
    }

    private func detailRow(icon: String, iconBg: Color, iconFg: Color, title: String, value: String, showDivider: Bool) -> some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(iconBg)
                    .frame(width: 30, height: 30)
                    .overlay(Image(systemName: icon).font(.system(size: 15)).foregroundStyle(iconFg))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 11))
                        .foregroundStyle(CompleteTaskUXPalette.muted)
                    Text(value)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(CompleteTaskUXPalette.ink)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 11)
            if showDivider {
                Divider().overlay(CompleteTaskUXPalette.border)
            }
        }
    }

    private var assignedRow: some View {
        HStack(alignment: .center, spacing: 12) {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(ProjectWorksRevampColors.blueTint)
                .frame(width: 30, height: 30)
                .overlay(Image(systemName: "person.2.fill").font(.system(size: 15)).foregroundStyle(CompleteTaskUXPalette.blue))
            VStack(alignment: .leading, spacing: 2) {
                Text("Assigned to")
                    .font(.system(size: 11))
                    .foregroundStyle(CompleteTaskUXPalette.muted)
                Text(assignedSummary)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(CompleteTaskUXPalette.ink)
            }
            Spacer(minLength: 0)
            assigneeAvatarStack
        }
        .padding(.vertical, 11)
    }

    private var assigneeAvatarStack: some View {
        let initials = assigneeInitialsList
        return HStack(spacing: -6) {
            ForEach(Array(initials.enumerated()), id: \.offset) { _, ini in
                Text(ini)
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 24, height: 24)
                    .background(
                        LinearGradient(
                            colors: [CompleteTaskUXPalette.blue, CompleteTaskUXPalette.blueLight],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .clipShape(Circle())
                    .overlay(Circle().stroke(Color.white, lineWidth: 1.5))
            }
        }
    }

    private var assigneeInitialsList: [String] {
        Array(assigneeNames.map { $0.removed ? "?" : Self.initials(from: $0.name) }.prefix(4))
    }

    private static func initials(from fullName: String) -> String {
        let parts = fullName.split(separator: " ").filter { !$0.isEmpty }
        if parts.count >= 2 {
            return String(parts[0].prefix(1) + parts[1].prefix(1)).uppercased()
        }
        if let p = parts.first { return String(p.prefix(2)).uppercased() }
        return "?"
    }

    private var checklistHeader: some View {
        HStack {
            Text("CHECKLIST")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(CompleteTaskUXPalette.muted)
                .tracking(0.4)
            Spacer()
            Text(checklistDoneLabel)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(CompleteTaskUXPalette.blue)
        }
        .padding(.leading, 4)
    }

    @ViewBuilder
    private var checklistCarryOutButton: some View {
        if canCarryOut && !displayTask.isCompleted {
            Button { showingCarryOut = true } label: {
                readOnlyChecklistCard
                    .overlay(alignment: .bottomTrailing) {
                        HStack(spacing: 4) {
                            Text(TaskRulebook.actionLabel(.complete))
                                .font(.system(size: 13, weight: .semibold))
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .bold))
                        }
                        .foregroundStyle(CompleteTaskUXPalette.blue)
                        .padding(14)
                    }
            }
            .accessibilityIdentifier("completedTaskDetail.carryOutTasks")
            .buttonStyle(.plain)
        } else {
            readOnlyChecklistCard
        }
    }

    private var readOnlyChecklistCard: some View {
        VStack(spacing: 0) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(CompleteTaskUXPalette.border)
                        .frame(height: 5)
                    Capsule()
                        .fill(
                            LinearGradient(
                                colors: [CompleteTaskUXPalette.blue, CompleteTaskUXPalette.blueLight],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(width: max(8, geo.size.width * checklistProgress), height: 5)
                }
            }
            .frame(height: 5)
            .padding(.bottom, 14)
            ForEach(Array(displayTask.effectiveItems.enumerated()), id: \.element.id) { index, item in
                let ticked = displayTask.completedItemIds.contains(item.id)
                HStack(alignment: .center, spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(ticked ? CompleteTaskUXPalette.blue : Color.clear)
                            .frame(width: 20, height: 20)
                        if !ticked {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .stroke(Color(red: 197 / 255, green: 201 / 255, blue: 210 / 255), lineWidth: 1.5)
                                .frame(width: 20, height: 20)
                        } else {
                            Image(systemName: "checkmark")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(.white)
                        }
                    }
                    Text(item.title)
                        .font(.system(size: 13))
                        .foregroundStyle(ticked ? CompleteTaskUXPalette.muted : CompleteTaskUXPalette.ink)
                        .strikethrough(ticked, color: CompleteTaskUXPalette.muted)
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 8)
                if index < displayTask.effectiveItems.count - 1 {
                    Divider().overlay(CompleteTaskUXPalette.border)
                }
            }
        }
        .padding(14)
        .background(ProjectWorksRevampColors.surface)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(CompleteTaskUXPalette.border, lineWidth: 0.5))
    }

    private var carryOutLabelButton: some View {
        Button {
            runPrimaryAction()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: primaryAction == .reopen ? "arrow.uturn.backward" : (primaryAction == .start ? "play.fill" : "checkmark.circle.fill"))
                    .font(.system(size: 16))
                Text(actionBusy ? "Saving…" : primaryAction.map(TaskRulebook.actionLabel) ?? "")
                    .font(.system(size: 15, weight: .semibold))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .foregroundStyle(.white)
            .background(CompleteTaskUXPalette.blue)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .accessibilityIdentifier("completedTaskDetail.playFill")
        .buttonStyle(.plain)
        .disabled(actionBusy)
    }

    private var attachmentsSection: some View {
        Group {
            let n = (displayTask.attachedFileURL != nil ? 1 : 0) + displayTask.attachedImageURLs.count
            if n > 0 {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 4) {
                        Text("ATTACHMENTS")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(CompleteTaskUXPalette.muted)
                            .tracking(0.4)
                        Text("· \(n) file\(n == 1 ? "" : "s")")
                            .font(.system(size: 11, weight: .regular))
                            .foregroundStyle(Color(red: 197 / 255, green: 201 / 255, blue: 210 / 255))
                    }
                    .padding(.leading, 4)
                    VStack(spacing: 0) {
                        if let fileURL = displayTask.attachedFileURL {
                            attachmentRow(icon: "doc.fill", iconBg: CompleteTaskUXPalette.requiredBg, iconFg: CompleteTaskUXPalette.requiredFg, title: displayTask.attachedFileName ?? "File", subtitle: "Tap to view", url: fileURL, reportFileName: displayTask.attachedFileName ?? "", showDivider: !displayTask.attachedImageURLs.isEmpty)
                        }
                        ForEach(Array(displayTask.attachedImageURLs.enumerated()), id: \.offset) { idx, url in
                            attachmentRow(icon: "photo", iconBg: ProjectWorksRevampColors.greenTint, iconFg: CompleteTaskUXPalette.green, title: "Image \(idx + 1)", subtitle: "Tap to view", url: url, reportFileName: "", showDivider: idx < displayTask.attachedImageURLs.count - 1)
                        }
                    }
                    .padding(.horizontal, 14)
                    .background(ProjectWorksRevampColors.surface)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(CompleteTaskUXPalette.border, lineWidth: 0.5))
                }
            }
        }
    }

    private func attachmentRow(icon: String, iconBg: Color, iconFg: Color, title: String, subtitle: String, url: String, reportFileName: String, showDivider: Bool) -> some View {
        VStack(spacing: 0) {
            Button {
                viewing = TaskAttachmentViewerItem(url: url, title: title)
            } label: {
                HStack(spacing: 12) {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(iconBg)
                        .frame(width: 32, height: 32)
                        .overlay(Image(systemName: icon).font(.system(size: 17)).foregroundStyle(iconFg))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(CompleteTaskUXPalette.ink)
                        Text(subtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(CompleteTaskUXPalette.muted)
                    }
                    Spacer()
                    Image(systemName: "eye")
                        .font(.system(size: 16))
                        .foregroundStyle(CompleteTaskUXPalette.blue)
                }
                .padding(.vertical, 11)
            }
            .accessibilityIdentifier("completedTaskDetail.arrowDownCircle")
            .buttonStyle(.plain)
            .fileReportContextMenu(
                FileReportTarget(surface: "task_attachment", parentId: displayTask.id.uuidString, fileRef: url, fileName: reportFileName),
                presented: $reportTarget
            )
            if showDivider { Divider().overlay(CompleteTaskUXPalette.border) }
        }
    }

    private func completionReportTarget(_ url: String) -> FileReportTarget {
        FileReportTarget(surface: "task_attachment", parentId: displayTask.id.uuidString, fileRef: url)
    }

    private var completionSummarySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Completion")
            VStack(alignment: .leading, spacing: 8) {
                if let by = displayTask.completedBy {
                    Text("Completed by \(by)")
                        .font(.system(size: 13))
                }
                if let at = displayTask.completedAt {
                    Text(at.organizationText(date: .abbreviated, time: .shortened))
                        .font(.system(size: 12))
                        .foregroundStyle(CompleteTaskUXPalette.muted)
                }
                if let notes = displayTask.completionNotes, !notes.isEmpty {
                    Text(notes)
                        .font(.system(size: 13))
                        .foregroundStyle(CompleteTaskUXPalette.ink)
                }
                if !displayTask.completionImages.isEmpty {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 90), spacing: 8)], spacing: 8) {
                        ForEach(Array(displayTask.completionImages.enumerated()), id: \.offset) { _, url in
                            Button {
                                viewing = TaskAttachmentViewerItem(url: url, title: "Proof photo")
                            } label: {
                                TaskCompletionImageView(urlString: url)
                                    .frame(height: 90)
                                    .frame(maxWidth: .infinity)
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                            .accessibilityLabel("Open proof photo")
                            .accessibilityIdentifier("completedTaskDetail.completionImage")
                            .buttonStyle(.plain)
                            .fileReportContextMenu(completionReportTarget(url), presented: $reportTarget)
                        }
                    }
                }
                ForEach(Array(displayTask.completionFiles.enumerated()), id: \.offset) { _, url in
                    TaskCompletionFileRow(urlString: url, onOpen: { viewing = TaskAttachmentViewerItem(url: url, title: completionFileLabel(url)) })
                        .fileReportContextMenu(completionReportTarget(url), presented: $reportTarget)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(ProjectWorksRevampColors.surface)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(CompleteTaskUXPalette.border, lineWidth: 0.5))
        }
    }

    private var activityCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            activityRow(initials: Self.initials(from: displayTask.createdBy), gradient: [CompleteTaskUXPalette.blue, CompleteTaskUXPalette.blueLight], title: "\(displayTask.createdBy) created this task", subtitle: displayTask.createdAt.organizationText(date: .abbreviated, time: .shortened))
            if displayTask.updatedAt > displayTask.createdAt.addingTimeInterval(60) {
                activityRow(initials: "•", gradient: [CompleteTaskUXPalette.muted, CompleteTaskUXPalette.muted], title: "Task updated", subtitle: displayTask.updatedAt.organizationText(date: .abbreviated, time: .shortened))
            }
        }
        .padding(14)
        .background(ProjectWorksRevampColors.surface)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(CompleteTaskUXPalette.border, lineWidth: 0.5))
    }

    private func activityRow(initials: String, gradient: [Color], title: String, subtitle: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(initials.count > 2 ? String(initials.prefix(2)) : initials)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(
                    LinearGradient(colors: gradient, startPoint: .topLeading, endPoint: .bottomTrailing)
                )
                .clipShape(Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12))
                    .foregroundStyle(CompleteTaskUXPalette.ink)
                Text(subtitle)
                    .font(.system(size: 10))
                    .foregroundStyle(CompleteTaskUXPalette.muted)
            }
        }
    }

    private func completionFileLabel(_ url: String) -> String {
        let decoded = URL(string: url).flatMap { $0.lastPathComponent.removingPercentEncoding } ?? "File"
        return decoded.components(separatedBy: "/").last ?? "File"
    }

    /// `opened` is the task as the complete step opened it: a photo a colleague added meanwhile stays (`taskEditFields`).
    /// Nil when it was saved, else why not: the complete step stays open with it and nobody is told.
    private func applyCompletion(of opened: ProjectTask, completedBy: String, images: [String], files: [String], notes: String?) async -> String? {
        // RULEBOOK 1.89.0 §34: who and when from `taskStatusChangeFields`; ticks are the real items (F25), older kept.
        guard var updatedTask = TaskRulebook.applyingStatus(.completed, to: opened, by: completedBy) else {
            return refused("Couldn't save. The app's rules did not load — close and reopen the app, then try again.")
        }
        var ticks = updatedTask.completedItemIds
        for item in updatedTask.items where !ticks.contains(item.id) { ticks.append(item.id) }
        updatedTask.completedItemIds = ticks
        updatedTask.completionImages = images
        updatedTask.completionFiles = files
        updatedTask.completionNotes = notes
        updatedTask.updatedAt = Date()
        guard await taskStore.updateTaskReportingError(updatedTask, opened: opened, listWaits: true) else {
            return refused(taskStore.lastWriteError
                ?? TaskRulebook.copy("errors", "saveFailed", fallback: "The task wasn't saved. Check your connection and try again."))
        }
        Feedback.saved(true)
        Task { await notificationService.notifyTaskCompleted(task: updatedTask, completedBy: completedBy) }
        return nil
    }

    /// The complete step shows why it was not saved; closed meanwhile, this screen does.
    private func refused(_ reason: String) -> String {
        if !showingCarryOut { actionError = reason }
        Feedback.saved(false)
        return reason
    }
}

// MARK: - Multi-Select Views

/// The edit-task picker for one kind (owner decision 17 Nov, web #364 `peopleForTaskPicker`): one row per person,
/// ghosts and no-email `operatives` rows not offered; unticking a person removes every id of theirs (both kinds); an
/// assignment no row shows stays listed under "Already assigned" so it can be removed (guardrail 3).
private struct TaskPersonMultiSelectView: View {
    let kind: TaskPersonKind
    @Binding var selectedManagers: Set<UUID>
    @Binding var selectedOperatives: Set<UUID>
    let managers: [Manager]
    let operatives: [Operative]
    let index: TaskPersonIndex
    var tradePresetFilter: String? = nil
    @Environment(\.dismiss) private var dismiss

    private struct Row: Identifiable {
        let id: UUID
        let name: String
        let trade: String
    }

    private var rows: [Row] {
        let people = TaskPeopleRulebook.pickerPeople(
            managers: managers,
            operatives: operatives,
            route: kind == .manager ? .managers : .operatives,
            index: index
        )
        let all: [Row] = kind == .manager
            ? people.managers.map { Row(id: $0.id, name: $0.fullName, trade: $0.tradeTypePreset ?? "") }
            : people.operatives.map { Row(id: $0.id, name: $0.name, trade: $0.tradeTypePreset ?? "") }
        guard let fp = tradePresetFilter?.trimmingCharacters(in: .whitespacesAndNewlines), !fp.isEmpty else { return all }
        return all.filter { $0.trade.trimmingCharacters(in: .whitespacesAndNewlines) == fp }
    }

    private var extras: [TaskPickerExtra] {
        let rowKind = kind
        let shown: [(kind: TaskPersonKind, id: UUID)] = rows.map { (kind: rowKind, id: $0.id) }
        let sortedIds: (Set<UUID>) -> [UUID] = { $0.sorted { $0.uuidString < $1.uuidString } }
        return TaskPeopleRulebook.extras(
            shown: shown,
            managers: kind == .manager ? sortedIds(selectedManagers) : [],
            operatives: kind == .operative ? sortedIds(selectedOperatives) : [],
            index: index
        )
    }

    private func isOn(_ rowKind: TaskPersonKind, _ id: UUID) -> Bool {
        TaskPeopleRulebook.isSelected(rowKind, id, managers: selectedManagers, operatives: selectedOperatives, index: index)
    }

    private func toggle(_ rowKind: TaskPersonKind, _ id: UUID) {
        let next = TaskPeopleRulebook.toggle(rowKind, id, managers: selectedManagers, operatives: selectedOperatives, index: index)
        selectedManagers = next.managers
        selectedOperatives = next.operatives
    }

    private var idPrefix: String { kind == .manager ? "managerMultiSelect" : "operativeMultiSelect" }

    var body: some View {
        NavigationView {
            List {
                ForEach(rows) { row in
                    Button(action: { toggle(kind, row.id) }) {
                        HStack {
                            Text(row.name)
                            Spacer()
                            if isOn(kind, row.id) {
                                Image(systemName: "checkmark")
                                    .foregroundColor(.blue)
                            }
                        }
                    }
                        .accessibilityIdentifier("\(idPrefix).row.\(row.id).checkmark")
                }
                let extras = self.extras
                if !extras.isEmpty {
                    Section("Already assigned") {
                        ForEach(extras) { extra in
                            Button(action: { toggle(extra.kind, extra.id) }) {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(extra.label)
                                        Text("Already assigned · tap to remove")
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "checkmark")
                                        .foregroundColor(.blue)
                                }
                            }
                                .accessibilityIdentifier("\(idPrefix).extra.\(extra.id)")
                        }
                    }
                }
            }
            .navigationTitle(kind == .manager ? "Select Managers" : "Select Operatives")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") {
                        dismiss()
                    }
                        .accessibilityIdentifier("\(idPrefix).done")
                }
            }
        }
    }
}

/// Shown when someone who may not schedule (an operative) reaches a job's Scheduling. Same words as web
/// `JobSchedulingGate`.
enum JobSchedulingAccessCopy {
    static let noAccessTitle = "You can't open scheduling"
    static let noAccessMessage = "Scheduling is for admins and managers. Your own bookings are on My Schedule."
}

/// Who opens a job's Active users: its tile, and the button on the job's Location page.
enum JobActiveUsersAccess {
    /// RULEBOOK 1.160.0 §21 (owner 23 Dec) `canViewJobActiveUsers`: admins, and any manager of the job linked by any id
    /// they go by, their account included; or whoever could already open it here.
    static func mayOpen(_ user: AppUser, project: Project, managers: [Manager], users: [AppUser]) -> Bool {
        let rulebookAllows = CanonicalBusinessEngine.canViewJobActiveUsers(
            viewer: RulebookRosterLists.levelRow(user),
            job: project.jobAccessFields,
            managers: managers.map { ["id": $0.firestoreDocumentId, "email": $0.email] },
            roster: users.map {
                ["id": $0.id, "email": $0.email, "formerUserIds": $0.formerUserIds, "sameEmailUserIds": $0.sameEmailUserIds] as [String: Any]
            }
        )
        return rulebookAllows || couldAlreadyOpen(user, project: project, managers: managers)
    }

    /// This app's check before 1.160.0. The rulebook refuses a manager or admin who is also in operative mode ("never an
    /// operative"); they keep their way in here until the owner decides.
    private static func couldAlreadyOpen(_ user: AppUser, project: Project, managers: [Manager]) -> Bool {
        if user.isSuperAdmin || user.permissions.adminAccess || user.role == .admin { return true }
        guard user.permissions.manager else { return false }
        let email = user.email.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return managers.contains { manager in
            manager.email.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) == email
                && project.allAssignedManagerIds.contains(manager.id)
        }
    }
}
