//
//  ManageUsersView.swift
//  Project Planner
//
//  Created by Assistant on 24/10/2025.
//

import SwiftUI
import UIKit
import FirebaseAuth
import FirebaseFirestore

struct ManageUsersView: View {
    @EnvironmentObject var userStore: UserStore
    @EnvironmentObject var bookingStore: BookingStore
    @EnvironmentObject var operativeStore: OperativeStore
    @EnvironmentObject var holidayStore: HolidayStore
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    @EnvironmentObject var notificationService: NotificationService
    @EnvironmentObject private var smartCache: SmartCacheService
    @Environment(\.dismiss) private var dismiss
    
    @State private var showingAddUser = false
    @State private var selectedUser: AppUser?
    /// Fix-it lists and deep links open Edit user straight away (row taps open the profile summary).
    @State private var directEditUser: AppUser?
    @State private var showingEditUser = false
    @State private var userToDelete: AppUser?
    @State private var showingDeleteConfirmation = false
    /// A refused delete (RULEBOOK 1.31.0 `lineManagerChangeBlock` lists the reports; `userDeleteRefusal`).
    @State private var deleteErrorMessage: String?
    /// Fault 77: the person was deleted, but not everything of theirs was removed.
    @State private var deleteStopped: PersonDeleteStopped?
    @State private var selectedTab = 0 // 0: Admins, 1: Managers, 2: Operatives
    @State private var rosterSegment: UserRosterSegment = .active
    @State private var searchText = ""
    @State private var userToSendSignUpEmail: AppUser?
    @State private var isSendingSignUpEmail = false
    @State private var signUpEmailMessage: String?
    
    var initialTab: Int = 0
    var userToHighlight: AppUser? = nil

    private var isManagerOperativeManagement: Bool {
        guard let u = userStore.displayUser else { return false }
        if userStore.hasAdminAccess() { return false }
        return CanonicalBusinessEngine.canManageOperatives(u.permissionSubject)
    }

    /// Signed in with Firebase Auth but org user doc not in memory yet — show spinner instead of “access denied”.
    private var needsProfileBeforeManageUsersGate: Bool {
        Auth.auth().currentUser != nil && userStore.currentUser == nil
    }

    private func openPendingUserEdit() {
        guard let userId = WorkCatalogueDeepLink.pendingEditUserId else { return }
        guard let user = userStore.organizationUsers.first(where: { $0.id == userId })
                ?? (userStore.currentUser?.id == userId ? userStore.currentUser : nil) else { return }
        WorkCatalogueDeepLink.pendingEditUserId = nil
        directEditUser = user
    }
    
    /// Always a pushed full page in the caller's navigation stack, with the system back button
    /// (no Done button, no nested NavigationStack). Home and the Settings hub both push it.
    var body: some View {
        Group {
            VStack(spacing: 0) {
                if needsProfileBeforeManageUsersGate {
                    VStack(spacing: 16) {
                        ProgressView()
                        Text("Loading profile…")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .task {
                        await userStore.loadCurrentUser()
                    }
                } else if !userStore.canManageUsers() {
                    if isManagerOperativeManagement {
                        ScrollView {
                            manageUsersScrollContent
                        }
                        .background(PPColor.page.ignoresSafeArea())
                    } else {
                        // Only admins can manage users – hide content from everyone else
                        manageUsersAccessDeniedView
                    }
                } else if userStore.organizationUsers.isEmpty {
                    emptyStateView
                } else {
                    ScrollView {
                        manageUsersScrollContent
                    }
                    .background(PPColor.page.ignoresSafeArea())
                    .refreshable {
                        await userStore.loadOrganizationUsers()
                    }
                }
            }
            .background(PPColor.page.ignoresSafeArea())
            .navigationTitle(isManagerOperativeManagement && !userStore.canManageUsers() ? "Manage Operatives" : "Manage Users")
            .navigationBarTitleDisplayMode(.inline)
            .ppNavyNavigationBar()
            .toolbar {
                if userStore.canManageUsers() {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button("Add") {
                            showingAddUser = true
                        }
                        .accessibilityIdentifier("manageUsers.add")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white)
                        // RULEBOOK §2: invites are online only.
                        .disabled(!smartCache.isOnline)
                    }
                }
            }
            .sheet(isPresented: $showingAddUser) {
                AddUserView(mode: .admin)
                    .environmentObject(userStore)
                    .environmentObject(firebaseBackend)
                    .environmentObject(smartCache)
            }
            .onAppear {
                openPendingUserEdit()
            }
            .onChange(of: userStore.organizationUsers.count) { _, _ in
                openPendingUserEdit()
            }
            // Owner issue #17 (17 Nov): a row opens the person's profile summary; its Edit profile opens Edit user.
            .sheet(item: $selectedUser) { user in
                NavigationStack {
                    UserProfileSummaryView(user: user)
                }
                .environmentObject(userStore)
                .environmentObject(bookingStore)
                .environmentObject(operativeStore)
                .environmentObject(holidayStore)
                .environmentObject(firebaseBackend)
                .environmentObject(notificationService)
                .environmentObject(smartCache)
            }
            // Fix-it lists and deep links (pending edit, highlighted user) still open Edit user directly.
            .sheet(item: $directEditUser) { user in
                NavigationStack {
                    EditUserView(user: user)
                }
                .environmentObject(userStore)
                .environmentObject(bookingStore)
                .environmentObject(operativeStore)
                .environmentObject(holidayStore)
                .environmentObject(firebaseBackend)
                .environmentObject(notificationService)
                .environmentObject(smartCache)
            }
            // RULEBOOK 1.59.0 §11: the delete went ahead but the person's past bookings could not keep their name.
            .alert(
                "Deleted",
                isPresented: Binding(get: { userStore.deleteNotice != nil }, set: { if !$0 { userStore.deleteNotice = nil } })
            ) {
                Button("OK") { userStore.deleteNotice = nil }
            } message: {
                Text(userStore.deleteNotice ?? "")
            }
            .modifier(PersonDeleteStoppedAlert(stopped: $deleteStopped))
            .alert(
                "Could not delete",
                isPresented: Binding(get: { deleteErrorMessage != nil }, set: { if !$0 { deleteErrorMessage = nil } })
            ) {
                Button("OK") { deleteErrorMessage = nil }
            } message: {
                Text(deleteErrorMessage ?? "")
            }
            .alert("Delete User", isPresented: $showingDeleteConfirmation) {
                Button("Cancel", role: .cancel) {
                    userToDelete = nil
                }
                    .accessibilityIdentifier("manageUsers.cancel")
                Button("Delete", role: .destructive) {
                    if let user = userToDelete {
                        if userStore.canDeleteUser(user) {
                            Task {
                                print("🔥🔥🔥 DEBUG: Delete button tapped for user: \(user.fullName)")
                                userStore.errorMessage = nil
                                let stopped = await userStore.deleteUser(user, bookingStore: bookingStore, operativeStore: operativeStore)
                                await userStore.loadOrganizationUsers()
                                await MainActor.run {
                                    userToDelete = nil
                                    if userStore.rosterRow(for: user.id) != nil, let message = userStore.errorMessage {
                                        deleteErrorMessage = message
                                        Feedback.saved(false)
                                    } else if let stopped {
                                        // One message, with the one about their former-person record when there is one.
                                        deleteStopped = stopped.adding(userStore.deleteNotice)
                                        userStore.deleteNotice = nil
                                        Feedback.saved(false)
                                    } else {
                                        Feedback.saved(true)
                                    }
                                }
                            }
                        }
                    }
                }
                    .accessibilityIdentifier("manageUsers.delete")
                    .disabled(!smartCache.isOnline)
            } message: {
                if let user = userToDelete {
                    if !userStore.canDeleteUser(user) {
                        Text("Cannot delete the organization creator.")
                    } else {
                        // RULEBOOK 1.181.0 §11 (P483) `deleteUserQuestion`, with what `userDeleteWrites` does to their bookings.
                        Text(CanonicalBusinessEngine.deleteUserQuestionText(
                            firstName: user.firstName, surname: user.surname, email: user.email,
                            actorManagesOperatives: userStore.actorManagesOperativesOnly,
                            onlyLeavesThisCompany: userStore.ownCompanyIsAnother(user)
                        ))
                    }
                }
            }
        }
        .task {
            await userStore.loadOrganizationUsers()
            if initialTab >= 0 && initialTab <= 2 {
                selectedTab = initialTab
            }
            if let userToHighlight, userToHighlight.isStoredUserDocument {
                directEditUser = userToHighlight
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        }
        .onAppear {
            if initialTab >= 0 && initialTab <= 2 {
                selectedTab = initialTab
            }
        }
        .onChange(of: selectedTab) { _, _ in
            rosterSegment = .active
            searchText = ""
        }
        .onChange(of: showingAddUser) { oldValue, newValue in
            // Reload users when add user sheet is dismissed
            if !newValue {
                Task {
                    print("🔥🔥🔥 DEBUG: Add user sheet dismissed, reloading users...")
                    await userStore.loadOrganizationUsers()
                }
            }
        }
        .refreshable {
            await userStore.loadOrganizationUsers()
        }
        .alert("Check your email", isPresented: Binding(
            get: { userStore.selfEmailChangeNotice != nil },
            set: { if !$0 { userStore.selfEmailChangeNotice = nil } }
        )) {
            Button("OK") { userStore.selfEmailChangeNotice = nil }
                .accessibilityIdentifier("manageUsers.selfEmailChange.ok")
        } message: {
            Text(userStore.selfEmailChangeNotice ?? "")
        }
    }

    // MARK: - Revamped list (matches manage-users-iphone.html / ManageUsers.tsx)

    private var manageUsersScrollContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            manageUsersNavyHeader

            VStack(alignment: .leading, spacing: 14) {
                if !smartCache.isOnline {
                    // RULEBOOK §2: every Manage Users change is online only.
                    Label(OfflinePolicy.onlineOnlyMessage, systemImage: "wifi.slash")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                        .accessibilityIdentifier("offlinePolicy.onlineOnlyMessage")
                }
                if userStore.hasAdminAccess() && !usersMissingLineManager.isEmpty {
                    usersMissingLineManagerNotice
                }
                if userStore.hasAdminAccess() && !usersMissingPayRate.isEmpty {
                    usersMissingPayRateNotice
                }
                if userStore.hasAdminAccess() && !usersWithAccountTypeOutOfSync.isEmpty {
                    accountTypeOutOfSyncNotice
                }
                if userStore.hasAdminAccess() && !usersMissingLevel.isEmpty {
                    usersMissingLevelNotice
                }
                manageUsersListHeader
                manageUsersCardList
            }
            .padding(.top, 18)
            .padding(.bottom, 40)
            .ppContentSheet()
        }
    }

    /// `usersMissingLineManager` over the loaded roster: operatives and managers saved before the line-manager
    /// requirement, and (RULEBOOK 1.28.0) admins with no line manager whose self-manage toggles are not both on
    /// (§8, §11). Their timesheets and requests reach every other active admin meanwhile.
    private var usersMissingLineManager: [AppUser] {
        AnnualLeaveApproval.usersMissingLineManager(userStore.organizationUsers)
    }

    /// RULEBOOK 1.14.0 §8, §11: active self-employed people saved before the pay-rate rule with no rate above 0 (a missing
    /// employment type reads as self-employed). Admins only, like web. 1.184.0 `organizationUsersMissingPayRate`: the
    /// rate somebody has at another company is none here.
    ///
    /// 25 Nov (owner: a ghost with a day rate was listed): while `privatePay` is on the rate is on the person's pay
    /// profile, laid over the roster only once it has been read. Nobody is listed until the roster overlay is ready and
    /// their own read did not fail, so a stripped users document is never read as "no rate" (as web). 1.189.0: somebody
    /// whose own company is another one is listed only once their pay here was read, with `privatePay` on or off.
    private var usersMissingPayRate: [AppUser] {
        let privatePay = SecuritySwitchContext.privatePay
        if privatePay && userStore.rosterPayOverlayLoad != .ready { return [] }
        let failed = (privatePay ? userStore.rosterPayFailedIds : [])
            .union(userStore.visitorPay.failedIds).union(userStore.visitorPay.waitingIds)
        let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId ?? ""
        return PayRateRequiredRulebook.usersMissingPayRate(
            rosterListed(userStore.organizationUsers, segment: .active),
            organizationId: organizationId,
            privatePay: privatePay,
            payProfiles: userStore.rosterPayProfiles(organizationId: organizationId),
            otherCompanyPayRead: true
        )
            .filter { person in
                !([person.id] + person.formerUserIds).contains { failed.contains($0.lowercased()) }
            }
    }

    /// "1 self-employed person needs a pay rate"; not "self-employed" once somebody whose type is not set is listed.
    private var usersMissingPayRateTitle: String {
        let missing = usersMissingPayRate
        let kind = missing.contains(where: \.employmentTypeNotChosenHere) ? "" : "self-employed "
        return missing.count == 1
            ? "1 \(kind)person needs a pay rate"
            : "\(missing.count) \(kind)people need a pay rate"
    }

    private var usersMissingPayRateNotice: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(
                usersMissingPayRateTitle,
                systemImage: "banknote"
            )
            .font(.subheadline.weight(.semibold))
            Text(CanonicalBusinessEngine.payRateRequiredMessage)
                .font(.caption)
                .foregroundStyle(.secondary)
            ForEach(usersMissingPayRate, id: \.id) { person in
                Button {
                    directEditUser = person
                } label: {
                    Text(person.fullName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? person.email : person.fullName)
                        .font(.footnote)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.blue)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .padding(.horizontal, 4)
        .accessibilityIdentifier("manageUsers.usersMissingPayRate")
    }

    /// RULEBOOK 1.12.2 §11 `accountTypeSyncState`: active people whose user type was only partly saved (users
    /// document vs the live `members.{uid}`). Opening the person and pressing Save finishes it on every record.
    private var usersWithAccountTypeOutOfSync: [AppUser] {
        rosterListed(userStore.organizationUsers, segment: .active).filter { person in
            person.accountTypeSyncState(in: firebaseBackend)?.inSync == false
        }
    }

    /// RULEBOOK 1.23.1 §11 `CanonicalBusinessEngine` `usersMissingLevel(roster)`: people with no user level (web lists
    /// them in Settings → Data health; iOS has no Data health screen, so admins see them here, where Change user type
    /// sets the level). Each row opens the person.
    private var usersMissingLevel: [AppUser] {
        RulebookRosterLists.usersMissingLevel(userStore.organizationUsers)
    }

    private var usersMissingLevelNotice: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(
                usersMissingLevel.count == 1 ? "1 person has no user level" : "\(usersMissingLevel.count) people have no user level",
                systemImage: "person.crop.circle.badge.questionmark"
            )
            .font(.subheadline.weight(.semibold))
            Text(RulebookRosterLists.missingLevelMessage)
                .font(.caption)
                .foregroundStyle(.secondary)
            ForEach(usersMissingLevel, id: \.id) { person in
                Button {
                    directEditUser = person
                } label: {
                    Text(person.fullName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? person.email : person.fullName)
                        .font(.footnote)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.blue)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .padding(.horizontal, 4)
        .accessibilityIdentifier("manageUsers.usersMissingLevel")
    }

    private var accountTypeOutOfSyncNotice: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(CanonicalBusinessEngine.accountTypeOutOfSyncMessage, systemImage: "exclamationmark.triangle.fill")
                .font(.subheadline.weight(.semibold))
            ForEach(usersWithAccountTypeOutOfSync, id: \.id) { person in
                Button {
                    directEditUser = person
                } label: {
                    Text(person.fullName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? person.email : person.fullName)
                        .font(.footnote)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.blue)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .padding(.horizontal, 4)
        .accessibilityIdentifier("manageUsers.accountTypeOutOfSync")
    }

    private var usersMissingLineManagerNotice: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(
                usersMissingLineManager.count == 1
                    ? "1 person needs a line manager for timesheet and annual leave approval."
                    : "\(usersMissingLineManager.count) people need a line manager for timesheet and annual leave approval.",
                systemImage: "person.crop.circle.badge.exclamationmark"
            )
            .font(.subheadline.weight(.semibold))
            ForEach(usersMissingLineManager, id: \.id) { person in
                Button {
                    directEditUser = person
                } label: {
                    Text(person.fullName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? person.email : person.fullName)
                        .font(.footnote)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.blue)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .padding(.horizontal, 4)
        .accessibilityIdentifier("manageUsers.usersMissingLineManager")
    }

    /// Home-style navy header: the people count the list already shows, then the existing role tabs, status chips and search.
    private var manageUsersNavyHeader: some View {
        VStack(alignment: .leading, spacing: 14) {
            PPOverviewTitle(
                eyebrow: manageUsersHeaderEyebrow,
                count: "\(filteredUsers.count)",
                countLabel: rosterSegment.title.lowercased()
            )
            .padding(.bottom, 4)

            if userStore.canManageUsers() {
                manageUsersRoleSegment
                manageUsersStatusChips
                manageUsersSearchBar
            } else {
                // Manage Operatives: search first for fast filtering.
                manageUsersSearchBar
                manageUsersStatusChips
            }
        }
        .padding(.horizontal, PPMetrics.screenGutter)
        .padding(.top, 14)
        .padding(.bottom, PPMetrics.headerBottomPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .ppNavyHeader()
    }

    /// Header caption only. Manage Operatives always lists operatives (same tab rule as `filteredUsers`).
    private var manageUsersHeaderEyebrow: String {
        userStore.canManageUsers() ? roleSectionTitle : "Operatives"
    }

    private var manageUsersRoleSegment: some View {
        HStack(spacing: 4) {
            manageUsersRoleButton(title: "Admins", tab: 0)
            manageUsersRoleButton(title: "Managers", tab: 1)
            manageUsersRoleButton(title: "Operatives", tab: 2)
        }
        .padding(4)
        .background(Capsule(style: .continuous).fill(PPColor.onNavyFill))
        .overlay(Capsule(style: .continuous).strokeBorder(PPColor.onNavyStroke, lineWidth: 0.5))
    }

    private func manageUsersRoleButton(title: String, tab: Int) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.2)) { selectedTab = tab }
        } label: {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(selectedTab == tab ? PPColor.navy : Color.white.opacity(0.82))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 9)
                .background(
                    Capsule(style: .continuous)
                        .fill(selectedTab == tab ? Color.white : Color.clear)
                )
                .contentShape(Capsule(style: .continuous))
        }
        .accessibilityIdentifier("manageUsers.\(AccessibilityID.token(title))")
        .buttonStyle(.plain)
    }

    private var manageUsersStatusChips: some View {
        HStack(spacing: 8) {
            ForEach(UserRosterSegment.allCases) { segment in
                let selected = rosterSegment == segment
                let count = rosterCount(for: segment)
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { rosterSegment = segment }
                } label: {
                    HStack(spacing: 6) {
                        Text(segment.title)
                        Text("\(count)")
                            .font(.caption2.weight(.bold))
                            .monospacedDigit()
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(selected ? PPColor.navy.opacity(0.10) : Color.white.opacity(0.12))
                            )
                    }
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(selected ? PPColor.navy : Color.white.opacity(0.85))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(selected ? Color.white : PPColor.onNavyFill)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(selected ? Color.clear : PPColor.onNavyStroke, lineWidth: 0.5)
                    )
                }
                .accessibilityIdentifier("manageUsers.row.\(segment.id)")
                .buttonStyle(.plain)
            }
        }
    }

    private var manageUsersSearchBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(PPColor.onNavySecondary)
            TextField(searchPlaceholder, text: $searchText)
                .accessibilityIdentifier("manageUsers.\(AccessibilityID.token(searchPlaceholder))")
                .font(.system(size: 16))
                .textInputAutocapitalization(.words)
                .autocorrectionDisabled()
                .submitLabel(.search)
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(PPColor.onNavySecondary)
                }
                .accessibilityIdentifier("manageUsers.clearSearch")
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .foregroundStyle(.white)
        .background(PPColor.onNavyFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(PPColor.onNavyStroke, lineWidth: 0.5)
        )
    }

    private var searchPlaceholder: String {
        if isManagerOperativeManagement && !userStore.canManageUsers() {
            return "Search operatives by name"
        }
        switch selectedTab {
        case 0: return "Search admins by name"
        case 1: return "Search managers by name"
        default: return "Search operatives by name"
        }
    }

    private var manageUsersListHeader: some View {
        HStack {
            Text(roleSectionTitle.uppercased())
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .tracking(0.8)
            Spacer()
            if !filteredUsers.isEmpty {
                Text("\(filteredUsers.count) \(filteredUsers.count == 1 ? "person" : "people")")
                    .font(.footnote)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 4)
    }

    @ViewBuilder
    private var manageUsersCardList: some View {
        if filteredUsers.isEmpty {
            manageUsersEmptyCard
        } else {
            LazyVStack(spacing: 10) {
                ForEach(filteredUsers) { user in
                    ManageUserRowView(user: user, showAdminBadge: selectedTab == 1 && (user.permissions.adminAccess || user.isSuperAdmin)) {
                        guard user.isStoredUserDocument else { return }
                        selectedUser = user
                    }
                    .environmentObject(userStore)
                    .contextMenu {
                        if userStore.canDeleteUser(user) && smartCache.isOnline {
                            Button(role: .destructive) {
                                userToDelete = user
                                showingDeleteConfirmation = true
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                                .accessibilityIdentifier("manageUsers.row.\(user.id).delete")
                        }
                    }
                }
            }
        }
    }

    private var manageUsersEmptyCard: some View {
        VStack(spacing: 14) {
            PPIconTile(
                symbol: searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "person.3.fill" : "magnifyingglass",
                family: .people,
                size: PPMetrics.quickActionIcon,
                lifted: true
            )
            if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text("No matches for “\(searchText.trimmingCharacters(in: .whitespacesAndNewlines))”")
                    .font(.system(.title3, design: .rounded))
                    .fontWeight(.semibold)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.center)
                Text("Try another spelling, first name, surname, or email.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 260)
            } else {
                Text("No \(rosterSegment.title.lowercased()) \(roleSectionTitle.lowercased())")
                    .font(.system(.title3, design: .rounded))
                    .fontWeight(.semibold)
                    .foregroundStyle(.primary)
                Text(
                    userStore.canManageUsers()
                    ? "There are no \(rosterSegment.title.lowercased()) \(roleSectionTitle.lowercased()) right now. Try another filter or add someone new."
                    : "There are no \(rosterSegment.title.lowercased()) \(roleSectionTitle.lowercased()) right now. Ask an admin if someone is missing."
                )
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 260)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
        .padding(.horizontal, 20)
        .background(PPColor.card, in: RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
    }

    private var roleSectionTitle: String {
        switch selectedTab {
        case 0: return "Administrators"
        case 1: return "Managers"
        default: return "Operatives"
        }
    }

    private func usersForRoleTab(_ tab: Int) -> [AppUser] {
        switch tab {
        case 0:
            return userStore.rosterList(.admins)
        case 1:
            return userStore.rosterList(.managers)
        default:
            return userStore.rosterList(.operatives)
        }
    }

    private var filteredUsers: [AppUser] {
        let tab = userStore.canManageUsers() ? selectedTab : 2
        var users = rosterListed(usersForRoleTab(tab), segment: rosterSegment)
        users = users.filter { ManageOperativesSearch.matches(user: $0, query: searchText) }
        return ManageOperativesSearch.sorted(users, query: searchText)
    }

    private func rosterCount(for segment: UserRosterSegment) -> Int {
        let tab = userStore.canManageUsers() ? selectedTab : 2
        return rosterListed(usersForRoleTab(tab), segment: segment).count
    }

    /// People on this tab. The claim set is `organizations/{orgId}/userEmails` document ids.
    private func rosterListed(_ users: [AppUser], segment: UserRosterSegment) -> [AppUser] {
        let listed = GhostRulebook.listed(
            users,
            claimedEmails: userStore.organizationUserEmailClaims
        ) ?? []
        return listed.filter { GhostRulebook.segment($0) == segment.canonicalSegment }
    }
    
    // MARK: - Access Denied (non-admins)
    
    private var manageUsersAccessDeniedView: some View {
        VStack(spacing: 18) {
            Spacer()
            PPIconTile(symbol: "lock.shield.fill", family: .system, size: PPMetrics.quickActionIcon, lifted: true)
            Text("Manage Users")
                .font(.system(.title2, design: .rounded))
                .fontWeight(.bold)
            Text("Only users with admin access can manage users. If you need access, ask an administrator.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal)
            Spacer()
        }
        .padding(20)
    }
    
    // MARK: - Empty State
    
    private var emptyStateView: some View {
        VStack(spacing: 24) {
            Spacer()
            
            PPIconTile(symbol: "person.3.fill", family: .people, size: PPMetrics.quickActionIcon, lifted: true)
            
            VStack(spacing: 8) {
                Text("No Users Yet")
                    .font(.system(.title2, design: .rounded))
                    .fontWeight(.bold)
                
                Text("Add your first user to get started")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            
            if userStore.canManageUsers() {
            Button("Add First User") {
                showingAddUser = true
            }
            .accessibilityIdentifier("manageUsers.addFirstUser")
            .ppProminentCapsule()
            .onlineOnly(isOnline: smartCache.isOnline)
            }
            
            Spacer()
        }
        .padding(20)
    }
    
    // MARK: - Tab Selector
    
    private var tabSelector: some View {
        HStack(spacing: 0) {
            TabButton(title: "Admins", isSelected: selectedTab == 0) {
                selectedTab = 0
            }
            
            TabButton(title: "Managers", isSelected: selectedTab == 1) {
                selectedTab = 1
            }
            
            TabButton(title: "Operatives", isSelected: selectedTab == 2) {
                selectedTab = 2
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(Color(.systemGroupedBackground))
    }
    
    // MARK: - Tab Content
    
    private var tabContent: some View {
        Group {
            switch selectedTab {
            case 0:
                adminsList
            case 1:
                managersList
            case 2:
                operativesList
            default:
                EmptyView()
            }
        }
    }
    
    // MARK: - Filtered Lists
    
    private var adminsList: some View {
        let admins = rosterListed(
            userStore.rosterList(.admins),
            segment: rosterSegment
        )
        return List {
            ForEach(admins) { user in
                ManageUserRowView(user: user, showAdminBadge: false) {
                    guard user.isStoredUserDocument else { return }
                    selectedUser = user
                }
                .environmentObject(userStore)
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    if userStore.canDeleteUser(user) && smartCache.isOnline {
                        Button(role: .destructive, action: {
                            userToDelete = user
                            showingDeleteConfirmation = true
                        }) {
                            Label("Delete", systemImage: "trash")
                        }
                            .accessibilityIdentifier("manageUsers.row.\(user.id).delete2")
                    }
                }
            }
        }
        .listStyle(PlainListStyle())
    }
    
    private var managersList: some View {
        let managers = rosterListed(
            userStore.rosterList(.managers),
            segment: rosterSegment
        )
        return List {
            ForEach(managers) { user in
                ManageUserRowView(user: user, showAdminBadge: user.permissions.adminAccess || user.isSuperAdmin) {
                    guard user.isStoredUserDocument else { return }
                    selectedUser = user
                }
                .environmentObject(userStore)
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    if userStore.canDeleteUser(user) && smartCache.isOnline {
                        Button(role: .destructive, action: {
                            userToDelete = user
                            showingDeleteConfirmation = true
                        }) {
                            Label("Delete", systemImage: "trash")
                        }
                            .accessibilityIdentifier("manageUsers.row.\(user.id).delete3")
                    }
                }
            }
        }
        .listStyle(PlainListStyle())
    }
    
    private var operativesList: some View {
        let operatives = rosterListed(
            userStore.rosterList(.operatives),
            segment: rosterSegment
        )
        return List {
            ForEach(operatives) { user in
                ManageUserRowView(user: user, showAdminBadge: false) {
                    guard user.isStoredUserDocument else { return }
                    selectedUser = user
                }
                .environmentObject(userStore)
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    if userStore.canDeleteUser(user) && smartCache.isOnline {
                        Button(role: .destructive, action: {
                            userToDelete = user
                            showingDeleteConfirmation = true
                        }) {
                            Label("Delete", systemImage: "trash")
                        }
                            .accessibilityIdentifier("manageUsers.row.\(user.id).delete4")
                    }
                }
            }
        }
        .listStyle(PlainListStyle())
    }
}

// MARK: - Badge flow (matches manage-users-iphone.html flex-wrap badges)

private struct ManageUserBadgeFlow: View {
    struct Badge: Identifiable {
        let id = UUID()
        let label: String
        let foreground: Color
        let background: Color
        let border: Color?

        init(label: String, foreground: Color, background: Color, border: Color?) {
            self.label = label
            self.foreground = foreground
            self.background = background
            self.border = border
        }
    }

    let badges: [Badge]

    var body: some View {
        FlowLayout(spacing: 6) {
            ForEach(badges) { badge in
                Text(badge.label)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(badge.foreground)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(badge.background)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay {
                        if let border = badge.border {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .stroke(border, lineWidth: 1)
                        }
                    }
            }
        }
    }
}

/// Simple left-to-right wrapping layout for badge chips.
private struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > maxWidth {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            rowHeight = max(rowHeight, size.height)
            x += size.width + spacing
        }
        return CGSize(width: maxWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

// MARK: - User Row View

struct ManageUserRowView: View {
    @EnvironmentObject var userStore: UserStore
    @EnvironmentObject private var smartCache: SmartCacheService
    
    let user: AppUser
    var showAdminBadge: Bool = false
    let onTap: () -> Void
    
    @State private var isSendingSignUpEmail = false
    @State private var isSendingResetPassword = false
    @State private var asksToSendReset = false
    @State private var rowEmailFeedback: String?
    
    // Check if current user is admin/super admin
    private var canSendSignUpEmail: Bool {
        guard let currentUser = userStore.displayUser else { return false }
        return currentUser.isSuperAdmin || currentUser.permissions.adminAccess
    }
    
    // Check if this user is a manager or operative (not admin)
    private var isManagerOrOperative: Bool {
        return (user.permissions.manager || user.permissions.operativeMode) && !user.permissions.adminAccess && !user.isSuperAdmin
    }
    
    /// Password reset on the row: anyone who has completed signup, except only a super admin may reset another super admin.
    /// Not for an Operatives manager whose own company is another one: the reset writes an invitation, which the rules refuse.
    private var canShowPasswordResetOnRow: Bool {
        guard user.passwordSet, !userStore.isVisitingOperativesManager else { return false }
        if user.isSuperAdmin {
            return userStore.currentUser?.isSuperAdmin == true
        }
        return true
    }
    
    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 13) {
                    avatarView
                    VStack(alignment: .leading, spacing: 2) {
                        Text(user.fullName.isEmpty ? user.email : user.fullName)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        // RULEBOOK 1.34.0 §11: a ghost has no email; its row says "No app login" instead.
                        Text(user.email.isEmpty ? GhostRulebook.badge(user) : user.email)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    HStack(spacing: 9) {
                        if user.passwordSet && canShowPasswordResetOnRow {
                            keyActionButton
                        } else if canSendSignUpEmail && !user.passwordSet && isManagerOrOperative && !user.email.isEmpty {
                            signUpActionButton
                        }
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
                if !badges.isEmpty {
                    ManageUserBadgeFlow(badges: badges.map {
                        ManageUserBadgeFlow.Badge(label: $0.label, foreground: $0.foreground, background: $0.background, border: $0.border)
                    })
                        .padding(.top, 12)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 13)
            .background(PPColor.card, in: RoundedRectangle(cornerRadius: PPMetrics.rowCardRadius, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: PPMetrics.rowCardRadius, style: .continuous))
        }
        .accessibilityIdentifier("manageUserRow.chevronRight")
        .buttonStyle(.plain)
        .alert("Email", isPresented: Binding(
            get: { rowEmailFeedback != nil },
            set: { if !$0 { rowEmailFeedback = nil } }
        )) {
            Button("OK") { rowEmailFeedback = nil }
                .accessibilityIdentifier("manageUserRow.ok")
        } message: {
            if let message = rowEmailFeedback {
                Text(message)
            }
        }
        .alert("Send a password reset email?", isPresented: $asksToSendReset) {
            Button("Send email") { sendPasswordResetFromRow() }
                .accessibilityIdentifier("manageUserRow.passwordReset.send")
            Button("Cancel", role: .cancel) {}
                .accessibilityIdentifier("manageUserRow.passwordReset.cancel")
        } message: {
            Text("To \(user.fullName.isEmpty ? user.email : "\(user.fullName) (\(user.email))").")
        }
    }

    private var avatarView: some View {
        Text(userInitials)
            .font(.system(size: 16, weight: .bold, design: .rounded))
            .foregroundStyle(.white)
            .frame(width: 46, height: 46)
            .background(avatarFamily.gradient, in: Circle())
            .overlay(Circle().strokeBorder(Color.white.opacity(0.22), lineWidth: 0.5))
    }

    /// Same role order as the old avatar colours: operative, then admin, then everyone else.
    private var avatarFamily: PPFamily {
        if user.permissions.operativeMode { return .sites }
        if user.permissions.adminAccess || user.isSuperAdmin { return .people }
        return .plan
    }

    private var userInitials: String {
        let f = user.firstName.prefix(1)
        let s = user.surname.prefix(1)
        let combined = "\(f)\(s)".uppercased()
        if combined.trimmingCharacters(in: .whitespaces).isEmpty {
            return String(user.email.prefix(2)).uppercased()
        }
        return combined
    }

    private struct RowBadge: Identifiable {
        let id = UUID()
        let label: String
        let foreground: Color
        let background: Color
        let border: Color?
    }

    static func adminBadgeLabel(_ user: AppUser) -> String {
        user.isSuperAdmin ? "Super Admin" : "Administrator"
    }

    private var badges: [RowBadge] {
        var items: [RowBadge] = []
        if user.isSuperAdmin || user.permissions.adminAccess {
            // As on the website: the Super Admin's badge names them so.
            items.append(.init(label: Self.adminBadgeLabel(user), foreground: Color(red: 0xE1 / 255, green: 0x1D / 255, blue: 0x48 / 255), background: Color(red: 0xFD / 255, green: 0xEC / 255, blue: 0xF1 / 255), border: nil))
        } else if user.permissions.manager {
            items.append(.init(label: "Manager", foreground: ManageUserProfilePalette.listBlue, background: ManageUserProfilePalette.chipBlueBg, border: nil))
        } else if user.permissions.operativeMode {
            items.append(.init(label: "Operative", foreground: Color(red: 0x15 / 255, green: 0xA3 / 255, blue: 0x4A / 255), background: Color(red: 0xE9 / 255, green: 0xF9 / 255, blue: 0xEF / 255), border: nil))
        }
        if let trade = tradeBadgeLabel {
            items.append(.init(label: trade, foreground: ManageUserProfilePalette.textSecondary, background: ProjectWorksRevampColors.grayTint, border: ProjectWorksRevampColors.searchBorder))
        }
        // RULEBOOK 1.34.0 §11 `ghostBadgeLabel`: "No app login" (or "No app login · Invited").
        let ghostBadge = GhostRulebook.badge(user)
        if !ghostBadge.isEmpty {
            items.append(.init(label: ghostBadge, foreground: ManageUserProfilePalette.textSecondary, background: ProjectWorksRevampColors.grayTint, border: ProjectWorksRevampColors.searchBorder))
        }
        if user.rosterSegment == .inactive {
            items.append(.init(label: "Inactive", foreground: ManageUserProfilePalette.textSecondary, background: ProjectWorksRevampColors.grayTint, border: nil))
        } else if user.rosterSegment == .pending {
            items.append(.init(label: "Pending invite", foreground: Color(red: 0xE0 / 255, green: 0x86 / 255, blue: 0x00 / 255), background: Color(red: 0xFF / 255, green: 0xF5 / 255, blue: 0xE6 / 255), border: nil))
        } else if user.passwordSet && !user.isGhost {
            items.append(.init(label: "Verified", foreground: Color(red: 0x15 / 255, green: 0xA3 / 255, blue: 0x4A / 255), background: Color(red: 0xE9 / 255, green: 0xF9 / 255, blue: 0xEF / 255), border: nil))
        }
        if showAdminBadge && !(user.isSuperAdmin || user.permissions.adminAccess) {
            items.insert(.init(label: "Admin", foreground: Color(red: 0xE1 / 255, green: 0x1D / 255, blue: 0x48 / 255), background: Color(red: 0xFD / 255, green: 0xEC / 255, blue: 0xF1 / 255), border: nil), at: 0)
        }
        return items
    }

    private var tradeBadgeLabel: String? {
        if let custom = user.tradeTypeCustom?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            return custom
        }
        if let preset = user.tradeTypePreset?.trimmingCharacters(in: .whitespacesAndNewlines), !preset.isEmpty, preset != "Other" {
            return preset
        }
        return nil
    }

    @ViewBuilder
    private var keyActionButton: some View {
        // One touch on this small button never sends an email: it asks first (owner, 31 December).
        Button(action: { asksToSendReset = true }) {
            Group {
                if isSendingResetPassword {
                    ProgressView().scaleEffect(0.75)
                } else {
                    Image(systemName: "key.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(ManageUserProfilePalette.chipPurpleFg)
                }
            }
            .frame(width: 30, height: 30)
            .background(ManageUserProfilePalette.chipPurpleBg)
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .accessibilityIdentifier("manageUserRow.sendPasswordReset")
        .buttonStyle(.plain)
        .disabled(isSendingResetPassword || isSendingSignUpEmail || !smartCache.isOnline)
        .accessibilityLabel("Send password reset email")
    }

    @ViewBuilder
    private var signUpActionButton: some View {
        Button(action: { sendSignUpEmail() }) {
            Group {
                if isSendingSignUpEmail {
                    ProgressView().scaleEffect(0.75)
                } else {
                    Image(systemName: "envelope.badge.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(ManageUserProfilePalette.listBlue)
                }
            }
            .frame(width: 30, height: 30)
            .background(ManageUserProfilePalette.chipBlueBg)
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .accessibilityIdentifier("manageUserRow.resendSignUp")
        .buttonStyle(.plain)
        .disabled(isSendingSignUpEmail || isSendingResetPassword || !smartCache.isOnline)
        .accessibilityLabel("Resend sign-up email with verification code")
    }
    
    private func sendSignUpEmail() {
        isSendingSignUpEmail = true
        rowEmailFeedback = nil

        Task {
            do {
                // AGENTS rule 2: the invitation is for the open organisation (never `user.organizationId`, the person's
                // home company), so `sendEmail` finds it in the organisation it is sent from.
                let openOrgId = try userStore.requireOpenOrganizationId()
                // RULEBOOK 1.190.0 §11: the open invitation again; a new one only when there is none and none can be open.
                let invitationId = try await ResendInvitation.invitationId(for: user, organizationId: openOrgId, userStore: userStore)
                let emailProblem = await userStore.sendSignUpEmailWithVerification(
                    email: user.email,
                    firstName: user.firstName,
                    surname: user.surname,
                    invitationId: invitationId,
                    organizationId: openOrgId
                )
                showSignUpEmailResult(problem: emailProblem)
            } catch {
                await MainActor.run {
                    isSendingSignUpEmail = false
                    rowEmailFeedback = ResendInvitation.failureText(error)
                    Feedback.saved(false)
                }
            }
        }
    }

    private func showSignUpEmailResult(problem: String?) {
        isSendingSignUpEmail = false
        if let problem {
            rowEmailFeedback = "❌ The sign-up email was not sent: \(problem). Please try again."
        } else {
            rowEmailFeedback = "✅ Sign-up email with verification code sent successfully to \(user.email)"
        }
        Feedback.saved(problem == nil)
    }
    
    private func sendPasswordResetFromRow() {
        isSendingResetPassword = true
        rowEmailFeedback = nil
        Task {
            let resetProblem = await userStore.sendPasswordResetEmail(to: user.email)
            let success = resetProblem == nil
            await MainActor.run {
                isSendingResetPassword = false
                rowEmailFeedback = success
                    ? "✅ Password reset email sent to \(user.email)."
                    : "❌ The password reset email was not sent: \(resetProblem ?? "unknown error")."
                Feedback.saved(success)
            }
        }
    }
}

// MARK: - Edit user dialogs (split out to keep EditUserView type-checkable)

private struct EditUserDialogModifier: ViewModifier {
    let user: AppUser
    @EnvironmentObject var notificationService: NotificationService
    @Binding var showingDeleteConfirmation: Bool
    @Binding var showingDeactivateConfirmation: Bool
    @Binding var saveErrorMessage: String?
    @Binding var showingEmploymentTypeConfirmation: Bool
    @Binding var employmentTypeConfirmationAccepted: Bool
    @Binding var showingEmploymentTypeEffectiveDatePicker: Bool
    @Binding var employmentTypeEffectiveDate: Date
    let employmentTypeDraft: EmploymentType
    @Binding var showingPayeDayRateWarning: Bool
    @Binding var pendingPayeDayRateText: String?
    @Binding var showingDayRateEffectiveChoice: Bool
    @Binding var showingQualificationsEditor: Bool
    @Binding var operativeForQualificationsEditor: Operative?
    let linkedOperative: Operative?
    let canEditPermissionsMatrix: Bool
    let operativeStore: OperativeStore
    let firebaseBackend: FirebaseBackend
    let userStore: UserStore
    @Binding var showingProfilePhotoSourcePicker: Bool
    @Binding var profilePhotoPickerSource: UIImagePickerController.SourceType
    @Binding var showingProfileImagePicker: Bool
    @Binding var pickedProfileImage: UIImage?
    @Binding var profilePhotoUploadMessage: String?
    let onDelete: () -> Void
    let onDeactivate: () -> Void
    let onPersistEdits: (Date?, Date?) -> Void
    let onUploadProfilePhoto: (UIImage) -> Void
    let calendarStartOfDay: (Date) -> Date
    let calendarStartOfTomorrow: () -> Date

    func body(content: Content) -> some View {
        content
            .alert("Delete user?", isPresented: $showingDeleteConfirmation) {
                Button("Cancel", role: .cancel) { }
                    .accessibilityIdentifier("editUserDialogModifier.cancel")
                Button("Delete", role: .destructive, action: onDelete)
                    .accessibilityIdentifier("editUserDialogModifier.delete")
            } message: {
                deleteUserAlertMessage
            }
            .alert("Deactivate user?", isPresented: $showingDeactivateConfirmation) {
                Button("Cancel", role: .cancel) { }
                    .accessibilityIdentifier("editUserDialogModifier.cancel2")
                Button("Deactivate", role: .destructive, action: onDeactivate)
                    .accessibilityIdentifier("editUserDialogModifier.deactivate")
            } message: {
                Text("Are you sure you want to deactivate \(user.fullName)? They will not be able to sign in until an administrator reactivates them.")
            }
            .alert("Could Not Save", isPresented: saveErrorPresented) {
                Button("OK") { saveErrorMessage = nil }
                    .accessibilityIdentifier("editUserDialogModifier.ok")
            } message: {
                if let msg = saveErrorMessage {
                    Text(msg)
                }
            }
            .alert("Change Employment Type?", isPresented: $showingEmploymentTypeConfirmation) {
                Button("Cancel", role: .cancel) {
                    employmentTypeConfirmationAccepted = false
                }
                    .accessibilityIdentifier("editUserDialogModifier.cancel3")
                Button("Confirm Change") {
                    employmentTypeConfirmationAccepted = true
                    employmentTypeEffectiveDate = calendarStartOfDay(Date())
                    showingEmploymentTypeEffectiveDatePicker = true
                }
                    .accessibilityIdentifier("editUserDialogModifier.confirmChange")
            } message: {
                Text("You are changing employment type to \(employmentTypeDraft.title). This affects timesheet access and rate handling.")
            }
            .alert("PAYE rate", isPresented: $showingPayeDayRateWarning) {
                Button("OK", role: .cancel) {
                    pendingPayeDayRateText = nil
                }
                    .accessibilityIdentifier("editUserDialogModifier.ok2")
            } message: {
                Text("This user is currently set as PAYE. If you add a rate, it will appear on the weekly report and on their timesheet.")
            }
            .sheet(isPresented: $showingEmploymentTypeEffectiveDatePicker) {
                employmentTypeEffectiveDateSheet
            }
            .confirmationDialog(
                "Rate change",
                isPresented: $showingDayRateEffectiveChoice,
                titleVisibility: .visible
            ) {
                Button("Today") {
                    onPersistEdits(calendarStartOfDay(Date()), nil)
                }
                    .accessibilityIdentifier("editUserDialogModifier.today")
                Button("Tomorrow") {
                    onPersistEdits(calendarStartOfTomorrow(), nil)
                }
                    .accessibilityIdentifier("editUserDialogModifier.tomorrow")
                Button("Cancel", role: .cancel) {}
                    .accessibilityIdentifier("editUserDialogModifier.cancel4")
            } message: {
                Text("When the rate is changed, the weekly report and invoicing use the new rate from the working day you choose. If you want the new rate to apply from tomorrow, choose Tomorrow.")
            }
            .sheet(isPresented: $showingQualificationsEditor, onDismiss: { operativeForQualificationsEditor = nil }) {
                qualificationsEditorSheet
            }
            .confirmationDialog("Profile photo", isPresented: $showingProfilePhotoSourcePicker, titleVisibility: .visible) {
                if UIImagePickerController.isSourceTypeAvailable(.camera) {
                    Button("Take Photo") {
                        profilePhotoPickerSource = .camera
                        showingProfileImagePicker = true
                    }
                        .accessibilityIdentifier("editUserDialogModifier.takePhoto")
                }
                Button("Photo Library") {
                    profilePhotoPickerSource = .photoLibrary
                    showingProfileImagePicker = true
                }
                    .accessibilityIdentifier("editUserDialogModifier.photoLibrary")
                Button("Cancel", role: .cancel) {}
                    .accessibilityIdentifier("editUserDialogModifier.cancel5")
            }
            .sheet(isPresented: $showingProfileImagePicker) {
                ProfileImagePicker(image: $pickedProfileImage, sourceType: profilePhotoPickerSource, onRefused: { profilePhotoUploadMessage = $0 })
            }
            .onChange(of: pickedProfileImage) { _, newImage in
                guard let newImage else { return }
                pickedProfileImage = nil
                onUploadProfilePhoto(newImage)
            }
            .alert("Profile photo", isPresented: profilePhotoUploadPresented) {
                Button("OK") { profilePhotoUploadMessage = nil }
                    .accessibilityIdentifier("editUserDialogModifier.ok3")
            } message: {
                if let profilePhotoUploadMessage {
                    Text(profilePhotoUploadMessage)
                }
            }
    }

    @ViewBuilder
    private var qualificationsEditorSheet: some View {
        if let operative = operativeForQualificationsEditor ?? linkedOperative {
            OperativeQualificationsEditorView(
                operative: operative,
                title: "Qualifications",
                canEditAssignments: canEditPermissionsMatrix
            )
            .environmentObject(operativeStore)
            .environmentObject(firebaseBackend)
            .environmentObject(notificationService)
            .environmentObject(userStore)
        }
    }

    private var saveErrorPresented: Binding<Bool> {
        Binding(
            get: { saveErrorMessage != nil },
            set: { if !$0 { saveErrorMessage = nil } }
        )
    }

    private var profilePhotoUploadPresented: Binding<Bool> {
        Binding(
            get: { profilePhotoUploadMessage != nil },
            set: { if !$0 { profilePhotoUploadMessage = nil } }
        )
    }

    /// RULEBOOK 1.181.0 §11 (P483) `deleteUserQuestion`, with what `userDeleteWrites` does to their bookings.
    private var deleteUserAlertMessage: some View {
        Text(CanonicalBusinessEngine.deleteUserQuestionText(
            firstName: user.firstName, surname: user.surname, email: user.email,
            actorManagesOperatives: userStore.actorManagesOperativesOnly,
            onlyLeavesThisCompany: userStore.ownCompanyIsAnother(user)
        ))
    }

    private var employmentTypeEffectiveDateSheet: some View {
        let london = CanonicalBusinessEngine.businessCalendar
        let today = london.startOfDay(for: Date())
        let tomorrow = london.date(byAdding: .day, value: 1, to: today) ?? today
        return NavigationStack {
            Form {
                Section {
                    Text("When should \(employmentTypeDraft.title) start? Timesheets and the weekly report use the type that applies on each working day.")
                        .font(.subheadline)
                }
                Section {
                    Button("Today") {
                        showingEmploymentTypeEffectiveDatePicker = false
                        onPersistEdits(nil, today)
                    }
                    .accessibilityIdentifier("editUser.employmentEffective.today")
                    Button("Tomorrow") {
                        showingEmploymentTypeEffectiveDatePicker = false
                        onPersistEdits(nil, tomorrow)
                    }
                    .accessibilityIdentifier("editUser.employmentEffective.tomorrow")
                }
                Section("Or pick a working day") {
                    DatePicker(
                        "Employment date",
                        selection: $employmentTypeEffectiveDate,
                        displayedComponents: .date
                    )
                    .closesCalendarOnDayPick(employmentTypeEffectiveDate)
                    .environment(\.calendar, OrganizationRulebookContext.calendar)
                    .environment(\.timeZone, OrganizationRulebookContext.timeZone)
                    .accessibilityIdentifier("editUserDialogModifier.selectTheDateThisUserStarts")
                    Button("Use this date") {
                        let selected = london.startOfDay(for: employmentTypeEffectiveDate)
                        showingEmploymentTypeEffectiveDatePicker = false
                        onPersistEdits(nil, selected)
                    }
                    .accessibilityIdentifier("editUserDialogModifier.save")
                }
            }
            .navigationTitle("Employment type")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        employmentTypeConfirmationAccepted = false
                        showingEmploymentTypeEffectiveDatePicker = false
                    }
                    .accessibilityIdentifier("editUserDialogModifier.cancel6")
                }
            }
        }
    }
}

// MARK: - Edit User View

struct EditUserView: View {
    @EnvironmentObject var userStore: UserStore
    @EnvironmentObject var bookingStore: BookingStore
    @EnvironmentObject var operativeStore: OperativeStore
    @EnvironmentObject var holidayStore: HolidayStore
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    @EnvironmentObject var notificationService: NotificationService
    @EnvironmentObject private var smartCache: SmartCacheService
    @Environment(\.dismiss) private var dismiss
    
    let user: AppUser
    /// When `true` (e.g. opened from the Managers roster shortcut), hide **Admin Access** — grant admin only via Change user type in full Manage Users.
    let suppressAdminAccessToggle: Bool
    @State private var permissions: UserPermissions
    /// The stored permissions the editor's draft started from. A save writes only the flags changed against this,
    /// and the draft follows the live row while nothing has been changed (RULEBOOK §1 partial writes).
    @State private var permissionsBaseline: UserPermissions
    @State private var isUpdating = false
    @State private var isActive: Bool
    @State private var showingDeleteConfirmation = false
    @State private var isResendingEmail = false
    @State private var resendEmailMessage: String?
    @State private var isSendingSignUpEmail = false
    @State private var signUpEmailMessage: String?
    @State private var isSendingResetPassword = false
    @State private var resetPasswordMessage: String?
    @State private var isTransferringSuperAdmin = false
    @State private var transferSuperAdminMessage: String?
    @State private var showingChangeSuperAdminPicker = false
    @State private var showingChangeSuperAdminConfirmation = false
    @State private var pendingSuperAdminUserId: String?
    @State private var isUpdatingActiveStatus = false
    @State private var activeStatusMessage: String?
    @State private var showingHolidayReport = false
    @State private var saveErrorMessage: String?
    /// Fault 77: the person was deleted, but not everything of theirs was removed. OK closes the screen.
    @State private var deleteStopped: PersonDeleteStopped?
    @State private var selectedAssignedManagerUserId: String?
    @State private var selectedLineManagerUserIds: Set<String> = []
    @State private var hasNoLineManagerDraft = false
    @State private var showingLineManagerPicker = false
    /// RULEBOOK 1.33.0 §11: the unaccepted invitation the signed-in manager sent this person, if any.
    @State private var sentInvitation: (accepted: Bool, invitedBy: String)?
    @State private var showingSelfBookOffConfirmation = false
    @State private var selfBookOffConfirmationAccepted = false
    @State private var dayRateText: String
    /// RULEBOOK 1.26.1 §8: the pay editor's record (`UserStore.payEditorRecord`, `CanonicalBusinessEngine`
    /// `payEditorStartingValues`) — the starting value AND the save baseline. Nil until read; while `privatePay` is off
    /// it is never read and the stored document is used, as before. 1.184.0: switch off, it is kept for somebody whose
    /// rate is changed in another company (`payChangedElsewhere`), without that rate.
    @State private var payRecord: AppUser?
    /// RULEBOOK 1.26.1 §8: read again when the security switches change while the editor is open (`PayEditorLoadGate`).
    @State private var payLoadGate = PayEditorLoadGate()
    /// The record the pay drafts were last seeded from; an untouched draft follows a re-read (nil: the opened row).
    @State private var payDraftSeed: AppUser?
    /// RULEBOOK 1.14.0 `payRateRequiredError`, shown under the rate field after a refused save.
    @State private var payRateFieldError: String?
    @State private var dayRateHistory: [OperativeDayRateHistoryEntry] = []
    /// The live pay-history rows by listener (`rateHistoryListenQueries`), merged by document id when shown.
    @State private var liveRateHistoryRows: [String: LiveDocumentRows] = [:]
    /// One id per Edit User screen, so two open screens never share (and remove) each other's pay-history listeners.
    @State private var rateHistoryListenerInstance = UUID().uuidString
    @State private var showingQualificationsEditor = false
    @State private var operativeForQualificationsEditor: Operative?
    @State private var openingQualificationsEditor = false
    @State private var showingDayRateEffectiveChoice = false
    @State private var tradePresetRaw: String
    @State private var tradeCustomText: String
    @State private var editFirstName: String
    @State private var editSurname: String
    @State private var editEmail: String
    @State private var editMobile: String
    @State private var didSyncIdentityDrafts = false
    /// The person as the boxes were filled. What the person at this screen changed is asked against this copy, never
    /// against the list as it reads now: a number, an email or "inactive" a colleague saved meanwhile is no change made
    /// here, so it is not put back. `permissionsBaseline`, `payDraftSeed` and `leaveEntitlementSeed` are the same for the
    /// toggles, the pay and the leave figures.
    @State private var openedUser: AppUser
    @State private var showingAdminAccessLockedMessage = false
    /// The message for a locked permission row (`ADMIN_LOCKED_PERMISSION_MESSAGE` for an admin's locked toggles).
    @State private var lockedPermissionMessage = UserRoleTransitionPolicy.adminAccessLockedUntilAccountTypeChanges
    @State private var showingProfilePhotoSourcePicker = false
    @State private var profilePhotoPickerSource: UIImagePickerController.SourceType = .photoLibrary
    @State private var showingProfileImagePicker = false
    @State private var pickedProfileImage: UIImage?
    @State private var isUploadingProfilePhoto = false
    @State private var profilePhotoUploadMessage: String?
    @State private var showingChangeUserType = false
    /// RULEBOOK 1.34.0 §11: Give app access (admins, a ghost not yet invited).
    @State private var showingGiveAppAccess = false
    @State private var ghostAccessEmail = ""
    @State private var ghostAccessMessage: String?
    @State private var isGivingAppAccess = false
    @State private var changeUserTypeDraft: ManagedAccountKind = .operative
    @State private var managerSelfBookDraft = false
    @State private var managerTransitionOperatives = false
    @State private var managerTransitionQualifications = true
    @State private var managerTransitionWeeklyReports = false
    @State private var managerTransitionDailyOverview = true
    @State private var managerTransitionSubContractors = false
    @State private var managerTransitionProjects = false
    @State private var managerTransitionSmallWorks = false
    @State private var operativeTransitionMaterials = false
    @State private var operativeTransitionSiteAudit = true
    @State private var isApplyingUserType = false
    @State private var userTypeChangeMessage: String?
    /// Somebody whose own company is another one: the switches their membership here holds, as the sheet read them.
    @State private var userTypeSwitchesHere: [String: Bool]?
    @State private var userTypeSwitchesUnread = false
    @State private var showingPromoteToAdminConfirmation = false
    @State private var showingDeactivateConfirmation = false
    @State private var annualLeaveDaysText: String
    @State private var annualLeaveStartMonth: Int
    @State private var annualLeaveEndMonth: Int
    @State private var annualLeaveCarriesOver: Bool
    /// `users/{uid}.employmentStartDate` draft (`YYYY-MM-DD`, empty = none). RULEBOOK 1.13.0 §4.4, admins only.
    @State private var employmentStartDateDraft: String
    @State private var annualLeaveEnabledDraft: Bool
    @State private var remainingLeaveText = ""
    /// The allowance figures the editor was opened with; the save writes only what changed against them (review of #258).
    @State private var leaveEntitlementSeed: AnnualLeaveEntitlementDraft
    @State private var baselineRemainingText = ""
    /// RULEBOOK 1.40.0 §4.4: this person's manual adjustments, for the remaining figure shown (read only).
    @StateObject private var leaveAdjustmentsModel = AnnualLeaveAdjustmentsModel()
    /// RULEBOOK 1.40.0 (review r306 #2): the employment type from the person's pay record.
    @StateObject private var leaveEmploymentModel = AnnualLeaveEmploymentModel()
    @State private var employmentTypeDraft: EmploymentType
    /// Somebody chose a type in the menu: for a person with none here ("Not set"), Self-employed is a change too.
    @State private var employmentTypeChosen = false
    @State private var showingEmploymentTypeConfirmation = false
    @State private var employmentTypeConfirmationAccepted = false
    @State private var showingEmploymentTypeEffectiveDatePicker = false
    @State private var employmentTypeEffectiveDate = Date()
    @State private var vatDraft = SensitiveFieldDraft()
    @State private var utrDraft = SensitiveFieldDraft()
    @State private var isLoadingTaxIds = false
    @State private var taxIdsRead = TaxIdsRead.loading
    /// What was typed when they were invited, filled in and not saved: somebody whose own company is another one, for admins.
    @State private var invitationHere: InvitationDetails?
    @State private var showingPayeDayRateWarning = false
    @State private var pendingPayeDayRateText: String?

    init(user: AppUser, suppressAdminAccessToggle: Bool = false) {
        self.user = user
        self.suppressAdminAccessToggle = suppressAdminAccessToggle
        self._openedUser = State(initialValue: user)
        self._permissions = State(initialValue: user.permissions)
        self._permissionsBaseline = State(initialValue: user.permissions)
        self._isActive = State(initialValue: user.isActive)
        self._selectedAssignedManagerUserId = State(initialValue: user.assignedManagerUserId)
        // The stored ids until `syncEditUserDraftsFromStore` (onAppear) maps them with `lineManagerSelectedIds`.
        self._selectedLineManagerUserIds = State(initialValue: Set(user.lineManagerUserIds))
        self._hasNoLineManagerDraft = State(initialValue: user.hasNoLineManager)
        self._managerSelfBookDraft = State(initialValue: user.permissions.annualLeaveSelfBook)
        self._dayRateText = State(initialValue: Self.formatPayrollRateText(user: user))
        self._tradePresetRaw = State(initialValue: user.tradeTypePreset ?? "")
        self._tradeCustomText = State(initialValue: user.tradeTypeCustom ?? "")
        self._editFirstName = State(initialValue: user.firstName)
        self._editSurname = State(initialValue: user.surname)
        self._editEmail = State(initialValue: user.email)
        self._editMobile = State(initialValue: user.mobileNumber ?? "")
        self._annualLeaveDaysText = State(initialValue: EditUserView.formatAnnualLeaveDaysText(user.annualLeaveDaysPerYear))
        self._annualLeaveStartMonth = State(initialValue: user.annualLeaveYearStartMonth)
        self._annualLeaveEndMonth = State(initialValue: user.annualLeaveYearEndMonth)
        self._annualLeaveCarriesOver = State(initialValue: user.annualLeaveCarriesOver)
        self._leaveEntitlementSeed = State(initialValue: AnnualLeaveEntitlementDraft.seeded(from: user, formatDays: EditUserView.formatAnnualLeaveDaysText))
        self._employmentStartDateDraft = State(initialValue: user.employmentStartDate ?? "")
        self._annualLeaveEnabledDraft = State(initialValue: user.annualLeaveEnabled)
        self._employmentTypeDraft = State(initialValue: user.employmentType)
    }

    private static func formatAnnualLeaveDaysText(_ days: Double) -> String {
        let rounded = (days * 10).rounded() / 10
        if abs(rounded - Double(Int(rounded))) < 0.001 {
            return String(Int(rounded))
        }
        return String(format: "%.1f", rounded)
    }
    
    private var isManagerOperativeOnly: Bool {
        userStore.isActingManagerOperativeManagementOnly() && !userStore.isVisitingOperativesManager
    }
    
    private var canEditPermissionsMatrix: Bool {
        // RULEBOOK 1.31.0: the Super Admin edits their own profile (photo, name, contact); their permissions stay
        // locked (the save skips them on a Super Admin profile). Nobody else edits the Super Admin.
        // One test with the profile summary's "Edit profile" button (`UserStore.canOpenEditProfile`).
        userStore.canOpenEditProfile(displayedUser, opened: user) && !editsNameAndQualificationsOnly
    }

    /// The person at the screen is a manager with Operatives whose own company is another one: this page is then the name
    /// this company uses and the qualifications, which is all the security rules take from them.
    private var editsNameAndQualificationsOnly: Bool {
        userStore.canEditNameAndQualifications(displayedUser, opened: user)
    }

    /// Super Admin profile: the flag, or the organisation creator when those ids have drifted apart.
    private var isViewingSuperAdminProfile: Bool {
        user.isSuperAdmin || displayedUser.isSuperAdmin || userStore.isOrganizationCreator(userId: user.id)
    }

    /// Change Super Admin is only on the signed-in Super Admin's own profile (`canChangeSuperAdmin`): the company's creator
    /// too, with no Super Admin mark stored.
    private var canOfferChangeSuperAdmin: Bool {
        userStore.canChangeSuperAdmin(on: user) || userStore.canChangeSuperAdmin(on: displayedUser)
    }

    /// RULEBOOK 1.188.0 §11 `superAdminSuccessors`, by name. Only on the signed-in person's own profile.
    private var superAdminTransferCandidates: [AppUser] {
        userStore.superAdminSuccessors.filter { $0.id != user.id && $0.id != displayedUser.id }
    }

    private var pendingSuperAdminCandidate: AppUser? {
        guard let pendingSuperAdminUserId else { return nil }
        return superAdminTransferCandidates.first(where: { $0.id == pendingSuperAdminUserId })
            ?? userStore.organizationUsers.first(where: { $0.id == pendingSuperAdminUserId })
    }

    private var pendingSuperAdminConfirmationMessage: String {
        guard pendingSuperAdminUserId != nil else { return "" }
        return CanonicalBusinessEngine.superAdminChangeMessage(pendingSuperAdminCandidate)
    }

    private func rosterDisplayName(_ candidate: AppUser) -> String {
        let name = candidate.fullName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? candidate.email : name
    }
    
    /// Admin-level account tools (status, delete, some emails).
    private var canUseAdminAccountTools: Bool {
        userStore.hasAdminAccess()
    }
    
    /// RULEBOOK 1.31.0 (owner decision 7): a manager with the Operatives permission deactivates and deletes operatives
    /// (operative level only); `userDeleteRefusal` / the security rules still decide each write.
    private var canManageThisOperative: Bool {
        guard userStore.actorManagesOperativesOnly else { return false }
        let role = UserStore.staffAccountRole(for: displayedUser)
        return role.isOperativeMode && !role.isManager && !role.isAdmin && !role.isSuperAdmin
    }

    /// Password / invitation actions also available to managers who only manage operatives.
    private var canShowCredentialActions: Bool {
        // RULEBOOK 1.34.0 §11: a ghost has no login — no password reset or sign-up email (Give app access invites one).
        guard !isGhostProfile else { return false }
        return canUseAdminAccountTools || (isManagerOperativeOnly && (user.permissions.operativeMode || user.role == .operative))
    }

    /// RULEBOOK 1.34.0 §11: this person is a ghost operative (no login, no email, no phone, always self-employed).
    private var isGhostProfile: Bool { displayedUser.isGhost }

    /// RULEBOOK 1.34.0 §11 `canUpgradeGhost(viewer, ghost)`: an admin, an active ghost not yet invited.
    private var canGiveAppAccess: Bool {
        GhostRulebook.canUpgrade(viewer: userStore.currentUser, ghost: displayedUser)
    }

    /// Give app access: the email the invitation goes to (a converted row's `inviteEmailHint` pre-filled), then the
    /// rulebook's `ghostUpgradeWrites` and the usual set-up email (`UserStore.giveGhostAppAccess`).
    private var giveAppAccessSheet: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("name@company.com", text: $ghostAccessEmail)
                        .keyboardType(.emailAddress)
                        .textContentType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("editUser.giveAppAccess.email")
                } header: {
                    Text("Email")
                } footer: {
                    Text(CanonicalBusinessEngine.ghostUpgradeHelp)
                }
                if let ghostAccessMessage {
                    Section {
                        Text(ghostAccessMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle(CanonicalBusinessEngine.ghostUpgradeLabel)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showingGiveAppAccess = false }
                        .accessibilityIdentifier("editUser.giveAppAccess.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send invitation") { giveAppAccess() }
                        .accessibilityIdentifier("editUser.giveAppAccess.send")
                        .disabled(isGivingAppAccess || !smartCache.isOnline)
                }
            }
        }
    }

    private func giveAppAccess() {
        guard !isGivingAppAccess else { return }
        isGivingAppAccess = true
        ghostAccessMessage = nil
        let ghost = displayedUser
        let email = ghostAccessEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            let result = await userStore.giveGhostAppAccess(ghost, email: email)
            await MainActor.run {
                isGivingAppAccess = false
                if let error = result.error {
                    ghostAccessMessage = error
                    // App access was given but the email failed: the sheet closes (the invitation exists) and the
                    // message says to resend.
                    if result.invitationId != nil { showingGiveAppAccess = false }
                } else {
                    showingGiveAppAccess = false
                    ghostAccessMessage = "Invitation sent to \(email.lowercased()). They stay bookable as they are until they accept."
                }
                Feedback.saved(refusal: result.error)
            }
        }
    }
    
    private var linkedOperativeForUser: Operative? {
        let key: String
        if canEditIdentityDetails {
            let emailKey = editEmail.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            let fallback = displayedUser.email.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            key = emailKey.isEmpty ? fallback : emailKey
        } else {
            key = displayedUser.email.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // An empty email names nobody (ghosts have none); a converted ghost's row keeps the ghost's id (RULEBOOK 1.34.0).
        guard !key.isEmpty else {
            return operativeStore.operativeRow(for: displayedUser)
        }
        return operativeStore.allOperatives.first {
            $0.email.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) == key
        }
    }
    
    /// Fresh row from the store (e.g. after profile photo upload).
    private var displayedUser: AppUser {
        userStore.rosterRow(for: user.id) ?? user
    }
    
    private var canUploadProfilePhoto: Bool {
        canEditPermissionsMatrix
    }

    private var canEditIdentityDetails: Bool {
        canEditPermissionsMatrix && (!userStore.isOrganizationCreator(userId: user.id) || viewerIsEditedPerson)
    }

    private var identityDirty: Bool {
        guard canEditIdentityDetails else { return false }
        return identityDraft != UserIdentityDraft(openedUser)
    }

    private var nameHereDirty: Bool {
        let opened = UserIdentityDraft(openedUser)
        return identityDraft.firstName != opened.firstName || identityDraft.surname != opened.surname
    }

    /// The four contact boxes as on screen.
    private var identityDraft: UserIdentityDraft {
        UserIdentityDraft(firstName: editFirstName, surname: editSurname, email: editEmail, mobile: editMobile)
    }

    /// The line manager boxes as they stand are what is stored: they were just saved, or just filled again.
    private func openedTakesLineManagerBoxes() {
        openedUser.setLineManagerUserIds(Array(selectedLineManagerUserIds).sorted())
        openedUser.hasNoLineManager = hasNoLineManagerDraft
    }

    /// The rate (or type) on the boxes was just saved, while the page stays open for something that was not.
    private func openedTakesPay(_ change: (inout AppUser) -> Void) {
        var seed = payDraftSeed ?? openedUser
        change(&seed)
        payDraftSeed = seed
    }

    /// Manager accounts turn Admin Access on through Change user type, not this switch.
    private var isManagerLevelAccount: Bool {
        if user.isSuperAdmin || displayedUser.isSuperAdmin { return false }
        if permissions.adminAccess || user.role == .admin || displayedUser.role == .admin { return false }
        if permissions.operativeMode { return false }
        return permissions.manager || user.role == .manager || displayedUser.role == .manager
    }

    /// 17 Nov (owner bug): the annual leave allowance shows for every level, the Super Admin included (web
    /// `editUserAnnualLeaveSection`); only the Super Admin edits their own (`canEditTargetUserPermissions`).
    /// Known duplication: web decides the same in `lib/staff/editUserSections.ts`; change both together.
    private var shouldShowAnnualLeaveAccessToggle: Bool {
        guard userStore.canEditTargetUserPermissions(displayedUser) else { return false }
        return draftHasUserLevel
    }

    /// The draft has a user level (`userMissingLevel` false over its level flags, through `CanonicalBusinessEngine`),
    /// or the operative role, or it is the Super Admin's profile. Every level shows the allowance (web
    /// `editUserAnnualLeaveSection`).
    private var draftHasUserLevel: Bool {
        isViewingSuperAdminProfile || user.role == .operative || !RulebookRosterLists.inviteHasNoLevel(permissions)
    }

    private var annualLeaveAccessDirty: Bool {
        guard shouldShowAnnualLeaveAccessToggle else { return false }
        return annualLeaveEnabledDraft != openedUser.annualLeaveEnabled
    }

    private var annualLeaveAllowanceCopy: CanonicalBusinessEngine.CanonicalAnnualLeaveAllowanceCopy {
        CanonicalBusinessEngine.annualLeaveAllowanceCopy() ?? CanonicalBusinessEngine.CanonicalAnnualLeaveAllowanceCopy(
            toggleTitle: "Annual leave allowance",
            toggleDescription: "Turn off annual leave allowances using this toggle. This is generally used for self-employed staff who do not get paid annual leave, therefore they do not have a set number of days per year.",
            toggleNote: "When off, this person can still book and see annual leave. They see days taken in the company leave year, not a remaining balance or days per year.",
            remainingTitle: "Manually adjust this user's remaining annual leave allowance for this year",
            remainingNote: "This number will reset to the Days per year figure at the end of your company year."
        )
    }

    private var annualLeaveAccessSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            ManageUserSectionTitle(text: annualLeaveAllowanceCopy.toggleTitle)
            ManageUserCard {
                if displayedUser.detailsNotReadHere {
                    // 1.195.0: this company's leave settings for somebody of another company, "…" or "Not loaded".
                    Text(displayedUser.detailShown(nil, empty: ""))
                        .font(.caption)
                        .foregroundStyle(ManageUserProfilePalette.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .accessibilityIdentifier("editUser.leaveSettingsNotRead")
                } else {
                ManageUserPermissionToggleRow(
                    iconName: "calendar.badge.clock",
                    iconBackground: ManageUserProfilePalette.chipBlueBg,
                    iconForeground: ManageUserProfilePalette.chipBlueFg,
                    title: annualLeaveAllowanceCopy.toggleTitle,
                    subtitle: annualLeaveAllowanceCopy.toggleDescription,
                    isOn: $annualLeaveEnabledDraft,
                    isDisabled: !canEditPermissionsMatrix
                )
                Text(annualLeaveAllowanceCopy.toggleNote)
                    .font(.caption)
                    .foregroundStyle(ManageUserProfilePalette.textSecondary)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 12)
                }
            }
        }
    }

    private var shouldShowAnnualLeaveEntitlementSection: Bool {
        guard userStore.canEditTargetUserPermissions(displayedUser) else { return false }
        guard annualLeaveEnabledDraft, !displayedUser.detailsNotReadHere else { return false }
        // Every level, as web (17 Nov owner bug: admins and the Super Admin had no allowance fields on iPhone).
        return draftHasUserLevel
    }

    /// The remaining figure as the rulebook gives it, or nil until the pay record and the adjustments have loaded
    /// (review r306 #2, #9).
    private func remainingLeaveSummary(for subject: AppUser) -> AnnualLeaveUsageSummary? {
        let employment = leaveEmploymentModel.employment(for: subject, backend: firebaseBackend)
        guard employment.ready, leaveAdjustmentsModel.isLoaded(for: [subject.id]) else { return nil }
        let org = firebaseBackend.currentOrganization?.settings.annualLeaveDefaults ?? .default
        return AnnualLeavePolicy.usageSummary(
            bookings: holidayStore.myBookings(account: subject, operatives: operativeStore.allOperatives),
            daysPerYear: subject.annualLeaveDaysPerYear,
            startMonth: subject.annualLeaveYearStartMonth,
            endMonth: subject.annualLeaveYearEndMonth,
            carriesOver: subject.annualLeaveCarriesOver,
            annualLeaveEnabled: true,
            orgDaysPerYear: org.daysPerYear,
            orgStartMonth: org.startMonth,
            orgEndMonth: org.endMonth,
            yearAllowance: subject.annualLeaveYearAllowance,
            yearAllowanceKey: subject.annualLeaveYearAllowanceKey,
            employmentStartDayKey: subject.employmentStartDate,
            // RULEBOOK 1.40.0 §4.4: PAYE days only (the type from the pay record), with this year's adjustments.
            employment: employment.employment,
            adjustments: leaveAdjustmentsModel.rows(for: [subject.id])
        )
    }

    private func currentRemainingDays(for subject: AppUser) -> Double {
        remainingLeaveSummary(for: subject)?.remainingDays ?? 0
    }

    /// The Edit User remaining line: the figure, "Counting leave…" until it is known, or the read error.
    private func remainingLeaveLine(for subject: AppUser) -> String {
        if leaveAdjustmentsModel.failed(for: [subject.id]) { return AnnualLeaveAdjustmentsModel.readError }
        guard let summary = remainingLeaveSummary(for: subject) else { return "Counting leave…" }
        return "\(AnnualLeavePolicy.formatAllowanceDays(summary.remainingDays ?? 0)) days"
    }

    private func parsedRemainingForSave() -> Double? {
        let t = remainingLeaveText.replacingOccurrences(of: ",", with: ".").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let d = Double(t), d >= 0 else { return nil }
        return CanonicalBusinessEngine.snapLeaveDays(d)
    }

    private func parsedAnnualLeaveDaysForSave() -> Double? {
        let t = annualLeaveDaysText.replacingOccurrences(of: ",", with: ".").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let d = Double(t), d > 0 else { return nil }
        return AnnualLeavePolicy.clampDaysPerYear(d)
    }

    /// The allowance draft as on screen.
    private var leaveEntitlementDraft: AnnualLeaveEntitlementDraft {
        AnnualLeaveEntitlementDraft(
            daysText: annualLeaveDaysText,
            startMonth: annualLeaveStartMonth,
            endMonth: annualLeaveEndMonth,
            carriesOver: annualLeaveCarriesOver
        )
    }

    /// Changed against the figures the editor was opened with — never against the roster row as re-read, so a row
    /// re-parsed once the organisation's leave defaults arrive, or a stored 0, is not a change (review of #258).
    private var annualLeaveEntitlementDirty: Bool {
        guard shouldShowAnnualLeaveEntitlementSection else { return false }
        return !leaveEntitlementDraft.editedFields(since: leaveEntitlementSeed).isEmpty
            || remainingLeaveText != baselineRemainingText
    }

    /// RULEBOOK 1.13.0 §4.4: an admin changed the start date the leave year joined is pro rata from.
    private var employmentStartDateDirty: Bool {
        guard canUseAdminAccountTools else { return false }
        return employmentStartDateDraft != (openedUser.employmentStartDate ?? "")
    }

    private var employmentStartDateBinding: Binding<Date> {
        Binding(
            get: { OrganizationRulebookContext.date(fromDayKey: employmentStartDateDraft) ?? OrganizationRulebookContext.calendar.startOfDay(for: Date()) },
            set: { employmentStartDateDraft = OrganizationRulebookContext.dayKey($0) }
        )
    }

    @ViewBuilder
    private var employmentStartDateRow: some View {
        if canUseAdminAccountTools {
            VStack(alignment: .leading, spacing: 6) {
                Text("Start date")
                    .font(.subheadline.weight(.semibold))
                if employmentStartDateDraft.isEmpty {
                    Button("Set start date") {
                        employmentStartDateDraft = OrganizationRulebookContext.dayKey(Date())
                    }
                    .accessibilityIdentifier("editUser.employmentStartDate.set")
                } else {
                    HStack {
                        DatePicker("Start date", selection: employmentStartDateBinding, displayedComponents: .date)
                            .closesCalendarOnDayPick(employmentStartDateBinding.wrappedValue)
                            .labelsHidden()
                            .environment(\.timeZone, OrganizationRulebookContext.timeZone)
                            .accessibilityIdentifier("editUser.employmentStartDate")
                        Spacer()
                        Button("Clear") { employmentStartDateDraft = "" }
                            .accessibilityIdentifier("editUser.employmentStartDate.clear")
                    }
                }
                Text("The day this person started. Their allowance for that leave year is pro rata from it. Leave blank for a full allowance.")
                    .font(.caption)
                    .foregroundStyle(ManageUserProfilePalette.textSecondary)
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 14)
        }
    }

    private var annualLeaveEntitlementSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            ManageUserSectionTitle(text: "Annual leave")
            ManageUserCard {
                AnnualLeaveEntitlementEditor(
                    daysText: $annualLeaveDaysText,
                    startMonth: $annualLeaveStartMonth,
                    endMonth: $annualLeaveEndMonth,
                    carriesOver: $annualLeaveCarriesOver,
                    isEnabled: canEditPermissionsMatrix
                )
                .padding(14)
                // RULEBOOK 1.40.0 (owner decision 11 Nov H35): no "set remaining" box any more — days are added or taken
                // off with a reason on the person's annual leave page (Annual leave → Team); a stored override still
                // counts until its leave year ends.
                VStack(alignment: .leading, spacing: 6) {
                    Text("Remaining this leave year")
                        .font(.subheadline.weight(.semibold))
                    Text(remainingLeaveLine(for: userStore.rosterRow(for: user.id) ?? user))
                        .font(.body.weight(.semibold))
                        .monospacedDigit()
                        .accessibilityIdentifier("editUser.remainingLeave")
                    Text("To add or take off days, open this person on Annual leave → Team and choose Adjust leave. Each change needs a reason and is kept as history.")
                        .font(.caption)
                        .foregroundStyle(ManageUserProfilePalette.textSecondary)
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 14)
                .task(id: user.id) {
                    leaveAdjustmentsModel.listen(backend: firebaseBackend, userIds: [user.id])
                }
                employmentStartDateRow
            }
        }
    }

    private var headerDisplayName: String {
        guard canEditIdentityDetails else { return displayedUser.fullName }
        let combined = "\(editFirstName) \(editSurname)".trimmingCharacters(in: .whitespacesAndNewlines)
        return combined.isEmpty ? displayedUser.fullName : combined
    }

    private var profileInitialsLetters: String {
        let f = canEditIdentityDetails ? editFirstName : displayedUser.firstName
        let s = canEditIdentityDetails ? editSurname : displayedUser.surname
        let a = String(f.prefix(1)).uppercased()
        let b = String(s.prefix(1)).uppercased()
        if a.isEmpty && b.isEmpty {
            return "\(String(displayedUser.firstName.prefix(1)))\(String(displayedUser.surname.prefix(1)))".uppercased()
        }
        return "\(a)\(b)"
    }

    private func isValidEmail(_ raw: String) -> Bool {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t.contains("@"), t.contains(".") else { return false }
        return true
    }

    private var editNavigationTitle: String {
        permissions.operativeMode ? "Edit operative" : "Edit user"
    }

    private var showOperativeSetupCard: Bool {
        let eligible = permissions.operativeMode || permissions.manager || permissions.adminAccess
        return eligible && canEditPermissionsMatrix
    }

    private var lineManagerSummary: String {
        guard permissions.operativeMode || permissions.manager || permissions.adminAccess else { return "" }
        // RULEBOOK 1.11.0 §11: `lineManagerSummary(person, roster)`.
        return LineManagerRulebook.summary(
            for: draftUserForAnnualLeaveValidation,
            selectedIds: selectedLineManagerUserIds,
            hasNoLineManager: hasNoLineManagerDraft,
            roster: userStore.unfoldedOrganizationUsers
        )
    }

    private var operativeSetupSectionTitle: String {
        if displayedUser.isSuperAdmin { return "Super Admin setup" }
        switch accountKind {
        case "operative": return "Operative setup"
        case "admin": return "Administrator setup"
        default: return "Manager setup"
        }
    }

    private var roleHeaderIconName: String {
        if permissions.operativeMode {
            return "wrench.and.screwdriver.fill"
        }
        if permissions.adminAccess {
            return "person.badge.key.fill"
        }
        return "person.fill"
    }

    private var isPromotingToAdministrator: Bool {
        let currentKind = UserRoleTransitionPolicy.kind(for: permissions)
        return changeUserTypeDraft == .administrator && (currentKind == .manager || currentKind == .operative)
    }

    /// Somebody whose own company is another one, as the user type rules read them: with the switches of this company.
    private func userTypeSubjectHere(_ stored: AppUser) -> [String: Any]? {
        userTypeSwitchesHere.map {
            OrgMembershipSwitches.subject(["role": stored.role.rawValue, "isSuperAdmin": stored.isSuperAdmin], holding: $0)
        }
    }

    private static func rulebookLevel(of kind: ManagedAccountKind) -> RulebookPermissionLevel {
        kind == .administrator ? .admin : kind == .manager ? .manager : .operative
    }

    /// The sheet of somebody whose own company is another one starts from the switches of their membership here, read as it
    /// opens. Nothing is saved while that has not been read. Everybody else: nothing to read.
    private func readUserTypeSwitchesHere() async {
        guard userStore.userTypeSwitchesNeedReading(userStore.rosterRow(for: user.id) ?? user) else { return }
        isApplyingUserType = true
        let read = await userStore.userTypeSwitches(userId: user.id)
        isApplyingUserType = false
        userTypeSwitchesUnread = read == .unread
        userTypeChangeMessage = userTypeSwitchesUnread ? CanonicalBusinessEngine.companyDetailsUnreadMessage : nil
        if case .here(let held) = read {
            userTypeSwitchesHere = held
            applyDraftsForChangeUserTypeSelection()
        }
    }

    private var changeUserTypeIsNoOp: Bool {
        if userTypeSwitchesUnread { return false }
        let currentKind = UserRoleTransitionPolicy.kind(for: self.permissions)
        var permissions = self.permissions
        if let here = userTypeSubjectHere(userStore.rosterRow(for: user.id) ?? user),
           let kept = CanonicalBusinessEngine.accountTypePermissions(kind: Self.rulebookLevel(of: currentKind), previous: here) {
            permissions = permissions.applying(kept)
        }
        if changeUserTypeDraft != currentKind { return false }
        switch changeUserTypeDraft {
        case .operative:
            return operativeTransitionMaterials == permissions.materials
                && operativeTransitionSiteAudit == permissions.siteAudit
        case .manager:
            return managerSelfBookDraft == permissions.annualLeaveSelfBook
                && managerTransitionOperatives == permissions.operatives
                && managerTransitionQualifications == permissions.qualifications
                && managerTransitionWeeklyReports == permissions.weeklyReports
                && managerTransitionDailyOverview == permissions.dailyOverview
                && managerTransitionSubContractors == permissions.subContractors
                && managerTransitionProjects == permissions.projects
                && managerTransitionSmallWorks == permissions.smallWorks
        case .administrator:
            return managerSelfBookDraft == permissions.annualLeaveSelfBook
        }
    }

    private func applyDraftsForChangeUserTypeSelection() {
        // RULEBOOK 1.15.0 §11 `accountTypePermissions`: the sheet opens on the person's saved toggles for the new type
        // (only the level flags change), never a preset.
        let level: RulebookPermissionLevel = changeUserTypeDraft == .administrator ? .admin
            : changeUserTypeDraft == .manager ? .manager : .operative
        let stored = userStore.rosterRow(for: user.id) ?? user
        if let kept = CanonicalBusinessEngine.accountTypePermissions(
            kind: level,
            previous: userTypeSubjectHere(stored) ?? CanonicalBusinessEngine.permissionSubject(
                permissions: stored.permissions,
                role: stored.role.rawValue,
                isSuperAdmin: stored.isSuperAdmin
            )
        ) {
            managerSelfBookDraft = kept["annualLeaveSelfBook"] ?? managerSelfBookDraft
            managerTransitionOperatives = kept["operatives"] ?? managerTransitionOperatives
            managerTransitionQualifications = kept["qualifications"] ?? managerTransitionQualifications
            managerTransitionWeeklyReports = kept["weeklyReports"] ?? managerTransitionWeeklyReports
            managerTransitionDailyOverview = kept["dailyOverview"] ?? managerTransitionDailyOverview
            managerTransitionSubContractors = kept["subContractors"] ?? managerTransitionSubContractors
            managerTransitionProjects = kept["projects"] ?? managerTransitionProjects
            managerTransitionSmallWorks = kept["smallWorks"] ?? managerTransitionSmallWorks
            operativeTransitionMaterials = kept["materials"] ?? operativeTransitionMaterials
            operativeTransitionSiteAudit = kept["siteAudit"] ?? operativeTransitionSiteAudit
            return
        }
        if let m = UserRoleTransitionPolicy.managerConfigForSheet(current: permissions, selectedKind: changeUserTypeDraft) {
            managerSelfBookDraft = m.annualLeaveSelfBook
            managerTransitionOperatives = m.operatives
            managerTransitionQualifications = m.qualifications
            managerTransitionWeeklyReports = m.weeklyReports
            managerTransitionDailyOverview = m.dailyOverview
            managerTransitionSubContractors = m.subContractors
            managerTransitionProjects = m.projects
            managerTransitionSmallWorks = m.smallWorks
        }
        if let o = UserRoleTransitionPolicy.operativeConfigForSheet(current: permissions, selectedKind: changeUserTypeDraft) {
            operativeTransitionMaterials = o.materials
            operativeTransitionSiteAudit = o.siteAudit
        }
    }

    /// Account kind of the stored row from the rulebook (`accountKindFromFlags`: super admin, then admin flag or
    /// role, then operative mode), so the Change user type sheet opens on the type the header shows.
    private func storedAccountKind(of subject: AppUser) -> ManagedAccountKind {
        switch CanonicalBusinessEngine.accountKindFromFlags(
            isSuperAdmin: subject.isSuperAdmin,
            role: subject.role.rawValue,
            adminAccess: subject.permissions.adminAccess,
            manager: subject.permissions.manager,
            operativeMode: subject.permissions.operativeMode
        ) ?? "" {
        case "admin": return .administrator
        case "operative": return .operative
        case "manager": return .manager
        default: return UserRoleTransitionPolicy.kind(for: subject.permissions)
        }
    }

    /// While nothing has been changed on this screen, the draft follows the stored row (live roster, read-back).
    private func followStoredPermissionsIfDraftUnchanged() {
        let stored = displayedUser.permissions
        guard permissions == permissionsBaseline, stored != permissionsBaseline else { return }
        permissions = stored
        permissionsBaseline = stored
    }

    private var displayRoleLabel: String {
        switch accountKind {
        case "operative": return UserRole.operative.displayName
        case "admin": return UserRole.admin.displayName
        case "manager": return UserRole.manager.displayName
        default: return user.role.displayName
        }
    }

    private var accountKind: String {
        CanonicalBusinessEngine.accountKindFromFlags(
            isSuperAdmin: displayedUser.isSuperAdmin,
            role: displayedUser.role.rawValue,
            adminAccess: permissions.adminAccess,
            manager: permissions.manager,
            operativeMode: permissions.operativeMode
        ) ?? "manager"
    }

    private var employmentTypeChanged: Bool {
        let stored = payBaselineUser
        return employmentTypeDraft != stored.employmentType || (employmentTypeChosen && stored.employmentTypeNotChosenHere)
    }

    /// The type as the row shows it: the choice made here, else what this company stores ("Not set" for somebody whose own
    /// company is another one and nobody chose one here).
    private var employmentTypeRowValue: String {
        let stored = payBaselineUser
        return employmentTypeChanged || stored.otherCompanyPay == nil ? employmentTypeDraft.title : stored.employmentTypeTitle()
    }

    private var shouldConfirmEmploymentTypeChange: Bool {
        guard employmentTypeChanged else { return false }
        guard let actingUser = userStore.currentUser else { return false }
        if actingUser.permissions.operativeMode { return false }
        return actingUser.isSuperAdmin || actingUser.permissions.adminAccess || actingUser.permissions.manager
    }

    private var employmentTransitionSummary: String {
        if displayedUser.employmentTypeNotChosenHere { return CanonicalBusinessEngine.employmentTypeNotSetLabel }
        return CanonicalBusinessEngine.employmentEffectiveLabel(
            employmentType: displayedUser.employmentType.rawValue,
            transitionFrom: displayedUser.employmentTypeTransitionFrom?.rawValue,
            effectiveAt: displayedUser.employmentTypeEffectiveAt
        ) ?? "Effective immediately"
    }
    
    // Check if any changes have been made
    /// RULEBOOK 1.12.2 §11 `accountTypeSyncState(...).repair`: the level to finish on every record, nil when the user
    /// type is the same on the users document and `members.{uid}`.
    private var accountTypeRepair: RulebookPermissionLevel? {
        let stored = userStore.rosterRow(for: user.id) ?? user
        return stored.accountTypeSyncState(in: firebaseBackend)?.repair
    }

    private var hasChanges: Bool {
        if editsNameAndQualificationsOnly { return nameHereDirty }
        if canUseAdminAccountTools && !isViewingSuperAdminProfile && accountTypeRepair != nil { return true }
        if employmentStartDateDirty { return true }
        if invitationHere?.unsaved.isEmpty == false { return true }
        let dayRateEligible = permissions.operativeMode || permissions.manager || permissions.adminAccess
        let trimmedTradeP = tradePresetRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTradeC = tradeCustomText.trimmingCharacters(in: .whitespacesAndNewlines)
        let origTradeP = openedUser.tradeTypePreset?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let origTradeC = openedUser.tradeTypeCustom?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let tradeChanged = dayRateEligible && (trimmedTradeP != origTradeP || trimmedTradeC != origTradeC)
        let billingChanged = canViewTaxIds && taxIdsRead == .ready && (vatDraft.isDirty || utrDraft.isDirty)
        // RULEBOOK 1.26.1 §8: against the record the pay boxes were filled from.
        let payrollRateDirty = isPayrollRateDirty(versus: payBaselineUser)
        let operativeProfileChanged = (permissions.operativeMode || permissions.manager || permissions.adminAccess) && (
            LineManagerRulebook.selectionChanged(selectedLineManagerUserIds, from: openedUser, roster: userStore.unfoldedOrganizationUsers) ||
            hasNoLineManagerDraft != openedUser.hasNoLineManager ||
            payrollRateDirty
        )
        let staffDayRateChanged = !permissions.operativeMode && (permissions.manager || permissions.adminAccess)
            && payrollRateDirty
        let permissionsDirty = !isViewingSuperAdminProfile && permissions != permissionsBaseline
        if canUseAdminAccountTools {
            return identityDirty ||
                permissionsDirty ||
                isActive != openedUser.isActive ||
                operativeProfileChanged ||
                staffDayRateChanged ||
                tradeChanged ||
                employmentTypeChanged ||
                annualLeaveAccessDirty ||
                annualLeaveEntitlementDirty ||
                billingChanged
        }
        if canEditPermissionsMatrix && (identityDirty || operativeProfileChanged || tradeChanged || staffDayRateChanged || employmentTypeChanged || annualLeaveAccessDirty || annualLeaveEntitlementDirty || billingChanged) {
            return true
        }
        if isManagerOperativeOnly && !isViewingSuperAdminProfile && (user.permissions.operativeMode || user.role == .operative) {
            return identityDirty ||
                permissions.materials != permissionsBaseline.materials ||
                permissions.siteAudit != permissionsBaseline.siteAudit ||
                tradeChanged ||
                employmentTypeChanged ||
                annualLeaveAccessDirty ||
                annualLeaveEntitlementDirty ||
                billingChanged
        }
        return false
    }

    /// Rulebook `sensitiveProfileBoxesShown` for this subject. False shows "Held by admin" and reads nothing.
    private var canViewTaxIds: Bool {
        userStore.sensitiveProfileBoxesShown(
            of: user.id, homeOrganizationId: displayedUser.storedOrganizationId,
            organizationId: firebaseBackend.currentOrganization?.firestoreDocumentId
        )
    }

    /// RULEBOOK 1.187.0 (91): their own company is another one, so the numbers cannot be read here: no rows at all.
    private var taxIdRowsLeftOut: Bool {
        userStore.sensitiveProfileKeptByOwnCompany(
            of: user.id, homeOrganizationId: displayedUser.storedOrganizationId,
            organizationId: firebaseBackend.currentOrganization?.firestoreDocumentId
        )
    }

    private func loadTaxIds() async {
        guard canViewTaxIds else { return }
        isLoadingTaxIds = true
        let profile = await userStore.loadSensitiveProfile(for: displayedUser)
        isLoadingTaxIds = false
        taxIdsRead.finish(profile, vat: &vatDraft, utr: &utrDraft)
    }

    private var draftUserForAnnualLeaveValidation: AppUser {
        var draft = displayedUser
        draft.permissions = permissions
        draft.hasNoLineManager = hasNoLineManagerDraft
        draft.setLineManagerUserIds(Array(selectedLineManagerUserIds).sorted())
        if !selectedLineManagerUserIds.isEmpty { draft.hasNoLineManager = false }
        draft.annualLeaveEnabled = annualLeaveEnabledDraft
        draft.isActive = isActive
        return draft
    }

    /// `lineManagerRequiredError` for the user as it will be saved (RULEBOOK §8, §11).
    private var lineManagerRequiredMessage: String? {
        guard canEditPermissionsMatrix else { return nil }
        return AnnualLeaveApproval.lineManagerRequiredError(
            for: draftUserForAnnualLeaveValidation,
            users: userStore.organizationUsers
        )
    }

    private var lineManagerRoutingBlocked: Bool {
        lineManagerRequiredMessage != nil
    }

    private var lineManagerValidationMessage: String? {
        lineManagerRequiredMessage
    }

    /// `CanonicalBusinessEngine.canSelfBookAnnualLeave(user, roster)` before and after this save (RULEBOOK §9).
    private var willDisableAnnualLeaveSelfBookOnSave: Bool {
        let roster = userStore.organizationUsers
        return AnnualLeaveSelfBookPolicy.canSelfBookAnnualLeave(for: displayedUser, users: roster)
            && !AnnualLeaveSelfBookPolicy.canSelfBookAnnualLeave(for: draftUserForAnnualLeaveValidation, users: roster)
    }

    /// RULEBOOK 1.11.0 §11: `lineManagerCandidates(person, roster)`.
    private var lineManagerCandidates: [AppUser] {
        LineManagerRulebook.candidates(for: draftUserForAnnualLeaveValidation, roster: userStore.unfoldedOrganizationUsers)
    }
    
    var body: some View {
        editUserNavigationStack
            .sheet(isPresented: $showingHolidayReport) {
                HolidayReportView(user: user)
                    .environmentObject(holidayStore)
                    .environmentObject(operativeStore)
                    .environmentObject(userStore)
                    .environmentObject(firebaseBackend)
            }
            .sheet(isPresented: $showingChangeUserType) {
                changeUserTypeSheet
            }
            .sheet(isPresented: $showingGiveAppAccess) {
                giveAppAccessSheet
            }
            .task {
                await loadDayRateHistory()
            }
            // RULEBOOK §1 `LIVE_COLLECTIONS` "Pay history listens while open" and 1.26.0 §8 `rateHistoryQueryPlan`: the
            // person's `operativeDayRateHistory` rows stay live while Edit User is open (web `watchOperativeDayRateHistory`).
            .listensWhileOpen("operativeDayRateHistory", keyPrefix: "operativeDayRateHistory.editUser.\(rateHistoryListenerInstance)",
                              firebaseBackend: firebaseBackend, queries: rateHistoryListenQueries) { queryKey, rows in
                applyLiveRateHistoryRows(queryKey: queryKey, rows: rows)
            }
            .task {
                await loadSentInvitationForLineManagerLock()
            }
    }

    // MARK: Line manager set once, then locked (RULEBOOK 1.33.0 §11)

    /// `canChangeLineManager(actor, target, { invitation })`: admins change anyone's line manager; an Operatives-toggle
    /// manager only on an operative's invitation they sent that is not accepted yet (adding is Add User). Otherwise
    /// the line manager is shown read-only (`LINE_MANAGER_LOCKED_MESSAGE`).
    private var mayChangeLineManager: Bool {
        guard let actor = userStore.currentUser else { return false }
        return CanonicalBusinessEngine.canChangeLineManager(
            actor: actor.lineManagerAccessRow,
            target: user.lineManagerAccessRow,
            invitation: sentInvitation
        )
    }

    /// The person's line manager as this editor opened it — the stored ids mapped to the roster ids the picker shows
    /// (`lineManagerSelectedIds`), as the draft starts — so an untouched picker never counts as a change.
    private var lineManagerBaselineRow: [String: Any] {
        var baseline = displayedUser
        let ids = LineManagerRulebook.selectedIds(for: openedUser, roster: userStore.unfoldedOrganizationUsers)
        baseline.hasNoLineManager = openedUser.hasNoLineManager
        baseline.setLineManagerUserIds(Array(ids).sorted())
        if !ids.isEmpty { baseline.hasNoLineManager = false }
        return baseline.lineManagerAccessRow
    }

    private func loadSentInvitationForLineManagerLock() async {
        // Only someone who is not an admin, editing a person who has not signed up yet, can be helped by an invitation.
        guard !user.passwordSet, !userStore.hasAdminAccess(),
              let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId,
              let uid = firebaseBackend.currentUser?.uid else { return }
        sentInvitation = await firebaseBackend.loadSentInvitation(
            organizationId: orgId, uid: uid, email: user.email, profileEmail: userStore.currentUser?.email
        )
    }

    private var editUserNavigationStack: some View {
        NavigationStack {
            editUserScrollView
        }
        .modifier(PersonDeleteStoppedAlert(stopped: $deleteStopped, onClose: { dismiss() }))
        .modifier(EditUserDialogModifier(
            user: user,
            showingDeleteConfirmation: $showingDeleteConfirmation,
            showingDeactivateConfirmation: $showingDeactivateConfirmation,
            saveErrorMessage: $saveErrorMessage,
            showingEmploymentTypeConfirmation: $showingEmploymentTypeConfirmation,
            employmentTypeConfirmationAccepted: $employmentTypeConfirmationAccepted,
            showingEmploymentTypeEffectiveDatePicker: $showingEmploymentTypeEffectiveDatePicker,
            employmentTypeEffectiveDate: $employmentTypeEffectiveDate,
            employmentTypeDraft: employmentTypeDraft,
            showingPayeDayRateWarning: $showingPayeDayRateWarning,
            pendingPayeDayRateText: $pendingPayeDayRateText,
            showingDayRateEffectiveChoice: $showingDayRateEffectiveChoice,
            showingQualificationsEditor: $showingQualificationsEditor,
            operativeForQualificationsEditor: $operativeForQualificationsEditor,
            linkedOperative: linkedOperativeForUser,
            canEditPermissionsMatrix: canEditPermissionsMatrix || editsNameAndQualificationsOnly,
            operativeStore: operativeStore,
            firebaseBackend: firebaseBackend,
            userStore: userStore,
            showingProfilePhotoSourcePicker: $showingProfilePhotoSourcePicker,
            profilePhotoPickerSource: $profilePhotoPickerSource,
            showingProfileImagePicker: $showingProfileImagePicker,
            pickedProfileImage: $pickedProfileImage,
            profilePhotoUploadMessage: $profilePhotoUploadMessage,
            onDelete: deleteUser,
            onDeactivate: toggleActiveStatus,
            onPersistEdits: { dayRateAt, employmentAt in
                Task {
                    await PersonSave.$organizationId.withValue(firebaseBackend.currentOrganization?.firestoreDocumentId) {
                        await runPersistUserEdits(dayRateEffectiveAt: dayRateAt, employmentTypeEffectiveAt: employmentAt)
                    }
                }
            },
            onUploadProfilePhoto: { image in
                Task { await uploadPickedProfilePhoto(image) }
            },
            calendarStartOfDay: { calendarStartOfDay($0) },
            calendarStartOfTomorrow: calendarStartOfTomorrow
        ))
            .sheet(isPresented: $showingChangeSuperAdminPicker, onDismiss: {
                if pendingSuperAdminUserId != nil {
                    showingChangeSuperAdminConfirmation = true
                }
            }) {
                changeSuperAdminPicker
            }
            .alert("Change Super Admin?", isPresented: $showingChangeSuperAdminConfirmation) {
                Button("Cancel", role: .cancel) {
                    pendingSuperAdminUserId = nil
                }
                    .accessibilityIdentifier("editUser.cancel")
                Button("Change Super Admin") {
                    if let candidate = pendingSuperAdminCandidate {
                        transferSuperAdmin(to: candidate)
                    }
                }
                    .accessibilityIdentifier("editUser.changeSuperAdmin")
            } message: {
                Text(pendingSuperAdminConfirmationMessage)
            }
            .alert("Turn off Annual Leave Management?", isPresented: $showingSelfBookOffConfirmation) {
            Button("Cancel", role: .cancel) {
                selfBookOffConfirmationAccepted = false
            }
                .accessibilityIdentifier("editUser.cancel2")
            Button("Continue") {
                selfBookOffConfirmationAccepted = true
                saveChanges()
            }
                .accessibilityIdentifier("editUser.continue")
        } message: {
            Text(ManageUsersLeaveCopy.selfBookOffMessage)
        }
    }

    private var editUserScrollView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if !smartCache.isOnline {
                    // RULEBOOK §2: every Manage Users change is online only.
                    Label(OfflinePolicy.onlineOnlyMessage, systemImage: "wifi.slash")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, PPMetrics.screenGutter)
                        .padding(.top, 12)
                        .accessibilityIdentifier("offlinePolicy.onlineOnlyMessage")
                }
                if canUseAdminAccountTools && accountTypeRepair != nil && !showingChangeUserType {
                    // RULEBOOK 1.12.2 §11 `accountTypeSyncState`: Save finishes the partly saved user type.
                    Label(CanonicalBusinessEngine.accountTypeOutOfSyncMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Color.orange)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.orange.opacity(0.12))
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .padding(.horizontal, PPMetrics.screenGutter)
                        .padding(.top, 12)
                        .accessibilityIdentifier("editUser.accountTypeOutOfSync")
                }
                if invitationHere?.unsaved.isEmpty == false {
                    // RULEBOOK 1.195.0 §11 `memberDetailsFromInvitation`: Save keeps them.
                    Label(CanonicalBusinessEngine.memberDetailsFromInvitationMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Color.orange)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.orange.opacity(0.12))
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .padding(.horizontal, PPMetrics.screenGutter)
                        .padding(.top, 12)
                        .accessibilityIdentifier("editUser.detailsFromInvitation")
                }
                if payRecordLoading {
                    // RULEBOOK 1.26.1 §8: with `privatePay` on, nothing is edited or saved before the starting record.
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("Loading pay…")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, PPMetrics.screenGutter)
                    .padding(.top, 12)
                    .accessibilityIdentifier("editUser.payLoading")
                }
                if editsNameAndQualificationsOnly {
                    nameAndQualificationsSections
                } else {
                    editUserFormSections
                        .disabled(payRecordLoading)
                }
            }
        }
        .onAppear(perform: syncEditUserDraftsFromStore)
        .onAppear(perform: followStoredPermissionsIfDraftUnchanged)
        .task(id: "\(user.id)#\(payLoadGate.generation)") { await refreshPayFromPayProfile() }
        .task(id: "\(user.id)#\(displayedUser.detailsNotReadHere)") { await takeDetailsHere() }
        // RULEBOOK 1.26.1 §8: a switch change re-reads the `CanonicalBusinessEngine.payEditorStartingValues` record.
        .onReceive(NotificationCenter.default.publisher(for: .securitySwitchesDidChange)) { _ in
            payLoadGate.switchChanged()
        }
        .onChange(of: displayedUser.permissions) { _, _ in
            followStoredPermissionsIfDraftUnchanged()
        }
        .alert("Admin Access", isPresented: $showingAdminAccessLockedMessage) {
            Button("OK", role: .cancel) { }
                .accessibilityIdentifier("editUser.ok")
        } message: {
            Text(lockedPermissionMessage)
        }
        .background(PPColor.page.ignoresSafeArea())
        .navigationTitle(editNavigationTitle)
        .navigationBarTitleDisplayMode(.inline)
        .ppNavyNavigationBar()
        .toolbar { editUserToolbarContent }
        .safeAreaInset(edge: .bottom) { editUserSaveFooter }
    }

    /// Why Save will not go through, in red directly above a Save button at the foot of the form (the toolbar Save
    /// stays): a refused save's message, else the rule refusing this save as it stands (`lineManagerRequiredError`,
    /// LINE_MANAGER_REQUIRED_MESSAGE), else the pay-rate refusal. Web shows the same message above its Save.
    private var editUserSaveBlockingMessage: String? {
        if let saveErrorMessage, !saveErrorMessage.isEmpty { return saveErrorMessage }
        if let lineManagerRequiredMessage { return lineManagerRequiredMessage }
        if let payRateFieldError, !payRateFieldError.isEmpty { return payRateFieldError }
        // The page with the name and the qualifications only shows none of those details and saves none.
        return editsNameAndQualificationsOnly ? nil : displayedUser.detailsHereError
    }

    @ViewBuilder
    private var editUserSaveFooter: some View {
        if canEditPermissionsMatrix || editsNameAndQualificationsOnly, hasChanges || editUserSaveBlockingMessage != nil {
            VStack(alignment: .leading, spacing: 8) {
                if let message = editUserSaveBlockingMessage {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("editUser.saveBlockingMessage")
                }
                Button {
                    saveChanges()
                } label: {
                    Text(isUpdating ? "Saving…" : "Save")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(ManageUserProfilePalette.primaryBlue)
                        )
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("editUser.saveFooter")
                .disabled(isUpdating || !hasChanges || lineManagerRoutingBlocked || !smartCache.isOnline || payRecordLoading)
                .opacity((isUpdating || !hasChanges || lineManagerRoutingBlocked || !smartCache.isOnline || payRecordLoading) ? 0.55 : 1)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(ProjectWorksRevampColors.surface)
            .overlay(alignment: .top) { Divider() }
        }
    }

    @ViewBuilder
    private var editUserFormSections: some View {
        VStack(spacing: 18) {
            userInfoHeader
            userDetailsChromeSection
            if showOperativeSetupCard {
                VStack(alignment: .leading, spacing: 8) {
                    ManageUserSectionTitle(text: operativeSetupSectionTitle)
                    operativeAndManagerSetupCard
                }
            }
            if shouldShowAnnualLeaveAccessToggle {
                annualLeaveAccessSection
            }
            if shouldShowAnnualLeaveEntitlementSection {
                annualLeaveEntitlementSection
            }
            editUserBillingAndTimesheetsSections
            if canUseAdminAccountTools && !isViewingSuperAdminProfile {
                activeToggleChromeSection
            }
            // RULEBOOK 1.34.0 §11: a ghost has no login, so no permissions to show.
            if !isGhostProfile {
                permissionsSection
            }
            if let lineManagerValidationMessage {
                Text(lineManagerValidationMessage)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 4)
            }
            if canShowCredentialActions || canUseAdminAccountTools || canOfferChangeSuperAdmin || canGiveAppAccess {
                actionsChromeSection
            }
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 32)
    }

    /// The page for `editsNameAndQualificationsOnly`: the same two rows, each where the whole page has it.
    private var nameAndQualificationsSections: some View {
        VStack(spacing: 18) {
            userInfoHeader
            VStack(alignment: .leading, spacing: 8) {
                ManageUserSectionTitle(text: "User details")
                ManageUserCard {
                    VStack(spacing: 0) {
                        ManageUserNameEditRow(firstName: $editFirstName, surname: $editSurname)
                        nameHereNote
                    }
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                ManageUserSectionTitle(text: operativeSetupSectionTitle)
                ManageUserCard { qualificationsRow }
            }
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 32)
    }

    /// Whose name it is, or why it cannot be changed.
    private var nameHereNote: some View {
        Text(userStore.canEditName(of: displayedUser)
             ? "The name \(firebaseBackend.currentOrganization?.name ?? "this company") uses for them. Their other companies keep their own."
             : CanonicalBusinessEngine.memberNameRefusedMessage)
            .font(.system(size: 11))
            .foregroundStyle(ManageUserProfilePalette.textSecondary)
            .padding(.horizontal, 14)
            .padding(.bottom, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var qualificationsRow: some View {
        ManageUserNavigationSubtitleRow(
            iconName: "graduationcap.fill",
            iconBackground: ManageUserProfilePalette.chipBlueBg,
            iconForeground: ManageUserProfilePalette.chipBlueFg,
            title: "Qualifications",
            subtitle: openingQualificationsEditor ? "Opening…" : "Manage assigned qualifications",
            action: { openQualificationsEditor() }
        )
        .disabled(openingQualificationsEditor)
    }

    @ViewBuilder
    private var editUserBillingAndTimesheetsSections: some View {
        // RULEBOOK 1.34.0 §8, §11: a ghost has no timesheets and no tax ids.
        if !isGhostProfile && !taxIdRowsLeftOut && (canEditPermissionsMatrix || canViewTaxIds) {
            VStack(alignment: .leading, spacing: 8) {
                ManageUserSectionTitle(text: "Employment & timesheets")
                billingDetailsCard
            }
        }
    }

    @ToolbarContentBuilder
    private var editUserToolbarContent: some ToolbarContent {
        ToolbarItem(placement: .navigationBarLeading) {
            Button("Cancel") { dismiss() }
                .accessibilityIdentifier("editUser.cancel3")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(ManageUserProfilePalette.textPrimary)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(Capsule(style: .continuous).fill(ProjectWorksRevampColors.surface))
                .overlay(
                    Capsule(style: .continuous)
                        .stroke(ProjectWorksRevampColors.searchBorder, lineWidth: 0.5)
                )
        }
        ToolbarItem(placement: .navigationBarTrailing) {
            if canEditPermissionsMatrix || editsNameAndQualificationsOnly {
                Button("Save") { saveChanges() }
                    .accessibilityIdentifier("editUser.save")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(hasChanges ? Color.white : ManageUserProfilePalette.textSecondary)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 7)
                    .background(
                        Capsule(style: .continuous)
                            .fill(hasChanges ? ManageUserProfilePalette.primaryBlue : Color(.systemGray5))
                    )
                    .disabled(isUpdating || !hasChanges || lineManagerRoutingBlocked || !smartCache.isOnline || payRecordLoading)
            }
        }
    }

    private func syncEditUserDraftsFromStore() {
        guard !didSyncIdentityDrafts else { return }
        didSyncIdentityDrafts = true
        let u = userStore.rosterRow(for: user.id) ?? user
        openedUser = u
        isActive = u.isActive
        tradePresetRaw = u.tradeTypePreset ?? ""
        tradeCustomText = u.tradeTypeCustom ?? ""
        employmentStartDateDraft = u.employmentStartDate ?? ""
        if payDraftSeed == nil { dayRateText = Self.formatPayrollRateText(user: u) }
        editFirstName = u.firstName
        editSurname = u.surname
        editEmail = u.email
        editMobile = u.mobileNumber ?? ""
        annualLeaveDaysText = EditUserView.formatAnnualLeaveDaysText(u.annualLeaveDaysPerYear)
        annualLeaveStartMonth = u.annualLeaveYearStartMonth
        annualLeaveEndMonth = u.annualLeaveYearEndMonth
        annualLeaveCarriesOver = u.annualLeaveCarriesOver
        leaveEntitlementSeed = AnnualLeaveEntitlementDraft.seeded(from: u, formatDays: EditUserView.formatAnnualLeaveDaysText)
        annualLeaveEnabledDraft = u.annualLeaveEnabled
        let remaining = EditUserView.formatAnnualLeaveDaysText(currentRemainingDays(for: u))
        remainingLeaveText = remaining
        baselineRemainingText = remaining
        employmentTypeDraft = u.employmentType
        employmentTypeChosen = false
        vatDraft.reset(saved: vatDraft.saved)
        utrDraft.reset(saved: utrDraft.saved)
        hasNoLineManagerDraft = u.hasNoLineManager
        // RULEBOOK 1.14.0 §11 `lineManagerSelectedIds`: a stored id on the other users document of the same person
        // selects that person's one picker option.
        selectedLineManagerUserIds = LineManagerRulebook.selectedIds(for: u, roster: userStore.unfoldedOrganizationUsers)
        selectedAssignedManagerUserId = u.assignedManagerUserId
    }

    /// 1.195.0 §11: this company's own details of somebody whose own company is another one, once they are read; a box
    /// changed here stays as typed. Then, for an admin, what was typed when they were invited, for Save to keep.
    private func takeDetailsHere() async {
        let now = displayedUser
        guard now.otherCompanyDetails?.read == .loaded else { return }
        fillDetails(now.details, over: openedUser.details)
        openedTakesDetails(now.details)
        openedUser.otherCompanyDetails = now.otherCompanyDetails
        guard invitationHere == nil, canUseAdminAccountTools, let found = await userStore.invitationDetails(of: now),
              !Task.isCancelled, !isUpdating else { return }
        fillDetails(found.filledIn, over: openedUser.details)
        invitationHere = found
    }

    /// Puts `next` in every box that still shows `seed`.
    private func fillDetails(_ next: PersonDetails, over seed: PersonDetails) {
        func follow<T: Equatable>(_ draft: inout T, _ value: (PersonDetails) -> T) {
            draft = PayEditorLoadGate.reseeded(draft: draft, seededWith: value(seed), record: value(next))
        }
        follow(&editMobile) { $0.mobileNumber ?? "" }
        follow(&tradePresetRaw) { $0.tradeTypePreset ?? "" }
        follow(&tradeCustomText) { $0.tradeTypeCustom ?? "" }
        follow(&employmentStartDateDraft) { $0.employmentStartDate ?? "" }
        follow(&annualLeaveEnabledDraft) { $0.annualLeaveEnabled }
        follow(&annualLeaveDaysText) { EditUserView.formatAnnualLeaveDaysText($0.annualLeaveDaysPerYear) }
        follow(&annualLeaveStartMonth) { $0.annualLeaveYearStartMonth }
        follow(&annualLeaveEndMonth) { $0.annualLeaveYearEndMonth }
        follow(&annualLeaveCarriesOver) { $0.annualLeaveCarriesOver }
    }

    private func openedTakesDetails(_ details: PersonDetails) {
        openedUser.details = details
        leaveEntitlementSeed = AnnualLeaveEntitlementDraft.seeded(from: openedUser, formatDays: EditUserView.formatAnnualLeaveDaysText)
    }

    /// The details as on the page; what it has no box for is as `base`.
    private func detailsOnPage(over base: PersonDetails) -> PersonDetails {
        func text(_ draft: String) -> String? {
            let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        var details = base
        details.mobileNumber = text(editMobile)
        details.tradeTypePreset = text(tradePresetRaw)
        details.tradeTypeCustom = text(tradeCustomText)
        details.employmentStartDate = text(employmentStartDateDraft)
        details.annualLeaveEnabled = annualLeaveEnabledDraft
        if annualLeaveDaysText != EditUserView.formatAnnualLeaveDaysText(base.annualLeaveDaysPerYear) {
            details.annualLeaveDaysPerYear = parsedAnnualLeaveDaysForSave() ?? -1
        }
        details.annualLeaveYearStartMonth = annualLeaveStartMonth
        details.annualLeaveYearEndMonth = annualLeaveEndMonth
        details.annualLeaveCarriesOver = annualLeaveCarriesOver
        return details
    }

    private var changeUserTypeSheet: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text(ManageUsersLeaveCopy.changeUserTypeIntro)
                        .font(.subheadline)
                        .foregroundStyle(ManageUserProfilePalette.textSecondary)

                    Picker("Account type", selection: $changeUserTypeDraft) {
                        ForEach(ManagedAccountKind.allCases) { kind in
                            Text(kind.title).tag(kind)
                        }
                    }
                    .accessibilityIdentifier("editUser.accountType")
                    .pickerStyle(.segmented)
                    .onChange(of: changeUserTypeDraft) { oldKind, newKind in
                        guard oldKind != newKind else { return }
                        applyDraftsForChangeUserTypeSelection()
                    }

                    if changeUserTypeDraft == .manager {
                        Text("Manager access")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(ManageUserProfilePalette.textPrimary)

                        VStack(spacing: 0) {
                            ManageUserExpandablePermissionToggleRow(
                                iconName: "person.crop.rectangle.stack.fill",
                                iconBackground: ManageUserProfilePalette.chipPurpleBg,
                                iconForeground: ManageUserProfilePalette.chipPurpleFg,
                                title: changeTypeRowLabel("operatives", level: .manager),
                                description: changeTypeRowHelp("operatives", level: .manager),
                                isOn: $managerTransitionOperatives
                            )
                            ManageUserCardDivider()
                            ManageUserExpandablePermissionToggleRow(
                                iconName: "beach.umbrella.fill",
                                iconBackground: ManageUserProfilePalette.chipBlueBg,
                                iconForeground: ManageUserProfilePalette.chipBlueFg,
                                title: changeTypeRowLabel("annualLeaveSelfBook", level: .manager),
                                description: changeTypeRowHelp("annualLeaveSelfBook", level: .manager),
                                isOn: $managerSelfBookDraft
                            )
                            // RULEBOOK 1.32.0 §11: `weeklyReports` is admin-only — the row shows only while the
                            // rulebook's manager rows (`permissionToggleRows`) still list it.
                            if editPermissionRows(level: .manager).contains(where: { $0.field == "weeklyReports" }) {
                                ManageUserCardDivider()
                                ManageUserExpandablePermissionToggleRow(
                                    iconName: "doc.text.fill",
                                    iconBackground: ManageUserProfilePalette.chipTealBg,
                                    iconForeground: ManageUserProfilePalette.chipTealFg,
                                    title: changeTypeRowLabel("weeklyReports", level: .manager),
                                    description: changeTypeRowHelp("weeklyReports", level: .manager),
                                    isOn: $managerTransitionWeeklyReports
                                )
                            }
                            ManageUserCardDivider()
                            ManageUserExpandablePermissionToggleRow(
                                iconName: "calendar.badge.clock",
                                iconBackground: ManageUserProfilePalette.chipTealBg,
                                iconForeground: ManageUserProfilePalette.chipTealFg,
                                title: changeTypeRowLabel("dailyOverview", level: .manager),
                                description: changeTypeRowHelp("dailyOverview", level: .manager),
                                isOn: $managerTransitionDailyOverview
                            )
                            ManageUserCardDivider()
                            ManageUserExpandablePermissionToggleRow(
                                iconName: "person.2.wave.2.fill",
                                iconBackground: ManageUserProfilePalette.chipTealBg,
                                iconForeground: ManageUserProfilePalette.chipTealFg,
                                title: changeTypeRowLabel("subContractors", level: .manager),
                                description: changeTypeRowHelp("subContractors", level: .manager),
                                isOn: $managerTransitionSubContractors
                            )
                            ManageUserCardDivider()
                            ManageUserExpandablePermissionToggleRow(
                                iconName: "rosette",
                                iconBackground: ManageUserProfilePalette.chipPinkBg,
                                iconForeground: ManageUserProfilePalette.chipPinkFg,
                                title: changeTypeRowLabel("qualifications", level: .manager),
                                description: changeTypeRowHelp("qualifications", level: .manager),
                                isOn: $managerTransitionQualifications
                            )
                            ManageUserCardDivider()
                            ManageUserExpandablePermissionToggleRow(
                                iconName: "folder.fill",
                                iconBackground: ManageUserProfilePalette.chipBlueBg,
                                iconForeground: ManageUserProfilePalette.chipBlueFg,
                                title: changeTypeRowLabel("projects", level: .manager),
                                description: changeTypeRowHelp("projects", level: .manager),
                                isOn: $managerTransitionProjects
                            )
                            ManageUserCardDivider()
                            ManageUserExpandablePermissionToggleRow(
                                iconName: "hammer.fill",
                                iconBackground: ManageUserProfilePalette.chipBlueBg,
                                iconForeground: ManageUserProfilePalette.chipBlueFg,
                                title: changeTypeRowLabel("smallWorks", level: .manager),
                                description: changeTypeRowHelp("smallWorks", level: .manager),
                                isOn: $managerTransitionSmallWorks
                            )
                        }
                        .background(ProjectWorksRevampColors.surface)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .stroke(ProjectWorksRevampColors.searchBorder, lineWidth: 0.5)
                        )

                        Text(ManageUsersLeaveCopy.changeUserTypeLeaveNote)
                            .font(.caption)
                            .foregroundStyle(ManageUserProfilePalette.textSecondary)
                    }

                    if changeUserTypeDraft == .administrator {
                        Text("Administrator access")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(ManageUserProfilePalette.textPrimary)

                        ManageUserCard {
                            ManageUserExpandablePermissionToggleRow(
                                iconName: "beach.umbrella.fill",
                                iconBackground: ManageUserProfilePalette.chipBlueBg,
                                iconForeground: ManageUserProfilePalette.chipBlueFg,
                                title: changeTypeRowLabel("annualLeaveSelfBook", level: .admin),
                                description: changeTypeRowHelp("annualLeaveSelfBook", level: .admin),
                                isOn: $managerSelfBookDraft
                            )
                        }

                        Text("Other administrator permissions are granted automatically.")
                            .font(.caption)
                            .foregroundStyle(ManageUserProfilePalette.textSecondary)
                    }

                    if changeUserTypeDraft == .operative {
                        Text("Operative access")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(ManageUserProfilePalette.textPrimary)

                        VStack(spacing: 0) {
                            ManageUserExpandablePermissionToggleRow(
                                iconName: "shippingbox.fill",
                                iconBackground: ManageUserProfilePalette.chipAmberBg,
                                iconForeground: ManageUserProfilePalette.chipAmberFg,
                                title: changeTypeRowLabel("materials", level: .operative),
                                description: changeTypeRowHelp("materials", level: .operative),
                                isOn: $operativeTransitionMaterials
                            )
                            ManageUserCardDivider()
                            ManageUserExpandablePermissionToggleRow(
                                iconName: "checklist",
                                iconBackground: ManageUserProfilePalette.chipTealBg,
                                iconForeground: ManageUserProfilePalette.chipTealFg,
                                title: changeTypeRowLabel("siteAudit", level: .operative),
                                description: changeTypeRowHelp("siteAudit", level: .operative),
                                isOn: $operativeTransitionSiteAudit
                            )
                        }
                        .background(ProjectWorksRevampColors.surface)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .stroke(ProjectWorksRevampColors.searchBorder, lineWidth: 0.5)
                        )

                        Text("These match the optional extras when adding an operative. Line manager and day rate can be set after the type change on the main edit screen.")
                            .font(.caption)
                            .foregroundStyle(ManageUserProfilePalette.textSecondary)
                    }

                    if let userTypeChangeMessage {
                        Text(userTypeChangeMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }

                    Button {
                        if isPromotingToAdministrator {
                            showingPromoteToAdminConfirmation = true
                        } else {
                            Task { await applyChangeUserType() }
                        }
                    } label: {
                        if isApplyingUserType {
                            ProgressView()
                                .frame(maxWidth: .infinity)
                        } else {
                            Text("Apply")
                                .font(.system(size: 15, weight: .semibold))
                                .frame(maxWidth: .infinity)
                        }
                    }
                    .accessibilityIdentifier("editUser.apply")
                    .buttonStyle(.borderedProminent)
                    .tint(ManageUserProfilePalette.primaryBlue)
                    .disabled(isApplyingUserType || changeUserTypeIsNoOp)
                }
                .padding(20)
            }
            .background(ManageUserProfilePalette.pageBackground.ignoresSafeArea())
            .navigationTitle("Change user type")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        showingChangeUserType = false
                        userTypeChangeMessage = nil
                        showingPromoteToAdminConfirmation = false
                    }
                        .accessibilityIdentifier("editUser.close")
                }
            }
        }
        .overlay {
            if showingPromoteToAdminConfirmation {
                promoteToAdminConfirmationOverlay
            }
        }
    }

    private var promoteToAdminConfirmationOverlay: some View {
        ZStack {
            Color.black.opacity(0.4)
                .ignoresSafeArea()
                
                .accessibilityIdentifier("editUser.tap").onTapGesture {
                    guard !isApplyingUserType else { return }
                    showingPromoteToAdminConfirmation = false
                }

            VStack(spacing: 16) {
                Image(systemName: "person.badge.key.fill")
                    .font(.system(size: 28, weight: .semibold))
                    .foregroundStyle(ManageUserProfilePalette.chipPurpleFg)
                    .frame(width: 56, height: 56)
                    .background(ManageUserProfilePalette.chipPurpleBg)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))

                Text("Make this user an administrator?")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(ManageUserProfilePalette.textPrimary)
                    .multilineTextAlignment(.center)

                Text("\(user.fullName) will get full administrator access, including user management and organisation settings. Only another administrator can change this later.")
                    .font(.system(size: 14))
                    .foregroundStyle(ManageUserProfilePalette.textSecondary)
                    .multilineTextAlignment(.center)

                VStack(spacing: 10) {
                    Button {
                        showingPromoteToAdminConfirmation = false
                        Task { await applyChangeUserType() }
                    } label: {
                        Text("Yes, make administrator")
                            .font(.system(size: 15, weight: .semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                    }
                    .accessibilityIdentifier("editUser.yesMakeAdministrator")
                    .buttonStyle(.borderedProminent)
                    .tint(ManageUserProfilePalette.primaryBlue)
                    .disabled(isApplyingUserType)

                    Button {
                        showingPromoteToAdminConfirmation = false
                    } label: {
                        Text("Cancel")
                            .font(.system(size: 15, weight: .medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                    }
                    .accessibilityIdentifier("editUser.cancel4")
                    .buttonStyle(.plain)
                    .foregroundStyle(ManageUserProfilePalette.textSecondary)
                    .disabled(isApplyingUserType)
                }
            }
            .padding(22)
            .frame(maxWidth: 340)
            .background(ProjectWorksRevampColors.surface)
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .shadow(color: Color.black.opacity(0.16), radius: 24, y: 10)
            .padding(.horizontal, 28)
        }
    }

    private func applyChangeUserType() async {
        if userTypeSwitchesUnread {
            // Read again first; the next Apply saves what the sheet shows then.
            await readUserTypeSwitchesHere()
            return
        }
        await MainActor.run {
            isApplyingUserType = true
            userTypeChangeMessage = nil
        }
        let managerConfig: ManagerUserTypeTransitionConfig? = (changeUserTypeDraft == .manager || changeUserTypeDraft == .administrator)
            ? (changeUserTypeDraft == .manager
                ? ManagerUserTypeTransitionConfig(
                    annualLeaveSelfBook: managerSelfBookDraft,
                    operatives: managerTransitionOperatives,
                    skills: false,
                    qualifications: managerTransitionQualifications,
                    weeklyReports: managerTransitionWeeklyReports,
                    dailyOverview: managerTransitionDailyOverview,
                    subContractors: managerTransitionSubContractors,
                    projects: managerTransitionProjects,
                    smallWorks: managerTransitionSmallWorks
                )
                : ManagerUserTypeTransitionConfig(
                    annualLeaveSelfBook: managerSelfBookDraft,
                    operatives: permissions.operatives,
                    skills: false,
                    qualifications: true,
                    weeklyReports: permissions.weeklyReports,
                    dailyOverview: permissions.dailyOverview,
                    subContractors: permissions.subContractors,
                    projects: permissions.projects,
                    smallWorks: permissions.smallWorks
                ))
            : nil
        let operativeConfig: OperativeUserTypeTransitionConfig? = changeUserTypeDraft == .operative
            ? OperativeUserTypeTransitionConfig(materials: operativeTransitionMaterials, siteAudit: operativeTransitionSiteAudit)
            : nil
        var newPerms = UserRoleTransitionPolicy.permissions(
            for: changeUserTypeDraft,
            carryingFrom: permissions,
            manager: managerConfig,
            operative: operativeConfig
        )
        newPerms.skills = false
        let nextRole: UserRole
        switch changeUserTypeDraft {
        case .operative: nextRole = .operative
        case .manager: nextRole = .manager
        case .administrator: nextRole = .admin
        }
        _ = nextRole
        // RULEBOOK 1.11.0 §11: `accountTypeChangeWrites` — users/{uid}, members.{uid} and the membership together.
        let level: RulebookPermissionLevel = changeUserTypeDraft == .administrator ? .admin
            : changeUserTypeDraft == .manager ? .manager : .operative
        // RULEBOOK 1.15.0 §11 `accountTypeWritePermissions`: a type change keeps every saved toggle; only the level
        // flags change, and only the toggles this sheet shows for the new level take the screen's values. The old
        // preset (`UserRoleTransitionPolicy`) no longer decides the stored toggles.
        let screen: [String: Bool]
        switch changeUserTypeDraft {
        case .administrator:
            screen = ["annualLeaveSelfBook": managerSelfBookDraft]
        case .manager:
            screen = [
                "annualLeaveSelfBook": managerSelfBookDraft,
                "operatives": managerTransitionOperatives,
                "qualifications": managerTransitionQualifications,
                "weeklyReports": managerTransitionWeeklyReports,
                "dailyOverview": managerTransitionDailyOverview,
                "subContractors": managerTransitionSubContractors,
                "projects": managerTransitionProjects,
                "smallWorks": managerTransitionSmallWorks,
            ]
        case .operative:
            screen = ["materials": operativeTransitionMaterials, "siteAudit": operativeTransitionSiteAudit]
        }
        let storedPerson = userStore.rosterRow(for: user.id) ?? user
        let storedSubject = CanonicalBusinessEngine.permissionSubject(
            permissions: storedPerson.permissions,
            role: storedPerson.role.rawValue,
            isSuperAdmin: storedPerson.isSuperAdmin
        )
        if let kept = CanonicalBusinessEngine.accountTypeWritePermissions(kind: level, person: storedSubject, screen: screen) {
            newPerms = storedPerson.permissions.applying(kept)
        }
        let result = await userStore.changeAccountType(
            userId: user.id,
            kind: level,
            screenPermissions: newPerms,
            sheetToggles: screen,
            holidayStore: holidayStore,
            linkedOperativeUUID: linkedOperativeForUser?.id
        )
        let ok = result.ok
        await MainActor.run {
            isApplyingUserType = false
            if let note = result.note { userTypeChangeMessage = note }
            Feedback.saved(ok)
        }
        if ok {
            // `updateUserPermissions` read the saved document back from the server; this screen shows that copy.
            await userStore.loadOrganizationUsers(forceRefresh: true)
            await holidayStore.loadData()
            await MainActor.run {
                if let fresh = userStore.rosterRow(for: user.id) {
                    permissions = fresh.permissions
                    permissionsBaseline = fresh.permissions
                    selectedLineManagerUserIds = LineManagerRulebook.selectedIds(for: fresh, roster: userStore.unfoldedOrganizationUsers)
                    selectedAssignedManagerUserId = fresh.assignedManagerUserId
                    hasNoLineManagerDraft = fresh.hasNoLineManager
                    openedTakesLineManagerBoxes()
                    isActive = fresh.isActive
                    openedUser.isActive = fresh.isActive
                }
                if permissions.operativeMode {
                    Task { await loadDayRateHistory() }
                } else {
                    dayRateHistory = []
                }
                showingChangeUserType = false
            }
        } else {
            await MainActor.run {
                // Refused or not stored: show the stored type again, never the one that was asked for.
                let stored = userStore.rosterRow(for: user.id) ?? user
                permissions = stored.permissions
                permissionsBaseline = stored.permissions
                changeUserTypeDraft = storedAccountKind(of: stored)
                applyDraftsForChangeUserTypeSelection()
                userTypeChangeMessage = userStore.errorMessage ?? "Could not update account type. Nothing was changed."
            }
        }
    }
    
    private var userInfoHeader: some View {
        ManageUserCard {
            VStack(spacing: 12) {
                ZStack(alignment: .bottomTrailing) {
                    ZStack {
                        if let urlString = displayedUser.profilePhotoURL,
                           URL(string: urlString) != nil {
                            // `profilePhotoUpdatedAt` refreshes the cached picture; a stale URL is re-fetched (§12).
                            ProfilePhotoAvatar(urlString: urlString, updatedAt: displayedUser.profilePhotoUpdatedAt) {
                                profileInitialsPlaceholder
                            }
                        } else {
                            profileInitialsPlaceholder
                        }
                    }
                    .frame(width: 84, height: 84)
                    .clipShape(Circle())

                    if canUploadProfilePhoto {
                        Button {
                            showingProfilePhotoSourcePicker = true
                        } label: {
                            Image(systemName: "camera.fill")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 28, height: 28)
                                .background(ManageUserProfilePalette.primaryBlue)
                                .clipShape(Circle())
                                .overlay(Circle().stroke(Color.white, lineWidth: 2.5))
                        }
                        .accessibilityLabel("Change profile photo")
                        .accessibilityIdentifier("editUser.cameraFill")
                        .buttonStyle(.plain)
                        .disabled(isUploadingProfilePhoto)
                        .offset(x: 2, y: 2)
                    }
                }
                .overlay {
                    if isUploadingProfilePhoto {
                        ProgressView()
                            .padding(8)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                }

                VStack(spacing: 4) {
                    Text(headerDisplayName)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(ManageUserProfilePalette.textPrimary)

                    HStack(spacing: 6) {
                        roleStatusChip(
                            text: displayRoleLabel,
                            systemImage: roleHeaderIconName,
                            foreground: ManageUserProfilePalette.operativeChipLabel,
                            background: ManageUserProfilePalette.chipPurpleBg
                        )
                        if user.passwordSet {
                            roleStatusChip(
                                text: "Verified",
                                systemImage: "checkmark.circle.fill",
                                foreground: ManageUserProfilePalette.chipTealFg,
                                background: ManageUserProfilePalette.chipTealBg
                            )
                        } else {
                            roleStatusChip(
                                text: "Pending",
                                systemImage: "clock.fill",
                                foreground: ManageUserProfilePalette.chipAmberFg,
                                background: ManageUserProfilePalette.chipAmberBg
                            )
                        }
                        roleStatusChip(
                            text: user.isActive ? "Active" : "Inactive",
                            systemImage: "smallcircle.filled.circle.fill",
                            foreground: ManageUserProfilePalette.chipBlueFg,
                            background: ManageUserProfilePalette.chipBlueBg
                        )
                    }
                    .padding(.top, 4)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity)
        }
    }

    private func roleStatusChip(text: String, systemImage: String, foreground: Color, background: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage)
                .font(.system(size: 11, weight: .semibold))
            Text(text)
                .font(.system(size: 11, weight: .medium))
        }
        .foregroundStyle(foreground)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(background)
        .clipShape(Capsule(style: .continuous))
    }

    private var profileInitialsPlaceholder: some View {
        Circle()
            .fill(
                LinearGradient(
                    colors: [
                        ManageUserProfilePalette.avatarGradientTop,
                        ManageUserProfilePalette.avatarGradientBottom,
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .overlay(
                Text(profileInitialsLetters)
                    .font(.system(size: 26, weight: .medium))
                    .foregroundStyle(.white)
                    .tracking(0.5)
            )
            .opacity(displayedUser.isActive ? 1 : 0.45)
    }

    private var userDetailsChromeSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            ManageUserSectionTitle(text: "User details")
            ManageUserCard {
                VStack(spacing: 0) {
                    if canEditIdentityDetails {
                        ManageUserNameEditRow(firstName: $editFirstName, surname: $editSurname)
                            // RULEBOOK 1.81.0 §11 (`canWriteMemberName`): locked for writers the rules refuse.
                            .disabled(!userStore.canEditName(of: displayedUser))
                        // RULEBOOK 1.82.0 §11 (`memberNameEditPlan`): the name edited here is always this company's
                        // own name for them (their other companies keep their own).
                        nameHereNote
                        if !isGhostProfile {
                        ManageUserCardDivider()
                        ManageUserDetailTextFieldRow(
                            iconName: "envelope.fill",
                            iconBackground: ManageUserProfilePalette.chipBlueBg,
                            iconForeground: ManageUserProfilePalette.chipBlueFg,
                            label: "Email",
                            placeholder: "name@company.com",
                            text: $editEmail,
                            keyboard: .emailAddress,
                            contentType: .emailAddress,
                            autocapitalization: .never
                        )
                        ManageUserCardDivider()
                        ManageUserDetailTextFieldRow(
                            iconName: "phone.fill",
                            iconBackground: ManageUserProfilePalette.chipTealBg,
                            iconForeground: ManageUserProfilePalette.chipTealFg,
                            label: "Mobile number",
                            placeholder: displayedUser.detailShown(nil, empty: "Optional"),
                            text: $editMobile,
                            keyboard: .phonePad,
                            contentType: .telephoneNumber,
                            autocapitalization: .never
                        )
                        .disabled(displayedUser.detailsNotReadHere)
                        }
                    } else {
                        ManageUserDetailStaticRow(
                            iconName: "person.fill",
                            iconBackground: ManageUserProfilePalette.chipPurpleBg,
                            iconForeground: ManageUserProfilePalette.chipPurpleFg,
                            label: "Name",
                            value: displayedUser.fullName
                        )
                        if !isGhostProfile {
                        ManageUserCardDivider()
                        ManageUserDetailStaticRow(
                            iconName: "envelope.fill",
                            iconBackground: ManageUserProfilePalette.chipBlueBg,
                            iconForeground: ManageUserProfilePalette.chipBlueFg,
                            label: "Email",
                            value: displayedUser.email
                        )
                        ManageUserCardDivider()
                        ManageUserDetailStaticRow(
                            iconName: "phone.fill",
                            iconBackground: ManageUserProfilePalette.chipTealBg,
                            iconForeground: ManageUserProfilePalette.chipTealFg,
                            label: "Mobile number",
                            value: displayedUser.detailShown(displayedUser.mobileNumber, empty: "—")
                        )
                        }
                    }
                    if isGhostProfile {
                        ManageUserCardDivider()
                        ManageUserDetailStaticRow(
                            iconName: "person.crop.circle.badge.questionmark",
                            iconBackground: ManageUserProfilePalette.chipPurpleBg,
                            iconForeground: ManageUserProfilePalette.chipPurpleFg,
                            label: "App access",
                            value: GhostRulebook.badge(displayedUser)
                        )
                    }
                    ManageUserCardDivider()
                    ManageUserDetailStaticRow(
                        iconName: "calendar",
                        iconBackground: ManageUserProfilePalette.chipAmberBg,
                        iconForeground: ManageUserProfilePalette.chipAmberFg,
                        label: "Last active",
                        value: lastSeenDisplay(for: displayedUser)
                    )
                    ManageUserCardDivider()
                    // RULEBOOK §8: employment type is pay (`canChangePersonPay`); 1.13.0 `canViewPersonPay` decides
                    // whether it is shown at all. 1.34.0 §11: a ghost is always self-employed — not shown.
                    if isGhostProfile || !userStore.canViewPay(of: displayedUser, context: .profile, asksCompany: false) {
                        EmptyView()
                    } else if canEditPermissionsMatrix && userStore.canChangePay(of: displayedUser) {
                        Menu {
                            ForEach(EmploymentType.allCases) { type in
                                Button(type.title) {
                                    employmentTypeDraft = type
                                    employmentTypeChosen = true
                                    employmentTypeConfirmationAccepted = false
                                    payRateFieldError = nil
                                }
                                    .accessibilityIdentifier("editUser.row.\(type.id)")
                            }
                        } label: {
                            ManageUserChevronRow(
                                iconName: "briefcase.fill",
                                iconBackground: ManageUserProfilePalette.chipBlueBg,
                                iconForeground: ManageUserProfilePalette.chipBlueFg,
                                label: "Employment type",
                                value: employmentTypeRowValue
                            )
                        }
                        .accessibilityIdentifier("editUser.briefcaseFill")
                        .buttonStyle(.plain)
                    } else {
                        ManageUserDetailStaticRow(
                            iconName: "briefcase.fill",
                            iconBackground: ManageUserProfilePalette.chipBlueBg,
                            iconForeground: ManageUserProfilePalette.chipBlueFg,
                            label: "Employment type",
                            value: employmentTypeRowValue
                        )
                    }
                    if !isGhostProfile {
                    ManageUserCardDivider()
                    ManageUserDetailStaticRow(
                        iconName: "calendar",
                        iconBackground: ManageUserProfilePalette.chipAmberBg,
                        iconForeground: ManageUserProfilePalette.chipAmberFg,
                        label: "Employment date",
                        value: employmentTransitionSummary
                    )
                    }
                }
            }
        }
    }

    private var operativeAndManagerSetupCard: some View {
        ManageUserCard {
            VStack(spacing: 0) {
                // The Super Admin needs no line manager and never sets their own (RULEBOOK §8, §16).
                if (permissions.operativeMode || permissions.manager || permissions.adminAccess) && !isViewingSuperAdminProfile {
                    lineManagerPickRow
                    ManageUserCardDivider()
                }
                if userStore.canViewPay(of: displayedUser, context: .profile, asksCompany: false), let payChangedElsewhere {
                    // RULEBOOK 1.184.0 §8 (P811): their rate is another company's, so it is not shown; this says where it
                    // is changed. 1.189.0: or that their pay here could not be read, so none is shown or saved.
                    ManageUserDetailStaticRow(
                        iconName: "sterlingsign",
                        iconBackground: ManageUserProfilePalette.chipCoralBg,
                        iconForeground: ManageUserProfilePalette.chipCoralFg,
                        label: "Pay rate",
                        value: payChangedElsewhere
                    )
                    .accessibilityIdentifier("editUser.payChangedElsewhere")
                    ManageUserCardDivider()
                } else if userStore.canViewPay(of: displayedUser, context: .profile, asksCompany: false) {
                ManageUserDayRateEditRow(
                    dayRateText: payRateFieldText,
                    currencySymbol: localeCurrencySymbol(),
                    isHourly: payRecordLoading ? nil : UserStore.storedPay(of: payBaselineUser).basis == "hourly"
                )
                    .onChange(of: dayRateText) { _, newValue in
                        payRateFieldError = nil
                        guard employmentTypeDraft == .paye else { return }
                        guard parseDayRate(newValue) != nil else { return }
                        guard parseDayRate(newValue) != displayedPayrollRate(for: payBaselineUser) else { return }
                        pendingPayeDayRateText = newValue
                        showingPayeDayRateWarning = true
                    }
                if let payRateFieldError {
                    Text(payRateFieldError)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("editUser.payRateRequired")
                }
                Text(CanonicalBusinessEngine.payBasisSaveNote)
                    .font(.caption2)
                    .foregroundStyle(ManageUserProfilePalette.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 6)
                ManageUserCardDivider()
                }
                tradeTypePickSection
                if userStore.canViewPay(of: displayedUser, context: .profile, asksCompany: false), (permissions.operativeMode || permissions.manager || permissions.adminAccess) && !dayRateHistory.isEmpty {
                    ManageUserCardDivider()
                    dayRateHistoryChromeBlock
                }
                if canEditPermissionsMatrix,
                   permissions.operativeMode || permissions.manager || permissions.adminAccess {
                    ManageUserCardDivider()
                    qualificationsRow
                }
            }
        }
    }

    private var taxIdColors: SensitiveFieldColors {
        SensitiveFieldColors(
            primary: ManageUserProfilePalette.textPrimary,
            secondary: ManageUserProfilePalette.textSecondary
        )
    }

    private var billingDetailsCard: some View {
        ManageUserCard {
            VStack(spacing: 0) {
                if canViewTaxIds && !isLoadingTaxIds && taxIdsRead == .failed {
                    Text(TaxIdsRead.notLoadedMessage)
                        .font(.system(size: 13))
                        .foregroundStyle(ManageUserProfilePalette.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 12)
                        .padding(.horizontal, 14)
                        .accessibilityIdentifier("editUser.billingNotLoaded")
                } else {
                    taxIdRow(
                        iconName: "doc.text.fill",
                        iconBackground: ManageUserProfilePalette.chipPurpleBg,
                        iconForeground: ManageUserProfilePalette.chipPurpleFg,
                        label: "VAT number",
                        placeholder: "If VAT registered",
                        draft: $vatDraft,
                        token: "editUser.vatNumber"
                    )
                    ManageUserCardDivider()
                    taxIdRow(
                        iconName: "number",
                        iconBackground: ManageUserProfilePalette.chipAmberBg,
                        iconForeground: ManageUserProfilePalette.chipAmberFg,
                        label: "UTR number",
                        placeholder: "Unique Taxpayer Reference",
                        draft: $utrDraft,
                        token: "editUser.utrNumber"
                    )
                }
            }
        }
        .task(id: user.id) { await loadTaxIds() }
    }

    private func taxIdRow(
        iconName: String,
        iconBackground: Color,
        iconForeground: Color,
        label: String,
        placeholder: String,
        draft: Binding<SensitiveFieldDraft>,
        token: String
    ) -> some View {
        HStack(alignment: .center, spacing: 12) {
            ManageUserIconChip(systemName: iconName, background: iconBackground, foreground: iconForeground)
            Group {
                if !canViewTaxIds {
                    SensitiveFieldHeldByAdmin(label: label, colors: taxIdColors, accessibilityToken: token)
                } else if isLoadingTaxIds {
                    ProgressView()
                } else {
                    SensitiveFieldEditor(
                        label: label,
                        placeholder: placeholder,
                        draft: draft,
                        colors: taxIdColors,
                        accessibilityToken: token
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 14)
    }

    private var lineManagerPickRow: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                showingLineManagerPicker = true
            } label: {
                ManageUserChevronRow(
                    iconName: "person.badge.plus",
                    iconBackground: ManageUserProfilePalette.chipPurpleBg,
                    iconForeground: ManageUserProfilePalette.chipPurpleFg,
                    label: "Line manager(s)",
                    value: lineManagerSummary
                )
            }
            .accessibilityIdentifier("editUser.personBadgePlus")
            .buttonStyle(.plain)
            // RULEBOOK 1.33.0 §11: read-only once the person has been added, unless an admin is editing.
            .disabled(!mayChangeLineManager)
            if !mayChangeLineManager {
                Text(CanonicalBusinessEngine.lineManagerLockedMessage)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 10)
                    .accessibilityIdentifier("editUser.lineManagerLocked")
            }
        }
        .sheet(isPresented: $showingLineManagerPicker) {
            LineManagersMultiSelectSheet(
                candidates: lineManagerCandidates.filter { $0.id != user.id },
                selectedIds: $selectedLineManagerUserIds,
                allowNoLineManager: LineManagerRulebook.allowsNoLineManager(for: draftUserForAnnualLeaveValidation),
                hasNoLineManager: $hasNoLineManagerDraft
            )
        }
        .onChange(of: selectedLineManagerUserIds) { _, newIds in
            if !newIds.isEmpty { hasNoLineManagerDraft = false }
        }
    }

    private var tradeRowValue: String {
        let trade = StaffTradeType.displayLabel(presetRaw: tradePresetRaw, custom: tradeCustomText)
        return displayedUser.detailShown(trade == "—" ? nil : trade, empty: trade)
    }

    private var tradeTypePickSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            Menu {
                ForEach(StaffTradeType.pickerCases) { trade in
                    Button(trade.rawValue) {
                        tradePresetRaw = trade.rawValue
                        if trade != .other {
                            tradeCustomText = ""
                        }
                    }
                        .accessibilityIdentifier("editUser.row.\(trade.id)")
                }
            } label: {
                ManageUserChevronRow(
                    iconName: "bolt.fill",
                    iconBackground: ManageUserProfilePalette.chipPinkBg,
                    iconForeground: ManageUserProfilePalette.chipPinkFg,
                    label: "Trade type",
                    value: tradeRowValue
                )
            }
            .accessibilityIdentifier("editUser.menu")
            .buttonStyle(.plain)
            .disabled(displayedUser.detailsNotReadHere)

            if tradePresetRaw == StaffTradeType.other.rawValue {
                TextField("Enter trade name", text: $tradeCustomText)
                    .accessibilityIdentifier("editUser.enterTradeName")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(ManageUserProfilePalette.textPrimary)
                    .padding(.horizontal, 14)
                    .padding(.leading, ManageUserProfilePalette.iconChipSize + 24)
                    .padding(.bottom, 12)
            }
        }
    }

    private var dayRateHistoryChromeBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Previous rates")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(ManageUserProfilePalette.textSecondary)
                .padding(.horizontal, 14)
                .padding(.top, 8)
            ForEach(dayRateHistory) { entry in
                HStack {
                    Text(entry.effectiveAt.organizationText(date: .abbreviated, time: .omitted))
                        .font(.system(size: 11))
                        .foregroundStyle(ManageUserProfilePalette.textSecondary)
                    Spacer()
                    Text(entry.dayRate.map { "\(localeCurrencySymbol())\(String(format: "%.2f", $0))\(entry.payBasis == "hourly" ? "/hr" : "/day")" } ?? "Not set")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(ManageUserProfilePalette.textPrimary)
                }
                .padding(.horizontal, 14)
            }
            .padding(.bottom, 8)
        }
    }
    
    private func uploadPickedProfilePhoto(_ image: UIImage) async {
        await MainActor.run { isUploadingProfilePhoto = true }
        let subject = displayedUser
        let success = await userStore.updateUserProfilePhoto(for: subject, image: image)
        await MainActor.run {
            isUploadingProfilePhoto = false
            if success {
                profilePhotoUploadMessage = "Profile photo updated."
            } else {
                profilePhotoUploadMessage = userStore.errorMessage ?? "Could not upload profile photo."
            }
            Feedback.saved(success)
        }
    }
    
    /// Whether this screen shows the person's previous rates at all (the gate `loadDayRateHistory` has always used).
    private var showsDayRateHistory: Bool {
        guard !editsNameAndQualificationsOnly else { return false }
        return permissions.operativeMode || permissions.manager || permissions.adminAccess
    }

    /// RULEBOOK 1.36.0 §8: every users id of the person (their own, the stored former and same-email ids).
    private var rateHistoryPersonUserIds: [String] {
        [user.id] + user.formerUserIds + user.sameEmailUserIds
    }

    /// Every `operatives` row of the person (`bookingIdsForAccount` through `personOperativeIds`), as in-app UUID strings.
    private var rateHistoryPersonOperativeIds: [String] {
        PayrollRateResolver.personOperativeIds(user: user, operative: linkedOperativeForUser, operatives: operativeStore.allOperatives)
    }

    /// The pay-history listeners while Edit User is open: `rateHistoryPersonListenQueries` over this viewer's
    /// `rateHistoryQueryPlan` (none when the screen shows no history, or the plan gives this viewer none of the person).
    private var rateHistoryListenQueries: [(key: String, query: (DocumentReference) -> Query)] {
        guard showsDayRateHistory else { return [] }
        let operativeIds = Set(rateHistoryPersonOperativeIds.map { $0.lowercased() })
        let rowIds = operativeStore.allOperatives
            .filter { operativeIds.contains($0.id.uuidString.lowercased()) }
            .map(\.documentId)
        return FirebaseBackend.rateHistoryPersonListenQueries(
            plan: firebaseBackend.rateHistoryPlan,
            userIds: rateHistoryPersonUserIds,
            operativeRowIds: rowIds
        )
    }

    /// One listener's server rows: kept by query, merged by document id, read through `parsePayRateHistoryDocuments`
    /// (`FirebaseBackend.operativeDayRateHistory(fromDocuments:)`) and shown as `loadDayRateHistory` shows them.
    private func applyLiveRateHistoryRows(queryKey: String, rows: LiveDocumentRows) {
        guard showsDayRateHistory else {
            liveRateHistoryRows = [:]
            dayRateHistory = []
            return
        }
        liveRateHistoryRows[queryKey] = rows
        let current = Set(rateHistoryListenQueries.map(\.key))
        liveRateHistoryRows = liveRateHistoryRows.filter { current.contains($0.key) }
        // Each query keeps its own latest rows; the list is shown only once every current query has answered, so one
        // query's first snapshot never replaces the rows the others (and the first load) already gave.
        guard current.isSubset(of: Set(liveRateHistoryRows.keys)) else { return }
        var seen = Set<String>()
        var merged: LiveDocumentRows = []
        for key in liveRateHistoryRows.keys.sorted() {
            for row in liveRateHistoryRows[key] ?? [] where seen.insert(row.id).inserted { merged.append(row) }
        }
        showDayRateHistory(FirebaseBackend.operativeDayRateHistory(fromDocuments: merged))
    }

    private func showDayRateHistory(_ collection: OperativeDayRateHistoryCollection) {
        // RULEBOOK 1.36.0 §8: previous rates under every id of the person (users ids from `personIdSet` through the
        // stored former / same-email ids, and every `operatives` row `bookingIdsForAccount` matches), without case.
        dayRateHistory = collection
            .entries(userIds: rateHistoryPersonUserIds, operativeIds: rateHistoryPersonOperativeIds)
            .sorted(by: { $0.effectiveAt > $1.effectiveAt })
    }

    private func loadDayRateHistory() async {
        guard showsDayRateHistory else {
            dayRateHistory = []
            return
        }
        guard let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId else { return }
        let collection = (try? await firebaseBackend.loadOperativeDayRateHistory(organizationId: orgId)) ?? .empty
        showDayRateHistory(collection)
    }

    private func lastSeenDisplay(for u: AppUser) -> String {
        guard userStore.canManageUsers() else { return "—" }
        // Newest heartbeat across all of the person's users documents, in the organisation time zone.
        guard let t = userStore.newestLastSeenAt(for: u) else { return "Never recorded" }
        return LastActiveText.format(t)
    }

    /// RULEBOOK §8: a rate or type starts at midnight of the day in the organisation's zone, never the phone's. On a phone
    /// east of the company its own midnight is still the company's day before.
    private func calendarStartOfDay(_ date: Date) -> Date {
        CanonicalBusinessEngine.businessCalendar.startOfDay(for: date)
    }

    private func calendarStartOfTomorrow() -> Date {
        let cal = CanonicalBusinessEngine.businessCalendar
        let tomorrow = cal.date(byAdding: .day, value: 1, to: Date()) ?? Date()
        return cal.startOfDay(for: tomorrow)
    }

    private func shouldPromptDayRateEffectiveChoice(subjectUser: AppUser) -> Bool {
        guard canEditPermissionsMatrix else { return false }
        guard isPayrollRateDirty(versus: subjectUser) else { return false }
        if permissions.operativeMode { return true }
        if !permissions.operativeMode && (permissions.manager || permissions.adminAccess) { return true }
        return false
    }

    /// Single edit field shows day or hourly — dirty must compare against whichever is currently displayed.
    private func displayedPayrollRate(for user: AppUser) -> Double? {
        UserStore.storedPay(of: user).amount
    }

    /// RULEBOOK 1.13.0 §8 (Q1 step C): pay is read pay profile first (`overlayPayProfile`), users document second —
    /// 1.26.0: only while `privatePay` is on (`UserStore.refreshPayFromPayProfile`); off, the editor is seeded from the
    /// users document. Drafts the editor has not touched follow the pay shown.
    ///
    /// RULEBOOK 1.26.1 §8 (`CanonicalBusinessEngine.payEditorStartingValues`): the record read here is both the drafts'
    /// starting value and every save baseline (`payBaselineUser`). While `privatePay` is on the form and Save wait for it
    /// (`payRecordLoading`), so no save runs on the pre-read value.
    private func refreshPayFromPayProfile() async {
        guard !editsNameAndQualificationsOnly else { return }
        let started = payLoadGate.generation
        let before = userStore.rosterRow(for: user.id) ?? user
        let after = await userStore.refreshPayFromPayProfile(of: before)
        // A switch change since this read began starts a newer read; this one is dropped.
        guard !Task.isCancelled, payLoadGate.finish(generation: started) else { return }
        let seed = payDraftSeed ?? openedUser
        payRecord = SecuritySwitchContext.privatePay || after.otherCompanyPay != nil ? after : nil
        payDraftSeed = after
        dayRateText = PayEditorLoadGate.reseeded(
            draft: dayRateText,
            seededWith: Self.formatPayrollRateText(user: seed),
            record: Self.formatPayrollRateText(user: after)
        )
        employmentTypeDraft = PayEditorLoadGate.reseeded(
            draft: employmentTypeDraft,
            seededWith: seed.employmentType,
            record: after.employmentType
        )
    }

    /// True while `privatePay` is on and the editor's starting record has not been read yet; for somebody whose own
    /// company is another one also with it off (`payKeptInCompanyProfile`).
    private var payRecordLoading: Bool {
        guard !editsNameAndQualificationsOnly else { return false }
        return payLoadGate.isLoading(privatePay: OtherCompanyPay.keptInProfile(
            displayedUser, organizationId: firebaseBackend.currentOrganization?.firestoreDocumentId
        ))
    }

    /// RULEBOOK 1.184.0 §8, §11 (P811): "Change this in Sam's own company.", shown in place of the rate, or nil when the
    /// rate is set here. 1.189.0: `PAY_NOT_READ_MESSAGE` when this company's pay for somebody of another company could not be
    /// read.
    private var payChangedElsewhere: String? {
        if let elsewhere = userStore.payChangedElsewhereText(for: displayedUser) { return elsewhere }
        guard let read = payRecord?.otherCompanyPay?.read, read != .known else { return nil }
        return CanonicalBusinessEngine.payNotReadMessage
    }

    /// The rate field. Empty while the starting record is read for somebody of another company: the list of people can
    /// hold that company's rate, which is never shown here.
    private var payRateFieldText: Binding<String> {
        guard payRecordLoading, CanonicalBusinessEngine.ownCompanyIsAnother(
            organizationId: firebaseBackend.currentOrganization?.firestoreDocumentId,
            homeOrganizationId: displayedUser.storedOrganizationId
        ) else { return $dayRateText }
        return .constant("")
    }

    /// The save baseline (RULEBOOK 1.26.1 §8): the stored person with the pay fields of the record the pay boxes were
    /// filled from (`payDraftSeed`), so a rate or type a colleague saved meanwhile is no change made here.
    private var payBaselineUser: AppUser {
        displayedUser.withPayFields(of: payDraftSeed ?? openedUser)
    }

    /// `payRateRequiredError` for the person as this save will leave them: the draft employment type and the rate on
    /// the field (the stored rate when the field is untouched), read with the stored basis. Nil when the writer may
    /// not set this person's pay (`canChangePersonPay`) or the rule passes.
    private var payRateRequiredMessageForSave: String? {
        let subject = payBaselineUser
        // The rate field is on the setup card; without it the person could not be given a rate here. 1.184.0: nor is a rate
        // asked for that is changed in another company.
        guard showOperativeSetupCard, userStore.canViewPay(of: subject, context: .profile, asksCompany: false), userStore.canChangePay(of: subject),
              payChangedElsewhere == nil else { return nil }
        let stored = UserStore.storedPay(of: subject)
        let amount = isPayrollRateDirty(versus: subject) ? parseDayRate(dayRateText) : stored.amount
        // 1.181.0 (P811): somebody of another company with no rate here can still have their name or line manager changed;
        // `opened` is the record this form started from.
        return PayRateRequiredRulebook.error(
            employmentType: employmentTypeDraft,
            payBasis: stored.basis,
            amount: amount,
            opened: payDraftSeed ?? openedUser,
            openOrganizationId: firebaseBackend.currentOrganization?.firestoreDocumentId,
            typeChosen: employmentTypeChanged || !subject.employmentTypeNotChosenHere
        )
    }

    /// RULEBOOK 1.181.0 §4.2 `typedMoney`: why the rate on the field cannot be read ("1,25"), else nil. Nothing is saved
    /// while there is one. Only where the field is shown.
    private var payRateTypedMessage: String? {
        guard showOperativeSetupCard, userStore.canViewPay(of: displayedUser, context: .profile, asksCompany: false) else { return nil }
        return typedDayRate(dayRateText).error
    }

    /// A rate that cannot be read counts as an edit too, so Save is there and says why.
    private func isPayrollRateDirty(versus user: AppUser) -> Bool {
        let typed = typedDayRate(dayRateText)
        return typed.error != nil || typed.amount != displayedPayrollRate(for: user)
    }

    private func openQualificationsEditor() {
        guard canEditPermissionsMatrix || editsNameAndQualificationsOnly else { return }
        openingQualificationsEditor = true
        Task {
            let subject = userStore.rosterRow(for: user.id) ?? user
            let op: Operative?
            // The row that is theirs, or a new one (`OperativeProfileLinkPolicy`). Only while another email is typed and
            // not saved yet, the entry on that email.
            let typedEmail = editEmail.trimmingCharacters(in: .whitespacesAndNewlines)
            let emailIsBeingChanged = canEditIdentityDetails && !typedEmail.isEmpty
                && typedEmail.caseInsensitiveCompare(subject.email.trimmingCharacters(in: .whitespacesAndNewlines)) != .orderedSame
            if emailIsBeingChanged, let linked = linkedOperativeForUser {
                op = linked
            } else {
                op = await userStore.ensureOperativeProfileForAppUser(subject, operativeStore: operativeStore)
            }
            await MainActor.run {
                openingQualificationsEditor = false
                operativeForQualificationsEditor = op
                if op != nil {
                    showingQualificationsEditor = true
                } else {
                    saveErrorMessage = userStore.operativeProfileLinkError
                        ?? "Could not create a linked operative profile for qualifications. Check email and try again."
                }
            }
        }
    }
    
    private var activeToggleChromeSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            ManageUserSectionTitle(text: "Account status")
            ManageUserCard {
                ManageUserPermissionToggleRow(
                    iconName: "smallcircle.filled.circle.fill",
                    iconBackground: ManageUserProfilePalette.chipBlueBg,
                    iconForeground: ManageUserProfilePalette.chipBlueFg,
                    title: "Active",
                    subtitle: "User can sign in and use the app",
                    isOn: $isActive
                )
            }
        }
    }

    /// Verified users: password reset only. Pending users: resend sign-up / invitation only (no Firebase reset — avoids clashing flows).
    private var actionsChromeSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            ManageUserSectionTitle(text: "Account actions")
            VStack(spacing: 8) {
                if canShowCredentialActions {
                    if user.passwordSet {
                        ManageUserAccountActionButton(
                            iconName: "key.fill",
                            iconBackground: ManageUserProfilePalette.chipBlueBg,
                            iconForeground: ManageUserProfilePalette.chipBlueFg,
                            title: "Send password reset",
                            action: { sendResetPasswordEmail() },
                            isBusy: isSendingResetPassword
                        )
                        .disabled(!smartCache.isOnline)
                    } else {
                        let isPendingManagerOrOperative = (user.permissions.manager || user.permissions.operativeMode) &&
                            !user.permissions.adminAccess && !user.isSuperAdmin
                        ManageUserAccountActionButton(
                            iconName: isPendingManagerOrOperative ? "envelope.badge.fill" : "envelope.fill",
                            iconBackground: ManageUserProfilePalette.chipBlueBg,
                            iconForeground: ManageUserProfilePalette.chipBlueFg,
                            title: isPendingManagerOrOperative
                                ? "Resend sign-up email (verification code)"
                                : "Resend verification email",
                            action: { resendVerificationEmail() },
                            isBusy: isResendingEmail || isSendingSignUpEmail
                        )
                        .disabled(!smartCache.isOnline)
                        Text("They have not finished setting a password yet. Resend the invitation email so they receive a new code and setup link.")
                            .font(.system(size: 11))
                            .foregroundStyle(ManageUserProfilePalette.textSecondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.leading, 4)
                    }

                    if let message = resetPasswordMessage ?? resendEmailMessage ?? signUpEmailMessage {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(ManageUserProfilePalette.textSecondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.leading, 4)
                    }
                }

                if canOfferChangeSuperAdmin {
                    ManageUserAccountActionButton(
                        iconName: "crown.fill",
                        iconBackground: ManageUserProfilePalette.chipPurpleBg,
                        iconForeground: ManageUserProfilePalette.chipPurpleFg,
                        title: "Change Super Admin",
                        subtitle: CanonicalBusinessEngine.superAdminChangeSubtitle,
                        action: {
                            transferSuperAdminMessage = nil
                            pendingSuperAdminUserId = nil
                            showingChangeSuperAdminPicker = true
                        },
                        isBusy: isTransferringSuperAdmin
                    )
                    .disabled(!smartCache.isOnline)
                }

                if let message = transferSuperAdminMessage {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(ManageUserProfilePalette.textSecondary)
                        .padding(.leading, 4)
                }

                if userStore.hasAdminAccess(),
                   !user.isSuperAdmin,
                   !user.permissions.adminAccess,
                   (user.permissions.manager || user.permissions.operativeMode) {
                    ManageUserAccountActionButton(
                        iconName: "chart.line.uptrend.xyaxis",
                        iconBackground: ManageUserProfilePalette.chipPurpleBg,
                        iconForeground: ManageUserProfilePalette.chipPurpleFg,
                        title: "Annual leave report",
                        action: { showingHolidayReport = true }
                    )
                }

                // RULEBOOK 1.34.0 §11 `canUpgradeGhost`: admins give a ghost app access (the invite placeholder flow).
                if canGiveAppAccess {
                    ManageUserAccountActionButton(
                        iconName: "envelope.badge.fill",
                        iconBackground: ManageUserProfilePalette.chipBlueBg,
                        iconForeground: ManageUserProfilePalette.chipBlueFg,
                        title: CanonicalBusinessEngine.ghostUpgradeLabel,
                        subtitle: CanonicalBusinessEngine.ghostUpgradeHelp,
                        action: {
                            ghostAccessEmail = displayedUser.inviteEmailHint ?? ""
                            ghostAccessMessage = nil
                            showingGiveAppAccess = true
                        },
                        isBusy: isGivingAppAccess
                    )
                    .disabled(!smartCache.isOnline)
                    .accessibilityIdentifier("editUser.giveAppAccess")
                }
                if let ghostAccessMessage {
                    Text(ghostAccessMessage)
                        .font(.caption)
                        .foregroundStyle(ManageUserProfilePalette.textSecondary)
                        .padding(.leading, 4)
                }

                if canUseAdminAccountTools,
                   canEditPermissionsMatrix,
                   !isGhostProfile,
                   !userStore.isOrganizationCreator(userId: user.id) {
                    ManageUserAccountActionButton(
                        iconName: "arrow.left.arrow.right.circle.fill",
                        iconBackground: ManageUserProfilePalette.chipPurpleBg,
                        iconForeground: ManageUserProfilePalette.chipPurpleFg,
                        title: "Change user type",
                        subtitle: "Switch between operative, manager, or administrator",
                        action: {
                            followStoredPermissionsIfDraftUnchanged()
                            changeUserTypeDraft = storedAccountKind(of: displayedUser)
                            userTypeSwitchesHere = nil
                            userTypeSwitchesUnread = false
                            applyDraftsForChangeUserTypeSelection()
                            userTypeChangeMessage = nil
                            showingPromoteToAdminConfirmation = false
                            showingChangeUserType = true
                            Task { await readUserTypeSwitchesHere() }
                        }
                    )
                    .disabled(!smartCache.isOnline)
                }

                if canUseAdminAccountTools || canManageThisOperative,
                   !isViewingSuperAdminProfile {
                    ManageUserAccountActionButton(
                        iconName: "pause.circle.fill",
                        iconBackground: ManageUserProfilePalette.chipAmberBg,
                        iconForeground: ManageUserProfilePalette.chipAmberFg,
                        title: isActive ? "Deactivate user" : "Reactivate user",
                        subtitle: "Suspend access, keep history",
                        titleColor: ManageUserProfilePalette.chipAmberFg,
                        borderColor: ManageUserProfilePalette.chipAmberBg,
                        showsChevron: false,
                        action: {
                            if isActive {
                                showingDeactivateConfirmation = true
                            } else {
                                toggleActiveStatus()
                            }
                        },
                        isBusy: isUpdatingActiveStatus
                    )
                    .disabled(!smartCache.isOnline)

                    if let message = activeStatusMessage {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(ManageUserProfilePalette.textSecondary)
                            .padding(.leading, 4)
                    }
                }

                if canUseAdminAccountTools || canManageThisOperative,
                   userStore.canDeleteUser(user),
                   !isViewingSuperAdminProfile {
                    ManageUserAccountActionButton(
                        iconName: "trash.fill",
                        iconBackground: ManageUserProfilePalette.chipRedBg,
                        iconForeground: ManageUserProfilePalette.chipRedFg,
                        title: "Delete user",
                        subtitle: "Permanently remove account",
                        titleColor: ManageUserProfilePalette.chipRedFg,
                        borderColor: ManageUserProfilePalette.chipRedBg,
                        showsChevron: false,
                        action: { showingDeleteConfirmation = true }
                    )
                    .disabled(!smartCache.isOnline)
                }
            }
        }
    }

    private func transferSuperAdmin(to newOwner: AppUser) {
        isTransferringSuperAdmin = true
        transferSuperAdminMessage = nil
        pendingSuperAdminUserId = nil
        Task {
            let success = await userStore.transferSuperAdmin(to: newOwner.id)
            await MainActor.run {
                isTransferringSuperAdmin = false
                transferSuperAdminMessage = success
                    ? "✅ \(CanonicalBusinessEngine.superAdminChangedText(newOwner))"
                    : (userStore.errorMessage ?? "❌ Failed to transfer ownership.")
                if success { dismiss() }
                Feedback.saved(success)
            }
        }
    }

    private var changeSuperAdminPicker: some View {
        NavigationStack {
            Group {
                if superAdminTransferCandidates.isEmpty {
                    Text(CanonicalBusinessEngine.superAdminSuccessorEmpty)
                        .font(.body)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(ManageUserProfilePalette.textSecondary)
                        .padding(.horizontal, 24)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(superAdminTransferCandidates) { candidate in
                        Button {
                            pendingSuperAdminUserId = candidate.id
                            showingChangeSuperAdminPicker = false
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(rosterDisplayName(candidate))
                                    .font(.body)
                                    .foregroundStyle(ManageUserProfilePalette.textPrimary)
                                if !candidate.fullName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    Text(candidate.email)
                                        .font(.caption)
                                        .foregroundStyle(ManageUserProfilePalette.textSecondary)
                                }
                            }
                        }
                            .accessibilityIdentifier("editUser.button")
                    }
                }
            }
            .navigationTitle("Change Super Admin")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showingChangeSuperAdminPicker = false }
                        .accessibilityIdentifier("editUser.cancel5")
                }
            }
        }
    }

    private func toggleActiveStatus() {
        isUpdatingActiveStatus = true
        activeStatusMessage = nil
        let newValue = !isActive
        let target = userStore.rosterRow(for: user.id) ?? user
        Task {
            let ok = await userStore.updateUserActiveStatus(for: target, isActive: newValue)
            await MainActor.run {
                isUpdatingActiveStatus = false
                if ok {
                    isActive = newValue
                    openedUser.isActive = newValue
                    activeStatusMessage = newValue ? "✅ User reactivated." : "✅ User deactivated."
                    dismiss()
                } else {
                    activeStatusMessage = userStore.errorMessage ?? "❌ Could not update the status. Check your connection and try again."
                }
                Feedback.saved(ok)
            }
        }
    }
    
    private var permissionsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            if isViewingSuperAdminProfile {
                ManageUserSectionTitle(text: "Permissions")
                ManageUserCard {
                    VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .top, spacing: 12) {
                        ManageUserIconChip(
                            systemName: "lock.fill",
                            background: Color.orange.opacity(0.12),
                            foreground: Color.orange
                        )
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Super Admin")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(Color.orange)
                            Text("The Super Admin's permissions cannot be changed. Super Admin is passed on with Change Super Admin.")
                                .font(.system(size: 11))
                                .foregroundStyle(ManageUserProfilePalette.textSecondary)
                        }
                    }
                    .padding(16)
                    // Owner decision 4 Nov: the Super Admin card shows both self-manage toggles on, greyed out, with a
                    // note (RULEBOOK 1.28.0 `SUPER_ADMIN_SELF_MANAGE_MESSAGE`; the Super Admin reads both on).
                    ManageUserPermissionToggleRow(
                        iconName: "beach.umbrella.fill",
                        iconBackground: ManageUserProfilePalette.chipBlueBg,
                        iconForeground: ManageUserProfilePalette.chipBlueFg,
                        title: "Annual Leave Management",
                        subtitle: "Books their own annual leave without approval.",
                        isOn: .constant(true),
                        isDisabled: true
                    )
                    .accessibilityIdentifier("editUser.superAdmin.annualLeaveSelfBook")
                    ManageUserPermissionToggleRow(
                        iconName: "signature",
                        iconBackground: ManageUserProfilePalette.chipBlueBg,
                        iconForeground: ManageUserProfilePalette.chipBlueFg,
                        title: "Timesheet self-sign",
                        subtitle: "Signs their own timesheet without a line manager.",
                        isOn: .constant(true),
                        isDisabled: true
                    )
                    .accessibilityIdentifier("editUser.superAdmin.timesheetSelfSign")
                    Text(SuperAdminCardCopy.selfManageNote)
                        .font(.caption)
                        .foregroundStyle(ManageUserProfilePalette.textSecondary)
                        .padding(.horizontal, 14)
                        .padding(.bottom, 12)
                    }
                }
            } else if !canEditPermissionsMatrix {
                Text("You do not have permission to change access for this user. Ask an organisation admin.")
                    .font(.subheadline)
                    .foregroundStyle(ManageUserProfilePalette.textSecondary)
                    .padding(.top, 4)
            } else if isManagerOperativeOnly && (user.permissions.operativeMode || user.role == .operative) {
                VStack(alignment: .leading, spacing: 8) {
                    ManageUserSectionTitle(text: "Permissions")
                    Text("You can adjust materials and site audit for this operative. Other permissions are managed by an admin.")
                        .font(.system(size: 11))
                        .foregroundStyle(ManageUserProfilePalette.textSecondary)
                        .padding(.leading, 4)
                    ManageUserCard {
                        operativeMaterialsAndSiteAuditRows
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    ManageUserSectionTitle(text: "Permissions")
                    ManageUserCard {
                        VStack(spacing: 0) {
                            if permissions.operativeMode {
                                operativeMaterialsAndSiteAuditRows
                            } else {
                                adminAndManagerCapabilityPermissionRows
                            }
                        }
                    }
                }
            }
        }
    }

    /// The level the Edit User rows are shown for: `permissionLevelOf` the draft (its role and flags).
    private var editPermissionLevel: RulebookPermissionLevel {
        draftUserForAnnualLeaveValidation.permissionLevel
    }

    /// RULEBOOK 1.11.0 §11: `permissionToggleRows({ level, user: draft, mode: 'edit' })` — the rows Add User and its
    /// summary show for this level. Admins and super admins: every toggle on and greyed out except Annual Leave
    /// Management; managers: Materials and Site audit on and greyed out; operatives: Materials and Site audit.
    /// RULEBOOK 1.28.0: the Super Admin's self-manage rows are on and locked, a PAYE admin's Timesheet self-sign row is
    /// greyed out, and the viewer's own self-manage rows are locked (`viewerIsSubject`); each says why in `note`.
    private func editPermissionRows(level: RulebookPermissionLevel) -> [RulebookPermissionToggleRow] {
        CanonicalBusinessEngine.permissionToggleRows(
            level: level,
            user: draftUserForAnnualLeaveValidation.permissionSubject,
            mode: .edit,
            viewerIsSubject: viewerIsEditedPerson
        )
        .filter(\.visible)
        .filter { !(suppressAdminAccessToggle && $0.field == "adminAccess") }
    }

    /// RULEBOOK 1.42.0 §11: Change user type lists each toggle with the rulebook's row text (`permissionToggleRows`),
    /// never a copy of its own.
    /// When the script does not answer, the row keeps a plain display name (never a raw field key) and no help.
    private func changeTypeRowLabel(_ field: String, level: RulebookPermissionLevel) -> String {
        CanonicalBusinessEngine.permissionToggleText(field: field, level: level)?.label ?? Self.permissionFallbackName(field)
    }

    /// Neutral names for the Change user type rows, used only when `permissionToggleRows` did not answer.
    static func permissionFallbackName(_ field: String) -> String {
        switch field {
        case "operatives": return "Operatives"
        case "annualLeaveSelfBook": return "Annual Leave Management"
        case "weeklyReports": return "Weekly Report"
        case "dailyOverview": return "Daily Overview"
        case "subContractors": return "Sub Contractors"
        case "qualifications": return "Manage Qualifications"
        case "projects": return "Projects"
        case "smallWorks": return "Small Works"
        case "materials": return "Materials"
        case "siteAudit": return "Site audit"
        default: return "Permission"
        }
    }

    private func changeTypeRowHelp(_ field: String, level: RulebookPermissionLevel) -> String {
        CanonicalBusinessEngine.permissionToggleText(field: field, level: level)?.help ?? ""
    }

    /// The signed-in person is the person being edited: their own self-manage rows are locked. Plain id
    /// equality, as web (`EditUserProfile`) and the security rules (`request.auth.uid == userId`) decide it.
    private var viewerIsEditedPerson: Bool {
        guard let viewer = userStore.currentUser else { return false }
        return viewer.id == user.id
    }

    private func editPermissionBinding(_ row: RulebookPermissionToggleRow) -> Binding<Bool> {
        guard row.editable else { return .constant(row.value) }
        return Binding(
            get: { permissions.flag(row.field) ?? row.value },
            set: { permissions.setFlag(row.field, $0) }
        )
    }

    private static func permissionIcon(_ field: String) -> (name: String, background: Color, foreground: Color) {
        switch field {
        case "adminAccess": return ("person.badge.key.fill", ManageUserProfilePalette.chipPurpleBg, ManageUserProfilePalette.chipPurpleFg)
        case "projects": return ("folder.fill", ManageUserProfilePalette.chipBlueBg, ManageUserProfilePalette.chipBlueFg)
        case "smallWorks": return ("hammer.fill", ManageUserProfilePalette.chipBlueBg, ManageUserProfilePalette.chipBlueFg)
        case "weeklyReports": return ("doc.text.fill", ManageUserProfilePalette.chipTealBg, ManageUserProfilePalette.chipTealFg)
        case "dailyOverview": return ("calendar.badge.clock", ManageUserProfilePalette.chipTealBg, ManageUserProfilePalette.chipTealFg)
        case "subContractors": return ("person.2.wave.2.fill", ManageUserProfilePalette.chipTealBg, ManageUserProfilePalette.chipTealFg)
        case "annualLeaveSelfBook": return ("beach.umbrella.fill", ManageUserProfilePalette.chipBlueBg, ManageUserProfilePalette.chipBlueFg)
        case "timesheetSelfSign": return ("signature", ManageUserProfilePalette.chipBlueBg, ManageUserProfilePalette.chipBlueFg)
        case "operatives": return ("person.crop.rectangle.stack.fill", ManageUserProfilePalette.chipPurpleBg, ManageUserProfilePalette.chipPurpleFg)
        case "qualifications": return ("rosette", ManageUserProfilePalette.chipPinkBg, ManageUserProfilePalette.chipPinkFg)
        case "wholesalersOrderHistory": return ("building.2.fill", ManageUserProfilePalette.chipAmberBg, ManageUserProfilePalette.chipAmberFg)
        case "materials": return ("shippingbox.fill", ManageUserProfilePalette.chipAmberBg, ManageUserProfilePalette.chipAmberFg)
        case "siteAudit": return ("checklist", ManageUserProfilePalette.chipTealBg, ManageUserProfilePalette.chipTealFg)
        default: return ("switch.2", ManageUserProfilePalette.chipBlueBg, ManageUserProfilePalette.chipBlueFg)
        }
    }

    @ViewBuilder
    private func editPermissionRowsView(level: RulebookPermissionLevel) -> some View {
        let rows = editPermissionRows(level: level)
        VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.element.field) { index, row in
                if index > 0 { ManageUserCardDivider() }
                let icon = Self.permissionIcon(row.field)
                if row.field == "annualLeaveSelfBook" {
                    // RULEBOOK 1.28.0: having no line manager no longer self-books anyone; the toggle decides
                    // (`canSelfBookAnnualLeave`), and an admin with no line manager needs both self-manage toggles on
                    // (`lineManagerRequiredError` refuses the save otherwise).
                    ManageUserExpandablePermissionToggleRow(
                        iconName: icon.name,
                        iconBackground: icon.background,
                        iconForeground: icon.foreground,
                        title: row.label,
                        description: row.help,
                        isOn: editPermissionBinding(row),
                        isDisabled: !row.editable,
                        onDisabledTap: lockedPermissionTap(row, level: level)
                    )
                    .onChange(of: permissions.annualLeaveSelfBook) { oldValue, newValue in
                        if oldValue && !newValue {
                            selfBookOffConfirmationAccepted = false
                        }
                    }
                    permissionRowNote(row)
                } else {
                    ManageUserExpandablePermissionToggleRow(
                        iconName: icon.name,
                        iconBackground: icon.background,
                        iconForeground: icon.foreground,
                        title: row.label,
                        description: row.help,
                        isOn: editPermissionBinding(row),
                        isDisabled: !row.editable,
                        onDisabledTap: lockedPermissionTap(row, level: level)
                    )
                    permissionRowNote(row)
                }
            }
        }
    }

    /// RULEBOOK 1.28.0 `permissionToggleRows` `note`: why a self-manage row is greyed out.
    @ViewBuilder
    private func permissionRowNote(_ row: RulebookPermissionToggleRow) -> some View {
        if let note = row.note, !note.isEmpty {
            Text(note)
                .font(.caption)
                .foregroundStyle(ManageUserProfilePalette.textSecondary)
                .padding(.horizontal, 14)
                .padding(.bottom, 8)
                .accessibilityIdentifier("editUser.permissionNote.\(row.field)")
        }
    }

    /// A locked row explains why it cannot be changed.
    private func lockedPermissionTap(_ row: RulebookPermissionToggleRow, level: RulebookPermissionLevel) -> (() -> Void)? {
        guard !row.editable else { return nil }
        let message = row.note ?? (level == .admin
            ? CanonicalBusinessEngine.adminLockedPermissionMessage
            : "\(row.label) is always on for managers.")
        return {
            lockedPermissionMessage = message
            showingAdminAccessLockedMessage = true
        }
    }

    private var operativeMaterialsAndSiteAuditRows: some View {
        editPermissionRowsView(level: .operative)
    }

    /// Every row for an admin or manager (`permissionToggleRows`), in the rulebook's order.
    private var adminAndManagerCapabilityPermissionRows: some View {
        editPermissionRowsView(level: editPermissionLevel == .operative ? .manager : editPermissionLevel)
    }

    /// The save of `editsNameAndQualificationsOnly`: the name this company uses. The qualifications have their own Save.
    private func saveNameHere() {
        isUpdating = true
        Task {
            // A box left alone keeps what a colleague saved meanwhile.
            let name = identityDraft.applied(since: UserIdentityDraft(openedUser), onto: UserIdentityDraft(displayedUser))
            let saved = await userStore.saveNameHere(of: displayedUser, firstName: name.firstName, surname: name.surname)
            isUpdating = false
            if saved {
                dismiss()
            } else {
                saveErrorMessage = userStore.errorMessage ?? "Could not save these user changes. Please try again."
            }
            Feedback.saved(saved)
        }
    }

    private func saveChanges() {
        if editsNameAndQualificationsOnly { return saveNameHere() }
        isUpdating = true
        Task {
            // RULEBOOK 1.33.0 §11: a line manager once set is changed only by an admin (`canChangeLineManager`,
            // `lineManagerChanged`); the rules refuse the write otherwise.
            if !mayChangeLineManager,
               CanonicalBusinessEngine.lineManagerChanged(
                before: lineManagerBaselineRow,
                after: draftUserForAnnualLeaveValidation.lineManagerAccessRow
               ) {
                await MainActor.run {
                    isUpdating = false
                    saveErrorMessage = CanonicalBusinessEngine.lineManagerLockedMessage
                }
                return
            }
            if lineManagerRoutingBlocked {
                await MainActor.run {
                    isUpdating = false
                    saveErrorMessage = lineManagerValidationMessage
                }
                return
            }
            // RULEBOOK 1.181.0 §4.2 `typedMoney`: a rate that cannot be read is never guessed.
            // RULEBOOK 1.14.0 §8, §11 `payRateRequiredError`: a self-employed person as this save leaves them (including
            // a change to self-employed, immediate or dated) needs a rate above 0. Only when the writer may set pay.
            if let payMessage = payRateTypedMessage ?? payRateRequiredMessageForSave {
                await MainActor.run {
                    isUpdating = false
                    payRateFieldError = payMessage
                    saveErrorMessage = payMessage
                }
                return
            }
            // RULEBOOK 1.12.0 §4.4 `validateLeaveYearMonths`: when this save changes the leave-year months, a year that
            // is not 12 months is refused before anything is written.
            if canEditPermissionsMatrix && annualLeaveEntitlementDirty {
                let saved = userStore.rosterRow(for: user.id) ?? user
                let monthsChanged = annualLeaveStartMonth != saved.annualLeaveYearStartMonth
                    || annualLeaveEndMonth != saved.annualLeaveYearEndMonth
                if monthsChanged,
                   let leaveYearError = CanonicalBusinessEngine.leaveYearMonthsError(
                       startMonth: annualLeaveStartMonth,
                       endMonth: annualLeaveEndMonth
                   ) {
                    await MainActor.run {
                        isUpdating = false
                        saveErrorMessage = leaveYearError
                    }
                    return
                }
            }
            if willDisableAnnualLeaveSelfBookOnSave && !selfBookOffConfirmationAccepted {
                await MainActor.run {
                    isUpdating = false
                    showingSelfBookOffConfirmation = true
                }
                return
            }
            if shouldConfirmEmploymentTypeChange && !employmentTypeConfirmationAccepted {
                await MainActor.run {
                    isUpdating = false
                    showingEmploymentTypeConfirmation = true
                }
                return
            }
            if employmentTypeChanged && employmentTypeConfirmationAccepted {
                await MainActor.run {
                    isUpdating = false
                    employmentTypeEffectiveDate = calendarStartOfDay(Date())
                    showingEmploymentTypeEffectiveDatePicker = true
                }
                return
            }
            if canEditIdentityDetails && identityDirty {
                // A ghost has no email (RULEBOOK 1.34.0 §11); only its names are edited.
                guard isGhostProfile || isValidEmail(editEmail) else {
                    await MainActor.run {
                        isUpdating = false
                        saveErrorMessage = "Please enter a valid email address."
                    }
                    return
                }
            }

            let rateSubject = payBaselineUser
            if shouldPromptDayRateEffectiveChoice(subjectUser: rateSubject) {
                await MainActor.run {
                    isUpdating = false
                    showingDayRateEffectiveChoice = true
                }
                return
            }

            await PersonSave.$organizationId.withValue(firebaseBackend.currentOrganization?.firestoreDocumentId) {
                await runPersistUserEdits(dayRateEffectiveAt: nil, employmentTypeEffectiveAt: nil)
            }
        }
    }

    /// The `users/{uid}` fields this save would write that every company of the person shares: the toggles, trade,
    /// Timesheets on or off and annual leave settings, each under the condition its own write has below. Change user
    /// type is not here: it is saved per company.
    private func accountFieldsChanged(
        of subjectUser: AppUser,
        tradePresetChanged: Bool,
        tradeCustomChanged: Bool,
        employmentTypeEffectiveAt: Date?
    ) -> [String] {
        var fields: [String] = []
        if employmentStartDateDirty { fields.append("employmentStartDate") }
        guard canEditPermissionsMatrix else { return fields }
        if !isViewingSuperAdminProfile {
            let edited = UserPermissionsDraftMerge.applyingEdits(from: permissionsBaseline, to: permissions, onto: subjectUser.permissions)
            if canUseAdminAccountTools {
                fields += UserPermissionsDraftMerge.changedFields(from: subjectUser.permissions, to: edited)
            } else if isManagerOperativeOnly {
                fields += ["materials", "siteAudit"].filter { edited.flag($0) != subjectUser.permissions.flag($0) }
            }
        }
        if tradePresetChanged { fields.append("tradeTypePreset") }
        if tradeCustomChanged { fields.append("tradeTypeCustom") }
        if employmentTypeChanged,
           userStore.employmentTypeChangeSwitchesTimesheets(for: subjectUser, employmentType: employmentTypeDraft, effectiveAt: employmentTypeEffectiveAt) {
            fields.append("timesheetsEnabled")
        }
        if annualLeaveAccessDirty { fields.append("annualLeaveEnabled") }
        if annualLeaveEntitlementDirty {
            fields += leaveEntitlementDraft.editedFields(since: leaveEntitlementSeed)
            if remainingLeaveText != baselineRemainingText { fields.append("annualLeaveYearAllowance") }
        }
        return fields
    }

    /// Persists edit-user changes. When `dayRateEffectiveAt` is non-nil, day-rate history uses that calendar day as the effective start (weekly report / future invoicing).
    private func runPersistUserEdits(dayRateEffectiveAt: Date?, employmentTypeEffectiveAt: Date?) async {
        await MainActor.run { isUpdating = true }

        if let opened = invitationHere {
            // 1.195.0 §11: asked again now. What somebody else set meanwhile stays, for every box not changed here.
            guard let now = await userStore.invitationDetails(of: displayedUser, again: opened) else {
                await MainActor.run {
                    isUpdating = false
                    saveErrorMessage = CanonicalBusinessEngine.memberDetailsNotLoadedMessage
                }
                return
            }
            fillDetails(now.filledIn, over: opened.filledIn)
            openedTakesDetails(now.stored)
            invitationHere = now
        }

        // RULEBOOK 1.26.1 §8 (`CanonicalBusinessEngine.payEditorStartingValues`): the baseline is the editor's record.
        // `subjectUser` is the person as stored now; what was changed here is asked against `opened`.
        let subjectUser = payBaselineUser
        let opened = openedUser
        // The person's own `operatives` row (`personDedupeKey`): a ghost's empty email never picks another
        // no-email row, so its rate history is never filed under someone else's row (RULEBOOK 1.34.0).
        let linkedOpId = operativeStore.operativeRow(for: subjectUser)?.id

        let dayRateEligible = permissions.operativeMode || permissions.manager || permissions.adminAccess
        let trimmedP = tradePresetRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedC = tradeCustomText.trimmingCharacters(in: .whitespacesAndNewlines)
        let origP = opened.tradeTypePreset?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let origC = opened.tradeTypeCustom?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let tradeDirty = dayRateEligible && (trimmedP != origP || trimmedC != origC)
        if canEditPermissionsMatrix && tradeDirty, let tradeError = CanonicalBusinessEngine.editUserTradeError(
            before: (opened.tradeTypePreset, opened.tradeTypeCustom),
            after: (tradePresetRaw, tradeCustomText)
        ) {
            await MainActor.run {
                isUpdating = false
                saveErrorMessage = tradeError
            }
            return
        }

        // RULEBOOK 1.174.0 §11 `homeCompanyEditRefusal`: asked before the first write, so a refused save writes nothing.
        let changedAccountFields = accountFieldsChanged(
            of: subjectUser,
            tradePresetChanged: tradeDirty && trimmedP != origP,
            tradeCustomChanged: tradeDirty && trimmedC != origC,
            employmentTypeEffectiveAt: employmentTypeEffectiveAt
        )
        let emailChanged = canEditIdentityDetails && identityDirty && !isGhostProfile
            && StaffEmailIdentity.emailKey(editEmail) != StaffEmailIdentity.emailKey(opened.email)
        let mobileChanged = canEditIdentityDetails && identityDraft.mobile != UserIdentityDraft(opened).mobile
        // RULEBOOK 1.187.0 §11 (92): somebody of another company keeps the email of their own company.
        if let refusal = await userStore.otherCompanyEditRefusal(of: subjectUser, changedFields: changedAccountFields + (emailChanged ? ["email"] : []) + (mobileChanged ? ["mobileNumber"] : [])) {
            await MainActor.run {
                isUpdating = false
                saveErrorMessage = refusal
            }
            return
        }
        // RULEBOOK 1.188.0 §9 (136): more than 365 days of leave is refused before anything is written, never cut.
        if canEditPermissionsMatrix, annualLeaveEntitlementDirty,
           leaveEntitlementDraft.editedFields(since: leaveEntitlementSeed).contains(AnnualLeaveEntitlementDraft.daysField),
           let refusal = CanonicalBusinessEngine.personLeaveDaysRefusal(typed: annualLeaveDaysText) {
            await MainActor.run {
                isUpdating = false
                saveErrorMessage = refusal
            }
            return
        }
        // RULEBOOK 1.186.0 §11 `newEmailRefusal`: within one company an email belongs to one user. Nothing is written then.
        if emailChanged, let refusal = await userStore.newEmailRefusal(
            for: displayedUser, firstName: editFirstName, surname: editSurname, email: editEmail
        ) {
            await MainActor.run {
                isUpdating = false
                saveErrorMessage = refusal
            }
            return
        }

        var permissionsSuccess = true
        var didPersistPermissions = false
        if canEditPermissionsMatrix && !isViewingSuperAdminProfile {
            // Only the flags changed on this screen are sent, laid over the stored copy. A draft opened from an
            // older row never writes that row's flags back (an older copy turned an admin's adminAccess off).
            let editedPermissions = UserPermissionsDraftMerge.applyingEdits(
                from: permissionsBaseline,
                to: permissions,
                onto: subjectUser.permissions
            )
            if canUseAdminAccountTools && permissions != permissionsBaseline && editedPermissions != subjectUser.permissions {
                didPersistPermissions = true
                var outgoing = editedPermissions
                outgoing.skills = false
                let staffMaterialsAlwaysOn = subjectUser.isSuperAdmin
                    || outgoing.adminAccess
                    || subjectUser.role == .admin
                    || ((outgoing.manager || subjectUser.role == .manager) && !outgoing.operativeMode)
                if staffMaterialsAlwaysOn {
                    outgoing.materials = true
                    outgoing.siteAudit = true
                }
                if !outgoing.adminAccess && !outgoing.operativeMode {
                    outgoing.manager = true
                }
                permissionsSuccess = await userStore.updateUserPermissions(
                    userId: user.id,
                    permissions: outgoing,
                    holidayStore: holidayStore,
                    linkedOperativeUUID: linkedOpId
                )
            } else if isManagerOperativeOnly && (subjectUser.permissions.operativeMode || subjectUser.role == .operative),
                      (editedPermissions.materials != subjectUser.permissions.materials || editedPermissions.siteAudit != subjectUser.permissions.siteAudit) {
                didPersistPermissions = true
                var merged = subjectUser.permissions
                merged.materials = editedPermissions.materials
                merged.siteAudit = editedPermissions.siteAudit
                merged.skills = false
                permissionsSuccess = await userStore.updateUserPermissions(
                    userId: user.id,
                    permissions: merged,
                    holidayStore: holidayStore,
                    linkedOperativeUUID: linkedOpId
                )
            }
        }

        // RULEBOOK 1.12.2 §11 `accountTypeSyncState`: a user type only partly saved (older build, interrupted save) is
        // finished on every record from the profile's level, through the same `accountTypeChangeWrites` plan.
        if canUseAdminAccountTools && !isViewingSuperAdminProfile && permissionsSuccess,
           let repair = subjectUser.accountTypeSyncState(in: firebaseBackend)?.repair {
            let current = userStore.rosterRow(for: user.id) ?? subjectUser
            let repaired = await userStore.changeAccountType(
                userId: user.id,
                kind: repair,
                screenPermissions: current.permissions,
                holidayStore: holidayStore,
                linkedOperativeUUID: linkedOpId
            )
            if !repaired.ok { permissionsSuccess = false }
        }

        var activeSuccess = true
        let activeChanged = isActive != opened.isActive
        if (canUseAdminAccountTools || canManageThisOperative) && !isViewingSuperAdminProfile && activeChanged {
            activeSuccess = await userStore.updateUserActiveStatus(for: subjectUser, isActive: isActive)
            if activeSuccess { openedUser.isActive = isActive }
        }

        var operativeDetailsSuccess = true
        // Both sides read through `lineManagerSelectedIds`, so an untouched picker never rewrites the stored ids.
        let managerAssignmentChanged = LineManagerRulebook.selectionChanged(
            selectedLineManagerUserIds, from: opened, roster: userStore.unfoldedOrganizationUsers
        )
        let hasNoLineManagerChanged = hasNoLineManagerDraft != opened.hasNoLineManager
        // A text that cannot be read is refused before this point (`payRateTypedMessage`); it never becomes "no rate".
        let operativeDayRateChanged = typedDayRate(dayRateText).error == nil && isPayrollRateDirty(versus: subjectUser)
        let operativeProfileChanged =
            (permissions.operativeMode && (managerAssignmentChanged || operativeDayRateChanged || hasNoLineManagerChanged))
            || ((permissions.manager || permissions.adminAccess) && (managerAssignmentChanged || hasNoLineManagerChanged))
        if canEditPermissionsMatrix && lineManagerRoutingBlocked {
            await MainActor.run {
                isUpdating = false
                saveErrorMessage = lineManagerValidationMessage
            }
            return
        }
        if canEditPermissionsMatrix && operativeProfileChanged {
            if selectedLineManagerUserIds.contains(subjectUser.id) {
                await MainActor.run {
                    isUpdating = false
                    saveErrorMessage = "A user cannot be their own line manager."
                }
                return
            }
        }
        if canEditPermissionsMatrix && operativeProfileChanged {
            let parsedDayRate = parseDayRate(dayRateText)
            let effectiveForHistory: Date? = operativeDayRateChanged ? (dayRateEffectiveAt ?? calendarStartOfDay(Date())) : nil
            let rateToPersist = operativeDayRateChanged ? parsedDayRate : subjectUser.dayRate
            // Sorted for a deterministic first id; the store keeps the stored order (`stableLineManagerOrder`).
            let managerIds = hasNoLineManagerDraft ? [] : Array(selectedLineManagerUserIds).sorted()
            operativeDetailsSuccess = await userStore.updateOperativeProfileFields(
                for: subjectUser,
                assignedManagerUserId: managerIds.first,
                assignedManagerUserIds: managerIds,
                hasNoLineManager: hasNoLineManagerDraft,
                dayRate: permissions.operativeMode ? rateToPersist : subjectUser.dayRate,
                operativeStore: operativeStore,
                dayRateEffectiveAt: effectiveForHistory,
                // Only an operative's rate is saved here; staff rates go through `updateManagerDayRate`.
                updateDayRate: permissions.operativeMode && operativeDayRateChanged,
                // RULEBOOK 1.33.0 §11: an actor who may not change the line manager writes no line-manager keys.
                mayChangeLineManager: mayChangeLineManager && (managerAssignmentChanged || hasNoLineManagerChanged)
            )
            if operativeDetailsSuccess {
                openedTakesLineManagerBoxes()
                if operativeDayRateChanged, permissions.operativeMode { openedTakesPay { UserStore.applyRate(parsedDayRate, to: &$0) } }
            }
        }

        var managerDayRateSuccess = true
        let staffDayRateChanged = !permissions.operativeMode && (permissions.manager || permissions.adminAccess)
            && operativeDayRateChanged
        if canEditPermissionsMatrix && staffDayRateChanged {
            let parsed = parseDayRate(dayRateText)
            let effective = dayRateEffectiveAt ?? calendarStartOfDay(Date())
            managerDayRateSuccess = await userStore.updateManagerDayRate(
                for: subjectUser,
                dayRate: parsed,
                effectiveAt: effective
            )
            if managerDayRateSuccess { openedTakesPay { UserStore.applyRate(parsed, to: &$0) } }
        }

        // The profile was saved, but the copy onto the person's own Operatives row failed: shown, never silent.
        var rowCopyFailure: String?
        var tradeSuccess = true
        if canEditPermissionsMatrix && tradeDirty {
            tradeSuccess = await userStore.updateUserStaffTrade(
                for: subjectUser,
                tradeTypePreset: trimmedP.isEmpty ? nil : trimmedP,
                tradeTypeCustom: trimmedC.isEmpty ? nil : trimmedC,
                operativeStore: operativeStore
            )
            if tradeSuccess { rowCopyFailure = userStore.lastLinkedRowCopyError }
            if tradeSuccess {
                openedUser.tradeTypePreset = trimmedP
                openedUser.tradeTypeCustom = trimmedC
            }
        }

        var employmentTypeSuccess = true
        if canEditPermissionsMatrix && employmentTypeChanged {
            employmentTypeSuccess = await userStore.updateUserEmploymentType(
                userId: user.id,
                employmentType: employmentTypeDraft,
                effectiveAt: employmentTypeEffectiveAt
            )
            if employmentTypeSuccess {
                openedTakesPay { $0.employmentType = employmentTypeDraft }
                employmentTypeChosen = false
            }
        }

        var employmentStartSuccess = true
        if employmentStartDateDirty {
            employmentStartSuccess = await userStore.updateUserEmploymentStartDate(
                userId: user.id,
                dayKey: employmentStartDateDraft.isEmpty ? nil : employmentStartDateDraft
            )
            if employmentStartSuccess { openedUser.employmentStartDate = employmentStartDateDraft }
        }

        var annualLeaveEnabledSuccess = true
        if canEditPermissionsMatrix && annualLeaveAccessDirty {
            annualLeaveEnabledSuccess = await userStore.updateUserAnnualLeaveEnabled(userId: user.id, enabled: annualLeaveEnabledDraft)
            if annualLeaveEnabledSuccess { openedUser.annualLeaveEnabled = annualLeaveEnabledDraft }
        }

        var annualLeaveSuccess = true
        if canEditPermissionsMatrix && annualLeaveEntitlementDirty {
            let editedLeaveFields = leaveEntitlementDraft.editedFields(since: leaveEntitlementSeed)
            // A days figure nobody changed is not checked or written (a stored 0 never blocks Save).
            let typedDays = editedLeaveFields.contains(AnnualLeaveEntitlementDraft.daysField)
                ? parsedAnnualLeaveDaysForSave()
                : subjectUser.annualLeaveDaysPerYear
            guard let days = typedDays else {
                await MainActor.run {
                    isUpdating = false
                    saveErrorMessage = "Enter a valid annual leave allowance (a positive number of days)."
                }
                return
            }
            let writeRemaining = remainingLeaveText != baselineRemainingText
            var yearAllowance: Double?
            var yearAllowanceKey: String?
            if writeRemaining {
                guard let remaining = parsedRemainingForSave() else {
                    await MainActor.run {
                        isUpdating = false
                        saveErrorMessage = "Enter the remaining allowance in steps of 0.5."
                    }
                    return
                }
                let summary = AnnualLeavePolicy.usageSummary(
                    bookings: holidayStore.myBookings(account: subjectUser, operatives: operativeStore.allOperatives),
                    daysPerYear: days,
                    startMonth: annualLeaveStartMonth,
                    endMonth: annualLeaveEndMonth,
                    carriesOver: annualLeaveCarriesOver,
                    annualLeaveEnabled: true,
                    orgDaysPerYear: (firebaseBackend.currentOrganization?.settings.annualLeaveDefaults ?? .default).daysPerYear,
                    orgStartMonth: (firebaseBackend.currentOrganization?.settings.annualLeaveDefaults ?? .default).startMonth,
                    orgEndMonth: (firebaseBackend.currentOrganization?.settings.annualLeaveDefaults ?? .default).endMonth,
                    yearAllowance: subjectUser.annualLeaveYearAllowance,
                    yearAllowanceKey: subjectUser.annualLeaveYearAllowanceKey,
                    employmentStartDayKey: subjectUser.employmentStartDate
                )
                guard let override = CanonicalBusinessEngine.applyRemainingOverride(
                    remaining: remaining,
                    taken: summary.takenDays,
                    pending: summary.pendingDays,
                    yearKey: summary.yearKey
                ) else {
                    await MainActor.run {
                        isUpdating = false
                        saveErrorMessage = "Could not save the remaining allowance."
                    }
                    return
                }
                yearAllowance = override.annualLeaveYearAllowance
                yearAllowanceKey = override.annualLeaveYearAllowanceKey
            }
            annualLeaveSuccess = await userStore.updateUserAnnualLeaveEntitlement(
                userId: user.id,
                daysPerYear: days,
                startMonth: annualLeaveStartMonth,
                endMonth: annualLeaveEndMonth,
                carriesOver: annualLeaveCarriesOver,
                yearAllowance: yearAllowance,
                yearAllowanceKey: yearAllowanceKey,
                writeYearAllowance: writeRemaining,
                fields: AnnualLeaveEntitlementDraft.fieldsToWrite(edited: editedLeaveFields, user: subjectUser)
            )
            if annualLeaveSuccess { leaveEntitlementSeed = leaveEntitlementDraft }
        }

        var billingSuccess = true
        if canViewTaxIds && taxIdsRead == .ready && (vatDraft.isDirty || utrDraft.isDirty) {
            let saved = await userStore.updateUserBillingProfile(userId: user.id, vat: vatDraft, utr: utrDraft)
            billingSuccess = saved != nil
            if let saved {
                vatDraft.reset(saved: saved.vatNumber)
                utrDraft.reset(saved: saved.utrNumber)
            }
        }

        var identitySuccess = true
        if canEditIdentityDetails && identityDirty {
            userStore.lastLinkedRowCopyError = nil
            // The boxes changed here over the person as stored now: a box left alone keeps what a colleague saved.
            let typed = identityDraft
            let contact = typed.applied(since: UserIdentityDraft(opened), onto: UserIdentityDraft(displayedUser))
            identitySuccess = await userStore.updateUserIdentityProfile(
                userId: user.id,
                firstName: contact.firstName,
                surname: contact.surname,
                email: contact.email,
                mobileNumber: contact.mobile.isEmpty ? nil : contact.mobile,
                emailChecked: emailChanged,
                operativeStore: operativeStore
            )
            if identitySuccess, let failure = userStore.lastLinkedRowCopyError { rowCopyFailure = failure }
            if identitySuccess { typed.fill(&openedUser) }
        }

        var invitationSuccess = true
        if let invitation = invitationHere, identitySuccess, tradeSuccess, employmentStartSuccess, annualLeaveEnabledSuccess, annualLeaveSuccess {
            // What was filled in and has no save of its own above: the same as this company's own setting, or no box here.
            let left = invitation.left(
                changedOnPage: detailsOnPage(over: invitation.filledIn).fields(differingFrom: invitation.filledIn),
                saved: changedAccountFields + (mobileChanged ? ["mobileNumber"] : [])
            )
            invitationSuccess = await userStore.saveInvitationDetails(left, userId: user.id)
            if invitationSuccess { invitationHere = nil }
        }

        if didPersistPermissions && permissionsSuccess {
            await holidayStore.loadData()
        }

        // Never delete leave (owner decision 4 Nov): switching Annual Leave Management off keeps every approved and
        // pending record; only future leave is requested instead of saved approved.

        await MainActor.run {
            isUpdating = false
            showingDayRateEffectiveChoice = false
            employmentTypeConfirmationAccepted = false
            showingEmploymentTypeEffectiveDatePicker = false
            selfBookOffConfirmationAccepted = false
            if identitySuccess && permissionsSuccess && activeSuccess && operativeDetailsSuccess && managerDayRateSuccess && tradeSuccess && employmentTypeSuccess && employmentStartSuccess && annualLeaveEnabledSuccess && annualLeaveSuccess && billingSuccess && invitationSuccess {
                if let rowCopyFailure {
                    saveErrorMessage = rowCopyFailure
                    Feedback.saved(false)
                } else {
                    dismiss()
                    Feedback.saved(true)
                }
            } else {
                if !permissionsSuccess {
                    // A refused permission save shows the stored flags again, never the unsaved ones.
                    let stored = userStore.rosterRow(for: user.id) ?? user
                    permissions = stored.permissions
                    permissionsBaseline = stored.permissions
                }
                saveErrorMessage = userStore.errorMessage ?? "Could not save these user changes. Please try again."
                Feedback.saved(false)
            }
        }
    }

    /// The stored amount for the stored basis (`readStoredRates`), as the single rate field shows it: "200.00", or in
    /// full when it has more than two decimals (18.375; RULEBOOK 1.181.0 §4.2).
    private static func formatPayrollRateText(user: AppUser) -> String {
        guard let amount = UserStore.storedPay(of: user).amount else { return "" }
        return CanonicalBusinessEngine.moneyFieldText(amount, usual: String(format: "%.2f", amount))
    }

    /// RULEBOOK 1.181.0 §4.2 `typedMoney`: the typed rate, or the stored one while the field still shows it.
    private func typedDayRate(_ input: String) -> RulebookTypedMoney {
        CanonicalBusinessEngine.typedMoney(input, stored: UserStore.storedPay(of: payDraftSeed ?? openedUser).amount)
    }

    private func parseDayRate(_ input: String) -> Double? {
        typedDayRate(input).amount
    }

    /// Organisation currency symbol (RULEBOOK §4.2), shown beside the rate.
    private func localeCurrencySymbol() -> String {
        OrgMoney.symbol()
    }
    
    private func sendResetPasswordEmail() {
        isSendingResetPassword = true
        resetPasswordMessage = nil
        Task {
            let resetProblem = await userStore.sendPasswordResetEmail(to: user.email)
            let success = resetProblem == nil
            await MainActor.run {
                isSendingResetPassword = false
                resetPasswordMessage = success
                    ? "✅ Password reset email sent to \(user.email). They should use the link in that email to choose a new password."
                    : "❌ The password reset email was not sent: \(resetProblem ?? "unknown error")."
                Feedback.saved(success)
            }
        }
    }
    
    private func resendVerificationEmail() {
        isResendingEmail = true
        resendEmailMessage = nil
        
        // Pending managers/operatives get sign-up email with verification code
        let isPendingManagerOrOperative = !user.passwordSet &&
                                         (user.permissions.manager || user.permissions.operativeMode) &&
                                         !user.permissions.adminAccess &&
                                         !user.isSuperAdmin
        
        if isPendingManagerOrOperative {
            sendSignUpEmailToUser()
            return
        }
        
        // Other pending users: their open invitation again, else a brand new one
        Task {
            await createNewInvitation()
        }
    }
    
    private func createNewInvitation() async {
        do {
            // AGENTS rule 2: the invitation is for the open organisation (never `user.organizationId`, the person's
            // home company), so `sendEmail` finds it in the organisation it is sent from.
            let openOrgId = try userStore.requireOpenOrganizationId()
            // RULEBOOK 1.190.0 §11: the open invitation again; a new one only when there is none and none can be open.
            let invitationId = try await ResendInvitation.invitationId(for: user, organizationId: openOrgId, userStore: userStore)
            let emailProblem = await userStore.resendInvitationEmail(
                email: user.email,
                firstName: user.firstName,
                surname: user.surname,
                invitationId: invitationId,
                organizationId: openOrgId
            )
            resendEmailMessage = emailProblem.map { "❌ The email was not sent: \($0). Please try again." }
                ?? "✅ Verification email sent successfully to \(user.email)"
            isResendingEmail = false
            Feedback.saved(refusal: emailProblem)
        } catch let error where error is InvitationReadError || error is ResendInvitation.Refused {
            resendEmailMessage = "❌ \(error.localizedDescription)"
            isResendingEmail = false
            Feedback.saved(false)
        } catch {
            await MainActor.run {
                resendEmailMessage = "❌ Failed to create invitation: \(error.localizedDescription)"
                isResendingEmail = false
                Feedback.saved(false)
            }
        }
    }

    private func sendSignUpEmailToUser() {
        if !isSendingSignUpEmail {
            isSendingSignUpEmail = true
        }
        signUpEmailMessage = nil

        Task {
            do {
                // AGENTS rule 2: the invitation is for the open organisation (never `user.organizationId`, the person's
                // home company), so `sendEmail` finds it in the organisation it is sent from.
                let openOrgId = try userStore.requireOpenOrganizationId()
                // RULEBOOK 1.190.0 §11: the open invitation again; a new one only when there is none and none can be open.
                let invitationId = try await ResendInvitation.invitationId(for: user, organizationId: openOrgId, userStore: userStore)
                let emailProblem = await userStore.sendSignUpEmailWithVerification(
                    email: user.email,
                    firstName: user.firstName,
                    surname: user.surname,
                    invitationId: invitationId,
                    organizationId: openOrgId
                )
                showSignUpEmailResult(problem: emailProblem)
            } catch {
                await MainActor.run {
                    isSendingSignUpEmail = false
                    isResendingEmail = false
                    signUpEmailMessage = ResendInvitation.failureText(error)
                    resendEmailMessage = ResendInvitation.failureText(error)
                    Feedback.saved(false)
                }
            }
        }
    }

    private func showSignUpEmailResult(problem: String?) {
        isSendingSignUpEmail = false
        isResendingEmail = false
        let text: String
        if let problem {
            text = "❌ The sign-up email was not sent: \(problem). Please try again."
        } else {
            text = "✅ Sign-up email with verification code sent successfully to \(user.email)"
        }
        signUpEmailMessage = text
        resendEmailMessage = text
        Feedback.saved(problem == nil)
    }
    
    private func deleteUser() {
        print("🔥🔥🔥 DEBUG: Delete user function called for: \(user.fullName)")
        Task {
            userStore.errorMessage = nil
            let stopped = await userStore.deleteUser(user, bookingStore: bookingStore, operativeStore: operativeStore)
            // Reload users after deletion
            await userStore.loadOrganizationUsers()
            await MainActor.run {
                // A refused delete (RULEBOOK 1.31.0 `lineManagerChangeBlock` lists the reports) keeps the screen open.
                if userStore.rosterRow(for: user.id) != nil, let message = userStore.errorMessage {
                    saveErrorMessage = message
                    Feedback.saved(false)
                } else if let stopped {
                    deleteStopped = stopped.adding(userStore.deleteNotice)
                    userStore.deleteNotice = nil
                    Feedback.saved(false)
                } else {
                    dismiss()
                    Feedback.saved(true)
                }
            }
        }
    }
}

// MARK: - Tab Button

struct TabButton: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void
    
    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Text(title)
                    .font(.headline)
                    .foregroundColor(isSelected ? .indigo : .secondary)
                
                Rectangle()
                    .fill(isSelected ? Color.indigo : Color.clear)
                    .frame(height: 2)
            }
        }
        .accessibilityIdentifier("tab.\(AccessibilityID.token(title))")
        .frame(maxWidth: .infinity)
    }
}

#Preview {
    ManageUsersView()
        .environmentObject(UserStore())
        .environmentObject(BookingStore())
        .environmentObject(OperativeStore())
        .environmentObject(HolidayStore())
        .environmentObject(FirebaseBackend())
        .environmentObject(SmartCacheService())
}

/// Manage Users opened from Home (decision D2). Home is not inside a navigation stack (ContentView keeps
/// tab 0 out of one), so Home shows this stack with Manage Users already pushed. The system back button
/// pops it, and an empty path closes the stack without animation, so back returns to Home.
struct ManageUsersPushedFromHome: View {
    enum Route: Hashable {
        case manageUsers
    }

    @Binding var isPresented: Bool
    @State private var path: [Route] = [.manageUsers]

    var body: some View {
        NavigationStack(path: $path) {
            PPColor.page
                .ignoresSafeArea()
                .navigationDestination(for: Route.self) { _ in
                    ManageUsersView()
                }
        }
        .onChange(of: path) { _, newValue in
            guard newValue.isEmpty else { return }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                isPresented = false
            }
        }
    }
}

/// The note under the Super Admin's locked self-manage toggles (`SUPER_ADMIN_SELF_MANAGE_MESSAGE`, RULEBOOK 1.28.0).
enum SuperAdminCardCopy {
    static var selfManageNote: String {
        CanonicalBusinessEngine.constant("SUPER_ADMIN_SELF_MANAGE_MESSAGE", as: String.self)
            ?? "The Super Admin always books their own leave and signs their own timesheet."
    }
}
