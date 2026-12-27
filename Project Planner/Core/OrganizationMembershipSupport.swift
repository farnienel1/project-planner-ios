//
//  OrganizationMembershipSupport.swift
//  Project Planner
//
//  Multi-organisation membership summaries and trial access policy.
//

import Foundation
import FirebaseFirestore

nonisolated func firestoreAccountActive(from data: [String: Any]?) -> Bool {
    guard let data else { return true }
    if let value = firestoreBool(data["accountActive"]) { return value }
    return true
}

nonisolated func firestoreUserIsActive(from data: [String: Any]?) -> Bool {
    guard let data else { return true }
    if let value = firestoreBool(data["isActive"]) { return value }
    return true
}

struct OrgMembershipSummary: Identifiable, Equatable {
    let id: String
    let name: String
    let roleInOrg: String
    let isTrial: Bool
    let trialAccessBlocked: Bool
    /// `CanonicalBusinessEngine.hasAccess` for this company's nested billing map. Missing billing stays open.
    /// Trial locks stay on `trialAccessBlocked` and do not set this flag.
    let subscriptionHasAccess: Bool
    let createdAt: Date?

    var isActive: Bool { !trialAccessBlocked }

    var roleDisplayName: String {
        switch roleInOrg.lowercased() {
        case "admin": return "Admin"
        case "manager": return "Manager"
        case "member": return "Member"
        default:
            return roleInOrg.prefix(1).uppercased() + roleInOrg.dropFirst()
        }
    }
}

/// Companies the phone already knows. Built from `sessionMembershipIds` with an empty members scan.
enum OrganizationSwitcherCatalog {
    static func knownCompaniesBeforeScan(
        previous: [OrgMembershipSummary],
        rememberedOrganizationId: String?,
        documentOrganizationId: String?,
        explicitOrganizationId: String?,
        currentOrganizationId: String?,
        currentOrganizationName: String?,
        cachedNameForRemembered: String?
    ) -> [OrgMembershipSummary] {
        let ids = CanonicalBusinessEngine.sessionMembershipIds(
            discoveredIds: [],
            previousIds: previous.map(\.id),
            rememberedOrganizationId: rememberedOrganizationId,
            documentOrganizationId: documentOrganizationId,
            explicitOrganizationId: explicitOrganizationId,
            discoveryIncomplete: true
        ) ?? previous.map(\.id)
        return ids.map { organizationId in
            if let existing = previous.first(where: { organizationIdsMatch($0.id, organizationId) }) {
                return existing
            }
            let knownName: String? = {
                if organizationIdsMatch(currentOrganizationId, organizationId) { return currentOrganizationName }
                if organizationIdsMatch(rememberedOrganizationId, organizationId) { return cachedNameForRemembered }
                return nil
            }()
            let coalesced = CanonicalBusinessEngine.coalesceOrganizationName([knownName]) ?? ""
            return OrgMembershipSummary(
                id: organizationId,
                name: CanonicalBusinessEngine.displayOrganizationName(coalesced) ?? "Organisation",
                roleInOrg: "member",
                isTrial: false,
                trialAccessBlocked: false,
                subscriptionHasAccess: true,
                createdAt: nil
            )
        }
    }
}

enum OrganizationSwitchError: LocalizedError {
    case notAuthenticated
    case organizationNotFound
    case notAMember
    case trialBlocked(String)
    case subscriptionLapsed

    var errorDescription: String? {
        switch self {
        case .notAuthenticated:
            return "You must be signed in to switch organisation."
        case .organizationNotFound:
            return "That organisation could not be found."
        case .notAMember:
            return "You are not a member of that organisation."
        case .trialBlocked(let message):
            return message
        case .subscriptionLapsed:
            return SubscriptionLapsedCopy.headline
        }
    }
}

/// A company that does not open at sign-in (`trialLoginBlockMessage`), and the sentence that says why.
nonisolated struct BlockedCompany: Equatable, Sendable {
    let organizationId: String
    let message: String
}

enum OrganizationTrialPolicy {
    static let blockedLoginMessage = "Email info@projectplanner.us to unlock this organisation."

    /// Only the fields the trial rules read (the organisation document holds Timestamps the script cannot take).
    private static func trialFields(_ data: [String: Any]) -> [String: Any] {
        var out: [String: Any] = [:]
        for key in ["isTrial", "subscriptionStatus", "billingStatus", "trialAccessBlocked", "accessBlocked"] {
            if let value = data[key] as? Bool { out[key] = value } else if let value = data[key] as? String { out[key] = value }
        }
        for key in ["trialAccessBlockedMessage", "accessBlockedMessage"] {
            if let value = data[key] as? String { out[key] = value }
        }
        return out
    }

    /// Rulebook 1.132.0 `organizationIsTrial` (status trimmed, without case); this app's own test only when the script
    /// did not answer.
    static func isTrialOrganization(_ data: [String: Any]) -> Bool {
        if let answer = CanonicalBusinessEngine.callJSON("organizationIsTrial", arguments: [trialFields(data)]) as? Bool { return answer }
        if data["isTrial"] as? Bool == true { return true }
        let trimmed: (Any?) -> String = { (($0 as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        return trimmed(data["subscriptionStatus"]) == "trial" || trimmed(data["billingStatus"]) == "trial"
    }

    /// Rulebook 1.132.0 `organizationAccessBlocked`; this app's own test only when the script did not answer.
    static func isAccessBlocked(_ data: [String: Any]) -> Bool {
        if let answer = CanonicalBusinessEngine.callJSON("organizationAccessBlocked", arguments: [trialFields(data)]) as? Bool { return answer }
        if data["trialAccessBlocked"] as? Bool == true { return true }
        if data["accessBlocked"] as? Bool == true { return true }
        return false
    }

    /// Rulebook 1.155.0 `trialAccessBlocked`: the locked company's own message, else the standard one.
    static func blockedMessage(from data: [String: Any]) -> String {
        let answer = CanonicalBusinessEngine.callJSON("trialAccessBlocked", arguments: [trialFields(data)]) as? [String: Any]
        return answer?["message"] as? String ?? blockedLoginMessage
    }

    /// Blocks access when the org is explicitly locked, or when this trial org is not the user's first trial membership
    /// (rulebook 1.155.0 `trialLoginBlockMessage`). The lock is asked first, so it holds even when the script did not answer.
    /// `membershipsComplete` false: the list of companies was not read in full, so only a lock refuses (1.188.0, 85).
    static func loginBlockMessage(
        organizationId: String,
        orgData: [String: Any],
        memberships: [OrgMembershipSummary],
        membershipsComplete: Bool = true
    ) -> String? {
        if isAccessBlocked(orgData) {
            return blockedMessage(from: orgData)
        }

        let rows: [[String: Any]] = memberships.map { row in
            [
                "organizationId": row.id,
                "isTrial": row.isTrial,
                "createdAt": RulebookJSON.orNull(row.createdAt.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) }),
            ]
        }
        let input: [String: Any] = [
            "organizationId": organizationId, "orgData": trialFields(orgData), "memberships": rows,
            "membershipsComplete": membershipsComplete,
        ]
        return CanonicalBusinessEngine.callJSON("trialLoginBlockMessage", arguments: [input]) as? String
    }

    /// Whether the person has a company to choose instead of `organizationId`: not one that is locked itself.
    static func hasAnotherCompany(_ memberships: [OrgMembershipSummary], than organizationId: String) -> Bool {
        memberships.contains { !$0.trialAccessBlocked && !organizationIdsMatch($0.id, organizationId) }
    }

    static func membershipSummary(
        organizationId: String,
        orgData: [String: Any],
        roleInOrg: String
    ) -> OrgMembershipSummary {
        let createdAt: Date? = {
            if let ts = orgData["createdAt"] as? Timestamp {
                return ts.dateValue()
            }
            return nil
        }()
        let parsed = CanonicalBusinessEngine.parseOrganizationName(Organization.nameParsePayload(from: orgData)) ?? ""
        return OrgMembershipSummary(
            id: organizationId,
            name: CanonicalBusinessEngine.displayOrganizationName(parsed) ?? "Organisation",
            roleInOrg: roleInOrg,
            isTrial: isTrialOrganization(orgData),
            trialAccessBlocked: isAccessBlocked(orgData),
            subscriptionHasAccess: CanonicalBusinessEngine.hasAccess(
                billing: OrganizationBillingMap.payload(from: orgData)
            ) ?? true,
            createdAt: createdAt
        )
    }
}
