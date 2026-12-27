//
//  CreateProjectView.swift
//  Project Planner
//
//  New project flow (layout aligned with design reference).
//

import SwiftUI
import MapKit
import CoreLocation

struct CreateProjectView: View {
    @EnvironmentObject var projectStore: ProjectStore
    @EnvironmentObject var operativeStore: OperativeStore
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    @EnvironmentObject var notificationService: NotificationService
    @EnvironmentObject var userStore: UserStore
    @Environment(\.dismiss) private var dismiss

    @State private var projectJobNumber = ""
    @State private var projectSiteName = ""
    @State private var projectAddressLine1 = ""
    @State private var projectAddressLine2 = ""
    @State private var projectTownCity = ""
    @State private var projectPostcode = ""
    /// The company's days, whatever time zone the phone is in (guardrail 2); saved as the company's midnight, as the website.
    @State private var projectStartDate = BookingDay.organizationToday()
    @State private var projectEndDate = BookingDay.organizationToday(plus: 30)
    @State private var projectWorksType: String = ""
    @State private var projectDescription = ""
    @State private var selectedClient: Client?
    @State private var selectedManagers: [Manager] = []

    @State private var pinLatitude: Double?
    @State private var pinLongitude: Double?
    @State private var showingMapPinPicker = false
    @State private var addressFieldsExpanded = true
    @State private var officeBaseCoordinate: CLLocationCoordinate2D = CLLocationCoordinate2D(latitude: 51.5074, longitude: -0.1278)

    private var hasMapPin: Bool {
        pinLatitude != nil && pinLongitude != nil
    }

    @State private var isLoading = false
    /// One id per open form: pressing Create again after a save that failed cannot make a second job.
    @State private var newJobId = UUID()
    @State private var errorMessage: String?
    @State private var showingCreateClient = false
    @State private var showingCreateJobType = false
    @State private var showingCreateManager = false

    @FocusState private var focusedFieldKey: String?

    private let requiredFieldTotal = 7

    private func jobTypeFromString(_ type: String) -> JobType {
        switch type.lowercased() {
        case "small works", "smallworks": return .smallWorks
        case "maintenance": return .maintenance
        case "cat a", "cata": return .catA
        case "cat b", "catb": return .catB
        default: return .catA
        }
    }

    private var requiredFilledCount: Int {
        var n = 0
        if !projectJobNumber.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { n += 1 }
        if !projectSiteName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { n += 1 }
        if hasMapPin {
            n += 3
        } else {
            if !projectAddressLine1.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { n += 1 }
            if !projectTownCity.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { n += 1 }
            if !projectPostcode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { n += 1 }
        }
        if selectedClient != nil { n += 1 }
        if !selectedManagers.isEmpty { n += 1 }
        return n
    }

    private var availableManagersToAdd: [Manager] {
        ProjectManagerPickerSupport.availableManagers(
            operativeStore: operativeStore,
            userStore: userStore,
            excluding: selectedManagers
        )
    }

    private var progressFraction: CGFloat {
        CGFloat(requiredFilledCount) / CGFloat(requiredFieldTotal)
    }

    private var isFormValid: Bool {
        requiredFilledCount == requiredFieldTotal && projectStartDate <= projectEndDate
    }

    private var durationSummary: String {
        let days = OrganizationRulebookContext.calendar.dateComponents([.day], from: projectStartDate, to: projectEndDate).day ?? 0
        return "\(max(0, days)) days"
    }

    private var defaultMapCoordinate: CLLocationCoordinate2D {
        if let la = pinLatitude, let lo = pinLongitude {
            return CLLocationCoordinate2D(latitude: la, longitude: lo)
        }
        return officeBaseCoordinate
    }

    private func resolveOfficeBaseCoordinate() async {
        let london = CLLocationCoordinate2D(latitude: 51.5074, longitude: -0.1278)
        guard let org = firebaseBackend.currentOrganization else {
            officeBaseCoordinate = london
            return
        }
        if let lat = org.defaultLatitude, let lon = org.defaultLongitude {
            officeBaseCoordinate = CLLocationCoordinate2D(latitude: lat, longitude: lon)
            return
        }

        let parts: [String] = [
            org.officeAddressLine1,
            org.officeCity,
            org.officePostcode
        ].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        guard !parts.isEmpty else {
            officeBaseCoordinate = london
            return
        }

        let address = parts.joined(separator: ", ")
        if let coord = await GeocodingCacheService.shared.coordinate(for: address) {
            officeBaseCoordinate = coord
        } else {
            officeBaseCoordinate = london
        }
    }

    var body: some View {
        AnyView(
            NavigationStack {
            ZStack {
                PPColor.page.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        heroCard
                        requiredProgressCard

                        sectionHeader("Basics", showRequiredBadge: true)
                        basicsCard

                        addressSectionHeader
                        if addressFieldsExpanded || !hasMapPin {
                            addressCard
                        } else {
                            expandAddressFieldsRow
                        }
                        setPinOnMapRow

                        sectionHeader("Timeline", showRequiredBadge: true)
                        timelineCard
                        durationBanner

                        sectionHeader("Classification", showRequiredBadge: false)
                        classificationCard

                        sectionHeader("Team", showRequiredBadge: true)
                        teamCard

                        sectionHeader("Description", subtitle: "Optional")
                        descriptionCard

                        if let errorMessage {
                            Text(errorMessage)
                                .font(.footnote)
                                .foregroundStyle(.red)
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 8)
                    .padding(.bottom, 120)
                }
            }
            .navigationTitle("New project")
            .navigationBarTitleDisplayMode(.inline)
            .ppNavyNavigationBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .accessibilityIdentifier("createProject.cancel")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                }
            }
            .safeAreaInset(edge: .bottom) {
                bottomCreateBar
            }
            .sheet(isPresented: $showingCreateClient) {
                CreateClientView(onCreated: { client in
                    selectedClient = client
                })
                .environmentObject(projectStore)
                .environmentObject(notificationService)
                .environmentObject(userStore)
                .onDisappear { projectStore.loadData() }
            }
            .sheet(isPresented: $showingCreateJobType) {
                JobTypesManagementView()
                    .environmentObject(projectStore)
            }
            .sheet(isPresented: $showingCreateManager) {
                CreateManagerView()
                    .environmentObject(operativeStore)
            }
            .sheet(isPresented: $showingMapPinPicker) {
                MapPinPickerView(
                    initialCoordinate: defaultMapCoordinate,
                    selectedLatitude: $pinLatitude,
                    selectedLongitude: $pinLongitude,
                    onConfirm: { _ in }
                )
            }
            .onAppear {
                Task { await resolveOfficeBaseCoordinate() }
            }
            .onChange(of: pinLatitude) { _, _ in
                if hasMapPin { addressFieldsExpanded = false }
            }
            .onChange(of: pinLongitude) { _, _ in
                if hasMapPin { addressFieldsExpanded = false }
            }
            .overlay {
                if isLoading {
                    ProgressView("Saving…")
                        .padding()
                        .background(.ultraThinMaterial)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                }
            }
            }
        )
    }

    private var heroCard: some View {
        HStack(alignment: .center, spacing: 14) {
            ZStack(alignment: .bottomTrailing) {
                PPIconTile(symbol: "folder.fill", family: .sites, size: 52, lifted: true)
                PPPlusBadge()
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("Create a new project")
                    .font(.system(.headline, design: .rounded))
                    .fontWeight(.bold)
                    .foregroundStyle(.primary)
                Text("Fill in the essentials, add the rest later")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .background(PPColor.card, in: RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
    }

    private var requiredProgressCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Required fields")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(ProjectWorksRevampColors.muted)
                Spacer()
                Text("\(requiredFilledCount) of \(requiredFieldTotal)")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(ProjectWorksRevampColors.ink)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(ProjectWorksRevampColors.border)
                    Capsule()
                        .fill(ProjectWorksRevampColors.blue)
                        .frame(width: max(8, geo.size.width * progressFraction))
                }
            }
            .frame(height: 4)
        }
        .padding(10)
        .padding(.horizontal, 4)
        .background(ProjectWorksRevampColors.surface)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(ProjectWorksRevampColors.border, lineWidth: 0.5))
    }

    private func sectionHeader(_ title: String, subtitle: String? = nil, showRequiredBadge: Bool = false) -> some View {
        HStack(spacing: 8) {
            Text(title.uppercased())
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .tracking(0.8)
            if showRequiredBadge {
                Text("REQUIRED")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(ProjectWorksRevampColors.requiredPillFg)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(ProjectWorksRevampColors.requiredPillBg)
                    .clipShape(Capsule())
            }
            if let subtitle {
                Text("· \(subtitle)")
                    .font(.system(size: 11))
                    .foregroundStyle(ProjectWorksRevampColors.placeholderInk)
            }
            Spacer(minLength: 0)
        }
        .padding(.leading, 4)
    }

    private var addressSectionHeader: some View {
        HStack {
            HStack(spacing: 8) {
                Text("ADDRESS")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .tracking(0.8)
                if hasMapPin {
                    Text("MAP PIN SET")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(ProjectWorksRevampColors.activeGreen)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(ProjectWorksRevampColors.greenTint)
                        .clipShape(Capsule())
                } else {
                    Text("REQUIRED")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(ProjectWorksRevampColors.requiredPillFg)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(ProjectWorksRevampColors.requiredPillBg)
                        .clipShape(Capsule())
                }
            }
            Spacer()
        }
        .padding(.leading, 4)
    }

    private var basicsCard: some View {
        VStack(spacing: 0) {
            createFieldRow(
                icon: "number",
                iconBg: ProjectWorksRevampColors.blueTint,
                iconTint: ProjectWorksRevampColors.blue,
                label: "Project reference",
                prompt: "e.g. C646",
                text: $projectJobNumber,
                fieldKey: "jobNumber",
                required: true
            )
            Divider().overlay(ProjectWorksRevampColors.border)
            createFieldRow(
                icon: "textformat",
                iconBg: ProjectWorksRevampColors.jobTypePillBg,
                iconTint: ProjectWorksRevampColors.jobTypePillInk,
                label: "Site name",
                prompt: "e.g. Lancelot Place",
                text: $projectSiteName,
                fieldKey: "siteName",
                required: true
            )
        }
        .padding(.horizontal, 14)
        .background(PPColor.card)
        .clipShape(RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
    }

    private var expandAddressFieldsRow: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.22)) {
                addressFieldsExpanded = true
            }
        } label: {
            HStack(spacing: 12) {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(ProjectWorksRevampColors.canvas)
                    .frame(width: 30, height: 30)
                    .overlay(
                        Image(systemName: "chevron.down")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(ProjectWorksRevampColors.muted)
                    )
                VStack(alignment: .leading, spacing: 2) {
                    Text("Address fields hidden")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(ProjectWorksRevampColors.ink)
                    Text("Tap to show address line 1–2, town / city, and postcode")
                        .font(.system(size: 11))
                        .foregroundStyle(ProjectWorksRevampColors.muted)
                }
                Spacer()
            }
            .padding(12)
            .background(PPColor.card)
            .clipShape(RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
        }
        .accessibilityIdentifier("createProject.chevronDown")
        .buttonStyle(.plain)
    }

    private var addressCard: some View {
        VStack(spacing: 0) {
            createFieldRow(
                icon: "mappin.and.ellipse",
                iconBg: ProjectWorksRevampColors.pinRoseBg,
                iconTint: ProjectWorksRevampColors.pinRoseFg,
                label: "Address line 1",
                prompt: "Building number and street",
                text: $projectAddressLine1,
                fieldKey: "address1",
                required: true
            )
            Divider().overlay(ProjectWorksRevampColors.border)
            createFieldRow(
                icon: "square.dashed",
                iconBg: ProjectWorksRevampColors.canvas,
                iconTint: ProjectWorksRevampColors.muted,
                label: "Address line 2 · Optional",
                prompt: "Flat, unit, floor",
                text: $projectAddressLine2,
                fieldKey: "address2",
                required: false
            )
            Divider().overlay(ProjectWorksRevampColors.border)
            createFieldRow(
                icon: "building.2",
                iconBg: ProjectWorksRevampColors.canvas,
                iconTint: ProjectWorksRevampColors.muted,
                label: "Town / City",
                prompt: "e.g. London",
                text: $projectTownCity,
                fieldKey: "town",
                required: true
            )
            Divider().overlay(ProjectWorksRevampColors.border)
            createFieldRow(
                icon: "envelope",
                iconBg: ProjectWorksRevampColors.canvas,
                iconTint: ProjectWorksRevampColors.muted,
                label: "Postcode",
                prompt: "e.g. SW7 1DR",
                text: Binding(get: { projectPostcode }, set: { projectPostcode = UKPostcodeText.inputValue($0) }),
                fieldKey: "postcode",
                required: true,
                autocapitalization: .characters
            )
        }
        .padding(.horizontal, 14)
        .background(PPColor.card)
        .clipShape(RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
    }

    private var setPinOnMapRow: some View {
        Button {
            showingMapPinPicker = true
        } label: {
            HStack(spacing: 12) {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(ProjectWorksRevampColors.blueTint)
                    .frame(width: 30, height: 30)
                    .overlay(Image(systemName: "map").font(.system(size: 15, weight: .medium)).foregroundStyle(ProjectWorksRevampColors.blue))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Set pin on map")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(ProjectWorksRevampColors.ink)
                    Text(hasMapPin ? "Map Pin has been set." : "Place exact site location · Optional")
                        .font(.system(size: 11))
                        .foregroundStyle(hasMapPin ? ProjectWorksRevampColors.activeGreen : ProjectWorksRevampColors.muted)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(ProjectWorksRevampColors.placeholderInk)
            }
            .padding(12)
            .background(PPColor.card)
            .clipShape(RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
        }
        .accessibilityIdentifier("createProject.map")
        .buttonStyle(.plain)
    }

    private var timelineCard: some View {
        VStack(spacing: 0) {
            dateRow(icon: "calendar", iconBg: ProjectWorksRevampColors.greenTint, iconTint: ProjectWorksRevampColors.activeGreen, label: "Start date", date: $projectStartDate)
            Divider().overlay(ProjectWorksRevampColors.border)
            dateRow(icon: "flag.fill", iconBg: ProjectWorksRevampColors.endDateBg, iconTint: ProjectWorksRevampColors.endDateFg, label: "End date", date: $projectEndDate)
        }
        .padding(.horizontal, 14)
        .background(PPColor.card)
        .clipShape(RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
    }

    private static var companyDayStyle: Date.FormatStyle {
        var style = Date.FormatStyle.dateTime.weekday(.abbreviated).day().month(.abbreviated).year()
        style.timeZone = OrganizationRulebookContext.timeZone
        return style
    }

    private func dateRow(icon: String, iconBg: Color, iconTint: Color, label: String, date: Binding<Date>) -> some View {
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(iconBg)
                .frame(width: 30, height: 30)
                .overlay(Image(systemName: icon).font(.system(size: 15, weight: .medium)).foregroundStyle(iconTint))
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .font(.system(size: 11))
                    .foregroundStyle(ProjectWorksRevampColors.muted)
                Text(date.wrappedValue, format: Self.companyDayStyle)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(ProjectWorksRevampColors.ink)
            }
            Spacer()
            DatePicker("", selection: date, displayedComponents: .date)
                .closesCalendarOnDayPick(date.wrappedValue)
                .environment(\.timeZone, OrganizationRulebookContext.timeZone)
                .accessibilityIdentifier("createProject.dateRow")
                .labelsHidden()
            Image(systemName: "chevron.right")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(ProjectWorksRevampColors.placeholderInk)
                .allowsHitTesting(false)
        }
        .frame(minHeight: 48, alignment: .center)
        .contentShape(Rectangle())
    }

    private var durationBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "clock")
                .font(.system(size: 13))
                .foregroundStyle(ProjectWorksRevampColors.blue)
            Text("Duration: \(durationSummary)")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(ProjectWorksRevampColors.blue)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ProjectWorksRevampColors.blueTint)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var classificationCard: some View {
        VStack(spacing: 0) {
            clientMenuRow
            Divider().overlay(ProjectWorksRevampColors.border)
            jobTypeMenuRow
        }
        .padding(.horizontal, 14)
        .background(PPColor.card)
        .clipShape(RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
    }

    private var clientMenuRow: some View {
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(ProjectWorksRevampColors.amberTint)
                .frame(width: 30, height: 30)
                .overlay(Image(systemName: "building.2.fill").foregroundStyle(ProjectWorksRevampColors.upcomingAmber))
            VStack(alignment: .leading, spacing: 2) {
                Text("Client")
                    .font(.system(size: 11))
                    .foregroundStyle(ProjectWorksRevampColors.muted)
                Text(selectedClient?.name ?? "Choose a client")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(selectedClient == nil ? ProjectWorksRevampColors.placeholderInk : ProjectWorksRevampColors.ink)
            }
            Spacer()
            Image(systemName: "asterisk")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(ProjectWorksRevampColors.requiredPillFg)
            Menu {
                ForEach(projectStore.clients, id: \.id) { c in
                    Button(c.name) { selectedClient = c }
                        .accessibilityIdentifier("createProject.row.\(c.id)")
                }
                Button("Create client…") { showingCreateClient = true }
                    .accessibilityIdentifier("createProject.createClient2")
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(ProjectWorksRevampColors.muted)
            }
                .accessibilityLabel("Choose client")
                .accessibilityIdentifier("createProject.createClient")
        }
        .padding(.vertical, 10)
    }

    private var jobTypeMenuRow: some View {
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(ProjectWorksRevampColors.jobTypePillBg)
                .frame(width: 30, height: 30)
                .overlay(Image(systemName: "square.grid.2x2.fill").foregroundStyle(ProjectWorksRevampColors.jobTypePillInk))
            VStack(alignment: .leading, spacing: 2) {
                Text("Job type · Optional")
                    .font(.system(size: 11))
                    .foregroundStyle(ProjectWorksRevampColors.muted)
                Text(projectWorksType.isEmpty ? "Select job type" : projectWorksType)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(projectWorksType.isEmpty ? ProjectWorksRevampColors.placeholderInk : ProjectWorksRevampColors.ink)
            }
            Spacer()
            if projectStore.jobTypes.isEmpty {
                Button("Manage…") { showingCreateJobType = true }
                    .accessibilityIdentifier("createProject.manage")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(ProjectWorksRevampColors.blue)
            } else {
                Menu {
                    ForEach(projectStore.jobTypes.sorted(), id: \.self) { jt in
                        Button(jt) { projectWorksType = jt }
                            .accessibilityIdentifier("createProject.row.\(jt).\(AccessibilityID.token(jt))")
                    }
                    Button("Manage job types…") { showingCreateJobType = true }
                        .accessibilityIdentifier("createProject.manageJobTypes2")
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(ProjectWorksRevampColors.muted)
                }
                    .accessibilityLabel("Choose job type")
                    .accessibilityIdentifier("createProject.manageJobTypes")
            }
        }
        .padding(.vertical, 10)
    }

    private var teamCard: some View {
        ProjectAssignedManagersEditor(
            selectedManagers: $selectedManagers,
            availableManagersToAdd: availableManagersToAdd,
            hasNoCandidates: ProjectManagerPickerSupport.hasNoCandidates(userStore: userStore),
            onCreateManager: { showingCreateManager = true }
        )
    }

    private var descriptionCard: some View {
        ZStack(alignment: .topLeading) {
            TextEditor(text: $projectDescription)
                .accessibilityIdentifier("createProject.textEditor")
                .font(.system(size: 12))
                .frame(minHeight: 88)
                .scrollContentBackground(.hidden)
                .padding(10)
            if projectDescription.isEmpty {
                Text("Add notes, scope, key contacts or anything else the team should know about this project…")
                    .font(.system(size: 12))
                    .foregroundStyle(ProjectWorksRevampColors.placeholderInk)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 16)
                    .allowsHitTesting(false)
            }
        }
        .background(PPColor.card)
        .clipShape(RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
    }

    private var bottomCreateBar: some View {
        VStack(spacing: 8) {
            Button {
                createProject()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "folder.badge.plus")
                    Text("Create project")
                }
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
                .background(isFormValid && !isLoading ? ProjectWorksRevampColors.blueFill : ProjectWorksRevampColors.placeholderInk)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .accessibilityIdentifier("createProject.folderBadgePlus")
            .disabled(!isFormValid || isLoading)
            Text(isFormValid ? " " : "Fill the \(requiredFieldTotal) required fields to continue")
                .font(.system(size: 10))
                .foregroundStyle(ProjectWorksRevampColors.muted)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(
            // Owner 25 Nov: the page colour in light and dark mode (it was fixed white, a white band in dark mode).
            ProjectWorksRevampColors.canvas
                .shadow(color: .black.opacity(0.06), radius: 10, y: -2)
                .ignoresSafeArea(edges: .bottom)
        )
    }

    private func createFieldRow(
        icon: String,
        iconBg: Color,
        iconTint: Color,
        label: String,
        prompt: String,
        text: Binding<String>,
        fieldKey: String,
        required: Bool,
        autocapitalization: TextInputAutocapitalization = .never
    ) -> some View {
        HStack(alignment: .center, spacing: 12) {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(iconBg)
                .frame(width: 30, height: 30)
                .overlay(Image(systemName: icon).font(.system(size: 15, weight: .medium)).foregroundStyle(iconTint))
            VStack(alignment: .leading, spacing: 4) {
                Text(label)
                    .font(.system(size: 11))
                    .foregroundStyle(ProjectWorksRevampColors.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    
                    .accessibilityIdentifier("createProject.tap").onTapGesture { focusedFieldKey = fieldKey }
                TextField("", text: text, prompt: Text(prompt).foregroundStyle(ProjectWorksRevampColors.placeholderInk))
                    .accessibilityIdentifier("createProject.\(AccessibilityID.token(prompt))")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(ProjectWorksRevampColors.ink)
                    .textInputAutocapitalization(autocapitalization)
                    // A postcode is never autocorrected ("SW1X" must not become "Sw1×").
                    .autocorrectionDisabled(fieldKey == "postcode")
                    .keyboardType(fieldKey == "postcode" ? .asciiCapable : .default)
                    .textContentType(fieldKey == "postcode" ? .postalCode : nil)
                    .focused($focusedFieldKey, equals: fieldKey)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            if required {
                Image(systemName: hasMapPin && ["address1", "town", "postcode"].contains(fieldKey) ? "checkmark.circle.fill" : "asterisk")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(
                        hasMapPin && ["address1", "town", "postcode"].contains(fieldKey)
                            ? ProjectWorksRevampColors.activeGreen
                            : ProjectWorksRevampColors.requiredPillFg
                    )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        
        .accessibilityIdentifier("createProject.address1").onTapGesture { focusedFieldKey = fieldKey }
    }

    private func createProject() {
        guard let client = selectedClient else {
            errorMessage = "Please select a client"
            return
        }
        // RULEBOOK 1.31.0 §11 `jobManagerRequiredError`: a new job needs a manager (the rules refuse a create without one).
        if let managerError = CanonicalBusinessEngine.jobManagerRequiredError(managerIds: selectedManagers.map(\.firestoreDocumentId)) {
            errorMessage = managerError
            return
        }
        guard projectStartDate <= projectEndDate else {
            errorMessage = "End date must be on or after start date."
            return
        }
        isLoading = true
        errorMessage = nil

        let jobTypeEnum = projectWorksType.isEmpty ? .catA : jobTypeFromString(projectWorksType)
        let finalJobType = jobTypeEnum == .smallWorks ? .catA : jobTypeEnum
        let hasPin = pinLatitude != nil && pinLongitude != nil

        Task {
            let resolvedManagers = await ProjectManagerPickerSupport.resolveManagersForSave(
                selectedManagers,
                operativeStore: operativeStore
            )
            var project = Project(
                id: newJobId,
                jobNumber: projectJobNumber.trimmingCharacters(in: .whitespacesAndNewlines),
                siteName: projectSiteName.trimmingCharacters(in: .whitespacesAndNewlines),
                addressLine1: projectAddressLine1.trimmingCharacters(in: .whitespacesAndNewlines),
                addressLine2: projectAddressLine2.isEmpty ? nil : projectAddressLine2,
                townCity: projectTownCity.trimmingCharacters(in: .whitespacesAndNewlines),
                postcode: UKPostcodeText.display(projectPostcode),
                client: client,
                startDate: OrganizationRulebookContext.calendar.startOfDay(for: projectStartDate),
                endDate: OrganizationRulebookContext.calendar.startOfDay(for: projectEndDate),
                jobType: finalJobType,
                customJobType: projectWorksType.isEmpty ? nil : projectWorksType,
                manager: .custom,
                managerId: resolvedManagers.first?.id,
                managerIds: resolvedManagers.map(\.id),
                isLive: true,
                description: projectDescription.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : projectDescription,
                usesMapPinForLocation: hasPin,
                latitude: hasPin ? pinLatitude : nil,
                longitude: hasPin ? pinLongitude : nil
            )
            // The primary manager's name in the legacy `manager` label (web `managerLegacy`), never "Custom".
            project.managerName = resolvedManagers.first.map { $0.fullName.trimmingCharacters(in: .whitespacesAndNewlines) }
            do {
                try await projectStore.addProject(project)
                await MainActor.run {
                    isLoading = false
                    dismiss()
                    Feedback.saved(true)
                }
            } catch {
                await MainActor.run {
                    isLoading = false
                    errorMessage = (error as? RecordEditRefusedError)?.message
                        ?? "Failed to save project: \(error.localizedDescription). Please try again."
                    Feedback.saved(false)
                }
            }
        }
    }
}

#Preview {
    CreateProjectView()
        .environmentObject(ProjectStore())
        .environmentObject(OperativeStore())
        .environmentObject(NotificationService())
        .environmentObject(UserStore())
}
