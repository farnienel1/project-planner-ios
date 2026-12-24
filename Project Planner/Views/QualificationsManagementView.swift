//
//  QualificationsManagementView.swift
//  Project Planner
//
//  Created by Assistant on 23/10/2025.
//

import SwiftUI

private enum QualificationsHubMode: String, CaseIterable, Identifiable {
    case organisation
    case mine

    var id: String { rawValue }

    var title: String {
        switch self {
        case .organisation: return "Organisation Qualifications"
        case .mine: return "My Qualifications"
        }
    }
}

struct QualificationsManagementView: View {
    @EnvironmentObject var operativeStore: OperativeStore
    @EnvironmentObject var userStore: UserStore
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    @EnvironmentObject var notificationService: NotificationService
    @Environment(\.dismiss) private var dismiss

    @State private var mode: QualificationsHubMode = .organisation
    @State private var showingAddQualification = false
    @State private var qualificationToEdit: Qualification?
    @State private var myOperative: Operative?
    @State private var isResolvingMyProfile = false
    @State private var myProfileError: String?

    private var canManageOrganisation: Bool {
        // UI-only gate. Org catalogue + My Qualifications data are independent of this flag.
        userStore.canManageOrganisationQualifications()
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    qualificationsHeaderTitle

                    if canManageOrganisation {
                        Picker("Qualifications", selection: $mode) {
                            ForEach(QualificationsHubMode.allCases) { tab in
                                Text(tab.title).tag(tab)
                            }
                        }
                        .accessibilityIdentifier("qualificationsManagement.qualifications")
                        .pickerStyle(.segmented)
                        .padding(.top, 16)
                    }
                }
                .padding(.horizontal, PPMetrics.screenGutter)
                .padding(.top, 12)
                .padding(.bottom, PPMetrics.headerBottomPadding)
                .frame(maxWidth: .infinity, alignment: .leading)
                .ppNavyHeader()

                Group {
                    if canManageOrganisation && mode == .organisation {
                        organisationQualificationsContent
                    } else {
                        myQualificationsContent
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .modifier(QualificationsContentSheet())
            }
            .background(PPColor.page.ignoresSafeArea())
            .navigationTitle("Qualifications")
            .navigationBarTitleDisplayMode(.inline)
            .ppNavyNavigationBar()
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button(action: { dismiss() }) {
                        Image(systemName: "xmark")
                    }
                        .buttonStyle(PPOnNavyCircleButtonStyle(size: 36))
                        .accessibilityIdentifier("qualificationsManagement.close")
                }

                if canManageOrganisation && mode == .organisation {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button("Add") {
                            showingAddQualification = true
                        }
                            .fontWeight(.semibold)
                            .foregroundStyle(.white)
                            .accessibilityIdentifier("qualificationsManagement.add")
                    }
                }
            }
            .sheet(isPresented: $showingAddQualification) {
                NavigationStack {
                    AddQualificationView()
                        .environmentObject(operativeStore)
                }
            }
            .sheet(item: $qualificationToEdit) { qualification in
                NavigationStack {
                    EditOrganisationQualificationView(qualification: qualification)
                        .environmentObject(operativeStore)
                }
            }
            .task {
                if !canManageOrganisation {
                    mode = .mine
                }
                await resolveMyOperativeIfNeeded()
            }
            .onChange(of: mode) { _, newMode in
                if newMode == .mine {
                    Task { await resolveMyOperativeIfNeeded() }
                }
            }
        }
    }

    /// Navy header title. Shows the organisation template count already loaded in `operativeStore.qualifications`.
    @ViewBuilder
    private var qualificationsHeaderTitle: some View {
        if canManageOrganisation && mode == .organisation {
            let count = operativeStore.qualifications.count
            PPOverviewTitle(
                eyebrow: "Organisation qualifications",
                count: "\(count)",
                countLabel: count == 1 ? "template" : "templates"
            )
        } else {
            PPNavyPageTitle(eyebrow: "Qualifications", title: "My Qualifications")
        }
    }

    @ViewBuilder
    private var organisationQualificationsContent: some View {
        if operativeStore.qualifications.isEmpty {
            VStack(spacing: 0) {
                VStack(spacing: 16) {
                    PPIconTile(symbol: "graduationcap.fill", family: .people, size: PPMetrics.quickActionIcon, lifted: true)

                    Text("No Qualifications Added Yet")
                        .font(.system(.title2, design: .rounded))
                        .fontWeight(.bold)
                        .multilineTextAlignment(.center)

                    Text("Add organisation qualification templates. Staff can then assign them on My Qualifications, with their own expiry dates and certificates.")
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)

                    Button("Create New Qualification") {
                        showingAddQualification = true
                    }
                    .accessibilityIdentifier("qualificationsManagement.createNewQualification")
                    .ppProminentCapsule()
                    .padding(.top, 4)
                }
                .padding(20)
                .frame(maxWidth: .infinity)
                .background(PPColor.card, in: RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
                .padding(.horizontal, PPMetrics.screenGutter)
                .padding(.top, 20)

                Spacer(minLength: 0)
            }
        } else {
            QualificationLibraryBrowser(
                items: operativeStore.qualifications,
                activeId: qualificationToEdit?.id,
                onSelect: { qualificationToEdit = $0 }
            )
        }
    }

    @ViewBuilder
    private var myQualificationsContent: some View {
        if let myOperative {
            OperativeQualificationsEditorView(
                operative: myOperative,
                title: "My Qualifications",
                canEditAssignments: true,
                presentation: .myQualifications,
                usesOwnNavigationStack: false
            )
            .environmentObject(operativeStore)
            .environmentObject(firebaseBackend)
            .environmentObject(notificationService)
            .environmentObject(userStore)
        } else if isResolvingMyProfile {
            ProgressView("Loading your qualifications…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView(
                "Profile not linked",
                systemImage: "person.crop.circle.badge.questionmark",
                description: Text(myProfileError ?? "Could not find a staff profile for your account. Ask an admin to check your email matches your operative record.")
            )
        }
    }

    @MainActor
    private func resolveMyOperativeIfNeeded() async {
        guard myOperative == nil, !isResolvingMyProfile else { return }
        guard let user = userStore.currentUser else {
            myProfileError = "You are not signed in."
            return
        }
        isResolvingMyProfile = true
        defer { isResolvingMyProfile = false }

        if let existing = operativeMatching(email: user.email) {
            myOperative = existing
            return
        }

        if let created = await userStore.ensureOperativeProfileForAppUser(user, operativeStore: operativeStore) {
            myOperative = created
        } else {
            myProfileError = userStore.operativeProfileLinkError
                ?? "Could not create a linked profile for your qualifications. Check your account email and try again."
        }
    }

    private func operativeMatching(email: String) -> Operative? {
        let e = email.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return CanonicalBusinessEngine.preferredOperativeRow(operativeStore.allOperatives.filter {
            $0.email.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) == e
        })
    }
}

struct AddQualificationView: View {
    @EnvironmentObject var operativeStore: OperativeStore
    @Environment(\.dismiss) private var dismiss

    @State private var qualificationName = ""
    @State private var isLoading = false
    @State private var errorMessage: String?

    var body: some View {
        Form {
            Section("Qualification Details") {
                TextField("Qualification Name", text: $qualificationName)
                    .accessibilityIdentifier("addQualification.qualificationName")
                    .textInputAutocapitalization(.words)

                Text("Expiration dates and certificates are set when someone assigns this qualification on My Qualifications.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            if let errorMessage = errorMessage {
                Section {
                    Text(errorMessage)
                        .foregroundStyle(PPColor.danger)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(PPColor.page.ignoresSafeArea())
        .navigationTitle("Add Qualification")
        .navigationBarTitleDisplayMode(.inline)
        .ppNavyNavigationBar()
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                Button("Cancel") {
                    dismiss()
                }
                    .foregroundStyle(.white)
                    .accessibilityIdentifier("addQualification.cancel")
            }

            ToolbarItem(placement: .navigationBarTrailing) {
                Button("Save") {
                    saveQualification()
                }
                .accessibilityIdentifier("addQualification.save")
                .disabled(!isFormValid || isLoading)
                .fontWeight(.semibold)
                .foregroundStyle(isFormValid && !isLoading ? Color.white : PPColor.onNavySecondary)
            }
        }
    }

    private var isFormValid: Bool {
        !qualificationName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func saveQualification() {
        guard isFormValid, !isLoading else { return }
        isLoading = true
        errorMessage = nil

        let trimmedName = qualificationName.trimmingCharacters(in: .whitespacesAndNewlines)
        if operativeStore.qualifications.contains(where: {
            $0.name.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(trimmedName) == .orderedSame
        }) {
            errorMessage = "A qualification with this name already exists."
            isLoading = false
            return
        }

        let qualification = Qualification(
            name: trimmedName,
            hasEndDate: false,
            endDate: nil
        )

        Task { @MainActor in
            await operativeStore.addQualification(qualification)
            isLoading = false
            dismiss()
            // Local result: the catalogue write reports no failure back to this screen.
            Feedback.saved(true)
        }
    }
}

struct EditOrganisationQualificationView: View {
    @EnvironmentObject var operativeStore: OperativeStore
    @Environment(\.dismiss) private var dismiss

    let qualification: Qualification

    @State private var qualificationName: String
    @State private var isLoading = false
    @State private var isDeleting = false
    @State private var errorMessage: String?
    @State private var showingDeleteConfirm = false

    init(qualification: Qualification) {
        self.qualification = qualification
        _qualificationName = State(initialValue: qualification.name)
    }

    private var trimmedName: String {
        qualificationName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var hasChanges: Bool {
        trimmedName.caseInsensitiveCompare(qualification.name.trimmingCharacters(in: .whitespacesAndNewlines)) != .orderedSame
            || trimmedName != qualification.name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canSave: Bool {
        !trimmedName.isEmpty && hasChanges && !isLoading && !isDeleting
    }

    var body: some View {
        Form {
            Section("Qualification") {
                TextField("Name", text: $qualificationName)
                    .accessibilityIdentifier("editOrganisationQualification.name")
                    .textInputAutocapitalization(.words)
                let detail = [qualification.section, qualification.awardingBody, qualification.code]
                    .compactMap { value -> String? in
                        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        return trimmed.isEmpty ? nil : trimmed
                    }
                    .joined(separator: " · ")
                if !detail.isEmpty {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                Button(role: .destructive) {
                    showingDeleteConfirm = true
                } label: {
                    if isDeleting {
                        ProgressView()
                    } else {
                        Text("Delete Qualification")
                    }
                }
                .accessibilityIdentifier("editOrganisationQualification.deleteQualification")
                .disabled(isLoading || isDeleting)
            } footer: {
                Text("Deleting removes this template from the organisation list. Existing assignments on staff profiles are not automatically removed.")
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
        .navigationTitle("Edit Qualification")
        .navigationBarTitleDisplayMode(.inline)
        .ppNavyNavigationBar()
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
                    .foregroundStyle(.white)
                    .accessibilityIdentifier("editOrganisationQualification.cancel")
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(isLoading ? "Saving…" : "Save") {
                    Task { await saveChanges() }
                }
                .accessibilityIdentifier("editOrganisationQualification.saving")
                .disabled(!canSave)
                .foregroundStyle(canSave ? Color.white : PPColor.onNavySecondary)
                .fontWeight(canSave ? .semibold : .regular)
            }
        }
        .confirmationDialog(
            "Delete “\(qualification.name)”?",
            isPresented: $showingDeleteConfirm,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                Task { await deleteQualification() }
            }
                .accessibilityIdentifier("editOrganisationQualification.delete")
            Button("Cancel", role: .cancel) {}
                .accessibilityIdentifier("editOrganisationQualification.cancel2")
        } message: {
            Text("This cannot be undone.")
        }
    }

    @MainActor
    private func saveChanges() async {
        guard canSave else { return }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        if operativeStore.qualifications.contains(where: {
            $0.id != qualification.id
                && $0.name.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(trimmedName) == .orderedSame
        }) {
            errorMessage = "A qualification with this name already exists."
            return
        }

        var updated = qualification
        updated.name = trimmedName
        updated.updatedAt = Date()
        await operativeStore.updateQualification(updated)
        dismiss()
        // Local result: the catalogue write reports no failure back to this screen.
        Feedback.saved(true)
    }

    @MainActor
    private func deleteQualification() async {
        isDeleting = true
        errorMessage = nil
        defer { isDeleting = false }
        await operativeStore.deleteQualification(qualification)
        dismiss()
        // Local result: the catalogue write reports no failure back to this screen.
        Feedback.saved(true)
    }
}

/// Light rounded sheet under the navy header (Home's content sheet, sized for a List or Form).
private struct QualificationsContentSheet: ViewModifier {
    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .padding(.top, 8)
            .background(PPColor.page)
            .clipShape(
                UnevenRoundedRectangle(
                    topLeadingRadius: PPMetrics.contentCornerRadius,
                    topTrailingRadius: PPMetrics.contentCornerRadius,
                    style: .continuous
                )
            )
            .padding(.top, -PPMetrics.contentOverlap)
    }
}

#Preview {
    QualificationsManagementView()
        .environmentObject(OperativeStore())
        .environmentObject(UserStore())
        .environmentObject(FirebaseBackend())
        .environmentObject(NotificationService())
}
