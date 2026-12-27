//
//  VisitedCompany.swift
//  Project Planner
//
//  RULEBOOK 1.130.0 §14 `organizationOpenDecision`: the signed-in person in an open company that is not their own. It
//  opens once this company itself says what they are here (their membership, or its list of members); a copy on this phone
//  of any age opens it as well, so without a signal it opens as always. The rights in their own company are never used
//  here. While it is open their membership is listened to, so a change of level, toggle or active made here shows by
//  itself. Nobody whose own company is open has any of this.
//

import Foundation

/// Whether the open company may be shown. Always `.open` in the person's own company.
nonisolated enum CompanyOpening: Equatable, Sendable {
    case open
    /// This company has not answered yet.
    case wait
    /// The sentence the rulebook gives.
    case refuse(String)
}

nonisolated struct VisitedCompany: Equatable, Sendable {
    var userId: String
    var organizationId: String
    var opening: CompanyOpening
}

/// What this phone could read about the person in a company.
nonisolated struct VisitAnswer: @unchecked Sendable {
    enum Read: @unchecked Sendable {
        /// From the server; nil: there is none.
        case server([String: Any]?)
        /// This phone's copy: the server did not answer.
        case phone([String: Any])
        /// The server does not let this person read it. `phone`: this phone's copy.
        case refused(phone: [String: Any]?)
        case nothing

        var data: [String: Any]? {
            switch self {
            case .server(let data), .refused(phone: let data): return data
            case .phone(let data): return data
            case .nothing: return nil
            }
        }
    }

    var membershipRead: Read
    var organizationRead: Read

    /// The membership they accepted.
    var membership: [String: Any]? {
        guard let data = membershipRead.data else { return nil }
        let status = (data["status"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return status == "pending" ? nil : data
    }

    /// This company's own document. Not this phone's copy when the server says that they have no membership and may not
    /// read the company: that copy still lists them.
    var organization: [String: Any]? {
        if case .refused = organizationRead, case .server = membershipRead, membership == nil { return nil }
        return organizationRead.data
    }

    var creatorUserId: String? { organization?["creatorUserId"] as? String }

    func membersRole(userId: String) -> String? {
        let raw = (organization?["members"] as? [String: Any])?[userId] as? String
        let role = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return role.isEmpty ? nil : role
    }

    /// `organizationOpenDecision` `membershipRead`. No membership is only "loaded" when the company's list could be asked
    /// as well: without it nothing says that they are not a member.
    var membershipReadWord: String {
        switch membershipRead {
        case .server(nil):
            if case .nothing = organizationRead { return "failed" }
            return "loaded"
        case .server: return "loaded"
        case .phone, .refused, .nothing: return membershipRead.data == nil ? "failed" : "cached"
        }
    }

    func opening(userId: String, organizationId: String, homeOrganizationId: String?) -> CompanyOpening {
        CanonicalBusinessEngine.organizationOpenDecision(
            organizationId: organizationId,
            userId: userId,
            homeOrganizationId: homeOrganizationId,
            membershipRead: membershipReadWord,
            hasMembership: membership != nil,
            membersRole: membersRole(userId: userId),
            creatorUserId: creatorUserId
        )
    }
}

/// Which snapshots of the person's own membership say something new.
nonisolated struct OwnMembershipMemo {
    private var heard = false
    private var last: NSDictionary?

    /// `known`: what the company was opened with, nil when that is not known.
    init(known: VisitAnswer.Read? = nil) {
        switch known {
        case .server(let data): note(data)
        case .phone(let data): note(data)
        default: break
        }
    }

    private mutating func note(_ data: [String: Any]?) {
        heard = true
        last = data.map { NSDictionary(dictionary: $0) }
    }

    mutating func isNews(_ data: [String: Any]?, fromCache: Bool) -> Bool {
        // No copy on this phone is no answer; the server's that follows it is.
        if data == nil, fromCache { return false }
        if heard, last == data.map({ NSDictionary(dictionary: $0) }) { return false }
        note(data)
        return true
    }
}

extension CanonicalBusinessEngine {
    /// `organizationOpenDecision`. `.wait` when the script did not answer: nothing is opened on a guess.
    nonisolated static func organizationOpenDecision(
        organizationId: String,
        userId: String,
        homeOrganizationId: String?,
        membershipRead: String,
        hasMembership: Bool,
        membersRole: String?,
        creatorUserId: String?
    ) -> CompanyOpening {
        let input: [String: Any] = [
            "organizationId": organizationId,
            "userId": userId,
            "user": ["organizationId": homeOrganizationId ?? ""],
            "membershipRead": membershipRead,
            "membership": hasMembership ? [String: Any]() : NSNull(),
            "membersRole": membersRole.map { $0 as Any } ?? NSNull(),
            "creatorUserId": creatorUserId.map { $0 as Any } ?? NSNull(),
        ]
        let row = callJSON("organizationOpenDecision", arguments: [input]) as? [String: Any]
        switch row?["decision"] as? String {
        case "open": return .open
        case "refuse": return .refuse(row?["message"] as? String ?? "")
        default: return .wait
        }
    }
}

extension AppUser {
    /// The person while this company has not said what they are here: no rights at all, and not a profile that was read
    /// (`isProvisional`), so nothing is worked out from it.
    func notOpened(organizationId: String) -> AppUser {
        var user = self
        user.organizationId = organizationId
        user.role = .viewer
        user.permissions = UserPermissions(
            adminAccess: false,
            manager: false,
            materials: false,
            operativeMode: false,
            dailyOverview: false,
            siteAudit: false,
            wholesalersOrderHistory: false
        )
        user.isSuperAdmin = false
        user.isActive = true
        user.isProvisional = true
        return user
    }
}
