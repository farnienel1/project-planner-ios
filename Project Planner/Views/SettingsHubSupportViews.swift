//
//  SettingsHubSupportViews.swift
//  Project Planner
//
//  Detail screens for the two-layer settings hub (see DesignReference/project_planner_settings_two_layers.html).
//

import SwiftUI
import FirebaseAuth
import UIKit

// MARK: - Profile (read-only + account actions)

private struct SettingsProfileSheetsModifier: ViewModifier {
    @Binding var showingManualLinkSheet: Bool
    @Binding var manualLinkOrganizationId: String
    @Binding var isLinking: Bool
    @Binding var linkError: String?
    @Binding var showingProfilePhotoSourcePicker: Bool
    @Binding var profilePhotoPickerSource: UIImagePickerController.SourceType
    @Binding var showingProfileImagePicker: Bool
    @Binding var pickedProfileImage: UIImage?
    @Binding var profilePhotoUploadMessage: String?
    let onManualLink: () -> Void
    let onProfilePhotoPicked: (UIImage) -> Void

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $showingManualLinkSheet) {
                manualLinkSheet
            }
            .confirmationDialog("Profile photo", isPresented: $showingProfilePhotoSourcePicker, titleVisibility: .visible) {
                if UIImagePickerController.isSourceTypeAvailable(.camera) {
                    Button("Take Photo") {
                        profilePhotoPickerSource = .camera
                        showingProfileImagePicker = true
                    }
                        .accessibilityIdentifier("settingsProfileSheetsModifier.takePhoto")
                }
                Button("Photo Library") {
                    profilePhotoPickerSource = .photoLibrary
                    showingProfileImagePicker = true
                }
                    .accessibilityIdentifier("settingsProfileSheetsModifier.photoLibrary")
                Button("Cancel", role: .cancel) {}
                    .accessibilityIdentifier("settingsProfileSheetsModifier.cancel")
            }
            .sheet(isPresented: $showingProfileImagePicker) {
                ProfileImagePicker(image: $pickedProfileImage, sourceType: profilePhotoPickerSource, onRefused: { profilePhotoUploadMessage = $0 })
            }
            .onChange(of: pickedProfileImage) { _, newImage in
                guard let newImage else { return }
                pickedProfileImage = nil
                onProfilePhotoPicked(newImage)
            }
            .alert("Profile photo", isPresented: profilePhotoUploadPresented) {
                Button("OK") { profilePhotoUploadMessage = nil }
                    .accessibilityIdentifier("settingsProfileSheetsModifier.ok")
            } message: {
                if let profilePhotoUploadMessage {
                    Text(profilePhotoUploadMessage)
                }
            }
    }

    private var profilePhotoUploadPresented: Binding<Bool> {
        Binding(
            get: { profilePhotoUploadMessage != nil },
            set: { if !$0 { profilePhotoUploadMessage = nil } }
        )
    }

    private var manualLinkSheet: some View {
        NavigationStack {
            Form {
                Section("Link to organisation") {
                    TextField("Organisation ID", text: $manualLinkOrganizationId)
                        .accessibilityIdentifier("settingsProfileSheetsModifier.organisationID")
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if let linkError {
                        Text(linkError).font(.caption).foregroundStyle(.red)
                    }
                    Button("Link", action: onManualLink)
                        .accessibilityIdentifier("settingsProfileSheetsModifier.link")
                        .disabled(isLinking || manualLinkOrganizationId.isEmpty)
                }
            }
            .scrollContentBackground(.hidden)
            .background(PPColor.page.ignoresSafeArea())
            .navigationTitle("Manual link")
            .navigationBarTitleDisplayMode(.inline)
            .ppNavyNavigationBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        showingManualLinkSheet = false
                        manualLinkOrganizationId = ""
                        linkError = nil
                    }
                        .accessibilityIdentifier("settingsProfileSheetsModifier.cancel2")
                        .font(.body.weight(.semibold))
                        .tint(.white)
                }
            }
        }
    }
}

/// Leaving My Profile with an unsaved VAT / UTR draft asks first. Pushed from Settings: the back chevron
/// (`settingsUnsavedLeave`). As the root of the Home avatar's sheet: Done, with the same question, and swipe-down is
/// disabled while the draft is unsaved.
private struct ProfileLeaveGuard: ViewModifier {
    let isSheetRoot: Bool
    let isDirty: Bool
    let onLeave: () -> Void
    @State private var showingConfirm = false

    @ViewBuilder
    func body(content: Content) -> some View {
        if isSheetRoot {
            content
                .interactiveDismissDisabled(isDirty)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") {
                            if isDirty { showingConfirm = true } else { onLeave() }
                        }
                        .accessibilityIdentifier("homeProfileCard.done")
                    }
                }
                .alert("Unsaved changes", isPresented: $showingConfirm) {
                    Button("Cancel", role: .cancel) {}
                        .accessibilityIdentifier("settingsUnsavedLeave.cancel")
                    Button("Continue", action: onLeave)
                        .accessibilityIdentifier("settingsUnsavedLeave.continue")
                } message: {
                    Text("You have changes that have not been saved. Leave this page and discard them?")
                }
        } else {
            content.settingsUnsavedLeave(isDirty: isDirty, onLeave: onLeave)
        }
    }
}

/// RULEBOOK 1.35.0 §12: the one My Profile screen. Settings → My Profile and the Home avatar (`HomeProfileCardSheet`)
/// both open it; it holds every field the two screens had (photo, name, email, organisation, rate, employment type,
/// billing details, qualifications) and the "Your figures" card (`MyProfileFiguresCard`, `myProfileSummary`).
struct SettingsProfileDetailView: View {
    /// True when the screen is the root of the Home avatar's sheet: Done (asking first when the VAT / UTR draft is
    /// unsaved) instead of the back chevron, and no swipe-down while the draft is unsaved.
    var isSheetRoot: Bool = false
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    @EnvironmentObject var userStore: UserStore
    @EnvironmentObject var operativeStore: OperativeStore
    /// RULEBOOK 1.13.0 §8 (Q1 step C): the person's own pay, read pay profile first (`overlayPayProfile`).
    @State private var payShownUser: AppUser?
    @State private var showingManualLinkSheet = false
    @State private var manualLinkOrganizationId = ""
    @State private var isLinking = false
    @State private var linkError: String?
    @State private var showingProfilePhotoSourcePicker = false
    @State private var profilePhotoPickerSource: UIImagePickerController.SourceType = .photoLibrary
    @State private var showingProfileImagePicker = false
    @State private var pickedProfileImage: UIImage?
    @State private var isUploadingProfilePhoto = false
    @State private var profilePhotoUploadMessage: String?
    @State private var vatDraft = SensitiveFieldDraft()
    @State private var utrDraft = SensitiveFieldDraft()
    @State private var isLoadingBillingDetails = false
    @State private var taxIdsRead = TaxIdsRead.loading
    @State private var isSavingBillingDetails = false
    @State private var billingSaveMessage: String?
    /// Owner 8 Dec (checklist 1.213): the person's own mobile number, edited here as on web My Profile. `savedMobile` is
    /// the profile's `mobileNumber` this draft started from.
    @State private var mobileDraft = ""
    @State private var savedMobile = ""
    @State private var isSavingMobile = false
    @State private var mobileSaveMessage: String?
    /// The colour of `mobileSaveMessage`: true for a plain "saved", false for a refusal or a failed row copy.
    @State private var mobileSaveSucceeded = false
    @FocusState private var mobileFocused: Bool
    @Environment(\.dismiss) private var dismiss

    private var mobileDirty: Bool {
        mobileDraft.trimmingCharacters(in: .whitespacesAndNewlines) != savedMobile
    }

    private var isDirty: Bool {
        vatDraft.isDirty || utrDraft.isDirty || mobileDirty
    }

    private var billingColors: SensitiveFieldColors {
        SensitiveFieldColors(
            primary: Color.primary,
            secondary: Color.secondary,
            accent: PPColor.brand,
            destructive: PPColor.danger
        )
    }

    private var displayName: String {
        if let u = userStore.currentUser {
            let full = "\(u.firstName) \(u.surname)".trimmingCharacters(in: .whitespaces)
            if !full.isEmpty { return full }
        }
        if let e = firebaseBackend.currentUser?.email {
            return e.components(separatedBy: "@").first?.capitalized ?? e
        }
        return "Account"
    }

    var body: some View {
        profileScroll
            .background(PPColor.page.ignoresSafeArea())
            .scrollDismissesKeyboard(.interactively)
            .toolbar {
                // The phone pad has no Return key.
                ToolbarItemGroup(placement: .keyboard) {
                    if mobileFocused {
                        Spacer()
                        Button("Done") { mobileFocused = false }
                            .accessibilityIdentifier("settingsProfileDetail.mobileNumberDone")
                    }
                }
            }
            .navigationTitle("My Profile")
            .navigationBarTitleDisplayMode(.inline)
            .ppNavyNavigationBar()
            .safeAreaInset(edge: .bottom) {
                SettingsStickySaveBar(isDirty: isDirty, isSaving: isSavingBillingDetails || isSavingMobile) {
                    Task { await saveProfile() }
                }
            }
            .modifier(ProfileLeaveGuard(isSheetRoot: isSheetRoot, isDirty: isDirty) {
                vatDraft.reset(saved: vatDraft.saved)
                utrDraft.reset(saved: utrDraft.saved)
                mobileDraft = savedMobile
                dismiss()
            })
            .modifier(SettingsProfileSheetsModifier(
                showingManualLinkSheet: $showingManualLinkSheet,
                manualLinkOrganizationId: $manualLinkOrganizationId,
                isLinking: $isLinking,
                linkError: $linkError,
                showingProfilePhotoSourcePicker: $showingProfilePhotoSourcePicker,
                profilePhotoPickerSource: $profilePhotoPickerSource,
                showingProfileImagePicker: $showingProfileImagePicker,
                pickedProfileImage: $pickedProfileImage,
                profilePhotoUploadMessage: $profilePhotoUploadMessage,
                onManualLink: { Task { await manuallyLink() } },
                onProfilePhotoPicked: { image in
                    Task { await uploadPickedProfilePhoto(image) }
                }
            ))
            .task(id: userStore.currentUser?.id) { await loadBillingDetails() }
            .task(id: "\(userStore.currentUser?.id ?? "")|\(userStore.currentUser?.mobileNumber ?? "")") { loadMobile() }
            // Reruns once the switches are known (and when they change), not only once per person (review of #240).
            .task(id: "\(userStore.currentUser?.id ?? "")|\(SecuritySwitchContext.hasRead)|\(SecuritySwitchContext.privatePay)") {
                guard let me = userStore.currentUser else { return }
                // RULEBOOK 1.26.0 §8 (`AppUser.payShown`, `CanonicalBusinessEngine` `overlayPayProfile`): the pay profile
                // only while `privatePay` is on; otherwise the users document as stored. 1.189.0: of somebody whose own
                // company is another one `currentUserWithPay` holds this company's pay already.
                guard SecuritySwitchContext.privatePay, userStore.currentUserWithPay?.otherCompanyPay == nil else {
                    payShownUser = nil
                    return
                }
                // Only a profile that came back is shown; a failed read or no document (a profile filed under a former
                // id) falls back to the overlaid record (`currentUserWithPay`), never the stripped document.
                if let profile = await firebaseBackend.loadPayProfile(subjectId: me.id) {
                    payShownUser = me.payShown(with: profile, privatePay: SecuritySwitchContext.privatePay)
                } else {
                    payShownUser = nil
                }
            }
    }

    /// RULEBOOK §8 (review of #240): the person's own pay as shown — their pay profile when read here, else the record
    /// with it laid over (`currentUserWithPay`); nothing while it is not known (never the stripped document).
    private var profilePayUser: AppUser? {
        if let payShownUser { return payShownUser }
        guard userStore.ownPayReady else { return nil }
        return userStore.currentUserWithPay
    }

    private var profileScroll: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                SettingsHubChrome.sectionTitle("Profile image")
                SettingsHubChrome.card {
                    HStack(spacing: 12) {
                        profileAvatar
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Profile photo")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(Color.primary)
                            Text("Used across Home and Settings")
                                .font(.caption)
                                .foregroundStyle(Color.secondary)
                        }
                        Spacer()
                        if isUploadingProfilePhoto {
                            ProgressView()
                        } else {
                            Button("Change") {
                                showingProfilePhotoSourcePicker = true
                            }
                            .accessibilityIdentifier("settingsProfileDetail.change")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(PPColor.brand)
                        }
                    }
                    .padding(.vertical, 12)
                }

                SettingsHubChrome.card {
                    profileValueRow("Name", displayName)
                    SettingsHubChrome.divider()
                    if let email = firebaseBackend.currentUser?.email {
                        profileValueRow("Email", email)
                        SettingsHubChrome.divider()
                    }
                    mobileRow
                    SettingsHubChrome.divider()
                    if let org = firebaseBackend.currentOrganization {
                        profileValueRow(
                            "Organisation",
                            CanonicalBusinessEngine.displayOrganizationName(org.name) ?? org.name
                        )
                    } else {
                        profileValueRow("Organisation", "Not linked", valueColor: PPColor.danger)
                    }
                    // Read-only rate (§12): `readStoredRates` honours `payBasis`; `formatMoney` in the organisation currency.
                    if let user = profilePayUser,
                       let stored = CanonicalBusinessEngine.readStoredRates(
                           payBasis: user.payBasis,
                           dayRate: user.dayRate,
                           hourlyRate: user.hourlyRate
                       ) {
                        if stored.payBasis == "hourly", let hourly = stored.hourlyRate {
                            SettingsHubChrome.divider()
                            profileValueRow("Hourly rate", OrgMoney.format(hourly))
                        } else if let dayRate = stored.dayRate {
                            SettingsHubChrome.divider()
                            profileValueRow("Day rate", OrgMoney.format(dayRate))
                        }
                    }
                    // Employment type today in the organisation zone (`employmentTypeOnDay` through `AppUser.employmentType(on:)`).
                    if let user = profilePayUser {
                        SettingsHubChrome.divider()
                        profileValueRow("Employment type", user.employmentTypeTitle(on: Date()))
                    }
                    SettingsHubChrome.divider()
                    profileValueRow("Qualifications", qualificationsText)
                        .accessibilityIdentifier("settingsProfileDetail.qualifications")
                }

                MyProfileFiguresCard()
                    .padding(.top, 8)

                SettingsHubChrome.sectionTitle("Billing details")
                SettingsHubChrome.card {
                    VStack(alignment: .leading, spacing: 8) {
                        if isLoadingBillingDetails {
                            ProgressView()
                                .padding(.vertical, 12)
                        } else if taxIdsRead == .failed {
                            Text(TaxIdsRead.notLoadedMessage)
                                .font(.caption)
                                .foregroundStyle(Color.secondary)
                                .padding(.vertical, 12)
                                .accessibilityIdentifier("settingsProfileDetail.billingNotLoaded")
                        } else {
                            SensitiveFieldEditor(
                                label: "VAT number",
                                placeholder: "VAT number (if registered)",
                                draft: $vatDraft,
                                colors: billingColors,
                                accessibilityToken: "settingsProfileDetail.vatNumber"
                            )
                            .padding(.top, 12)
                            SettingsHubChrome.divider()
                            SensitiveFieldEditor(
                                label: "UTR number",
                                placeholder: "UTR number",
                                draft: $utrDraft,
                                colors: billingColors,
                                accessibilityToken: "settingsProfileDetail.utrNumber"
                            )
                        }
                        SettingsHubChrome.divider()
                        if let uid = userStore.currentUser?.id {
                            // RULEBOOK §2: saved offline, waiting for the server.
                            PendingSyncIndicator(entityId: UserStore.billingOutboxEntityId(userId: uid))
                                .padding(.bottom, 4)
                        }
                        if let billingSaveMessage {
                            Text(billingSaveMessage)
                                .font(.caption)
                                .foregroundStyle(billingSaveMessage.contains("saved") ? ProjectWorksRevampColors.activeGreen : PPColor.danger)
                                .padding(.bottom, 8)
                        }
                    }
                }
                SettingsHubChrome.footer("Only you and your company's admins can see these. Invoices include them only when you tick \"\(CanonicalBusinessEngine.sensitiveExportOptionLabel ?? "")\".")

                if firebaseBackend.currentOrganization == nil {
                    SettingsHubChrome.card {
                        Button("Link organisation manually") {
                            showingManualLinkSheet = true
                        }
                        .accessibilityIdentifier("settingsProfileDetail.linkOrganisationManually")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(PPColor.brand)
                        .padding(.vertical, 12)
                        .buttonStyle(.plain)
                    }
                    SettingsHubChrome.footer("Use only if automatic linking failed.")
                }
            }
            .padding(16)
        }
    }

    /// The person's own `operatives` row (`personDedupeKey`), for the qualification names (from the Home profile card).
    private var qualificationsText: String {
        guard let user = userStore.currentUser,
              let operative = operativeStore.operativeRow(for: user),
              !operative.qualifications.isEmpty else { return "None added" }
        return operative.qualifications.map(\.name).joined(separator: ", ")
    }

    private func profileValueRow(_ title: String, _ value: String, valueColor: Color = Color.secondary) -> some View {
        HStack {
            Text(title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Color.primary)
            Spacer()
            Text(value)
                .font(.subheadline)
                .foregroundStyle(valueColor)
                .multilineTextAlignment(.trailing)
        }
        .padding(.vertical, 12)
    }

    /// The editable mobile number (web My Profile "Mobile number"). Saved with the sticky Save bar.
    private var mobileRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Mobile number")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Color.primary)
                Spacer()
                TextField("Add your mobile number", text: $mobileDraft, prompt: mobilePrompt)
                    .font(.subheadline)
                    .keyboardType(.phonePad)
                    .textContentType(.telephoneNumber)
                    .multilineTextAlignment(.trailing)
                    .disabled(isSavingMobile || userStore.currentUser?.detailsNotReadHere == true)
                    .focused($mobileFocused)
                    .accessibilityLabel("Mobile number")
                    .accessibilityIdentifier("settingsProfileDetail.mobileNumber")
                    .onChange(of: mobileDraft) { _, value in
                        // A new edit replaces the last save's message (not the draft being reset to what was saved).
                        if !isSavingMobile && value.trimmingCharacters(in: .whitespacesAndNewlines) != savedMobile {
                            mobileSaveMessage = nil
                        }
                    }
            }
            if let mobileSaveMessage {
                Text(mobileSaveMessage)
                    .font(.caption)
                    .foregroundStyle(mobileSaveSucceeded ? ProjectWorksRevampColors.activeGreen : PPColor.danger)
                    .accessibilityIdentifier("settingsProfileDetail.mobileNumberMessage")
            }
        }
        .padding(.vertical, 12)
    }

    /// In a company that is not their own the number is that company's: whether it has one, or why it cannot be changed yet
    /// (`memberDetailText`).
    private var mobilePrompt: Text? {
        guard let me = userStore.currentUser, me.otherCompanyDetails != nil else { return nil }
        return Text(me.detailShown(nil, empty: ""))
    }

    /// The draft follows the saved profile while it is not being edited.
    private func loadMobile() {
        let stored = (userStore.currentUser?.mobileNumber ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !mobileDirty || mobileDraft.trimmingCharacters(in: .whitespacesAndNewlines) == stored else {
            savedMobile = stored
            return
        }
        savedMobile = stored
        mobileDraft = stored
    }

    /// One Save for the screen: the mobile number (when changed), then the billing details (when changed).
    private func saveProfile() async {
        var mobileOK = true
        if mobileDirty { mobileOK = await saveMobile() }
        if vatDraft.isDirty || utrDraft.isDirty { await saveBillingDetails() }
        else if mobileOK { Feedback.saved(true) }
    }

    /// Saves the person's own mobile number as web My Profile does (`UserStore.updateOwnMobileNumber`): their users
    /// document's `mobileNumber`, then — only once that is saved — the copy onto their own Operatives row as the
    /// person (RULEBOOK 1.113 §11, §16, `linkedRosterRowFor` + `linkedRosterRowProfileFields`). An empty number
    /// clears it.
    private func saveMobile() async -> Bool {
        let next = mobileDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        mobileFocused = false
        isSavingMobile = true
        mobileSaveMessage = nil
        userStore.errorMessage = nil
        let ok = await userStore.updateOwnMobileNumber(next, operativeStore: operativeStore)
        if ok {
            savedMobile = next
            mobileDraft = next
        }
        isSavingMobile = false
        if ok, let copyError = userStore.lastLinkedRowCopyError {
            mobileSaveSucceeded = false
            mobileSaveMessage = copyError
        } else if ok {
            mobileSaveSucceeded = true
            mobileSaveMessage = "Mobile number saved."
        } else {
            mobileSaveSucceeded = false
            mobileSaveMessage = userStore.errorMessage ?? "Could not save your mobile number."
            Feedback.saved(false)
        }
        return ok
    }

    private func loadBillingDetails() async {
        // A mobile number being typed does not stop the read: the boxes would show empty and a save would wipe the stored one.
        guard let user = userStore.currentUser, !isSavingBillingDetails,
              taxIdsRead != .ready || (!vatDraft.isDirty && !utrDraft.isDirty) else { return }
        isLoadingBillingDetails = true
        let profile = await userStore.loadSensitiveProfile(for: user)
        isLoadingBillingDetails = false
        taxIdsRead.finish(profile, vat: &vatDraft, utr: &utrDraft)
    }

    @ViewBuilder
    private var profileAvatar: some View {
        if let urlString = userStore.currentUser?.profilePhotoURL, URL(string: urlString) != nil {
            // `profilePhotoUpdatedAt` refreshes the cached picture; a stale URL is re-fetched (§12).
            ProfilePhotoAvatar(urlString: urlString, updatedAt: userStore.currentUser?.profilePhotoUpdatedAt) {
                Circle()
                    .fill(PPColor.brand.opacity(0.2))
                    .overlay(
                        Text(PlannerUIInitials.from(displayName))
                            .font(.headline)
                            .foregroundStyle(PPColor.brand)
                    )
            }
            .frame(width: 52, height: 52)
            .clipShape(Circle())
        } else {
            Circle()
                .fill(PPColor.brand.opacity(0.2))
                .frame(width: 52, height: 52)
                .overlay(
                    Text(PlannerUIInitials.from(displayName))
                        .font(.headline)
                        .foregroundStyle(PPColor.brand)
                )
        }
    }

    private func saveBillingDetails() async {
        // Only over the numbers that were read.
        guard let userId = userStore.currentUser?.id, taxIdsRead == .ready else { return }
        await MainActor.run {
            isSavingBillingDetails = true
            billingSaveMessage = nil
        }
        let saved = await userStore.updateUserBillingProfile(userId: userId, vat: vatDraft, utr: utrDraft)
        let ok = saved != nil
        await MainActor.run {
            isSavingBillingDetails = false
            if let saved {
                vatDraft.reset(saved: saved.vatNumber)
                utrDraft.reset(saved: saved.utrNumber)
            }
            billingSaveMessage = ok ? "Billing details saved." : (userStore.errorMessage ?? "Could not save billing details.")
            Feedback.saved(ok)
        }
    }

    private func manuallyLink() async {
        isLinking = true
        linkError = nil
        let ok = await firebaseBackend.manuallyLinkToOrganization(organizationId: manualLinkOrganizationId)
        await MainActor.run {
            isLinking = false
            if ok {
                showingManualLinkSheet = false
                manualLinkOrganizationId = ""
            } else {
                linkError = "Could not link. Check the organisation ID."
            }
            Feedback.saved(ok)
        }
    }

    private func uploadPickedProfilePhoto(_ image: UIImage) async {
        guard let appUser = userStore.currentUser else { return }
        await MainActor.run { isUploadingProfilePhoto = true }
        let success = await userStore.updateUserProfilePhoto(for: appUser, image: image)
        await MainActor.run {
            isUploadingProfilePhoto = false
            profilePhotoUploadMessage = success ? "Profile photo updated." : (userStore.errorMessage ?? "Could not upload profile photo.")
            Feedback.saved(success)
        }
        if success {
            await userStore.loadCurrentUser()
        }
    }
}

// MARK: - Notifications + schedule-related pings

struct SettingsNotificationsHubView: View {
    @EnvironmentObject var appSettings: AppSettingsStore
    @EnvironmentObject var notificationService: NotificationService
    @EnvironmentObject var userStore: UserStore
    @Environment(\.dismiss) private var dismiss
    let canConfigureMaterialCutOff: Bool

    @State private var draft = NotificationSettings()
    @State private var baseline = NotificationSettings()
    @State private var isSaving = false
    @State private var didLoad = false
    /// A failed save, shown so it is never silent (owner 25 Nov save sweep).
    @State private var saveError: String?

    private var isDirty: Bool { didLoad && draft != baseline }

    private var preferenceKeys: [String] {
        _ = canConfigureMaterialCutOff
        guard let audience = userStore.notificationPreferenceAudience() else { return [] }
        return CanonicalBusinessEngine.visibleNotificationPreferenceKeys(audience) ?? []
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                SettingsHubChrome.sectionTitle("Notifications")
                if let uid = userStore.currentUser?.id {
                    // RULEBOOK §2: toggles saved offline, waiting for the server.
                    PendingSyncIndicator(entityId: "notifications_\(uid)")
                        .padding(.bottom, 8)
                }
                if preferenceKeys.isEmpty {
                    SettingsHubChrome.card {
                        Text("Notification options for this account are managed by your organisation.")
                            .font(.subheadline)
                            .foregroundStyle(Color.secondary)
                            .padding(.vertical, 12)
                    }
                } else {
                    SettingsHubChrome.card {
                        ForEach(Array(preferenceKeys.enumerated()), id: \.element) { index, key in
                            HStack(alignment: .top, spacing: 12) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(preferenceCopy(for: key).title)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(Color.primary)
                                    Text(preferenceCopy(for: key).subtitle)
                                        .font(.caption)
                                        .foregroundStyle(Color.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer(minLength: 8)
                                Toggle("", isOn: Binding(
                                    get: { draft.canonicalPreferenceIsOn(key) },
                                    set: { enabled in
                                        draft.setCanonicalPreference(key, enabled: enabled)
                                    }
                                ))
                                .accessibilityIdentifier("settingsNotificationsHub.row.\(key).toggle")
                                .labelsHidden()
                                .tint(PPColor.brand)
                            }
                            .padding(.vertical, 11)
                            if index < preferenceKeys.count - 1 {
                                SettingsHubChrome.divider()
                            }
                        }
                    }
                    SettingsHubChrome.footer("Turn off any reminder you do not want. Organisation cut-off time is set in organisation settings. My Schedule extra locations are managed in Organisation Settings Hub → Schedule options.")
                }
                NotificationsCheckCard()
                // Feedback guide §5 (owner decision 1): this phone's sounds and haptics, outside the Save draft.
                FeedbackSettingsCard()
            }
            .padding(16)
        }
        .background(PPColor.page.ignoresSafeArea())
        .navigationTitle("My notifications")
        .navigationBarTitleDisplayMode(.inline)
        .ppNavyNavigationBar()
        .safeAreaInset(edge: .bottom) {
            SettingsStickySaveBar(isDirty: isDirty, isSaving: isSaving) {
                Task { await save() }
            }
        }
        .settingsUnsavedLeave(isDirty: isDirty) {
            draft = baseline
            dismiss()
        }
        .alert("Not saved", isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })) {
            Button("OK", role: .cancel) { saveError = nil }
        } message: {
            Text(saveError ?? "")
        }
        .onAppear(perform: loadDraft)
    }

    private func loadDraft() {
        guard !didLoad else { return }
        draft = appSettings.settings.notifications
        baseline = draft
        didLoad = true
    }

    private func save() async {
        guard !isSaving else { return }
        isSaving = true
        defer { isSaving = false }
        let previous = baseline
        appSettings.errorMessage = nil
        await appSettings.updateNotifications(draft, changedKeys: changedVisiblePreferences())
        // A failed save keeps the screen unsaved (Save stays on) and says so; the toggles never look saved.
        if let message = appSettings.errorMessage, !message.isEmpty {
            saveError = "Your notification settings were not saved. \(message)"
            Feedback.saved(false)
            return
        }
        if previous.canonicalPreferenceIsOn("materialOrderCutOff") != draft.canonicalPreferenceIsOn("materialOrderCutOff") {
            await notificationService.refreshDailyMaterialCutOffReminder()
        }
        if previous.canonicalPreferenceIsOn("qualificationExpiry") != draft.canonicalPreferenceIsOn("qualificationExpiry") {
            await notificationService.refreshQualificationExpiryReminders()
        }
        if previous.canonicalPreferenceIsOn("timesheetSubmissionReminder") != draft.canonicalPreferenceIsOn("timesheetSubmissionReminder") {
            await notificationService.refreshTimesheetSubmissionReminders()
        }
        await notificationService.refreshDeadlineAlerts()
        baseline = draft
        Feedback.saved(true)
    }

    /// Visible keys whose draft differs from the loaded values. Hidden keys are not in this patch.
    private func changedVisiblePreferences() -> [String: Bool] {
        var patch: [String: Bool] = [:]
        for key in preferenceKeys where draft.canonicalPreferenceIsOn(key) != baseline.canonicalPreferenceIsOn(key) {
            patch[key] = draft.canonicalPreferenceIsOn(key)
        }
        return patch
    }

    private func preferenceCopy(for key: String) -> (title: String, subtitle: String) {
        guard let copy = CanonicalBusinessEngine.notificationPreferenceCopy(
            key,
            audience: userStore.notificationPreferenceAudience()
        ), !copy.label.isEmpty else {
            return (key, "")
        }
        return (copy.label, copy.description)
    }
}
