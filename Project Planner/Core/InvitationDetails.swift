//
//  InvitationDetails.swift
//  Project Planner
//
//  RULEBOOK 1.195.0 §11 `memberDetailsFromInvitation`: what an admin typed on Add user about somebody who already had an
//  account in another company. They may not write it on this company's record of them (`memberDetails`) when they accept, so
//  it stays on the invitation, which their membership here names. Edit user opens with it filled in and the admin's Save
//  puts it on the record (web `invitationDetailsHere`, `setHereSinceOpened`). Nothing is written by itself, and nobody of
//  the open company is looked up.
//

import Foundation
import FirebaseFirestore

struct InvitationDetails {
    /// The invitation as stored, for asking again at Save.
    var invitation: [String: Any]
    /// This company's record of the person as it was read with it.
    var record: [String: Any]
    /// `memberDetailsFromInvitation`, by the field names of the record.
    var fields: [String: Any]
    /// The person's details here as stored, and with `fields` in them.
    var stored: PersonDetails
    var filledIn: PersonDetails

    init?(invitation: [String: Any], record: [String: Any], of person: AppUser, organizationId: String) {
        guard let home = person.storedOrganizationId,
              let fields = CanonicalBusinessEngine.memberDetailsFromInvitation(
                  organizationId: organizationId, invitation: invitation, record: record
              ),
              let stored = OtherCompanyDetails.details(of: person, organizationId: organizationId, home: home, record: record)
        else { return nil }
        self.invitation = invitation
        self.record = record
        self.fields = fields
        self.stored = stored
        if fields.isEmpty {
            filledIn = stored
        } else {
            guard let filled = OtherCompanyDetails.details(of: person, organizationId: organizationId, home: home, record: fields) else { return nil }
            filledIn = filled
        }
    }

    /// Those that are not on the record yet.
    var unsaved: [String: Any] { fields.filter { record[$0.key] == nil } }

    /// Those Save still has to write: not the ones changed on the page, nor the ones it wrote already.
    func left(changedOnPage: Set<String>, saved: [String]) -> [String: Any] {
        unsaved.filter { !changedOnPage.contains($0.key) && !saved.contains($0.key) }
    }
}

extension CanonicalBusinessEngine {
    /// `MEMBER_DETAILS_FROM_INVITATION_MESSAGE`.
    static let memberDetailsFromInvitationMessage: String = constant("MEMBER_DETAILS_FROM_INVITATION_MESSAGE", as: String.self)
        ?? "The details typed when this person was invited are filled in below. Check them and save to keep them for this company."

    /// `memberDetailsFromInvitation({ organizationId, invitation, record })`: nothing for the invitation of another
    /// company, and nothing once an admin has set a detail on the record. Nil when the script did not answer.
    static func memberDetailsFromInvitation(organizationId: String, invitation: [String: Any], record: [String: Any]) -> [String: Any]? {
        callJSON("memberDetailsFromInvitation", arguments: [
            ["organizationId": organizationId, "invitation": invitation, "record": record],
        ]) as? [String: Any]
    }
}

extension FirebaseBackend {
    /// The invitation the membership of `userId` here names; nil when there is none, or it could not be read.
    func invitationOfMembership(userId: String, organizationId: String) async -> [String: Any]? {
        let membership = db.collection("users").document(userId).collection("orgMemberships").document(organizationId)
        guard let id = try? await Self.readDocumentFromServer(membership, timeoutSeconds: 8).data()?["invitationId"] as? String,
              !id.isEmpty, !id.contains("/"),
              let stored = try? await Self.readDocumentFromServer(db.collection("invitations").document(id), timeoutSeconds: 8).data()
        else { return nil }
        return CanonicalBusinessEngine.peopleDocumentJSON(stored)
    }

    /// The open company's record of `userId` as the server has it now (none: empty); nil when it could not be read.
    func memberDetailsRecordNow(userId: String, organizationId: String) async -> [String: Any]? {
        let ref = db.collection("organizations").document(organizationId)
            .collection(CanonicalBusinessEngine.memberDetailsCollection).document(userId)
        guard let snapshot = try? await Self.readDocumentFromServer(ref, timeoutSeconds: 8) else { return nil }
        return CanonicalBusinessEngine.peopleDocumentJSON(snapshot.data() ?? [:])
    }
}

extension UserStore {
    /// What was typed when `person` was invited and is not on this company's record of them yet: for an admin, of somebody
    /// whose own company is another one. Nil when there is nothing. `again`, at Save: with the record as it is now,
    /// whatever is left; nil when that could not be read.
    func invitationDetails(of person: AppUser, again opened: InvitationDetails? = nil) async -> InvitationDetails? {
        guard let firebaseBackend, currentUser?.isRosterAdmin == true, person.otherCompanyDetails != nil,
              let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId else { return nil }
        let invitation: [String: Any]
        if let opened {
            invitation = opened.invitation
        } else {
            guard let stored = await firebaseBackend.invitationOfMembership(userId: person.id, organizationId: organizationId) else { return nil }
            invitation = stored
        }
        guard let record = await firebaseBackend.memberDetailsRecordNow(userId: person.id, organizationId: organizationId),
              organizationIdsMatch(firebaseBackend.currentOrganization?.firestoreDocumentId, organizationId),
              let found = InvitationDetails(invitation: invitation, record: record, of: person, organizationId: organizationId),
              opened != nil || !found.unsaved.isEmpty else { return nil }
        return found
    }

    /// Puts what is left of them on this company's record (`memberDetailsWrites`).
    func saveInvitationDetails(_ fields: [String: Any], userId: String) async -> Bool {
        guard !fields.isEmpty else { return true }
        guard let firebaseBackend else { return false }
        do {
            try await firebaseBackend.updateUserFields(userId: userId, fields)
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }
}
