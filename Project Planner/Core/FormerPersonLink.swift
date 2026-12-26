//
//  FormerPersonLink.swift
//  Project Planner
//
//  Owner list point 172 (RULEBOOK 1.59.0, 1.187.0 and 1.192.0 §11): somebody added again with the email of a deleted person
//  can get that person's old bookings, leave and history, as in the website's Add user (`AddUserScreen`). Who is offered
//  (`formerPeopleForEmail`) and which ids are linked (`formerPersonLinkWriteFields`) are the packed script's.
//

import Foundation
import FirebaseFirestore

/// The company's accounts and its Operatives entries, all of them as stored and read from the server.
struct FormerLinkPeople {
    var roster: [[String: Any]]
    var operatives: [[String: Any]]
}

enum FormerPersonLink {
    static var title: String { word("FORMER_PERSON_LINK_TITLE", "This email belonged to a former person") }
    static var linkLabel: String { word("FORMER_PERSON_LINK_ACTION", "Link their old records") }
    static var skipLabel: String { word("FORMER_PERSON_LINK_SKIP", "Keep separate") }
    static var failedNote: String {
        word("FORMER_PERSON_LINK_FAILED_NOTE", "Their old records could not be linked — link them in Settings → Data health.")
    }

    private static func word(_ name: String, _ fallback: String) -> String {
        CanonicalBusinessEngine.constant(name, as: String.self) ?? fallback
    }

    /// Whether the packed script leaves out an old id that is a colleague's Operatives entry (1.192.0). An older one would
    /// link it, and the new person would see that colleague's bookings: then nothing is offered. Asked with made-up ids.
    static let leavesOutColleaguesEntries: Bool = {
        let write = writeFields(
            personId: "new",
            formerPeople: [["id": "old", "displayName": "TEST", "email": "a@site.test", "personIds": ["old", "entry"]]],
            people: FormerLinkPeople(roster: [], operatives: [["id": "entry", "email": "b@site.test"]]),
            actorUserId: "admin"
        )
        return write?.ids == ["old"]
    }()

    /// `formerPeopleForEmail`: the former people on this email who still have an id nobody goes by. `operatives` nil: the
    /// entries were not read (yet).
    static func offered(
        email: String, formerPeople: [[String: Any]], roster: [[String: Any]], operatives: [[String: Any]]?
    ) -> [[String: Any]] {
        guard !formerPeople.isEmpty, leavesOutColleaguesEntries else { return [] }
        var input: [String: Any] = ["email": email, "formerPeople": formerPeople, "roster": roster]
        if let operatives { input["operatives"] = operatives }
        return CanonicalBusinessEngine.callJSON("formerPeopleForEmail", arguments: [input]) as? [[String: Any]] ?? []
    }

    /// `formerPersonLinkOfferMessage`.
    static func message(_ people: [[String: Any]]) -> String {
        CanonicalBusinessEngine.callJSON("formerPersonLinkOfferMessage", arguments: [people]) as? String
            ?? "A former person used this email before they were deleted. Link their old bookings, leave and history to this person?"
    }

    /// `formerPersonLinkWriteFields`: the ids to add to the new person's `formerUserIds`, and who wrote it. `people` nil:
    /// they could not be read (`rosterUnread`), and then nothing is linked.
    static func writeFields(
        personId: String, formerPeople: [[String: Any]], people: FormerLinkPeople?, actorUserId: String
    ) -> (ids: [String], set: [String: Any])? {
        let input: [String: Any] = [
            "person": ["id": personId], "formerPeople": formerPeople, "roster": people?.roster ?? [],
            "operatives": people?.operatives ?? [], "rosterUnread": people == nil, "actorUserId": actorUserId, "platform": "ios",
        ]
        guard let answer = CanonicalBusinessEngine.callJSON("formerPersonLinkWriteFields", arguments: [input]) as? [String: Any],
              let ids = (answer["arrayUnion"] as? [String: Any])?["formerUserIds"] as? [String], !ids.isEmpty,
              let set = answer["set"] as? [String: Any] else { return nil }
        return (ids, set)
    }

    /// `FormerPersonLinkEntry` of an `operatives` document: `id` is the document's id, the rest as stored.
    static func entry(id: String, data: [String: Any]) -> [String: Any] {
        var out: [String: Any] = ["id": id]
        for field in ["email", "linkedUserId", "userId", "uid"] {
            if let value = data[field] as? String { out[field] = value }
        }
        return out
    }
}

/// Holds what a bounded read got (`FirestoreWriteAck.run`).
private final class FormerLinkReadBox {
    var entries: [[String: Any]]?
    var roster: [[String: Any]]?
    /// `sameEmailUserIds` as stored on each account.
    var sameEmailIds: [String: [String]] = [:]

    func keep(_ id: String, _ data: [String: Any]) {
        sameEmailIds[id] = (data["sameEmailUserIds"] as? [Any] ?? []).compactMap { $0 as? String }
    }
}

extension FirebaseBackend {
    /// How long Add user waits for these reads before it goes on as if they could not be made (as the website).
    private static let formerLinkReadSeconds: Double = 10

    /// Every Operatives entry of the company from the server. Nil when they could not be read.
    func loadFormerLinkEntries(organizationId: String) async -> [[String: Any]]? {
        let box = FormerLinkReadBox()
        do {
            try await FirestoreWriteAck.run(
                timeoutSeconds: Self.formerLinkReadSeconds, timeoutError: FirestoreWriteAck.ReadTimedOut()
            ) {
                let snapshot = try await self.db.collection("organizations").document(organizationId)
                    .collection("operatives").getDocuments(source: .server)
                box.entries = snapshot.documents.map { FormerPersonLink.entry(id: $0.documentID, data: $0.data()) }
            }
        } catch {
            NSLog("FORMER_LINK_ENTRIES_NOT_READ org=%@ %@", organizationId, error.localizedDescription)
            return nil
        }
        return box.entries
    }

    /// Everybody of the company (`CompanyAccountsReader`, with the ids an account stores for others on its email) and every
    /// Operatives entry. Nil when any of it could not be read: then nothing is linked.
    func loadFormerLinkPeople(organizationId: String, email: String) async -> FormerLinkPeople? {
        guard let operatives = await loadFormerLinkEntries(organizationId: organizationId) else { return nil }
        let server = CompanyAccountsReads.server(db)
        let box = FormerLinkReadBox()
        let reads = CompanyAccountsReads(
            document: { path in
                let data = try await server.document(path)
                let parts = path.split(separator: "/")
                if let data, parts.count == 2, parts[0] == "users" { box.keep(String(parts[1]), data) }
                return data
            },
            users: { filters in
                let rows = try await server.users(filters)
                for row in rows { box.keep(row.id, row.data) }
                return rows
            },
            isRefused: server.isRefused
        )
        do {
            try await FirestoreWriteAck.run(
                timeoutSeconds: Self.formerLinkReadSeconds, timeoutError: FirestoreWriteAck.ReadTimedOut()
            ) {
                box.roster = try await CompanyAccountsReader.read(
                    organizationId: organizationId, email: email, everybody: true, personId: "", reads: reads
                ).accounts
            }
        } catch {
            NSLog("FORMER_LINK_PEOPLE_NOT_READ org=%@ %@", organizationId, error.localizedDescription)
            return nil
        }
        guard let roster = box.roster else { return nil }
        return FormerLinkPeople(
            roster: roster.map { row in
                var out = row
                out["sameEmailUserIds"] = box.sameEmailIds[row["id"] as? String ?? ""] ?? []
                return out
            },
            operatives: operatives
        )
    }

    /// The website's link write: `arrayUnion` onto the new person's `formerUserIds` (accepting the invitation copies them
    /// onto the account). False when it was not made: the person stays added, and Data health can still link them.
    func linkFormerPeople(_ write: (ids: [String], set: [String: Any]), to userId: String) async -> Bool {
        var fields = write.set
        fields["formerUserIds"] = FieldValue.arrayUnion(write.ids)
        fields["updatedAt"] = FieldValue.serverTimestamp()
        do {
            try await FirestoreWriteAck.run(timeoutSeconds: Self.formerLinkReadSeconds) {
                try await self.db.collection("users").document(userId).updateData(fields)
            }
            return true
        } catch {
            NSLog("FORMER_LINK_NOT_WRITTEN user=%@ %@", userId, error.localizedDescription)
            return false
        }
    }
}
