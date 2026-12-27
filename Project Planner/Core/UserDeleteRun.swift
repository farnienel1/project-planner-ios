//
//  UserDeleteRun.swift
//  Project Planner
//
//  RULEBOOK 1.186.0 §11 (36): runs the plan of `userDeleteWrites`, one batch for each step. A refused step is looked at on
//  the server first: when only its answer was lost it is done, although the second sending was refused
//  (`userDeleteLookBack`, `userDeleteStepOutcome`), and the plan carries on. A plan that stopped once the person was gone,
//  or when that is not known, is kept; pressing Delete again finishes that same plan, never a new one. In memory only.
//  Web `lib/staff/userDeleteRun.ts`.
//

import Foundation
import FirebaseFirestore

/// The server writes and reads a delete makes, so a test can answer them.
struct UserDeleteIO {
    var commit: (_ writes: [[String: Any]]) async throws -> Void
    /// The server's copy of a document by its path.
    var look: (_ path: String) async -> ServerCopy
    /// The person's own account. The rules refuse a look at one that is gone; the company's list shows it is.
    var lookAtAccount: () async -> ServerCopy
}

final class UserDeleteRun {
    struct Outcome {
        /// The account is known to be deleted.
        var gone: Bool
        /// The same, and this is the first answer that says so: what follows a delete is done once.
        var goneNow: Bool
        /// The optional former-person record was refused and the delete went ahead without it. Said once.
        var formerRecordSkipped: Bool
        /// Nil: nothing is left. Else the steps that did not run, whether that is known (`notDone`) or not, and the reason.
        var left: (steps: [String], outcome: String, reason: String)?
        /// Who else in the company has the person's email, as read for the plan.
        var onEmail: CompanyAccountsOnEmail?
    }

    let userId: String
    let onEmail: CompanyAccountsOnEmail?
    private let steps: [[String: Any]]
    private let io: UserDeleteIO
    private var next = 0
    private var gone = false
    private var goneTold = false
    private var formerRecordSkipped: Bool
    private var skippedTold = false

    init(userId: String, steps: [[String: Any]], formerRecordSkipped: Bool, onEmail: CompanyAccountsOnEmail?, io: UserDeleteIO) {
        self.userId = userId
        self.steps = steps
        self.formerRecordSkipped = formerRecordSkipped
        self.onEmail = onEmail
        self.io = io
    }

    private static var unfinished: [String: UserDeleteRun] = [:]

    static func key(actorUserId: String, organizationId: String, userId: String) -> String {
        "\(actorUserId)|\(organizationId)|\(userId)"
    }

    /// Runs a new plan. Throws only when the person is still there.
    static func start(_ run: UserDeleteRun, key: String) async throws -> Outcome {
        unfinished[key] = run
        return try await run.carryOn(key: key)
    }

    /// Pressed again: the plan that did not get to its end, carried on from where it stopped. Nil when there is none, or when
    /// the server shows the person there: nothing was deleted, so the delete is planned anew.
    static func resume(key: String) async throws -> Outcome? {
        guard let run = unfinished[key] else { return nil }
        if await run.io.lookAtAccount().state == .found {
            unfinished[key] = nil
            return nil
        }
        return try await run.carryOn(key: key)
    }

    private static func isOptional(_ write: [String: Any]) -> Bool { (write["optional"] as? Bool) == true }

    private func deletesAccount(_ writes: [[String: Any]]) -> Bool {
        writes.contains { ($0["op"] as? String) == "delete" && ($0["path"] as? String) == "users/\(userId)" }
    }

    private func answer(left: (steps: [String], outcome: String, reason: String)?) -> Outcome {
        let goneNow = gone && !goneTold
        let skipped = gone && formerRecordSkipped && !skippedTold
        if goneNow { goneTold = true }
        if skipped { skippedTold = true }
        return Outcome(gone: gone, goneNow: goneNow, formerRecordSkipped: skipped, left: left, onEmail: onEmail)
    }

    private func carryOn(key: String) async throws -> Outcome {
        while next < steps.count {
            let writes = steps[next]["writes"] as? [[String: Any]] ?? []
            let (outcome, error) = await runStep(writes)
            if outcome == "done" {
                next += 1
                if deletesAccount(writes) { gone = true }
                continue
            }
            // The person is still there: a refusal is said as it is, and the next press reads everything again.
            if !gone, let error, outcome == "notDone" || !deletesAccount(writes) {
                Self.unfinished[key] = nil
                throw error
            }
            let left = steps.dropFirst(next).compactMap { $0["step"] as? String }
            return answer(left: (left, outcome, error?.localizedDescription ?? ""))
        }
        Self.unfinished[key] = nil
        return answer(left: nil)
    }

    /// `done`, `notDone` or `unknown`, with the refusal.
    private func runStep(_ writes: [[String: Any]]) async -> (outcome: String, error: Error?) {
        do {
            try await io.commit(writes)
            return ("done", nil)
        } catch {
            let outcome = await lookBack(writes)
            // RULEBOOK 1.59.0, 1.82.0: older security rules refuse the optional writes, and the delete must still happen: the
            // same batch again without them.
            guard outcome != "done", FirebaseBackend.isPermissionDenied(error),
                  let retry = UserStore.userDeleteRetryWithoutOptional(writes) else { return (outcome, outcome == "done" ? nil : error) }
            var refusedAgain = false
            if !retry.rest.isEmpty {
                do {
                    try await io.commit(retry.rest)
                } catch let second {
                    refusedAgain = true
                    let outcome = await lookBack(retry.rest)
                    if outcome != "done" { return (outcome, second) }
                }
            }
            if retry.formerRecordDropped {
                // Refused twice and done all the same: the first batch was the one saved when its record is there.
                var recordIsThere = false
                if refusedAgain, let path = writes.first(where: { Self.isOptional($0) && ($0["op"] as? String) == "set" })?["path"] as? String {
                    recordIsThere = await io.look(path).state == .found
                }
                if !recordIsThere { formerRecordSkipped = true }
            }
            return ("done", nil)
        }
    }

    private func lookBack(_ writes: [[String: Any]]) async -> String {
        // The server's times are not in a plan's JSON fields, so a plan can always be given to the script.
        guard let looked = CanonicalBusinessEngine.callJSON("userDeleteLookBack", arguments: [writes]) as? [[String: Any]] else { return "unknown" }
        var rows: [[String: Any]] = []
        for write in looked {
            guard let path = write["path"] as? String else { continue }
            let read = path == "users/\(userId)" ? await io.lookAtAccount() : await io.look(path)
            rows.append(["write": write, "read": read.json])
        }
        return CanonicalBusinessEngine.callJSON("userDeleteStepOutcome", arguments: [rows]) as? String ?? "unknown"
    }
}

extension UserDeleteIO {
    /// `accountOrganizationId`: the company the person's users document names.
    static func server(_ db: Firestore, organizationId: String, userId: String, accountOrganizationId: String?) -> UserDeleteIO {
        func document(_ path: String) async -> ServerCopy {
            await ServerCopy.of { try await db.document(path).getDocument(source: .server) }
        }
        return UserDeleteIO(
            commit: { writes in try await UserDeleteIO.batch(writes, db: db).commit() },
            look: { await document($0) },
            lookAtAccount: {
                let read = await document("users/\(userId)")
                guard read.state == .refused, accountOrganizationId == organizationId else { return read }
                return await ServerCopy.of {
                    try await db.collection("users")
                        .whereField("organizationId", isEqualTo: organizationId)
                        .whereField(FieldPath.documentID(), isEqualTo: userId)
                        .getDocuments(source: .server).documents.first
                }
            }
        )
    }

    /// One batch of `userDeleteWrites`.
    private static func batch(_ writes: [[String: Any]], db: Firestore) -> WriteBatch {
        let batch = db.batch()
        for write in writes {
            guard let path = write["path"] as? String, !path.isEmpty else { continue }
            let ref = db.document(path)
            switch write["op"] as? String {
            case "delete":
                batch.deleteDocument(ref)
            case "update":
                var fields: [AnyHashable: Any] = [:]
                for field in write["deleteFields"] as? [String] ?? [] { fields[field] = FieldValue.delete() }
                if !fields.isEmpty { batch.updateData(fields, forDocument: ref) }
            case "set":
                var fields = write["fields"] as? [String: Any] ?? [:]
                for field in write["serverTimestampFields"] as? [String] ?? [] { fields[field] = FieldValue.serverTimestamp() }
                batch.setData(fields, forDocument: ref)
            default:
                continue
            }
        }
        return batch
    }
}
