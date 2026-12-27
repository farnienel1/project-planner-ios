//
//  FirebaseBackend+OrganizationMembership.swift
//  Project Planner
//
//  Multi-organisation membership listing, switching, and trial access enforcement.
//

import Foundation
import FirebaseAuth
import FirebaseFirestore

extension FirebaseBackend {
    /// Organisations this uid belongs to (members map or creator). Never scans the full collection.
    @MainActor
    func loadOrganizationMembershipDocuments(userId: String) async throws -> [(id: String, data: [String: Any], role: String)] {
        var byId: [String: (data: [String: Any], role: String)] = [:]

        let memberField = FieldPath(["members", userId])
        let memberSnapshot = try await db.collection("organizations")
            .whereField(memberField, isNotEqualTo: "")
            .getDocuments(source: FirestoreSource.server)
        for doc in memberSnapshot.documents {
            let data = doc.data()
            let members = data["members"] as? [String: String] ?? [:]
            byId[doc.documentID] = (data, members[userId] ?? "member")
        }

        let creatorSnapshot = try await db.collection("organizations")
            .whereField("creatorUserId", isEqualTo: userId)
            .getDocuments(source: FirestoreSource.server)
        for doc in creatorSnapshot.documents {
            if byId[doc.documentID] != nil { continue }
            byId[doc.documentID] = (doc.data(), "admin")
        }

        return byId.map { (id: $0.key, data: $0.value.data, role: $0.value.role) }
    }

    private func orgMembershipsCollection(userId: String) -> CollectionReference {
        db.collection("users").document(userId).collection("orgMemberships")
    }

    /// Loads only organisations the signed-in user belongs to.
    /// Must never scan the full `organizations` collection — that jetsams the Simulator
    /// once the project has more than a handful of orgs.
    @MainActor
    func fetchOrganizationsForCurrentUser() async -> [OrgMembershipSummary] {
        await fetchOrganizationMemberships().rows
    }

    /// `complete`: every read of the person's companies went through (RULEBOOK 1.188.0 §14, point 85: only then may the
    /// one-trial rule refuse a company).
    @MainActor
    func fetchOrganizationMemberships() async -> (rows: [OrgMembershipSummary], complete: Bool) {
        guard let userId = currentUser?.uid else { return (listedOrganizationMemberships, false) }
        let previous = listedOrganizationMemberships
        let known = knownOrganizationMembershipsBeforeScan()
        if !known.isEmpty {
            listedOrganizationMemberships = known
        }
        var byId: [String: (data: [String: Any], role: String)] = [:]
        var memberFailed = false
        var creatorFailed = false
        var membershipFailed = false

        do {
            let memberField = FieldPath(["members", userId])
            let memberSnapshot = try await sessionProbeQuery(
                db.collection("organizations").whereField(memberField, isNotEqualTo: ""),
                timeoutSeconds: 8
            )
            for doc in memberSnapshot.documents {
                guard let role = Self.listedMemberRole(in: doc.data(), userId: userId) else { continue }
                byId[doc.documentID] = (doc.data(), role)
            }
        } catch {
            memberFailed = true
            print("🔥🔥🔥 DEBUG: [OrgMembership] members query incomplete: \(error.localizedDescription)")
        }

        do {
            let creatorSnapshot = try await sessionProbeQuery(
                db.collection("organizations").whereField("creatorUserId", isEqualTo: userId),
                timeoutSeconds: 8
            )
            for doc in creatorSnapshot.documents where byId[doc.documentID] == nil {
                byId[doc.documentID] = (doc.data(), "admin")
            }
        } catch {
            creatorFailed = true
            print("🔥🔥🔥 DEBUG: [OrgMembership] creator query incomplete: \(error.localizedDescription)")
        }

        do {
            let membershipSnapshot = try await sessionProbeQuery(
                orgMembershipsCollection(userId: userId),
                timeoutSeconds: 8
            )
            for doc in membershipSnapshot.documents {
                let role = (doc.data()["role"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let resolved = (role?.isEmpty == false) ? role! : "member"
                if byId[doc.documentID] == nil {
                    byId[doc.documentID] = ([:], resolved)
                }
            }
        } catch {
            membershipFailed = true
            print("🔥🔥🔥 DEBUG: [OrgMembership] orgMemberships read incomplete: \(error.localizedDescription)")
        }

        let incomplete = memberFailed || creatorFailed || membershipFailed
        // A finished members or creator query can omit a company this phone already knows.
        // The script still returns the remembered id and the user-document id.
        let ids = CanonicalBusinessEngine.sessionMembershipIds(
            discoveredIds: Array(byId.keys),
            previousIds: previous.map(\.id),
            rememberedOrganizationId: cachedOrganizationIdString(),
            documentOrganizationId: sharedUserOrganizationId,
            explicitOrganizationId: organizationSwitchTargetId ?? sessionOrganizationId,
            discoveryIncomplete: incomplete
        )
        guard let ids else { return (previous, false) }

        let rows: [OrgMembershipSummary] = ids.map { organizationId in
            if let match = byId.first(where: { organizationIdsMatch($0.key, organizationId) }) {
                return OrganizationTrialPolicy.membershipSummary(
                    organizationId: match.key,
                    orgData: match.value.data,
                    roleInOrg: match.value.role
                )
            }
            if let existing = previous.first(where: { organizationIdsMatch($0.id, organizationId) }) {
                return existing
            }
            let knownName = CanonicalBusinessEngine.coalesceOrganizationName([
                organizationIdsMatch(currentOrganization?.firestoreDocumentId, organizationId)
                    ? currentOrganization?.name
                    : nil,
                cachedOrganizationName(matching: organizationId)
            ]) ?? ""
            return OrgMembershipSummary(
                id: organizationId,
                name: CanonicalBusinessEngine.displayOrganizationName(knownName) ?? "Organisation",
                roleInOrg: "member",
                isTrial: false,
                trialAccessBlocked: false,
                subscriptionHasAccess: true,
                createdAt: nil
            )
        }
        let activeId = sessionOrganizationId.isEmpty
            ? currentOrganization?.firestoreDocumentId
            : sessionOrganizationId
        let sorted = rows.sorted { lhs, rhs in
            let leftActive = organizationIdsMatch(lhs.id, activeId)
            let rightActive = organizationIdsMatch(rhs.id, activeId)
            if leftActive != rightActive { return leftActive }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        listedOrganizationMemberships = sorted
        return (sorted, !incomplete)
    }

    /// Remembered company and the user-document company, before the members or creator scan.
    @MainActor
    func knownOrganizationMembershipsBeforeScan() -> [OrgMembershipSummary] {
        OrganizationSwitcherCatalog.knownCompaniesBeforeScan(
            previous: listedOrganizationMemberships,
            rememberedOrganizationId: cachedOrganizationIdString(),
            documentOrganizationId: sharedUserOrganizationId,
            explicitOrganizationId: organizationSwitchTargetId ?? (sessionOrganizationId.isEmpty ? nil : sessionOrganizationId),
            currentOrganizationId: currentOrganization?.firestoreDocumentId,
            currentOrganizationName: currentOrganization?.name,
            cachedNameForRemembered: cachedOrganizationIdString().flatMap { cachedOrganizationName(matching: $0) }
        )
    }

    /// RULEBOOK 1.10.0 §14: `orgMembershipWriteFields({ organizationId, stored, next, writer, now })` against the stored
    /// membership, written as one partial update (or a create when none is stored). `writer` `admin` writes role,
    /// permissions, super admin and the active flag; `self` only accepts. Returns whether anything was written.
    /// Never a flat merge of the users document (the rules refuse a self-write that changes role or permissions).
    @discardableResult
    func writeOrgMembership(
        userId: String,
        organizationId: String,
        next: [String: Any],
        writer: String,
        createIfMissing: Bool = false
    ) async throws -> Bool {
        let orgId = normalizedOrganizationId(organizationId)
        guard !userId.isEmpty, !orgId.isEmpty else { return false }
        let ref = orgMembershipsCollection(userId: userId).document(orgId)
        let snap: DocumentSnapshot
        do {
            snap = try await ref.getDocument(source: .server)
        } catch {
            // RULEBOOK 1.12.2 §11: an admin reads a membership in their organisation, but older deployed rules let only
            // the person read it. A refused read must not stop a user type change: write the role and the nested
            // permissions as a merge (no read needed), which every rules version accepts from an admin.
            guard isFirestorePermissionDenied(error), writer == "admin" else { throw error }
            var merged: [String: Any] = [:]
            if let role = next["role"] as? String { merged["role"] = role }
            if let permissions = next["permissions"] as? [String: Bool], !permissions.isEmpty { merged["permissions"] = permissions }
            guard !merged.isEmpty else { throw error }
            try await ref.setData(merged, merge: true)
            return true
        }
        if !snap.exists && !createIfMissing { return false }
        guard let write = try Self.membershipWrite(
            organizationId: orgId, stored: snap.exists ? snap.data() ?? [:] : nil, next: next, writer: writer
        ) else { return false }
        if write.create {
            try await ref.setData(write.fields)
            return true
        }
        guard !write.fields.isEmpty else { return false }
        try await ref.updateData(write.fields)
        return true
    }

    /// What `orgMembershipWriteFields` writes for `next` over the `stored` membership, as Firestore takes it. Nil: nothing.
    private static func membershipWrite(
        organizationId orgId: String,
        stored: [String: Any]?,
        next: [String: Any],
        writer: String
    ) throws -> (create: Bool, fields: [String: Any])? {
        let stored: Any = stored.map { firestoreJSON($0) } ?? NSNull()
        let nowMarker = "__serverNow__"
        guard let write = CanonicalBusinessEngine.callJSON(
            "orgMembershipWriteFields",
            arguments: [["organizationId": orgId, "stored": stored, "next": next, "writer": writer, "now": nowMarker]]
        ) else {
            throw CanonicalWriteUnavailableError(function: "orgMembershipWriteFields")
        }
        guard let row = write as? [String: Any],
              var fields = row["fields"] as? [String: Any] else { return nil }
        for (key, value) in fields where (value as? String) == nowMarker { fields[key] = FieldValue.serverTimestamp() }
        if (row["mode"] as? String) == "create" {
            // With the company in it, as web and the server functions write one: they look for them by it.
            fields["organizationId"] = orgId
            return (true, fields)
        }
        for key in row["remove"] as? [String] ?? [] { fields[key] = FieldValue.delete() }
        return (false, fields)
    }

    /// RULEBOOK 1.191.0 §11, Deactivate or Reactivate here of somebody whose own company is another one: `accountActive` on
    /// their membership here and `staffRowsActiveWrites` on this company's own entries for them, which a manager's list
    /// reads, both put in `batch`. Their account is not written. All is read from the server first; nothing goes in the batch
    /// when that fails or they have no membership here (one is never created).
    func addStatusHere(
        of user: AppUser,
        homeOrganizationId: String,
        isActive: Bool,
        users: [[String: Any]],
        organizationId: String,
        to batch: WriteBatch
    ) async throws {
        let orgId = normalizedOrganizationId(organizationId)
        let ref = orgMembershipsCollection(userId: user.id).document(orgId)
        let staff: CompanyStaffHere
        let snapshot: DocumentSnapshot
        do {
            staff = try await companyStaffNow(organizationId: orgId, users: users)
            snapshot = try await Self.readDocumentFromServer(ref, timeoutSeconds: 8)
        } catch {
            throw StatusHereError.unread
        }
        guard let stored = snapshot.data() else { throw StatusHereError.noMembership }
        guard let entries = CanonicalBusinessEngine.staffRowsActiveWrites(
            organizationId: orgId,
            homeOrganizationId: homeOrganizationId,
            user: LinkedRosterRowContext.profileDocument(user),
            staff: staff,
            membership: stored,
            isActive: isActive,
            level: user.permissionLevel.rawValue
        ) else { throw CanonicalWriteUnavailableError(function: "staffRowsActiveWrites") }
        var fields = try Self.membershipWrite(
            organizationId: orgId, stored: stored, next: ["accountActive": isActive], writer: "admin"
        )?.fields ?? [:]
        for (key, value) in entries.membershipSet { fields[key] = value }
        for key in entries.membershipRemove { fields[key] = FieldValue.delete() }
        if !fields.isEmpty {
            fields["updatedAt"] = FieldValue.serverTimestamp()
            batch.updateData(fields, forDocument: ref)
        }
        let organization = db.collection("organizations").document(orgId)
        for entry in entries.entries {
            batch.updateData(
                WriteMetadata.stamped(["isActive": entry.isActive], userId: auth.currentUser?.uid),
                forDocument: organization.collection(entry.collection).document(entry.id)
            )
        }
    }

    /// RULEBOOK 1.88.0 §8, §11: this company's own line-manager record for `userId` here
    /// (`organizations/{orgId}/memberLineManagers/{uid}`; every active member may read it). Nil when missing, refused
    /// or failed — the person then has no line manager here (`organizationLineManagerFields` source `none`).
    func readMemberLineManagerRecord(
        userId: String, organizationId: String, fromThisPhone: Bool = false
    ) async -> [String: Any]? {
        let orgId = normalizedOrganizationId(organizationId)
        guard !userId.isEmpty, !orgId.isEmpty else { return nil }
        do {
            let ref = db.collection("organizations").document(orgId)
                .collection(CanonicalBusinessEngine.memberLineManagersCollection).document(userId)
            let snap = fromThisPhone
                ? try await ref.getDocument(source: .cache)
                : try await getDocumentWithServerTimeoutAndCacheFallback(ref, timeoutSeconds: 4)
            return snap.exists ? snap.data() : nil
        } catch {
            print("🔥🔥🔥 DEBUG: [OrgLineManager] record read failed: \(error.localizedDescription)")
            return nil
        }
    }

    /// RULEBOOK 1.10.0 §14: the membership as `parseOrgMembershipDocument` reads it (nested `permissions`, else the
    /// legacy flat keys, else the defaults). Nil when the script did not answer.
    static func orgMembership(organizationId: String, data: [String: Any]) -> (role: String, isSuperAdmin: Bool, accountActive: Bool, permissions: [String: Bool])? {
        guard let row = CanonicalBusinessEngine.callJSON("parseOrgMembershipDocument", arguments: [organizationId, firestoreJSON(data)]) as? [String: Any],
              let permissions = row["permissions"] as? [String: Bool] else { return nil }
        return (
            row["role"] as? String ?? "member",
            row["isSuperAdmin"] as? Bool ?? false,
            row["accountActive"] as? Bool ?? true,
            permissions
        )
    }

    /// `parseOrgMembershipDocument` permissions as `UserPermissions` (keys `ORG_MEMBERSHIP_PERMISSION_KEYS`).
    static func userPermissions(fromMembership flags: [String: Bool], fallback: UserPermissions) -> UserPermissions {
        var out = fallback
        out.adminAccess = flags["adminAccess"] ?? out.adminAccess
        out.manager = flags["manager"] ?? out.manager
        out.operatives = flags["operatives"] ?? out.operatives
        out.skills = flags["skills"] ?? out.skills
        out.qualifications = flags["qualifications"] ?? out.qualifications
        out.materials = flags["materials"] ?? out.materials
        out.projects = flags["projects"] ?? out.projects
        out.smallWorks = flags["smallWorks"] ?? out.smallWorks
        out.operativeMode = flags["operativeMode"] ?? out.operativeMode
        out.siteAudit = flags["siteAudit"] ?? out.siteAudit
        out.subContractors = flags["subContractors"] ?? out.subContractors
        out.wholesalersOrderHistory = flags["wholesalersOrderHistory"] ?? out.wholesalersOrderHistory
        out.annualLeaveSelfBook = flags["annualLeaveSelfBook"] ?? out.annualLeaveSelfBook
        // RULEBOOK 1.28.0: `timesheetSelfSign` is one of `ORG_MEMBERSHIP_PERMISSION_KEYS`.
        out.timesheetSelfSign = flags["timesheetSelfSign"] ?? out.timesheetSelfSign
        out.weeklyReports = flags["weeklyReports"] ?? out.weeklyReports
        out.dailyOverview = flags["dailyOverview"] ?? out.dailyOverview
        return out
    }

    @MainActor
    func switchActiveOrganization(to organizationId: String) async throws {
        guard let userId = currentUser?.uid,
              let userEmail = currentUser?.email else {
            throw OrganizationSwitchError.notAuthenticated
        }

        let trimmedId = normalizedOrganizationId(organizationId)
        guard !trimmedId.isEmpty else {
            throw OrganizationSwitchError.organizationNotFound
        }

        // RULEBOOK 1.171.0 §8: a timesheet decision pressed just before is saved in the company it was pressed in.
        try await TimesheetSaveOrder.shared.endInThisCompany()

        let orgDoc = try await db.collection("organizations").document(trimmedId).getDocument(source: FirestoreSource.server)
        guard orgDoc.exists, let orgData = orgDoc.data() else {
            throw OrganizationSwitchError.organizationNotFound
        }

        let members = orgData["members"] as? [String: Any] ?? [:]
        let creatorUserId = orgData["creatorUserId"] as? String
        let listedRole = (members[userId] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let roleInOrg = (listedRole?.isEmpty == false ? listedRole : nil) ?? (creatorUserId == userId ? "admin" : nil)
        guard let roleInOrg else {
            throw OrganizationSwitchError.notAMember
        }

        let memberships = await fetchOrganizationMemberships()
        if let blockMessage = OrganizationTrialPolicy.loginBlockMessage(
            organizationId: trimmedId,
            orgData: orgData,
            memberships: memberships.rows,
            membershipsComplete: memberships.complete
        ) {
            throw OrganizationSwitchError.trialBlocked(blockMessage)
        }

        if CanonicalBusinessEngine.hasAccess(billing: OrganizationBillingMap.payload(from: orgData)) == false {
            throw OrganizationSwitchError.subscriptionLapsed
        }

        let userDocRef = db.collection("users").document(userId)
        let userDoc = try await userDocRef.getDocument()
        let userData = userDoc.data() ?? [:]
        let sharedOrgId = normalizedOrganizationId(organizationIdFromFirestore(userData["organizationId"]) ?? "")
        if !sharedOrgId.isEmpty {
            sharedUserOrganizationId = sharedOrgId
        }
        // RULEBOOK 1.10.0 §14: switching writes nothing onto a membership (no `snapshotCurrentUserOntoMembership`): the
        // membership is written only by an admin of that company (`orgMembershipWriteFields`), and it is read with
        // `parseOrgMembershipDocument` when this phone opens that company.
        let destinationAccountActive = await loadDeviceSessionProfile(
            userId: userId,
            organizationId: trimmedId,
            roleInOrg: roleInOrg,
            userEmail: userEmail,
            creatorUserId: creatorUserId,
            sharedUserData: userData
        )

        let choice = CanonicalBusinessEngine.chooseSessionOrganization(
            explicitOrganizationId: trimmedId,
            rememberedOrganizationId: cachedOrganizationIdString(),
            documentOrganizationId: sharedUserOrganizationId,
            probes: [trimmedId: "allowed"]
        )
        guard let choice, !choice.organizationId.isEmpty else {
            throw OrganizationSwitchError.organizationNotFound
        }
        let chosenId = normalizedOrganizationId(choice.organizationId)
        guard organizationIdsMatch(chosenId, trimmedId) else {
            throw OrganizationSwitchError.organizationNotFound
        }
        persistRememberedOrganizationId = !(choice.persistOrganizationId ?? "").isEmpty
        sessionOrganizationId = chosenId

        stopScheduleLiveListeners()
        let organization = buildOrganizationFromDocument(orgId: trimmedId, data: orgData)
        // It opened, so a page that said it is locked is over (unlocked meanwhile and chosen again).
        blockedCompany = nil
        currentOrganization = organization
        errorMessage = nil
        storeOrganizationLocally(organization)
        hasBootstrappedOrgDataLoad = false
        isBootstrappingOrgDataLoad = false
        launchQuietUntil = nil
        if destinationAccountActive {
            broadcastOrganizationDidLoadIfNeeded(force: true)
        }
    }

    /// A company that is locked, or a trial that is not the person's first, does not open at sign-in. Somebody with another
    /// company stays signed in and chooses it on the page (`blockedCompany`); everybody else is signed out.
    @MainActor
    func rejectTrialBlockedOrganizationIfNeeded(organizationId: String, orgData: [String: Any]) async -> Bool {
        let isLocked = OrganizationTrialPolicy.isAccessBlocked(orgData)
        // Multi-trial rule only applies to trial orgs — skip the memberships fetch otherwise.
        guard isLocked || OrganizationTrialPolicy.isTrialOrganization(orgData) else {
            blockedCompany = nil
            return false
        }

        let memberships = await fetchOrganizationMemberships()
        guard let message = OrganizationTrialPolicy.loginBlockMessage(
            organizationId: organizationId,
            orgData: orgData,
            memberships: memberships.rows,
            membershipsComplete: memberships.complete
        ) else {
            blockedCompany = nil
            return false
        }

        // Without a signal the list of their companies may be short: who was on the page stays there.
        let wasBlocked = organizationIdsMatch(UserDefaults.standard.string(forKey: Self.blockedCompanyKey), organizationId)
        if OrganizationTrialPolicy.hasAnotherCompany(memberships.rows, than: organizationId) || (wasBlocked && !memberships.complete) {
            errorMessage = nil
            blockedCompany = BlockedCompany(organizationId: organizationId, message: message)
            return true
        }

        errorMessage = message
        // RULEBOOK §13: a forced sign-out removes this device's push token too (while the company is still
        // known, so same-email copies are found) — the one sign-out path, as `AppSignOut` uses.
        await signOutRemovingPushToken(reason: .trialBlocked)
        if keptChangesAtLastSignOut > 0 { errorMessage = forcedSignOutMessage(message) }
        currentOrganization = nil
        sessionOrganizationId = ""
        return true
    }

    /// Why the open company does not open, for somebody who has another one.
    var blockedCompanyMessage: String? {
        guard let blockedCompany, organizationIdsMatch(blockedCompany.organizationId, currentOrganization?.firestoreDocumentId) else { return nil }
        return blockedCompany.message
    }

    @MainActor
    func buildOrganizationFromDocument(orgId: String, data: [String: Any]) -> Organization {
        let orgSettings = Self.organizationSettingsFromOrgDocument(data)
        organizationHasFirestoreMyScheduleOptions = Self.organizationHasMyScheduleOptionsInDocument(data)
        var organization = Organization.make(fromFirestoreId: orgId, data: data, settings: orgSettings)
        Self.applyPayrollPolicyFields(from: data, to: &organization)
        return organizationKeepingKnownName(organization)
    }

    /// Explicit switch, then `cached_organizationId`, then `users/{uid}.organizationId`.
    /// Publishes the provisional company before probes so a booking snapshot for it is applied.
    /// Nil from the script is not replaced with another company.
    @MainActor
    @discardableResult
    func applySessionOrganizationChoice(
        userId: String,
        documentOrganizationId: String?,
        explicitOrganizationId: String?
    ) async -> CanonicalBusinessEngine.CanonicalSessionOrganizationChoice? {
        prepareRememberedOrganizationOwner(for: userId)
        let remembered = cachedOrganizationIdString()
        let provisional = CanonicalBusinessEngine.provisionalOrganizationId(
            explicitOrganizationId: explicitOrganizationId,
            rememberedOrganizationId: remembered,
            documentOrganizationId: documentOrganizationId
        ) ?? ""
        if !provisional.isEmpty {
            publishSessionOrganizationIfNeeded(provisional)
        }

        var probes: [String: String] = [:]
        for raw in [explicitOrganizationId, remembered, documentOrganizationId] {
            let organizationId = normalizedOrganizationId(raw ?? "")
            guard !organizationId.isEmpty else { continue }
            if probes.keys.contains(where: { organizationIdsMatch($0, organizationId) }) { continue }
            probes[organizationId] = await probeSessionOrganizationAccess(
                userId: userId,
                organizationId: organizationId
            )
        }

        guard let choice = CanonicalBusinessEngine.chooseSessionOrganization(
            explicitOrganizationId: explicitOrganizationId,
            rememberedOrganizationId: remembered,
            documentOrganizationId: documentOrganizationId,
            probes: probes
        ) else {
            return nil
        }
        guard !choice.organizationId.isEmpty else { return choice }
        persistRememberedOrganizationId = !(choice.persistOrganizationId ?? "").isEmpty
        if let persist = choice.persistOrganizationId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !persist.isEmpty {
            storeOrganizationIdLocally(persist)
        }
        publishSessionOrganizationIfNeeded(choice.organizationId)
        return choice
    }

    /// Timeout, permission-denied, missing, and failed reads are `unknown`, not `denied`.
    @MainActor
    func probeSessionOrganizationAccess(userId: String, organizationId: String) async -> String {
        let orgId = normalizedOrganizationId(organizationId)
        guard !userId.isEmpty, !orgId.isEmpty else {
            return CanonicalBusinessEngine.accessProbeFromReadError() ?? "unknown"
        }
        var orgRead = "failed"
        var listed = false
        var isCreator = false
        var membershipRead = "failed"

        do {
            let snap = try await sessionProbeDocument(db.collection("organizations").document(orgId))
            if snap.exists, let data = snap.data() {
                orgRead = "loaded"
                applyOrganizationDocumentBilling(from: data, organizationId: orgId)
                listed = Self.listedMemberRole(in: data, userId: userId) != nil
                let creator = (data["creatorUserId"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                isCreator = !creator.isEmpty && creator == userId
            } else {
                orgRead = "missing"
            }
        } catch {
            orgRead = "failed"
        }

        do {
            let snap = try await sessionProbeDocument(
                orgMembershipsCollection(userId: userId).document(orgId)
            )
            if snap.exists {
                let status = (snap.data()?["status"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased() ?? ""
                membershipRead = status == "pending" ? "pending" : "active"
            } else {
                membershipRead = "missing"
            }
        } catch {
            membershipRead = "failed"
        }

        return CanonicalBusinessEngine.orgAccessProbeFromReads(
            orgRead: orgRead,
            membershipRead: membershipRead,
            listed: listed,
            isCreator: isCreator
        ) ?? CanonicalBusinessEngine.accessProbeFromReadError() ?? "unknown"
    }

    private static func listedMemberRole(in data: [String: Any], userId: String) -> String? {
        let members = data["members"] as? [String: Any] ?? [:]
        guard let raw = members[userId] as? String else { return nil }
        let role = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return role.isEmpty ? nil : role
    }

    private enum SessionProbeTimeout: Error {
        case timedOut
    }

    private func sessionProbeDocument(
        _ ref: DocumentReference,
        timeoutSeconds: Double = 2.5
    ) async throws -> DocumentSnapshot {
        try await withThrowingTaskGroup(of: DocumentSnapshot.self) { group in
            group.addTask { try await ref.getDocument(source: .server) }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                throw SessionProbeTimeout.timedOut
            }
            defer { group.cancelAll() }
            guard let value = try await group.next() else { throw SessionProbeTimeout.timedOut }
            return value
        }
    }

    private func sessionProbeQuery(
        _ query: Query,
        timeoutSeconds: Double
    ) async throws -> QuerySnapshot {
        try await withThrowingTaskGroup(of: QuerySnapshot.self) { group in
            group.addTask { try await query.getDocuments(source: .server) }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                throw SessionProbeTimeout.timedOut
            }
            defer { group.cancelAll() }
            guard let value = try await group.next() else { throw SessionProbeTimeout.timedOut }
            return value
        }
    }

    /// Loads this phone's rights for `organizationId` into memory. Does not write `users/{uid}`.
    /// `answer`: what was read of the company already, in run `run` (`visitRun`): a later one's rights are not replaced.
    /// `fromThisPhone`: nothing more is asked of the server.
    @MainActor
    @discardableResult
    func loadDeviceSessionProfile(
        userId: String,
        organizationId: String,
        roleInOrg: String,
        userEmail: String,
        creatorUserId: String?,
        sharedUserData: [String: Any],
        answer: VisitAnswer? = nil,
        run: Int? = nil,
        fromThisPhone: Bool = false
    ) async -> Bool {
        let orgId = normalizedOrganizationId(organizationId)
        let base = Self.parseAppUserDocument(userId: userId, data: sharedUserData)
        if organizationIdsMatch(sharedUserOrganizationId, orgId) {
            deviceSessionProfile = nil
            userRole = base.role
            return base.isActive
        }
        let membershipData: [String: Any]?
        if let answer {
            membershipData = answer.membership
        } else {
            // RULEBOOK 1.130.0 §14: not read is not the own company's rights; this company's list says what they are here.
            membershipData = await visitRead(orgMembershipsCollection(userId: userId).document(orgId)).data
        }
        let isCreator = creatorUserId == userId
        let accountActive = firestoreAccountActive(from: membershipData)

        var profile: AppUser
        if let data = membershipData {
            profile = Self.parseAppUserDocument(userId: userId, data: data)
            profile.organizationId = orgId
            profile.isActive = accountActive
            // RULEBOOK 1.10.0 §14: role flags from `parseOrgMembershipDocument` (nested `permissions`, else flat).
            if let membership = Self.orgMembership(organizationId: orgId, data: data) {
                profile.permissions = Self.userPermissions(fromMembership: membership.permissions, fallback: profile.permissions)
                profile.isSuperAdmin = membership.isSuperAdmin
                profile.isActive = membership.accountActive
            }
            // RULEBOOK 1.191.0 §11: a membership that names no level has the one this company's own list says.
            profile = profile.atListedLevel(membership: data, listedRole: roleInOrg)
        } else {
            let shaped = Self.sessionPermissions(forMembersRole: roleInOrg, isCreator: isCreator)
            profile = base
            profile.organizationId = orgId
            profile.role = shaped.role
            profile.permissions = shaped.permissions
            profile.isSuperAdmin = shaped.isSuperAdmin
            profile.isActive = true
        }
        profile.id = userId
        // Made from the membership or from fields handed over, not from the account's own document.
        profile.accountNamesNoCompany = false
        // RULEBOOK 1.30.2 `organizationSelfManageFlags`: Annual Leave Management and Timesheet self-sign for THIS
        // organisation — the membership here (or the creator), never the users document of another company.
        profile = profile.applyingOrganizationSelfManageFlags(
            organizationId: orgId,
            userDocument: sharedUserData,
            membership: membershipData,
            creatorUserId: creatorUserId
        ).withSuperAdminOfOpenCompany(organizationId: orgId, homeOrganizationId: sharedUserOrganizationId, creatorUserId: creatorUserId)
        // RULEBOOK 1.88.0 §8, §11 `organizationLineManagerFields` (the `withOrganizationLineManager` rule with the
        // home company `sharedUserOrganizationId`): the line manager here is this company's own record for the
        // signed-in person (`memberLineManagers/{uid}`) when it holds one, else NONE here (empty fields; the home
        // company's line manager is never used here) — never the membership (a flat copy an older build made of the
        // users document onto it, or a 1.88 draft `lineManager` map, is ignored).
        let lineManagerRecord = await readMemberLineManagerRecord(userId: userId, organizationId: orgId, fromThisPhone: fromThisPhone)
        if let fields = CanonicalBusinessEngine.organizationLineManagerFields(
            organizationId: orgId,
            homeOrganizationId: sharedUserOrganizationId,
            assignedManagerUserIds: base.assignedManagerUserIds,
            assignedManagerUserId: base.assignedManagerUserId,
            hasNoLineManager: base.hasNoLineManager,
            record: lineManagerRecord
        ) {
            profile.assignedManagerUserIds = fields.ids
            profile.assignedManagerUserId = fields.single
            profile.hasNoLineManager = fields.hasNoLineManager
        }
        profile.email = base.email.isEmpty ? userEmail : base.email
        profile.firstName = base.firstName
        profile.surname = base.surname
        profile.mobileNumber = base.mobileNumber
        profile.profilePhotoURL = base.profilePhotoURL
        if let run, run != visitRun { return profile.isActive }
        if !organizationIdsMatch(sharedUserOrganizationId, orgId) {
            deviceSessionProfile = profile
        } else {
            deviceSessionProfile = nil
        }
        userRole = profile.role
        return profile.isActive
    }

    /// Applies the phone's company onto a profile loaded from `users/{uid}` without writing that document.
    /// In a company that is not their own that company says what they are (`organizationOpenDecision`, `visit`).
    @MainActor
    func applyDeviceSessionIfNeeded(to user: AppUser) async -> AppUser {
        let shared = normalizedOrganizationId(user.organizationId)
        if !shared.isEmpty {
            sharedUserOrganizationId = shared
        }
        guard let organizationId = visitedOrganizationId(user) else {
            deviceSessionProfile = nil
            endVisit()
            return user
        }
        visitRun += 1
        let run = visitRun
        async let membershipRead = visitRead(orgMembershipsCollection(userId: user.id).document(organizationId))
        async let organizationRead = visitRead(db.collection("organizations").document(organizationId))
        let answer = await VisitAnswer(membershipRead: membershipRead, organizationRead: organizationRead)
        guard organizationIdsMatch(visitedOrganizationId(user), organizationId) else {
            // Another company was opened meanwhile.
            return await applyDeviceSessionIfNeeded(to: user)
        }
        // Asked again meanwhile: that answer decides.
        let asks = asksBeforeOpening(user, organizationId: organizationId)
        let undecided = knownVisitProfile(user, organizationId: organizationId)
            ?? (asks ? user.notOpened(organizationId: organizationId) : user)
        guard run == visitRun else { return undecided }
        if case .server(let data?) = answer.organizationRead {
            applyOrganizationDocumentBilling(from: data, organizationId: organizationId)
        }
        let opening = answer.opening(userId: user.id, organizationId: organizationId, homeOrganizationId: shared)
        if opening == .open {
            guard let session = await openVisit(user, organizationId: organizationId, answer: answer, run: run) else { return undecided }
            settleVisit(user, organizationId: organizationId, opening: .open, answer: answer)
            return session
        }
        guard asks else {
            deviceSessionProfile = nil
            guard answer.organization != nil, answer.membershipReadWord == "failed" else { return user }
            return await profileWithoutMembership(user, organizationId: organizationId, creatorUserId: answer.creatorUserId)
        }
        // Open already and only the connection is missing: it stays open as it was.
        if answer.membershipReadWord == "failed", let known = knownVisitProfile(user, organizationId: organizationId) {
            settleVisit(user, organizationId: organizationId, opening: .open, answer: answer)
            return known
        }
        deviceSessionProfile = nil
        userRole = .basic
        // Not in the company asked for: said once the phone has settled on a company (`loadUserOrganization`).
        let settles = organizationLoadInProgress && answer.membershipReadWord != "failed"
        settleVisit(user, organizationId: organizationId, opening: settles ? .wait : opening, answer: answer)
        return user.notOpened(organizationId: organizationId)
    }

    /// What may be drawn of the signed-in person before the open company has answered: in their own company the profile
    /// itself; in another one what this phone already knows of them there, else nobody (`CompanyOpening.wait`).
    @MainActor
    func profileToDrawFirst(_ user: AppUser) async -> AppUser {
        guard let organizationId = visitedOrganizationId(user), asksBeforeOpening(user, organizationId: organizationId) else { return user }
        if let known = knownVisitProfile(user, organizationId: organizationId) { return known }
        sharedUserOrganizationId = normalizedOrganizationId(user.organizationId)
        let run = visitRun
        let answer = VisitAnswer(
            membershipRead: await phoneCopy(orgMembershipsCollection(userId: user.id).document(organizationId)),
            organizationRead: await phoneCopy(db.collection("organizations").document(organizationId))
        )
        if answer.opening(userId: user.id, organizationId: organizationId, homeOrganizationId: user.organizationId) == .open,
           let session = await openVisit(user, organizationId: organizationId, answer: answer, run: run, fromThisPhone: true) {
            settleVisit(user, organizationId: organizationId, opening: .open, answer: answer)
            return session
        }
        // Asked already: what was said then stays until there is another answer.
        if run == visitRun, visit?.userId != user.id || !organizationIdsMatch(visit?.organizationId, organizationId) {
            settleVisit(user, organizationId: organizationId, opening: .wait, answer: answer)
        }
        return knownVisitProfile(user, organizationId: organizationId) ?? user.notOpened(organizationId: organizationId)
    }

    /// Whether the open company may be shown (`ProjectPlannerRootView`).
    var companyOpening: CompanyOpening {
        guard let visit, organizationIdsMatch(visit.organizationId, currentOrganization?.firestoreDocumentId) else { return .open }
        return visit.opening
    }

    /// The person's level in the company just loaded: the account's in their own company; in another one what that
    /// company says (`deviceSessionProfile`), nothing until it has.
    func roleInOpenCompany(accountRole: String?, organizationId: String) -> UserRole {
        guard CanonicalBusinessEngine.ownCompanyIsAnother(organizationId: organizationId, homeOrganizationId: sharedUserOrganizationId),
              !CanonicalBusinessEngine.isPlatformOwnerEmail(currentUser?.email) else {
            return UserRole(rawValue: accountRole ?? UserRole.basic.rawValue) ?? .basic
        }
        guard let session = deviceSessionProfile, organizationIdsMatch(session.organizationId, organizationId) else { return .basic }
        return session.role
    }

    /// The company this phone is in, when the account names another one (or none).
    private func visitedOrganizationId(_ user: AppUser) -> String? {
        let organizationId = normalizedOrganizationId(
            currentOrganization?.firestoreDocumentId ?? cachedOrganizationIdString() ?? ""
        )
        guard !organizationId.isEmpty, !organizationIdsMatch(organizationId, normalizedOrganizationId(user.organizationId)) else { return nil }
        return organizationId
    }

    /// Their own company is another one. Not the platform owner, and not an account that names no company.
    private func asksBeforeOpening(_ user: AppUser, organizationId: String) -> Bool {
        !CanonicalBusinessEngine.isPlatformOwnerEmail(user.email)
            && CanonicalBusinessEngine.ownCompanyIsAnother(
                organizationId: organizationId, homeOrganizationId: normalizedOrganizationId(user.organizationId)
            )
    }

    /// The person as this company last said they are here, with the personal fields of `user`.
    private func knownVisitProfile(_ user: AppUser, organizationId: String) -> AppUser? {
        guard let session = deviceSessionProfile, session.id == user.id,
              organizationIdsMatch(session.organizationId, organizationId) else { return nil }
        return Self.mergedDeviceSessionProfile(session, user: user)
    }

    /// The person with the rights this company gives them. Nil when it was asked again meanwhile (`visitRun`).
    @MainActor
    private func openVisit(
        _ user: AppUser, organizationId: String, answer: VisitAnswer, run: Int, fromThisPhone: Bool = false
    ) async -> AppUser? {
        let shared = normalizedOrganizationId(user.organizationId)
        let creator = answer.creatorUserId
        var sharedData: [String: Any] = [
            "email": user.email,
            "firstName": user.firstName,
            "surname": user.surname,
            "organizationId": shared,
            "role": user.role.rawValue,
            "isActive": user.isActive
        ]
        if let mobile = user.mobileNumber { sharedData["mobileNumber"] = mobile }
        if let photo = user.profilePhotoURL { sharedData["profilePhotoURL"] = photo }
        // RULEBOOK 1.88.0: the users document's line manager (used only when it is this person's home company).
        sharedData["assignedManagerUserIds"] = user.assignedManagerUserIds
        if let single = user.assignedManagerUserId { sharedData["assignedManagerUserId"] = single }
        sharedData["hasNoLineManager"] = user.hasNoLineManager
        _ = await loadDeviceSessionProfile(
            userId: user.id,
            organizationId: organizationId,
            roleInOrg: answer.membersRole(userId: user.id) ?? (creator == user.id ? "admin" : "member"),
            userEmail: user.email,
            creatorUserId: creator,
            sharedUserData: sharedData,
            answer: answer,
            run: run,
            fromThisPhone: fromThisPhone
        )
        guard run == visitRun, let session = deviceSessionProfile else { return nil }
        let merged = Self.mergedDeviceSessionProfile(session, user: user)
        deviceSessionProfile = merged
        return merged
    }

    /// The membership could not be read, for the platform owner or an account that names no company: their rights stay, but
    /// RULEBOOK 1.30.2 `organizationSelfManageFlags` never carries the home company's self-manage toggles here (off until
    /// the membership read arrives, both on for this company's creator).
    @MainActor
    private func profileWithoutMembership(_ user: AppUser, organizationId: String, creatorUserId: String?) async -> AppUser {
        let shared = normalizedOrganizationId(user.organizationId)
        var fallback = user.applyingOrganizationSelfManageFlags(
            organizationId: organizationId,
            userDocument: nil,
            membership: nil,
            creatorUserId: creatorUserId
        ).carryingLegalAcceptance(from: user)
            .withSuperAdminOfOpenCompany(organizationId: organizationId, homeOrganizationId: shared, creatorUserId: creatorUserId)
        // RULEBOOK 1.88.0 §8, §11: nor the home company's line manager — this company's record, else none here.
        let lineManagerRecord = await readMemberLineManagerRecord(userId: user.id, organizationId: organizationId)
        if let fields = CanonicalBusinessEngine.organizationLineManagerFields(
            organizationId: organizationId,
            homeOrganizationId: shared,
            assignedManagerUserIds: user.assignedManagerUserIds,
            assignedManagerUserId: user.assignedManagerUserId,
            hasNoLineManager: user.hasNoLineManager,
            record: lineManagerRecord
        ) {
            fallback.assignedManagerUserIds = fields.ids
            fallback.assignedManagerUserId = fields.single
            fallback.hasNoLineManager = fields.hasNoLineManager
        }
        return fallback
    }

    /// One document of the open company: the server's answer within four seconds, else this phone's copy.
    private func visitRead(_ ref: DocumentReference) async -> VisitAnswer.Read {
        do {
            let snap = try await sessionProbeDocument(ref, timeoutSeconds: 4)
            return .server(snap.exists ? snap.data() : nil)
        } catch {
            let copy = await phoneCopy(ref)
            return LiveListenerAttachPolicy.isPermissionDenied(error) ? .refused(phone: copy.data) : copy
        }
    }

    private func phoneCopy(_ ref: DocumentReference) async -> VisitAnswer.Read {
        guard let snap = try? await ref.getDocument(source: .cache), snap.exists, let data = snap.data() else { return .nothing }
        return .phone(data)
    }

    @MainActor
    private func settleVisit(_ user: AppUser, organizationId: String, opening: CompanyOpening, answer: VisitAnswer) {
        let next = VisitedCompany(userId: user.id, organizationId: organizationId, opening: opening)
        if visit != next { visit = next }
        guard visitListener == nil || visitListenerPath != "\(user.id)/\(organizationId)" else { return }
        // What was not read is news as soon as it is heard: the company is then asked again.
        let known = answer.membershipReadWord == "failed" ? nil : answer.membershipRead
        listenToOwnMembership(userId: user.id, organizationId: organizationId, known: known)
    }

    /// Nobody is in a company that is not their own any more (own company opened, sign-out).
    func endVisit() {
        if visit != nil { visit = nil }
        visitListener?.remove()
        visitListener = nil
        visitListenerPath = ""
        visitListenerFailures = 0
        visitListenerGeneration = UUID()
        visitRun += 1
    }

    /// The person's own membership of the open company, for as long as it is open. Something new there is worked out as at
    /// opening (`UserStore.openCompanyAgain`), also when the connection comes back after the company could not be opened.
    @MainActor
    private func listenToOwnMembership(userId: String, organizationId: String, known: VisitAnswer.Read?) {
        visitListener?.remove()
        let path = "\(userId)/\(organizationId)"
        if visitListenerPath != path { visitListenerFailures = 0 }
        visitListenerPath = path
        let generation = UUID()
        visitListenerGeneration = generation
        ownMembershipMemo = OwnMembershipMemo(known: known)
        visitListener = orgMembershipsCollection(userId: userId).document(organizationId)
            .addSnapshotListener(includeMetadataChanges: true) { [weak self] snapshot, error in
                if let error {
                    NSLog("LIVE_LISTENER_FAILED key=ownMembership org=%@ error=%@", organizationId, error.localizedDescription)
                    let permissionDenied = LiveListenerAttachPolicy.isPermissionDenied(error)
                    Task { @MainActor [weak self] in
                        self?.ownMembershipListenerFailed(
                            userId: userId, organizationId: organizationId, generation: generation, permissionDenied: permissionDenied
                        )
                    }
                    return
                }
                guard let snapshot else { return }
                let data = snapshot.exists ? snapshot.data() : nil
                let fromCache = snapshot.metadata.isFromCache
                Task { @MainActor [weak self] in
                    guard let self, self.visitListenerGeneration == generation else { return }
                    if !fromCache { self.visitListenerFailures = 0 }
                    guard self.ownMembershipMemo.isNews(data, fromCache: fromCache) else { return }
                    await self.ownMembershipChanged?()
                }
            }
    }

    /// Attached again after `LiveListenerAttachPolicy.retryDelay` while the same company is open; the last known rights stay.
    @MainActor
    private func ownMembershipListenerFailed(userId: String, organizationId: String, generation: UUID, permissionDenied: Bool) {
        guard visitListenerGeneration == generation else { return }
        visitListener?.remove()
        visitListener = nil
        visitListenerFailures += 1
        // Nil: no more this time; the next time the account is read (launch, a return to the front) it is attached again.
        guard let delay = LiveListenerAttachPolicy.retryDelay(afterFailures: visitListenerFailures, permissionDenied: permissionDenied) else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, self.visitListenerGeneration == generation, self.visitListener == nil,
                  LiveListenerAttachPolicy.mayRetryAttach(
                      listenerOrganizationId: organizationId,
                      currentOrganizationId: self.currentOrganization?.firestoreDocumentId,
                      isAuthenticated: self.isAuthenticated
                  ) else { return }
            self.listenToOwnMembership(userId: userId, organizationId: organizationId, known: nil)
        }
    }

    /// The company-session profile (`orgMemberships/{org}`) with the personal fields of `users/{uid}` laid over it.
    /// RULEBOOK §12: the photo is personal; its upload time comes with it so avatars refresh in this company too.
    /// The legal acceptance lives on `users/{uid}`, never on the membership row: without it the session profile read
    /// `policyAccepted` false from `orgMemberships` and showed the legal gate after the accepted profile.
    static func mergedDeviceSessionProfile(_ session: AppUser, user: AppUser) -> AppUser {
        var merged = session
        merged.profilePhotoURL = user.profilePhotoURL
        merged.profilePhotoUpdatedAt = user.profilePhotoUpdatedAt
        return merged.carryingLegalAcceptance(from: user)
    }

    /// No membership snapshot yet: use the members-map role only. Do not copy toggles from another company.
    private static func sessionPermissions(forMembersRole role: String, isCreator: Bool) -> (role: UserRole, permissions: UserPermissions, isSuperAdmin: Bool) {
        if isCreator {
            return (
                .admin,
                UserPermissions(
                    adminAccess: true,
                    manager: true,
                    operatives: true,
                    qualifications: true,
                    materials: true,
                    projects: true,
                    smallWorks: true,
                    operativeMode: false,
                    siteAudit: true
                ),
                true
            )
        }
        let token = role.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if token.contains("admin") {
            return (
                .admin,
                UserPermissions(
                    adminAccess: true,
                    manager: true,
                    materials: true,
                    operativeMode: false,
                    siteAudit: true
                ),
                false
            )
        }
        if token.contains("operative") {
            return (
                .operative,
                UserPermissions(
                    adminAccess: false,
                    manager: false,
                    materials: false,
                    operativeMode: true,
                    siteAudit: true,
                    wholesalersOrderHistory: false
                ),
                false
            )
        }
        if token.contains("manager") {
            return (
                .manager,
                UserPermissions(
                    adminAccess: false,
                    manager: true,
                    materials: true,
                    operativeMode: false,
                    siteAudit: true
                ),
                false
            )
        }
        return (
            .viewer,
            UserPermissions(
                adminAccess: false,
                manager: false,
                materials: false,
                operativeMode: false,
                siteAudit: false,
                wholesalersOrderHistory: false
            ),
            false
        )
    }
}
