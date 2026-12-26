//
//  DeleteMyAccountView.swift
//  Project Planner
//
//  Settings › Personal › Delete my account
//

import FirebaseAppCheck
import FirebaseAuth
import SwiftUI

struct DeleteMyAccountView: View {
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    @EnvironmentObject var userStore: UserStore

    @State private var confirmation = ""
    @State private var password = ""
    @State private var message: String?
    @State private var showsDeleteButton = true
    @State private var isDeleting = false
    /// RULEBOOK 1.15.0 §11 `accountDeletionPath` `delete_with_company`: organisations deleted with the account; each
    /// name must be typed (`organizationDeleteConfirmationError`).
    @State private var companiesToConfirm: [AccountDeletionClient.CompanyToDelete] = []
    @State private var typedCompanyNames: [String: String] = [:]
    /// `handover_required`: make another admin the super admin first.
    @State private var handoverMessage: String?
    /// Point 180: the open company needs a new Super Admin first. They are chosen here, as on the website.
    @State private var needsHandoverHere = false
    @State private var handoverPick: SuperAdminHandoverPick?
    @State private var isHandingOver = false
    @State private var handoverDone = false

    private let consequences = [
        "This permanently deletes your Project Planner login. You will not be able to sign in again.",
        "Timesheets, invoices and other company records stay with the organisation. Your name on those records becomes “Deleted user”.",
        "This does not cancel your organisation’s subscription. An admin must manage billing separately."
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                SettingsHubChrome.card {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(Array(consequences.enumerated()), id: \.offset) { index, line in
                            Text("\(index + 1). \(line)")
                                .font(.subheadline)
                                .foregroundStyle(Color.primary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.vertical, 14)
                }

                if let handoverMessage {
                    Text(handoverMessage)
                        .font(.subheadline)
                        .foregroundStyle(PPColor.danger)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 4)
                        .padding(.bottom, 8)
                        .accessibilityIdentifier("deleteMyAccount.handoverRequired")
                }

                if handoverDone {
                    Text("Super admin handed over. You can delete your account now.")
                        .font(.subheadline)
                        .foregroundStyle(Color.primary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 4)
                        .padding(.bottom, 8)
                        .accessibilityIdentifier("deleteMyAccount.handoverDone")
                }

                if needsHandoverHere {
                    handoverLists
                        .onlineOnly(isOnline: !userStore.isOffline)
                }

                if !companiesToConfirm.isEmpty {
                    Text(CanonicalBusinessEngine.accountDeleteWithCompanyMessage)
                        .font(.subheadline)
                        .foregroundStyle(Color.primary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 4)
                        .padding(.bottom, 8)
                        .accessibilityIdentifier("deleteMyAccount.deleteWithCompany")
                    SettingsHubChrome.card {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(companiesToConfirm, id: \.orgId) { company in
                                labeledField("Type the company name: \(company.orgName)") {
                                    TextField(company.orgName, text: Binding(
                                        get: { typedCompanyNames[company.orgId] ?? "" },
                                        set: { typedCompanyNames[company.orgId] = $0 }
                                    ))
                                    .textFieldStyle(RoundedBorderTextFieldStyle())
                                    .autocorrectionDisabled()
                                    .accessibilityIdentifier("deleteMyAccount.companyName.\(company.orgId)")
                                }
                            }
                        }
                        .padding(.vertical, 8)
                    }
                }

                SettingsHubChrome.card {
                    VStack(alignment: .leading, spacing: 8) {
                        labeledField("Type DELETE") {
                            TextField("DELETE", text: $confirmation)
                                .textFieldStyle(RoundedBorderTextFieldStyle())
                                .textInputAutocapitalization(.characters)
                                .autocorrectionDisabled()
                                .accessibilityIdentifier("deleteMyAccount.confirmation")
                        }
                        Divider().overlay(Color(.separator))
                        labeledField("Current password") {
                            CustomSecureField(title: "Current password", text: $password)
                        }
                    }
                    .padding(.vertical, 8)
                }

                if let message {
                    Text(message)
                        .font(.subheadline)
                        .foregroundStyle(PPColor.danger)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 4)
                        .padding(.bottom, 8)
                        .accessibilityIdentifier("deleteMyAccount.message")
                }

                if showsDeleteButton {
                    Button(action: deleteAccount) {
                        HStack(spacing: 8) {
                            if isDeleting {
                                ProgressView()
                                    .progressViewStyle(CircularProgressViewStyle(tint: .white))
                            }
                            Text(isDeleting ? "Deleting…" : "Delete my account")
                                .font(.body.weight(.semibold))
                        }
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 52)
                        .background(PPColor.danger)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(isDeleting)
                    .padding(.top, 8)
                    .accessibilityIdentifier("deleteMyAccount.submit")
                }
            }
            .padding(16)
        }
        .background(PPColor.page.ignoresSafeArea())
        .task {
            loadDeletionPath()
            if needsHandoverHere { await userStore.loadOrganizationUsers() }
        }
        .alert(
            "Change Super Admin?",
            isPresented: Binding(get: { handoverPick != nil }, set: { if !$0 { handoverPick = nil } }),
            presenting: handoverPick
        ) { pick in
            Button("Cancel", role: .cancel) {}
                .accessibilityIdentifier("deleteMyAccount.handoverCancel")
            Button("Change Super Admin") { handOver(pick) }
                .accessibilityIdentifier("deleteMyAccount.handoverConfirm")
        } message: { pick in
            Text(SuperAdminHandover.question(pick))
        }
        .navigationTitle("Delete your account?")
        .navigationBarTitleDisplayMode(.inline)
        .ppNavyNavigationBar()
    }

    @ViewBuilder
    private var handoverLists: some View {
        let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId
        let ownId = userStore.currentUser?.id ?? ""
        let ownIds: Set<String> = [ownId, userStore.rosterRow(for: ownId)?.id ?? ownId]
        let admins = CanonicalBusinessEngine.superAdminSuccessors(
            userStore.organizationUsers, currentUserId: ownId, organizationId: organizationId
        ).filter { !ownIds.contains($0.id) }
        let members = SuperAdminHandover.members(
            userStore.organizationUsers, admins: admins, ownIds: ownIds, organizationId: organizationId
        )
        VStack(alignment: .leading, spacing: 0) {
            SettingsHubChrome.sectionTitle("Make one of these admins the super admin", sentenceCase: true)
            if admins.isEmpty {
                SettingsHubChrome.footer(CanonicalBusinessEngine.superAdminSuccessorEmpty)
            } else {
                handoverCard(admins, makeAdmin: false)
            }
            if !members.isEmpty {
                SettingsHubChrome.sectionTitle("Or make a member an admin and the super admin", sentenceCase: true)
                handoverCard(members, makeAdmin: true)
            }
        }
    }

    private func handoverCard(_ people: [AppUser], makeAdmin: Bool) -> some View {
        SettingsHubChrome.card {
            ForEach(Array(people.enumerated()), id: \.element.id) { index, person in
                if index > 0 { Divider().overlay(Color(.separator)) }
                Button {
                    handoverPick = SuperAdminHandoverPick(person: person, makeAdmin: makeAdmin)
                } label: {
                    Text(SuperAdminHandover.name(person))
                        .font(.body)
                        .foregroundStyle(Color.primary)
                        .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isHandingOver)
                .accessibilityIdentifier("deleteMyAccount.handover.\(person.id)")
            }
        }
    }

    /// The website's order (`handOver`): a member is made an administrator first, then Super Admin is passed on. Nothing of
    /// the account is deleted here: that stays its own step, with DELETE and the password.
    private func handOver(_ pick: SuperAdminHandoverPick) {
        guard !isHandingOver else { return }
        isHandingOver = true
        message = nil
        Task {
            var failure: String?
            if pick.makeAdmin {
                let change = await userStore.changeAccountType(
                    userId: pick.person.id, kind: .admin, screenPermissions: pick.person.permissions
                )
                if !change.ok { failure = userStore.errorMessage ?? "Could not hand over super admin." }
            }
            if failure == nil {
                let passedOn = await userStore.transferSuperAdmin(to: pick.person.id)
                if !passedOn { failure = userStore.errorMessage ?? "Could not hand over super admin." }
            }
            isHandingOver = false
            message = failure
            if failure == nil {
                handoverMessage = nil
                needsHandoverHere = false
                handoverDone = true
                showsDeleteButton = true
            }
            Feedback.saved(refusal: failure)
        }
    }

    private func labeledField<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Color.primary)
            content()
        }
        .padding(.vertical, 8)
    }

    /// RULEBOOK 1.15.0 §11 `accountDeletionPath` for the open organisation: hand over super admin first, or delete
    /// the company with the account (its name typed). The server decides again for every organisation.
    private func loadDeletionPath() {
        guard let org = firebaseBackend.currentOrganization else { return }
        switch deletionPathHere() {
        case .handoverRequired:
            handoverMessage = CanonicalBusinessEngine.accountHandoverRequiredMessage
            needsHandoverHere = true
            showsDeleteButton = false
        case .deleteWithCompany:
            companiesToConfirm = [AccountDeletionClient.CompanyToDelete(orgId: org.firestoreDocumentId, orgName: org.name)]
        case .delete:
            break
        }
    }

    private func deletionPathHere() -> RulebookAccountDeletionPath {
        guard let me = userStore.currentUser, let org = firebaseBackend.currentOrganization else { return .delete }
        var viewer = RulebookPeople.person(me)
        viewer["organizationId"] = me.organizationId
        let roster: [[String: Any]] = userStore.organizationUsers.map { user in
            var row = RulebookPeople.person(user)
            row["firstName"] = user.firstName
            row["surname"] = user.surname
            row["organizationId"] = user.organizationId
            return row
        }
        var orgRow: [String: Any] = ["id": org.firestoreDocumentId]
        if let creator = org.creatorUserId { orgRow["creatorUserId"] = creator }
        if let deletion = OrganizationBillingMap.dictionary(json: org.deletionJSON) { orgRow["deletion"] = deletion }
        return CanonicalBusinessEngine.accountDeletionPath(viewer: viewer, roster: roster, org: orgRow) ?? .delete
    }

    private func deleteAccount() {
        guard !isDeleting else { return }
        // Each company deleted with the account: its name typed exactly (`organizationDeleteConfirmationError`).
        for company in companiesToConfirm {
            if let error = CanonicalBusinessEngine.organizationDeleteConfirmationError(
                organizationName: company.orgName,
                typedName: typedCompanyNames[company.orgId] ?? "",
                typedConfirmation: AccountDeletionClient.requiredConfirmation
            ) {
                message = error
                return
            }
        }
        isDeleting = true
        message = nil
        let typedConfirmation = confirmation
        let typedPassword = password
        let companyNames = typedCompanyNames.filter { entry in companiesToConfirm.contains { $0.orgId == entry.key } }
        Task {
            let session = AccountDeletionSession()
            session.user = Auth.auth().currentUser
            let result = await AccountDeletionClient.perform(
                email: Self.authEmail(of: session.user),
                confirmation: typedConfirmation,
                password: typedPassword,
                confirmPassword: {
                    let current = Auth.auth().currentUser ?? session.user
                    session.user = try await Self.reauthenticate(user: current, password: typedPassword)
                },
                idToken: {
                    guard let live = session.user ?? Auth.auth().currentUser else {
                        throw AccountDeletionClient.TokenError.notSignedIn
                    }
                    return try await live.getIDToken(forcingRefresh: true)
                },
                appCheckToken: { try? await AppCheck.appCheck().token(forcingRefresh: false).token },
                tokenUserId: { session.user?.uid },
                sessionAfterFailure: {
                    await Self.sessionAfterFailedDelete()
                },
                companyNames: companyNames,
                userId: session.user?.uid,
                clearRememberedOrganization: {
                    firebaseBackend.clearLocalOrganizationCache()
                },
                clearPersistence: { uid in
                    await Self.clearThisPhone(of: uid)
                },
                signOut: {
                    AppSignOut.perform(firebaseBackend: firebaseBackend, userStore: userStore)
                }
            )
            isDeleting = false
            message = result.failureMessage
            if result.hidesDeleteButton {
                showsDeleteButton = false
            }
            if case .handoverRequired(let text) = result {
                handoverMessage = text
                message = nil
                // The list is for the open company only: the server may mean another one.
                handoverDone = false
                needsHandoverHere = deletionPathHere() == .handoverRequired
            }
            if case .companyDeleteRequired(_, let orgs) = result, !orgs.isEmpty {
                // The server named the organisations whose name is missing: ask for each one.
                for org in orgs where !companiesToConfirm.contains(where: { $0.orgId == org.orgId }) {
                    companiesToConfirm.append(org)
                }
            }
            Feedback.saved(refusal: result.failureMessage)
        }
    }

    /// What this phone still holds of a deleted account. Firebase may have ended the session before the sign-out below:
    /// then their waiting changes were put aside for them (`signedOutByApp`), and the sign-out no longer knows whose.
    static func clearThisPhone(of userId: String) async {
        OfflineOutboxStore.shared.signedOutByPerson(userId: userId)
        await PersistenceService().clearUserData(for: userId)
    }

    /// After an ambiguous delete response. A nil user, or reload / token refresh failing with
    /// user-not-found, invalid-credential, or user-token-expired, means the account is already gone.
    /// A successful reload means the user still exists, so the failure stays a failure.
    @MainActor
    private static func sessionAfterFailedDelete() async -> AccountDeletionClient.SessionAfterFailure {
        guard let user = Auth.auth().currentUser else {
            return AccountDeletionClient.sessionAfterFailure(reload: .missingUser, token: nil)
        }
        let reload = await authCheck { try await user.reload() }
        if reload == .missingUser || reload == .userStillExists {
            return AccountDeletionClient.sessionAfterFailure(reload: reload, token: nil)
        }
        if case .failed(let domain, let code) = reload, AccountDeletionClient.sessionEnded(authDomain: domain, code: code) {
            return AccountDeletionClient.sessionAfterFailure(reload: reload, token: nil)
        }
        let token = await authCheck { _ = try await user.getIDToken(forcingRefresh: true) }
        return AccountDeletionClient.sessionAfterFailure(reload: reload, token: token)
    }

    @MainActor
    private static func authCheck(
        _ call: () async throws -> Void
    ) async -> AccountDeletionClient.AuthCheck {
        do {
            try await call()
        } catch {
            let ns = error as NSError
            if Auth.auth().currentUser == nil {
                return .missingUser
            }
            return .failed(domain: ns.domain, code: ns.code)
        }
        return Auth.auth().currentUser == nil ? .missingUser : .userStillExists
    }

    /// Email/password credential for the signed-in Firebase user. A stored profile email is not used.
    private static func authEmail(of user: FirebaseAuth.User?) -> String? {
        guard let user else { return nil }
        let direct = user.email?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !direct.isEmpty { return direct }
        for info in user.providerData where info.providerID == EmailAuthProviderID {
            let email = info.email?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !email.isEmpty { return email }
        }
        return nil
    }

    /// Returns the user Firebase just reauthenticated, so the token refresh uses that session.
    private static func reauthenticate(user: FirebaseAuth.User?, password: String) async throws -> FirebaseAuth.User {
        guard let user else {
            throw AccountDeletionClient.PasswordCheckError.notSignedIn
        }
        guard let liveEmail = authEmail(of: user) else {
            throw AccountDeletionClient.PasswordCheckError.notSignedIn
        }
        let credential = EmailAuthProvider.credential(withEmail: liveEmail, password: password)
        do {
            let result = try await user.reauthenticate(with: credential)
            return result.user
        } catch {
            let ns = error as NSError
            throw AccountDeletionClient.passwordCheckFailure(authDomain: ns.domain, code: ns.code)
        }
    }
}

/// Holds the user across reauth and the token refresh that follows it.
private final class AccountDeletionSession: @unchecked Sendable {
    var user: FirebaseAuth.User?
}
