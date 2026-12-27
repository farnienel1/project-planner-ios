//
//  UserStore+SensitiveProfile.swift
//  Project Planner
//
//  RULEBOOK 1.187.0 §11 (point 91): the VAT number and UTR number on a person's page. Exports, timesheets and invoices keep
//  asking `canViewSensitiveProfile`.
//

import Foundation

extension UserStore {
    /// `sensitiveProfileBoxesShown`: whether this person's page shows (and reads) the two numbers. In a company that is not
    /// the person's own the server refuses that company's admins, so there it is only one's own page.
    func sensitiveProfileBoxesShown(of subjectUserId: String, homeOrganizationId: String?, organizationId: String?) -> Bool {
        guard let viewer = displayUser else { return false }
        let input: [String: Any] = [
            "viewerRole": RulebookJSON.orNull(RulebookJSON.object(Self.staffAccountRole(for: viewer))),
            "viewerUserId": viewer.id,
            "subjectUserId": subjectUserId,
            "organizationId": organizationId ?? "",
            "homeOrganizationId": homeOrganizationId ?? "",
        ]
        return CanonicalBusinessEngine.callJSON("sensitiveProfileBoxesShown", arguments: [input]) as? Bool == true
    }

    /// Whether the two rows are left out altogether: somebody else's page, and their own company is another one.
    func sensitiveProfileKeptByOwnCompany(of subjectUserId: String, homeOrganizationId: String?, organizationId: String?) -> Bool {
        displayUser?.id != subjectUserId
            && CanonicalBusinessEngine.ownCompanyIsAnother(organizationId: organizationId, homeOrganizationId: homeOrganizationId)
    }
}
