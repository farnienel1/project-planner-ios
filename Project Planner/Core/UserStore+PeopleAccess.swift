//
//  UserStore+PeopleAccess.swift
//  Project Planner
//
//  RULEBOOK 1.31.0 §11, §13 (web `lib/stores/userStore.ts` `removeFromManagedJobs`, `components/users/EditUserProfile.tsx`
//  `lineManagerBlocks`): the line-manager change block, taking a person off the jobs they manage, and the company
//  activity notices around it. Every decision is the packed script's (`lineManagerChangeBlock`,
//  `jobManagerRemovalWrites`, `changeRemovesJobManager`); this file only gathers inputs and commits the writes.
//

import Foundation
import FirebaseAuth
import FirebaseFirestore

extension UserStore {
    /// The person as the people-and-access rules read them (`RulebookPeople.person` with the name).
    func peopleAccessPerson(_ user: AppUser) -> [String: Any] {
        var row = RulebookPeople.person(user)
        row["firstName"] = user.firstName
        row["surname"] = user.surname
        row["organizationId"] = user.storedOrganizationId ?? user.organizationId
        return row
    }

    /// `lineManagerChangeBlock`: the refusal shown when `change` would leave people without their line manager — the
    /// rulebook message followed by the people who report to `person` — else nil. Uses the unfolded roster, so a report
    /// stored against the person's other users document is found too.
    func lineManagerChangeBlockMessage(for person: AppUser, change: RulebookPersonAccessChange) -> String? {
        guard let block = CanonicalBusinessEngine.lineManagerChangeBlock(
            person: peopleAccessPerson(person),
            roster: unfoldedRosterRows,
            change: change
        ) else {
            return nil
        }
        guard block.blocked else { return nil }
        let message = block.message ?? CanonicalBusinessEngine.lineManagerReportsBlockMessage
        let names = block.reports.map { "• \($0.name)" }.joined(separator: "\n")
        return names.isEmpty ? message : "\(message)\n\n\(names)"
    }

    /// RULEBOOK 1.182.0 §11 (P812): whose the open company's claim on `email` is, before the person is deleted
    /// (`userEmailClaimPath`, `parseUserEmailClaim`). Nil when there is no claim, it names nobody, or the person has no
    /// email. Throws when the claim could not be read. `read` gives the document's fields, nil when it does not exist.
    static func emailClaimUserId(
        organizationId: String,
        email: String,
        read: (String) async throws -> [String: Any]?
    ) async throws -> String? {
        guard let place = CanonicalBusinessEngine.callJSON("userEmailClaimPath", arguments: [organizationId, email]) else {
            throw EmailClaimUnread()
        }
        guard let path = place as? String else { return nil }
        var claim: [String: Any] = [:]
        if let userId = try await read(path)?["userId"] as? String { claim["userId"] = userId }
        guard let answer = CanonicalBusinessEngine.callJSON("parseUserEmailClaim", arguments: [claim]) else {
            throw EmailClaimUnread()
        }
        return answer as? String
    }

    /// The rulebook did not answer whose an email is.
    struct EmailClaimUnread: Error {}

    /// The signed-in account is a manager with the Operatives permission (not an admin): RULEBOOK 1.31.0 owner decision 7
    /// lets them add, edit, deactivate and delete operatives only (`userDeleteRefusal` `actorManagesOperatives`). Not where
    /// their own company is another one: the rules refuse it there.
    var actorManagesOperativesOnly: Bool {
        guard let me = currentUser else { return false }
        let role = Self.staffAccountRole(for: me)
        if role.isOperativeMode || role.isAdmin || role.isSuperAdmin { return false }
        return role.isManager && me.effectivePermissions.operatives && !visitsAsOperativesManager(me)
    }

    /// RULEBOOK 1.31.0 §11 `jobManagerRemovalWrites`: when `change` takes `person` off their jobs (made an operative,
    /// deactivated, deleted — `changeRemovesJobManager`), every job naming any of their ids loses them (the job stays,
    /// with no manager when none is left) and the admins are told (`job_manager_removed`). Reads every job of the open
    /// organisation, as web `removeFromManagedJobs` does. Returns the number of jobs changed (0 when nothing changed or a
    /// read failed). `roster` is the unfolded roster as it was before the change. `onFailure`: why it could not be done, for a
    /// caller that says so itself; without it `errorMessage` is set. `onEmail`: who else has the person's email, as read for
    /// a delete, so a colleague keeps their jobs.
    @discardableResult
    func removeFromManagedJobs(
        _ person: AppUser,
        change: RulebookPersonAccessChange,
        roster: [[String: Any]]? = nil,
        onEmail: CompanyAccountsOnEmail? = nil,
        onFailure: ((Error) -> Void)? = nil
    ) async -> Int {
        func failed(_ error: Error) {
            if let onFailure { return onFailure(error) }
            errorMessage = "Saved, but removing them from their jobs failed: \(error.localizedDescription)"
        }
        let personRow = peopleAccessPerson(person)
        guard CanonicalBusinessEngine.changeRemovesJobManager(person: personRow, change: change),
              let orgId = firebaseBackend?.currentOrganization?.firestoreDocumentId,
              !orgId.isEmpty else { return 0 }
        let db = Firestore.firestore()
        let orgRef = db.collection("organizations").document(orgId)
        func strings(_ value: Any?) -> [String] { (value as? [Any] ?? []).compactMap { $0 as? String } }
        var jobs: [[String: Any]] = []
        do {
            for collection in ["projects", "smallWorks"] {
                let snapshot = try await orgRef.collection(collection).getDocuments(source: .server)
                for document in snapshot.documents {
                    let data = document.data()
                    var job: [String: Any] = [
                        "id": document.documentID,
                        "collection": collection,
                        "managerIds": strings(data["managerIds"]),
                        "managerUserIds": strings(data["managerUserIds"]),
                        "assignedManagerUserIds": strings(data["assignedManagerUserIds"]),
                    ]
                    if let primary = data["managerId"] as? String { job["managerId"] = primary }
                    jobs.append(job)
                }
            }
        } catch {
            NSLog("JOB_MANAGER_REMOVAL_READ_FAILED %@", error.localizedDescription)
            failed(error)
            return 0
        }
        let managers = (try? await orgRef.collection("managers").getDocuments(source: .server))?.documents.map {
            PersonRosterRows.deleteRow(id: $0.documentID, data: $0.data())
        } ?? JobAccessContext.managers
        let writes = CanonicalBusinessEngine.jobManagerRemovalWrites(
            organizationId: orgId,
            person: personRow,
            change: change,
            jobs: jobs,
            roster: roster ?? unfoldedRosterRows,
            managers: managers,
            accounts: onEmail?.accounts,
            emailClaimUserId: onEmail?.emailClaimUserId
        )
        guard !writes.isEmpty else { return 0 }
        let actor = Auth.auth().currentUser?.uid
        do {
            for start in stride(from: 0, to: writes.count, by: 400) {
                let batch = db.batch()
                for write in writes[start..<min(start + 400, writes.count)] {
                    var fields: [String: Any] = [:]
                    for (key, ids) in write.setLists { fields[key] = ids }
                    if let primary = write.setManagerId { fields["managerId"] = primary }
                    for key in write.remove { fields[key] = FieldValue.delete() }
                    batch.updateData(WriteMetadata.stamped(fields, userId: actor), forDocument: db.document(write.path))
                }
                try await batch.commit()
            }
        } catch {
            NSLog("JOB_MANAGER_REMOVAL_REFUSED %@", error.localizedDescription)
            failed(error)
            return 0
        }
        let name = person.fullName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? person.email : person.fullName
        await notificationService?.notifyJobManagerRemoved(personId: person.id, name: name, jobCount: writes.count)
        return writes.count
    }

    /// The accounts on a deleted person's email that are somebody else's (`otherPeopleOnEmail`): they stay in the lists.
    static func colleaguesOnEmail(of user: AppUser, _ onEmail: CompanyAccountsOnEmail?) -> Set<String> {
        guard let onEmail else { return [] }
        let rows = CanonicalBusinessEngine.callJSON("otherPeopleOnEmail", arguments: [[
            "person": ["id": user.id, "formerUserIds": user.formerUserIds],
            "email": user.email, "accounts": onEmail.accounts, "emailClaimUserId": onEmail.emailClaimUserId ?? NSNull(),
        ] as [String: Any]]) as? [[String: Any]] ?? []
        return Set(rows.compactMap { $0["id"] as? String })
    }

    /// What follows a delete, once its account is known to be gone: the lists, the jobs and the admins' notice. Returns what
    /// was not removed, or that it is not known yet (`userDeleteLeftMessage`).
    func finishDelete(
        of user: AppUser,
        shownName: String,
        organizationId: String,
        outcome: UserDeleteRun.Outcome,
        roster: [[String: Any]]
    ) async -> PersonDeleteStopped? {
        var stopped = outcome.left.flatMap {
            PersonDeleteStopped.left(name: shownName, gone: outcome.gone, steps: $0.steps, outcome: $0.outcome, reason: $0.reason)
        }
        if outcome.formerRecordSkipped {
            // One message when the delete also stopped part-way (as OperativeStore): iOS shows one alert at a time.
            if let shown = stopped {
                stopped = shown.adding(CanonicalBusinessEngine.formerPersonRecordSkippedMessage)
            } else {
                deleteNotice = CanonicalBusinessEngine.formerPersonRecordSkippedMessage
            }
        }
        guard outcome.goneNow else { return stopped }
        // Remember the delete. A later short fetch must not put this person back, and must not be the way anyone else
        // disappears: a colleague on the same email stays, and a blank email is nobody's.
        let address = StaffEmailIdentity.emailKey(user.email)
        let stays = Self.colleaguesOnEmail(of: user, outcome.onEmail)
        let sameEmail: (AppUser) -> Bool = {
            !address.isEmpty && !stays.contains($0.id) && StaffEmailIdentity.emailKey($0.email).elementsEqual(address)
        }
        let neverBuried = Set([Auth.auth().currentUser?.uid ?? "", firebaseBackend?.currentOrganization?.creatorUserId ?? ""])
        let removedIds = (organizationUsers.filter(sameEmail).map(\.id) + [user.id]).filter { !neverBuried.contains($0) }
        RosterRetention.tombstone(removedIds, organizationId: organizationId)
        organizationUsers.removeAll { sameEmail($0) || $0.id == user.id }
        RosterRetention.save(organizationUsers, organizationId: organizationId)
        // RULEBOOK 1.31.0 §11, §13: a deleted manager is taken off their jobs (`job_manager_removed`); the admins hear that
        // an operative was deleted (`operative_deleted`), once the account is gone. A refusal here is said.
        await removeFromManagedJobs(user, change: .delete, roster: roster, onEmail: outcome.onEmail) { error in
            let jobs = PersonDeleteStopped.jobsLeft(name: shownName, error: error)
            stopped = stopped?.adding(jobs.message) ?? jobs
        }
        let role = Self.staffAccountRole(for: user)
        if role.isOperativeMode && !role.isAdmin && !role.isSuperAdmin {
            await notificationService?.notifyOperativeDeleted(userId: user.id, name: shownName.isEmpty ? "An operative" : shownName)
        }
        await loadOrganizationUsers()
        return stopped
    }
}
