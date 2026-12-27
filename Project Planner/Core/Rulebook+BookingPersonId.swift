//
//  Rulebook+BookingPersonId.swift
//  Project Planner
//
//  Rulebook 1.101.0 (docs/RULEBOOK.md §11 "Bookings filed under the login account…", owner decision 2 Dec). Web
//  `lib/canonical/bookingPersonId.ts`, called through `CanonicalBusinessEngine`; nothing is decided in Swift:
//    - `bookingPersonIdForWrite` — a new labour booking is filed under the person's login account id when the chosen
//      id is an `operatives` row that belongs to one; otherwise the chosen id unchanged.
//    - `bookingPersonIdForEdit` — an edit keeps the stored person id unless the person really changed.
//    - `operativeRowDuplicateOf` / `OPERATIVE_ROW_DUPLICATE_MESSAGE` — nobody gets a second Operatives row.
//  Context: the organisation id, the live `operatives` rows (`RulebookCatalogueOperativeSnapshot`) and the roster's
//  users documents (`RulebookRosterSnapshot`), with `matchUsersByEmail` (the context has no `userEmails`;
//  `operativeRowDuplicateOf` gets them beside it, as `companyEmailClaims`).
//  Every call fails open: when the context cannot be built or the script does not answer, the booking keeps the id the
//  screen chose and an Operatives row saves as before.
//

import Foundation

/// `operativeRowDuplicateOf(...)` → `{ existingRowId, reason: 'row' | 'account', accountId }`.
nonisolated struct RulebookOperativeRowDuplicate: Equatable, Sendable {
    var existingRowId: String
    var reason: String
    var accountId: String?
}

/// What `operativeRowDuplicateOf` answered: no duplicate, a duplicate, or nothing (the script did not answer).
nonisolated enum RulebookOperativeRowDuplicateAnswer: Equatable, Sendable {
    case none
    case duplicate(RulebookOperativeRowDuplicate)
    case unavailable
}

extension CanonicalBusinessEngine {
    /// `bookingPersonIdForWrite({ ...context, candidateId })`. Nil when the script did not answer.
    nonisolated static func bookingPersonIdForWrite(context: [String: Any], candidateId: String) -> String? {
        var input = context
        input["candidateId"] = candidateId
        return callJSON("bookingPersonIdForWrite", arguments: [input]) as? String
    }

    /// `bookingPersonIdForEdit({ ...context, storedId, requestedId })`. Nil when the script did not answer.
    nonisolated static func bookingPersonIdForEdit(context: [String: Any], storedId: String, requestedId: String) -> String? {
        var input = context
        input["storedId"] = storedId
        input["requestedId"] = requestedId
        return callJSON("bookingPersonIdForEdit", arguments: [input]) as? String
    }

    /// `operativeRowDuplicateOf({ ...context, draft: { id, email }, storedEmail, companyEmailClaims })`. The claims are
    /// `RulebookRosterSnapshot.emailClaimsHere` (1.199.0; an older script ignores them).
    nonisolated static func operativeRowDuplicateOf(
        context: [String: Any],
        draftId: String?,
        email: String?,
        storedEmail: String? = nil,
        companyEmailClaims: [String: String]? = nil
    ) -> RulebookOperativeRowDuplicateAnswer {
        var input = context
        input["draft"] = [
            "id": draftId.map { $0 as Any } ?? NSNull(),
            "email": email.map { $0 as Any } ?? NSNull(),
        ] as [String: Any]
        input["storedEmail"] = storedEmail.map { $0 as Any } ?? NSNull()
        input["companyEmailClaims"] = companyEmailClaims.map { $0 as Any } ?? NSNull()
        guard let answer = callJSON("operativeRowDuplicateOf", arguments: [input]) else { return .unavailable }
        if answer is NSNull { return .none }
        guard let row = answer as? [String: Any], let existing = row["existingRowId"] as? String, !existing.isEmpty else {
            return .unavailable
        }
        return .duplicate(RulebookOperativeRowDuplicate(
            existingRowId: existing,
            reason: row["reason"] as? String ?? "row",
            accountId: row["accountId"] as? String
        ))
    }

    /// `OPERATIVE_ROW_DUPLICATE_MESSAGE`. Nil when the script did not load (the check then fails open).
    nonisolated static var operativeRowDuplicateMessage: String? {
        constant("OPERATIVE_ROW_DUPLICATE_MESSAGE", as: String.self)
    }
}

/// The `BookingPersonContext` the 1.101.0 rules read, built from what this phone has loaded. App plumbing, not a rule.
enum BookingPersonIdContext {
    /// A users document as the rules read it (`organizationId` exactly as stored, `email`, `ghost`, `passwordSet`,
    /// names, `isActive`). A roster row read without its stored organisation is never an account of this organisation.
    static func userDocument(_ user: AppUser) -> [String: Any] {
        [
            "id": user.id,
            "data": [
                "organizationId": user.storedOrganizationId.map { $0 as Any } ?? NSNull(),
                "email": user.email,
                "ghost": user.isGhost,
                "passwordSet": user.passwordSet,
                "isActive": user.isActive,
                "firstName": user.firstName,
                "surname": user.surname,
                "name": user.documentName,
                "displayName": user.documentDisplayName,
            ] as [String: Any],
        ]
    }

    /// An `operatives` row as `{ id, data }` (`Operative.catalogueOperativeRow`: id, email, linkedUserId, isActive).
    static func operativeDocument(_ row: [String: Any]) -> [String: Any]? {
        guard let id = row["id"] as? String, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return ["id": id, "data": row]
    }

    /// `{ organizationId, operatives, users, matchUsersByEmail: true }`, or nil without an organisation.
    static func context(
        organizationId: String?,
        operativeRows: [[String: Any]],
        users: [AppUser]
    ) -> [String: Any]? {
        let organizationId = organizationId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !organizationId.isEmpty else { return nil }
        return [
            "organizationId": organizationId,
            "operatives": operativeRows.compactMap(operativeDocument),
            "users": users.map(userDocument),
            "matchUsersByEmail": true,
        ]
    }

    /// The live context: the Operatives list and the roster this phone holds now.
    static func live(organizationId: String?) -> [String: Any]? {
        context(
            organizationId: organizationId,
            operativeRows: RulebookCatalogueOperativeSnapshot.rows,
            users: RulebookRosterSnapshot.users
        )
    }
}

/// Files a labour booking's person through the 1.101.0 rules (`BookingStore`, before the payload is built).
enum BookingPersonFiling {
    /// `booking` with its person id set to `id` (the stored text, and the in-app key for it).
    static func applying(_ id: String, to booking: Booking) -> Booking {
        var booking = booking
        booking.operativeKey = id
        booking.operativeId = Booking.internalOperativeId(for: id)
        return booking
    }

    /// A new booking: `bookingPersonIdForWrite(candidateId: operativeId)`. Unchanged when there is nothing to resolve
    /// or the script does not answer.
    static func forCreate(_ booking: Booking, context: [String: Any]?) -> Booking {
        guard let context, let candidate = booking.writableOperativeId, !candidate.isEmpty,
              let resolved = CanonicalBusinessEngine.bookingPersonIdForWrite(context: context, candidateId: candidate)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !resolved.isEmpty, resolved != candidate else { return booking }
        return applying(resolved, to: booking)
    }

    /// An edit that carries a person: `bookingPersonIdForEdit(storedId:, requestedId:)` — the stored id is kept unless
    /// the person changed (then the new person is filed through `bookingPersonIdForWrite`).
    static func forEdit(_ booking: Booking, previous: Booking, context: [String: Any]?) -> Booking {
        guard let context, let requested = booking.writableOperativeId, !requested.isEmpty else { return booking }
        let stored = previous.writableOperativeId ?? ""
        guard let resolved = CanonicalBusinessEngine.bookingPersonIdForEdit(
            context: context, storedId: stored, requestedId: requested
        )?.trimmingCharacters(in: .whitespacesAndNewlines), !resolved.isEmpty else { return booking }
        if resolved == stored {
            // The same person: the stored id and its in-app key exactly as they were.
            var booking = booking
            booking.operativeKey = previous.operativeKey
            booking.operativeId = previous.operativeId
            return booking
        }
        return resolved == requested ? booking : applying(resolved, to: booking)
    }
}
