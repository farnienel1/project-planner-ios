//
//  EditProjectView.swift
//  Project Planner
//
//  Edit project or small works with redesigned layout, address vs map pin (mutually exclusive).
//

import SwiftUI
import MapKit

enum EditLocationMode: String, CaseIterable, Identifiable {
    case addressFields = "Address"
    case mapPin = "Map pin"
    var id: String { rawValue }
}

struct EditProjectView: View {
    @EnvironmentObject var projectStore: ProjectStore
    @EnvironmentObject var operativeStore: OperativeStore
    @EnvironmentObject var userStore: UserStore
    @Environment(\.dismiss) private var dismiss

    let project: Project
    /// The job as the form opened with it: `project` follows the list while the form is open. Only what was changed from
    /// this copy is saved, so a colleague's change that arrives meanwhile stays (`updateProject` `editedFrom`).
    @State private var openedProject: Project

    @State private var projectJobNumber: String
    @State private var projectSiteName: String
    @State private var projectAddressLine1: String
    @State private var projectAddressLine2: String
    @State private var projectTownCity: String
    @State private var projectPostcode: String
    @State private var projectStartDate: Date
    @State private var projectEndDate: Date
    @State private var projectWorksType: String
    @State private var projectDescription: String
    @State private var selectedClient: Client?
    @State private var selectedManagers: [Manager]
    /// RULEBOOK 1.30.3 `jobManagerAssignments`: the former-manager note per stored manager (amber in the picker).
    @State private var formerManagerNotes: [UUID: String] = [:]

    @State private var locationMode: EditLocationMode
    @State private var pinLatitude: Double?
    @State private var pinLongitude: Double?
    @State private var showingMapPinPicker = false
    @State private var showingQuickAddressForm = false

    // Backup so we can restore address when the user toggles to "Map pin"
    // but never actually drops a pin.
    @State private var addressBackupLine1: String = ""
    @State private var addressBackupLine2: String = ""
    @State private var addressBackupTownCity: String = ""
    @State private var addressBackupPostcode: String = ""

    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var showingCreateClient = false
    @State private var showingCreateJobType = false
    @State private var showingCreateManager = false
    @State private var managersHydratedFromRoster = false
    @State private var managersUserEdited = false
    @State private var editBaseline: EditProjectSnapshot?

    private var screenTitle: String {
        project.isSmallWorksDocument ? "Edit small work" : "Edit project"
    }

    private var heroGradient: LinearGradient {
        LinearGradient(
            colors: [
                ProjectWorksRevampColors.blue,
                ProjectWorksRevampColors.blueLight
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    init(project: Project) {
        self.project = project
        _openedProject = State(initialValue: project)
        _projectJobNumber = State(initialValue: project.jobNumber)
        _projectSiteName = State(initialValue: project.siteName)
        _projectAddressLine1 = State(initialValue: project.addressLine1)
        _projectAddressLine2 = State(initialValue: project.addressLine2 ?? "")
        _projectTownCity = State(initialValue: project.townCity)
        // Display only: a stored "Sw1× 9Hr" reads "SW1X 9HR"; it is written only when this form is saved.
        _projectPostcode = State(initialValue: UKPostcodeText.display(project.postcode))
        _addressBackupLine1 = State(initialValue: project.addressLine1)
        _addressBackupLine2 = State(initialValue: project.addressLine2 ?? "")
        _addressBackupTownCity = State(initialValue: project.townCity)
        _addressBackupPostcode = State(initialValue: UKPostcodeText.display(project.postcode))
        _projectStartDate = State(initialValue: project.startDate)
        _projectEndDate = State(initialValue: project.endDate)
        _projectDescription = State(initialValue: project.description ?? "")
        _selectedClient = State(initialValue: project.client)
        _locationMode = State(initialValue: project.usesMapPinForLocation ? .mapPin : .addressFields)
        _pinLatitude = State(initialValue: project.latitude)
        _pinLongitude = State(initialValue: project.longitude)

        let worksType: String = project.customJobType ?? {
            switch project.jobType {
            case .smallWorks: return "Small Works"
            case .maintenance: return "Maintenance"
            case .catA: return "CAT A"
            case .catB: return "CAT B"
            }
        }()
        _projectWorksType = State(initialValue: worksType)
        // The stored ids, kept as stored until `hydrateManagersIfNeeded` reads them through `jobManagerAssignments`.
        // No name or email is made up for them: an empty email never resolves to a manager row on save.
        _selectedManagers = State(initialValue: project.allAssignedManagerIds.map { id in
            Manager(id: id, firstName: "", lastName: "", email: "", mobileNumber: "")
        })
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    heroHeader

                    sectionLabel("Project")
                    projectFieldsCard

                    sectionLabel("Location")
                    Picker("", selection: $locationMode) {
                        ForEach(EditLocationMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .accessibilityIdentifier("editProject.picker")
                    .pickerStyle(.segmented)
                    .onChange(of: locationMode) { _, newValue in
                        applyMutualExclusion(for: newValue)
                    }

                    if locationMode == .addressFields {
                        addressFieldsCard
                    } else {
                        mapPinLocationCard
                    }

                    sectionLabel("Timeline")
                    timelineCard

                    durationBanner

                    sectionLabel("Classification")
                    classificationCard

                    sectionLabel("Team")
                    teamCard

                    sectionLabel("Description · Optional")
                    TextEditor(text: $projectDescription)
                        .accessibilityIdentifier("editProject.textEditor")
                        .frame(minHeight: 100)
                        .padding(12)
                        .background(PPColor.card)
                        .clipShape(RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
                        .overlay(alignment: .topLeading) {
                            if projectDescription.isEmpty {
                                Text("Add notes, scope, key contacts…")
                                    .foregroundStyle(ProjectWorksRevampColors.placeholderInk)
                                    .font(.system(size: 12))
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 18)
                                    .allowsHitTesting(false)
                            }
                        }

                    if let errorMessage {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 28)
            }
            .background(PPColor.page.ignoresSafeArea())
            .navigationTitle(screenTitle)
            .navigationBarTitleDisplayMode(.inline)
            .ppNavyNavigationBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .accessibilityIdentifier("editProject.cancel")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(PPColor.onNavyFill)
                        .clipShape(Capsule())
                        .overlay(Capsule().stroke(PPColor.onNavyStroke, lineWidth: 0.5))
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { saveProject() }
                        .accessibilityIdentifier("editProject.save")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 7)
                        .background(canSaveEdits ? PPColor.brand : ProjectWorksRevampColors.placeholderInk)
                        .clipShape(Capsule())
                        .disabled(!canSaveEdits)
                }
            }
            .onAppear {
                hydrateManagersIfNeeded()
            }
            .onChange(of: operativeStore.allManagers.map(\.id)) { _, _ in
                hydrateManagersIfNeeded()
            }
            .onChange(of: userStore.organizationUsers.map(\.id)) { _, _ in
                hydrateManagersIfNeeded()
            }
            .sheet(isPresented: $showingCreateClient) {
                CreateClientView()
                    .environmentObject(projectStore)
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
            .sheet(isPresented: $showingQuickAddressForm) {
                quickAddressFormSheet
            }
        }
    }

    private var defaultMapCoordinate: CLLocationCoordinate2D {
        if let la = pinLatitude, let lo = pinLongitude {
            return CLLocationCoordinate2D(latitude: la, longitude: lo)
        }
        return CLLocationCoordinate2D(latitude: 51.5074, longitude: -0.1278)
    }

    private func applyMutualExclusion(for mode: EditLocationMode) {
        let hadPin = pinLatitude != nil && pinLongitude != nil

        switch mode {
        case .addressFields:
            // If the user never actually set a pin, restore the address they had typed.
            // If a pin was set, address should remain cleared to avoid ambiguity.
            pinLatitude = nil
            pinLongitude = nil

            if !hadPin {
                projectAddressLine1 = addressBackupLine1
                projectAddressLine2 = addressBackupLine2
                projectTownCity = addressBackupTownCity
                projectPostcode = addressBackupPostcode
            }
        case .mapPin:
            // Backup typed address before clearing it (in case they back out without selecting a pin).
            addressBackupLine1 = projectAddressLine1
            addressBackupLine2 = projectAddressLine2
            addressBackupTownCity = projectTownCity
            addressBackupPostcode = projectPostcode

            projectAddressLine1 = ""
            projectAddressLine2 = ""
            projectTownCity = ""
            projectPostcode = ""
        }
    }

    private var heroHeader: some View {
        VStack(spacing: 12) {
            PPIconTile(
                symbol: project.isSmallWorksDocument ? "hammer.fill" : "folder.fill",
                family: project.isSmallWorksDocument ? PPFamily.trade : PPFamily.sites,
                size: 64,
                lifted: true
            )
            HStack(spacing: 8) {
                Text(projectJobNumber)
                    .font(.system(.title3, design: .rounded))
                    .fontWeight(.bold)
                    .foregroundStyle(.primary)
                if !projectWorksType.isEmpty {
                    Text(projectWorksType.uppercased())
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(ProjectWorksRevampColors.jobTypePillInk)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(ProjectWorksRevampColors.jobTypePillBg)
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                }
            }
            Text("Update details, dates and team")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(18)
        .background(PPColor.card, in: RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
    }

    private func sectionLabel(_ title: String) -> some View {
        Text(title.uppercased())
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.secondary)
            .tracking(0.8)
            .padding(.leading, 4)
    }

    private var projectFieldsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Project reference")
                .font(.system(size: 11))
                .foregroundStyle(ProjectWorksRevampColors.muted)
            TextField("Project reference", text: $projectJobNumber)
                .accessibilityIdentifier("editProject.projectReference")
                .font(.system(size: 13, weight: .medium))
            Divider().overlay(ProjectWorksRevampColors.border)
            Text("Project name")
                .font(.system(size: 11))
                .foregroundStyle(ProjectWorksRevampColors.muted)
            TextField("Project name", text: $projectSiteName)
                .accessibilityIdentifier("editProject.projectName")
                .font(.system(size: 13, weight: .medium))
        }
        .padding(14)
        .background(PPColor.card)
        .clipShape(RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
    }

    /// The postcode as typed: an x look-alike (such as ×) becomes x and letters upper case.
    private var postcodeBinding: Binding<String> {
        Binding(get: { projectPostcode }, set: { projectPostcode = UKPostcodeText.inputValue($0) })
    }

    private var addressFieldsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("Address line 1", text: $projectAddressLine1)
                .accessibilityIdentifier("editProject.addressLine1")
            TextField("Address line 2 (optional)", text: $projectAddressLine2)
                .accessibilityIdentifier("editProject.addressLine2Optional")
            TextField("Town / City", text: $projectTownCity)
                .accessibilityIdentifier("editProject.townCity")
            TextField("Postcode", text: postcodeBinding)
                .accessibilityIdentifier("editProject.postcode")
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
                .keyboardType(.asciiCapable)
                .textContentType(.postalCode)
        }
        .textFieldStyle(.roundedBorder)
        .padding(14)
        .background(PPColor.card)
        .clipShape(RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
    }

    private var mapPinLocationCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let la = pinLatitude, let lo = pinLongitude {
                Text(String(format: "Pinned at %.5f, %.5f", la, lo))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(ProjectWorksRevampColors.ink)
            } else {
                Text("No pin set yet")
                    .font(.system(size: 13))
                    .foregroundStyle(ProjectWorksRevampColors.muted)
            }
            Button {
                showingMapPinPicker = true
            } label: {
                HStack {
                    Image(systemName: "map")
                        .foregroundStyle(ProjectWorksRevampColors.muted)
                    Text("Set pin on map")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(ProjectWorksRevampColors.ink)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(ProjectWorksRevampColors.placeholderInk)
                }
                .padding(.vertical, 10)
            }
            .accessibilityIdentifier("editProject.map")
            .buttonStyle(.plain)
            Divider().overlay(ProjectWorksRevampColors.border)
            Button {
                showingQuickAddressForm = true
            } label: {
                HStack {
                    Image(systemName: "text.justify.left")
                        .foregroundStyle(ProjectWorksRevampColors.blue)
                    Text("Set address")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(ProjectWorksRevampColors.blue)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(ProjectWorksRevampColors.placeholderInk)
                }
                .padding(.vertical, 10)
            }
            .accessibilityIdentifier("editProject.textJustifyLeft")
            .buttonStyle(.plain)
        }
        .padding(14)
        .background(PPColor.card)
        .clipShape(RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
    }

    private var timelineCard: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Start date")
                    .font(.system(size: 11))
                    .foregroundStyle(ProjectWorksRevampColors.muted)
                Spacer()
                DatePicker("", selection: $projectStartDate, displayedComponents: .date)
                    .closesCalendarOnDayPick(projectStartDate)
                    .environment(\.timeZone, OrganizationRulebookContext.timeZone)
                    .accessibilityIdentifier("editProject.datePicker")
                    .labelsHidden()
            }
            .padding(.vertical, 12)
            .padding(.horizontal, 14)
            Divider().overlay(ProjectWorksRevampColors.border)
            HStack {
                Text("End date")
                    .font(.system(size: 11))
                    .foregroundStyle(ProjectWorksRevampColors.muted)
                Spacer()
                DatePicker("", selection: $projectEndDate, displayedComponents: .date)
                    .closesCalendarOnDayPick(projectEndDate)
                    .environment(\.timeZone, OrganizationRulebookContext.timeZone)
                    .accessibilityIdentifier("editProject.datePicker2")
                    .labelsHidden()
            }
            .padding(.vertical, 12)
            .padding(.horizontal, 14)
        }
        .background(PPColor.card)
        .clipShape(RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
    }

    private var durationBanner: some View {
        let comps = OrganizationRulebookContext.calendar.dateComponents([.month, .day], from: projectStartDate, to: projectEndDate)
        let months = comps.month ?? 0
        let days = comps.day ?? 0
        return HStack(spacing: 8) {
            Image(systemName: "clock")
                .foregroundStyle(ProjectWorksRevampColors.blue)
            Text("Project duration: \(months) months, \(days) days")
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
                Text(selectedClient?.name ?? "Select client")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(ProjectWorksRevampColors.ink)
            }
            Spacer()
            Menu {
                ForEach(projectStore.clients, id: \.id) { c in
                    Button(c.name) { selectedClient = c }
                        .accessibilityIdentifier("editProject.row.\(c.id)")
                }
                Button("Create client…") { showingCreateClient = true }
                    .accessibilityIdentifier("editProject.createClient2")
            } label: {
                Image(systemName: "chevron.down")
                    .foregroundStyle(ProjectWorksRevampColors.muted)
            }
                .accessibilityLabel("Choose client")
                .accessibilityIdentifier("editProject.createClient")
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 14)
    }

    private var jobTypeMenuRow: some View {
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(ProjectWorksRevampColors.jobTypePillBg)
                .frame(width: 30, height: 30)
                .overlay(Image(systemName: "square.grid.2x2.fill").foregroundStyle(Color(red: 0.325, green: 0.29, blue: 0.718)))
            VStack(alignment: .leading, spacing: 2) {
                Text("Job type")
                    .font(.system(size: 11))
                    .foregroundStyle(ProjectWorksRevampColors.muted)
                Text(projectWorksType.isEmpty ? "Select type" : projectWorksType)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(ProjectWorksRevampColors.ink)
            }
            Spacer()
            Menu {
                ForEach(projectStore.jobTypes.sorted(), id: \.self) { jt in
                    Button(jt) { projectWorksType = jt }
                        .accessibilityIdentifier("editProject.row.\(jt).\(AccessibilityID.token(jt))")
                }
                Button("Manage job types…") { showingCreateJobType = true }
                    .accessibilityIdentifier("editProject.manageJobTypes2")
            } label: {
                Image(systemName: "chevron.down")
                    .foregroundStyle(ProjectWorksRevampColors.muted)
            }
                .accessibilityLabel("Choose job type")
                .accessibilityIdentifier("editProject.manageJobTypes")
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 14)
    }

    /// RULEBOOK 1.10.0 §16: only someone who may change the manager list (`canChangeJobManagers`) gets the picker; a
    /// manager editing the details of a job they manage sees the managers read-only (the save leaves them as stored).
    @ViewBuilder
    private var teamCard: some View {
        if userStore.canChangeJobManagers(kind: project.jobKind) {
            ProjectAssignedManagersEditor(
                selectedManagers: $selectedManagers,
                availableManagersToAdd: availableManagersToAdd,
                formerNotes: formerManagerNotes,
                hasNoCandidates: ProjectManagerPickerSupport.hasNoCandidates(userStore: userStore),
                onCreateManager: { showingCreateManager = true },
                onEdited: { managersUserEdited = true }
            )
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Text("Managers")
                    .font(.subheadline.weight(.semibold))
                Text(selectedManagers.isEmpty ? "No managers assigned" : selectedManagers.map(readOnlyManagerLabel).joined(separator: ", "))
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                Text("Only an admin, or a manager with the \(project.isSmallWorksDocument ? "Small works" : "Projects") permission, can change a job's managers.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 12)
            .padding(.horizontal, 14)
            .accessibilityIdentifier("editProject.managersReadOnly")
        }
    }

    /// A manager in the read-only list: their name, with the former-manager note when the rulebook gives one.
    private func readOnlyManagerLabel(_ manager: Manager) -> String {
        let name = manager.fullName.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = name.isEmpty ? "Assigned manager" : name
        guard let note = formerManagerNotes[manager.id] else { return label }
        return "\(label) (\(note))"
    }

    private var availableManagersToAdd: [Manager] {
        ProjectManagerPickerSupport.availableManagers(
            operativeStore: operativeStore,
            userStore: userStore,
            excluding: selectedManagers
        )
    }

    private var quickAddressFormSheet: some View {
        NavigationStack {
            Form {
                TextField("Address line 1", text: $projectAddressLine1)
                    .accessibilityIdentifier("editProject.addressLine12")
                TextField("Address line 2 (optional)", text: $projectAddressLine2)
                    .accessibilityIdentifier("editProject.addressLine2Optional2")
                TextField("Town / City", text: $projectTownCity)
                    .accessibilityIdentifier("editProject.townCity2")
                TextField("Postcode", text: postcodeBinding)
                    .accessibilityIdentifier("editProject.postcode2")
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .keyboardType(.asciiCapable)
                    .textContentType(.postalCode)
            }
            .scrollContentBackground(.hidden)
            .background(PPColor.page.ignoresSafeArea())
            .navigationTitle("Set address")
            .navigationBarTitleDisplayMode(.inline)
            .ppNavyNavigationBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showingQuickAddressForm = false }
                        .accessibilityIdentifier("editProject.cancel2")
                        .foregroundStyle(.white)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { showingQuickAddressForm = false }
                        .accessibilityIdentifier("editProject.save2")
                        .fontWeight(.semibold)
                        .foregroundStyle(.white)
                }
            }
        }
    }

    private func jobTypeFromString(_ type: String) -> JobType {
        switch type.lowercased() {
        case "small works", "smallworks": return .smallWorks
        case "maintenance": return .maintenance
        case "cat a", "cata": return .catA
        case "cat b", "catb": return .catB
        default:
            if projectStore.jobTypes.contains(type) { return .catA }
            return .catA
        }
    }

    private var isFormValid: Bool {
        guard !projectJobNumber.isEmpty, !projectSiteName.isEmpty, selectedClient != nil else { return false }
        if locationMode == .mapPin {
            return pinLatitude != nil && pinLongitude != nil
        }
        return !projectAddressLine1.isEmpty && !projectTownCity.isEmpty && !projectPostcode.isEmpty
    }

    private var canSaveEdits: Bool {
        isFormValid && hasUnsavedChanges && !isLoading
    }

    private var hasUnsavedChanges: Bool {
        guard let editBaseline else { return false }
        return currentSnapshot != editBaseline
    }

    private var currentSnapshot: EditProjectSnapshot {
        EditProjectSnapshot(
            jobNumber: projectJobNumber,
            siteName: projectSiteName,
            addressLine1: projectAddressLine1,
            addressLine2: projectAddressLine2,
            townCity: projectTownCity,
            postcode: UKPostcodeText.display(projectPostcode),
            startDate: projectStartDate,
            endDate: projectEndDate,
            worksType: projectWorksType,
            description: projectDescription,
            clientId: selectedClient?.id,
            managerIds: selectedManagers.map(\.id),
            locationMode: locationMode.rawValue,
            pinLatitude: pinLatitude,
            pinLongitude: pinLongitude
        )
    }

    private func saveProject() {
        guard let client = selectedClient else {
            errorMessage = "Please select a client"
            return
        }
        isLoading = true
        errorMessage = nil

        let mappedWorksType = jobTypeFromString(projectWorksType)
        let finalJobType: JobType = {
            if project.isSmallWorksDocument { return .smallWorks }
            if projectWorksType.isEmpty { return .catA }
            return mappedWorksType == .smallWorks ? .catA : mappedWorksType
        }()
        let form = currentSnapshot
        let opened = openedProject
        // Nothing changed in the form, and a colleague changed the job meanwhile: nothing to save, the list keeps theirs.
        if form == editBaseline, project != opened {
            isLoading = false
            dismiss()
            Feedback.saved(true)
            return
        }

        Task {
            // Managers already stored on the job keep their stored ids, resolved or not (never a new manager row).
            let resolvedManagers = await ProjectManagerPickerSupport.resolveManagersForSave(
                selectedManagers,
                keepingStored: Set(opened.allAssignedManagerIds),
                operativeStore: operativeStore
            )
            var updatedProject = Self.editedJob(
                from: opened,
                form: form,
                client: client,
                jobType: finalJobType,
                managers: resolvedManagers
            )
            updatedProject.updatedAt = Date()
            projectStore.errorMessage = nil
            let saved = await projectStore.updateProject(updatedProject, editedFrom: opened)
            await MainActor.run {
                isLoading = false
                // A failed cloud save is shown, never closed over silently (launch data audit #10).
                if saved {
                    dismiss()
                } else {
                    errorMessage = projectStore.editNotSavedMessage(updatedProject)
                }
                Feedback.saved(saved)
            }
        }
    }

    /// The job as an edit saves it, diffed against `project` by the save (only changed fields are written). The job
    /// number is trimmed as on create. The legacy `manager` label is kept as read, so it is not sent and a name web
    /// stored there is never overwritten with "Custom". The stored document and manager ids are carried over, so every
    /// manager already on the job is written back in its stored spelling (`managerUserIds` is recomputed by the save).
    static func editedJob(
        from project: Project,
        form: EditProjectSnapshot,
        client: Client,
        jobType: JobType,
        managers: [Manager]
    ) -> Project {
        let usesPin = form.locationMode == EditLocationMode.mapPin.rawValue
        var job = Project(
            id: project.id,
            jobNumber: form.jobNumber.trimmingCharacters(in: .whitespacesAndNewlines),
            siteName: form.siteName,
            addressLine1: form.addressLine1,
            addressLine2: form.addressLine2.isEmpty ? nil : form.addressLine2,
            townCity: form.townCity,
            postcode: form.postcode,
            client: client,
            startDate: savedDay(form.startDate, opened: project.startDate),
            endDate: savedDay(form.endDate, opened: project.endDate),
            jobType: jobType,
            customJobType: form.worksType.isEmpty ? nil : form.worksType,
            manager: project.manager,
            managerId: managers.first?.id,
            managerIds: managers.map(\.id),
            isLive: project.isLive,
            description: form.description.isEmpty ? nil : form.description,
            notes: project.notes,
            hiddenOperativeUserIds: project.hiddenOperativeUserIds,
            usesMapPinForLocation: usesPin,
            latitude: usesPin ? form.pinLatitude : nil,
            longitude: usesPin ? form.pinLongitude : nil
        )
        job.createdAt = project.createdAt
        // The edit stays in the collection the job was read from (never routed by the picker type).
        job.sourceCollection = project.sourceCollection
        job.firestoreDocumentId = project.firestoreDocumentId
        job.storedManagerIds = project.storedManagerIds
        // The stored `manager` label (a name web wrote) is kept as read, never rewritten or removed by an edit.
        job.managerName = project.managerName
        return job
    }

    /// The day left as it was stays exactly as stored (nothing is written); another day is the company's midnight.
    static func savedDay(_ picked: Date, opened: Date) -> Date {
        let calendar = OrganizationRulebookContext.calendar
        return calendar.isDate(picked, inSameDayAs: opened) ? opened : calendar.startOfDay(for: picked)
    }

    private func hydrateManagersIfNeeded() {
        let rows = ProjectManagerPickerSupport.assignedManagers(
            for: openedProject,
            operativeStore: operativeStore,
            userStore: userStore
        )
        var notes: [UUID: String] = [:]
        for row in rows { if let note = row.note { notes[row.manager.id] = note } }
        formerManagerNotes = notes
        if !managersUserEdited {
            selectedManagers = rows.map(\.manager)
        }
        if editBaseline == nil {
            editBaseline = currentSnapshot
        }
    }
}

struct EditProjectSnapshot: Equatable {
    var jobNumber: String
    var siteName: String
    var addressLine1: String
    var addressLine2: String
    var townCity: String
    var postcode: String
    var startDate: Date
    var endDate: Date
    var worksType: String
    var description: String
    var clientId: UUID?
    var managerIds: [UUID]
    var locationMode: String
    var pinLatitude: Double?
    var pinLongitude: Double?
}
