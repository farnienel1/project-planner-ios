//
//  CompanyAccounts.swift
//  Project Planner
//
//  RULEBOOK 1.186.0 §11 (owner 26 Dec): within one company an email belongs to one user; the same email may be used in
//  other companies. Who else in the open company has an address is read from the server before Edit user saves a new
//  email and before a person is deleted (web `lib/staff/companyAccounts.ts` `readCompanyAccounts`). What the answer means
//  is the packed script's: `newEmailRefusal`, `personRosterRowBelongs`, `userDeleteWrites`, `jobManagerRemovalWrites`.
//

import Foundation
import FirebaseFirestore

/// The company's accounts (`CompanyAccount` rows for the script) and whose its claim on the asked email is.
struct CompanyAccountsOnEmail {
    var accounts: [[String: Any]]
    /// Nil: there is no claim, or it names nobody.
    var emailClaimUserId: String?
}

/// The server reads `CompanyAccountsReader` makes, so a test can answer them.
struct CompanyAccountsReads {
    /// The fields of a document, nil when it does not exist.
    var document: (String) async throws -> [String: Any]?
    /// The users documents that match every one of these equalities.
    var users: ([(field: String, value: String)]) async throws -> [(id: String, data: [String: Any])]
    /// The security rules refused the read.
    var isRefused: (Error) -> Bool

    /// Always the server, never this phone's copy.
    static func server(_ db: Firestore) -> CompanyAccountsReads {
        CompanyAccountsReads(
            document: { path in try await db.document(path).getDocument(source: .server).data() },
            users: { filters in
                var query: Query = db.collection("users")
                for filter in filters { query = query.whereField(filter.field, isEqualTo: filter.value) }
                return try await query.getDocuments(source: .server).documents.map { ($0.documentID, $0.data()) }
            },
            isRefused: { FirebaseBackend.isPermissionDenied($0) }
        )
    }
}

enum CompanyAccountsReader {
    /// The name fields of a users document or an Operatives or Managers row (web `storedPersonName`). Text only: a
    /// Firestore timestamp is not JSON.
    static func storedName(_ data: [String: Any]) -> [String: Any] {
        var out: [String: Any] = [:]
        for field in ["firstName", "surname", "lastName", "name", "displayName"] {
            out[field] = ((data[field] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return out
    }

    /// `CompanyAccount` of a users document. `passwordSet` missing stays missing: the script then counts them as signed in.
    static func account(id: String, data: [String: Any]) -> [String: Any] {
        var out = storedName(data)
        out["id"] = id
        out["email"] = ((data["email"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        out["formerUserIds"] = (data["formerUserIds"] as? [Any] ?? []).compactMap { $0 as? String }.filter { !$0.isEmpty }
        out["passwordSet"] = (data["passwordSet"] as? Bool).map { $0 as Any } ?? NSNull()
        return out
    }

    private static func key(_ value: Any?) -> String {
        ((value as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// The company's accounts and whose its claim on `email` is. `everybody` false reads only the accounts on `email`.
    /// When somebody besides `personId` is on it, everyone on it also gets the company's own name for them
    /// (`companyName`). Throws when any of it could not be read. A member the rules hide is kept: with the address when the
    /// claim names them, else by id only.
    static func read(
        organizationId: String,
        email: String,
        everybody: Bool,
        personId: String,
        reads: CompanyAccountsReads
    ) async throws -> CompanyAccountsOnEmail {
        let address = key(email)
        let claim = try await UserStore.emailClaimUserId(organizationId: organizationId, email: address, read: reads.document)
        var hidden: Set<String> = []
        func readAccount(_ id: String) async throws -> [String: Any]? {
            do {
                return try await reads.document("users/\(id)").map { account(id: id, data: $0) }
            } catch {
                guard reads.isRefused(error) else { throw error }
                hidden.insert(id)
                return ["id": id, "email": "", "formerUserIds": [String]()]
            }
        }
        var filters: [(field: String, value: String)] = [("organizationId", organizationId)]
        if !everybody { filters.append(("email", address)) }
        var accounts: [[String: Any]] = []
        if everybody || !address.isEmpty {
            accounts = try await reads.users(filters).map { account(id: $0.id, data: $0.data) }
        }
        var members: [String]?
        func memberIds() async throws -> [String] {
            if let members { return members }
            let data = try await reads.document("organizations/\(organizationId)") ?? [:]
            var ids = (data["members"] as? [String: Any]).map { Array($0.keys) } ?? []
            if let creator = data["creatorUserId"] as? String { ids.append(creator) }
            let read = Set(ids.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }).filter { !$0.isEmpty && !$0.contains("/") }.sorted()
            members = read
            return read
        }
        func listed(_ id: String) -> Int? { accounts.firstIndex { key($0["id"]) == key(id) } }
        if everybody {
            for id in try await memberIds() where listed(id) == nil {
                if let row = try await readAccount(id) { accounts.append(row) }
            }
        }
        if let claim, !claim.contains("/") {
            var known = listed(claim)
            if known == nil, let row = try await readAccount(claim) {
                var hiddenMember = false
                if hidden.contains(claim) { hiddenMember = try await memberIds().contains(claim) }
                if hiddenMember || (!address.isEmpty && key(row["email"]) == address) {
                    accounts.append(row)
                    known = accounts.count - 1
                }
            }
            if let known, let id = accounts[known]["id"] as? String, hidden.contains(id) { accounts[known]["email"] = address }
        }
        let onEmail = accounts.indices.filter { !address.isEmpty && key(accounts[$0]["email"]) == address }
        if onEmail.contains(where: { key(accounts[$0]["id"]) != key(personId) }) {
            let names = try await memberNames(of: onEmail.map { accounts[$0] }, organizationId: organizationId, reads: reads)
            for index in onEmail {
                if let name = CanonicalBusinessEngine.callJSON("memberNameFor", arguments: [accounts[index], names]) as? [String: Any] {
                    accounts[index]["companyName"] = storedName(name)
                }
            }
        }
        return CompanyAccountsOnEmail(accounts: accounts, emailClaimUserId: claim)
    }

    /// The company's own names (`memberNames`) under every id of these accounts. One the rules hide is none.
    private static func memberNames(
        of accounts: [[String: Any]],
        organizationId: String,
        reads: CompanyAccountsReads
    ) async throws -> [String: [String: String]] {
        var ids: [String] = []
        for account in accounts {
            for id in [account["id"] as? String ?? ""] + (account["formerUserIds"] as? [String] ?? []) where !id.isEmpty && !id.contains("/") && !ids.contains(id) {
                ids.append(id)
            }
        }
        var found: [(id: String, data: [String: Any])] = []
        for id in ids {
            do {
                if let data = try await reads.document("organizations/\(organizationId)/\(CanonicalBusinessEngine.memberNamesCollection)/\(id)") {
                    found.append((id, data))
                }
            } catch {
                guard reads.isRefused(error) else { throw error }
            }
        }
        return CanonicalBusinessEngine.parseMemberNames(found)
    }
}

extension CanonicalBusinessEngine {
    /// Who a new email may not go to, and the words (RULEBOOK 1.186.0 §11 `newEmailRefusal`). `person`: `{ id,
    /// formerUserIds, ghost, accountName }`; `before` and `next`: `{ firstName, surname, email, mobileNumber }`. `found` nil:
    /// who has the address could not be read, so a changed one is refused. Nil when it may be saved.
    nonisolated static func newEmailRefusal(
        person: [String: Any],
        before: [String: Any],
        next: [String: Any],
        sameEmailAccounts: [[String: Any]],
        emailClaimUserId: String?,
        emailUnread: Bool
    ) -> String? {
        var input: [String: Any] = [
            "person": person, "before": before, "next": next, "sameEmailAccounts": sameEmailAccounts, "emailUnread": emailUnread,
        ]
        if !emailUnread { input["emailClaimUserId"] = emailClaimUserId ?? NSNull() }
        guard let answer = callJSON("newEmailRefusal", arguments: [input]) else {
            // The script did not answer: a new email is never saved unchecked.
            return "Nothing was saved: the new email could not be checked. Check your connection and try again."
        }
        return answer as? String
    }

    /// `personRosterRowBelongs(row, { ids, email, accounts, emailClaimUserId })` (RULEBOOK 1.186.0 §11): whether an Operatives or
    /// Managers row is this person's. Without `onEmail` nobody else has the email. Nil when the script did not answer.
    nonisolated static func personRosterRowBelongs(
        id: String,
        data: [String: Any],
        personIds: [String],
        email: String,
        accounts: [[String: Any]]?,
        emailClaimUserId: String?
    ) -> Bool? {
        // Text fields only: a stored timestamp is not JSON.
        var fields: [String: Any] = [:]
        for field in ["email", "linkedUserId", "userId", "uid", "firstName", "surname", "lastName", "name", "displayName"] {
            if let text = data[field] as? String { fields[field] = text }
        }
        var owner: [String: Any] = ["ids": personIds, "email": email]
        if let accounts {
            owner["accounts"] = accounts
            owner["emailClaimUserId"] = emailClaimUserId ?? NSNull()
        }
        return callJSON("personRosterRowBelongs", arguments: [["id": id, "data": fields], owner]) as? Bool
    }

    /// `USER_DELETE_ROWS_UNREAD_MESSAGE` (1.188.0): the person's Operatives or Managers rows could not be read.
    nonisolated static var userDeleteRowsUnreadMessage: String {
        constant("USER_DELETE_ROWS_UNREAD_MESSAGE", as: String.self)
            ?? "Nothing was deleted: the staff records of this person could not be read. Check your connection and try again."
    }
}
