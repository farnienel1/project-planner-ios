//
//  Rulebook+Release112.swift
//  Project Planner
//
//  Typed wrappers for the functions rulebook 1.12.0 added (docs/RULEBOOK.md §4.4, §11, §16, §18): the forced app
//  update (`PLATFORM_CONFIG_APP_PATH`, `appUpdateRequired`), the 12-month leave year (`leaveYearEndMonth`,
//  `validateLeaveYearMonths`, `validateAnnualLeaveDefaults`, `LEAVE_YEAR_MONTHS_MESSAGE`) and the operative-only
//  invitation test (`invitationIsOperativeOnly`). Every answer comes from the packed script through
//  `CanonicalBusinessEngine.callJSON`; nothing is decided here.
//

import Foundation

extension CanonicalBusinessEngine {
    // MARK: - Forced app update (§18)

    /// `PLATFORM_CONFIG_APP_PATH` (`platformConfig/app`). Nil when the script did not answer.
    nonisolated static var platformConfigAppPath: String? {
        constant("PLATFORM_CONFIG_APP_PATH", as: String.self)
    }

    /// `appUpdateRequired({ platform: 'ios', runningBuild }, config)`. `config` is the `platformConfig/app` document
    /// as read (nil when missing). False when the script did not answer, so an unanswered check never blocks.
    nonisolated static func appUpdateRequired(runningBuild: Int?, config: [String: Any]?) -> Bool {
        var running: [String: Any] = ["platform": "ios"]
        running["runningBuild"] = runningBuild.map { $0 as Any } ?? NSNull()
        let configJSON: Any = config.map { FirebaseBackend.firestoreJSON($0) } ?? NSNull()
        return callJSON("appUpdateRequired", arguments: [running, configJSON]) as? Bool ?? false
    }

    // MARK: - Leave year (§4.4)

    /// `leaveYearEndMonth(startMonth)`: the month a leave year starting in `startMonth` ends (always 12 months).
    /// Nil when the script did not answer.
    nonisolated static func leaveYearEndMonth(startMonth: Int) -> Int? {
        (callJSON("leaveYearEndMonth", arguments: [startMonth]) as? NSNumber)?.intValue
    }

    /// `leaveYearStartMonth(endMonth)` (RULEBOOK 1.13.0 §4.4): the start month of the 12-month leave year that ends in
    /// `endMonth` (picking the end month moves the start, as web does). Nil when the script did not answer.
    nonisolated static func leaveYearStartMonth(endingIn endMonth: Int) -> Int? {
        (callJSON("leaveYearStartMonth", arguments: [endMonth]) as? NSNumber)?.intValue
    }

    /// `LEAVE_YEAR_MONTHS_MESSAGE`. Nil when the script did not answer.
    nonisolated static var leaveYearMonthsMessage: String? {
        constant("LEAVE_YEAR_MONTHS_MESSAGE", as: String.self)
    }

    /// `validateLeaveYearMonths(startMonth, endMonth)` for a person's leave year: nil when valid, else the message to
    /// show. When the script did not answer the save is refused with a retry message (the year was not checked).
    nonisolated static func leaveYearMonthsError(startMonth: Int, endMonth: Int) -> String? {
        leaveYearAnswer(callJSON("validateLeaveYearMonths", arguments: [startMonth, endMonth]))
    }

    /// `validateAnnualLeaveDefaults({ startMonth, endMonth })` for the organisation `annualLeaveDefaults` save.
    nonisolated static func annualLeaveDefaultsError(startMonth: Int, endMonth: Int) -> String? {
        leaveYearAnswer(callJSON("validateAnnualLeaveDefaults", arguments: [["startMonth": startMonth, "endMonth": endMonth]]))
    }

    nonisolated private static func leaveYearAnswer(_ answer: Any?) -> String? {
        if answer is NSNull { return nil }
        if let message = answer as? String { return message }
        return "Could not check the leave year. Try again."
    }

    // MARK: - Invitations (§11, §16)

    /// `invitationIsOperativeOnly(invitation)`: the invitation gives an operative and nothing more — the only kind a
    /// manager with operatives access (not an admin) may create. Nil when the script did not answer.
    nonisolated static func invitationIsOperativeOnly(_ invitation: [String: Any]) -> Bool? {
        callJSON("invitationIsOperativeOnly", arguments: [peopleDocumentJSON(invitation)]) as? Bool
    }
}

/// Add User / resend sign-up from a manager with operatives access who is not an admin: the security rules accept
/// only an operative-only invitation (`invitationIsOperativeOnly`), so the app refuses any other before writing.
nonisolated struct InvitationNotOperativeOnlyError: LocalizedError {
    var errorDescription: String? {
        "Managers can only invite operatives. Ask an admin to invite admins or managers."
    }
}

/// Fault 76 (owner 24 Dec): whether an email already belongs to somebody in the organisation could not be read, so nobody is
/// invited: nothing is written and the screen says why. Before, a failed read counted as "nobody has it".
nonisolated struct InviteEmailCheckFailure: LocalizedError {
    /// The website's sentence (`loadInviteClaimState`); not in the rulebook yet.
    static let notAnsweredMessage = "Checking who already has this email took too long. Try again."
    static let refusedMessage = "Could not check whether this email is already in the organisation. Try again."
    /// RULEBOOK 1.194.2 `EMAIL_ALREADY_USED_MESSAGE`: the one sentence for an email somebody here already has, from the script
    /// that has just said so.
    static var alreadyUsedMessage: String {
        CanonicalBusinessEngine.constant("EMAIL_ALREADY_USED_MESSAGE", as: String.self) ?? refusedMessage
    }

    let errorDescription: String?

    init(_ error: Error) {
        errorDescription = FirebaseBackend.isPermissionDenied(error) ? Self.refusedMessage : Self.notAnsweredMessage
    }

    /// Reading the account the email points to: the rules refuse the read of an account that is gone, and the check then
    /// goes on without it (as before). Any other failure stops the invite.
    static func readingPointedAccount(_ error: Error) -> InviteEmailCheckFailure? {
        FirebaseBackend.isPermissionDenied(error) ? nil : InviteEmailCheckFailure(error)
    }

    static func message(for error: Error) -> String {
        (error as? InviteEmailCheckFailure)?.errorDescription ?? refusedMessage
    }
}

/// Mass-assignment review of #263: the invitation check could not run (the inviter's level or the script's answer
/// is unknown), so nothing is written. Fail closed: the security rules are never the only guard.
nonisolated struct InvitationCheckUnavailableError: LocalizedError {
    var errorDescription: String? {
        "Couldn't check your permissions. Try again."
    }
}

extension InvitationDocument {
    /// Throws `InvitationNotOperativeOnlyError` when the inviter is not an admin and `fields` (the invitation about to
    /// be written) are not operative-only, and `InvitationCheckUnavailableError` when the script did not answer — a
    /// non-admin's invitation is never written unchecked (review of #263: fail closed).
    nonisolated static func requireAllowed(_ fields: [String: Any], inviterIsAdmin: Bool) throws {
        if inviterIsAdmin { return }
        guard let operativeOnly = CanonicalBusinessEngine.invitationIsOperativeOnly(fields) else {
            throw InvitationCheckUnavailableError()
        }
        if !operativeOnly { throw InvitationNotOperativeOnlyError() }
    }
}

extension InvitationDocument {
    /// Mass-assignment audit 17 Nov: the create fields of an invitation (`createFields`, `invitationCreateFields`)
    /// checked against the inviter (`requireAllowed`) — the fields actually written, never only a draft of the
    /// person's stored flags. `inviterIsAdmin` is the inviter's level in the open organisation
    /// (`UserStore.requireInviterIsAdmin`).
    nonisolated static func checkedCreateFields(from data: [String: Any], inviterIsAdmin: Bool) throws -> [String: Any] {
        let fields = try createFields(from: data)
        try requireAllowed(fields, inviterIsAdmin: inviterIsAdmin)
        return fields
    }
}

// MARK: - Self email change (RULEBOOK 1.13.0 §14, §16)

/// `selfEmailChangeAction` result.
nonisolated enum RulebookSelfEmailChangeAction: String, Sendable {
    case unchanged
    case invalid
    case verifyBeforeUpdate
}

/// `signInEmailSyncWrites` result: the users write and the `userEmails` claim moves.
nonisolated struct RulebookSignInEmailSync: Sendable {
    var email: String
    var claimSetPath: String?
    var claimSetUserId: String?
    var claimDeletePath: String?
}

extension CanonicalBusinessEngine {
    /// `selfEmailChangeAction({ storedEmail, nextEmail })`. Nil when the script did not answer.
    nonisolated static func selfEmailChangeAction(storedEmail: String, nextEmail: String) -> RulebookSelfEmailChangeAction? {
        (callJSON("selfEmailChangeAction", arguments: [["storedEmail": storedEmail, "nextEmail": nextEmail]]) as? String)
            .flatMap(RulebookSelfEmailChangeAction.init(rawValue:))
    }

    /// `selfEmailChangeSentMessage(nextEmail)`.
    nonisolated static func selfEmailChangeSentMessage(_ nextEmail: String) -> String {
        callJSON("selfEmailChangeSentMessage", arguments: [nextEmail]) as? String
            ?? "We sent a link to \(nextEmail). Open it to confirm, then sign in with \(nextEmail). Until then you sign in with your current email."
    }

    /// `signInEmailSyncWrites({ userId, organizationId, tokenEmail, tokenEmailVerified, storedEmail })`: nil when there
    /// is nothing to write (unverified token, same email) or the script did not answer.
    nonisolated static func signInEmailSyncWrites(
        userId: String,
        organizationId: String?,
        tokenEmail: String,
        tokenEmailVerified: Bool,
        storedEmail: String
    ) -> RulebookSignInEmailSync? {
        let input: [String: Any] = [
            "userId": userId,
            "organizationId": organizationId ?? "",
            "tokenEmail": tokenEmail,
            "tokenEmailVerified": tokenEmailVerified,
            "storedEmail": storedEmail,
        ]
        guard let row = callJSON("signInEmailSyncWrites", arguments: [input]) as? [String: Any],
              let user = row["userFields"] as? [String: Any],
              let email = user["email"] as? String else { return nil }
        let claimSet = row["claimSet"] as? [String: Any]
        return RulebookSignInEmailSync(
            email: email,
            claimSetPath: claimSet?["path"] as? String,
            claimSetUserId: (claimSet?["fields"] as? [String: Any])?["userId"] as? String,
            claimDeletePath: row["claimDelete"] as? String
        )
    }
}
