//
//  Rulebook+FormerPeopleWrites.swift
//  Project Planner
//
//  RULEBOOK 1.59.0 §11 "Former people on old bookings" (web `lib/stores/userStore.ts` `deleteUser`,
//  `lib/stores/operativeStore.ts` `deleteOperative`, `lib/people/formerPeople.ts` `formerPersonNeededFor`): deleting a
//  person, or an Operatives / Managers list row, who has bookings, leave, timesheets or pay history keeps one small
//  record `organizations/{orgId}/deletedPeople/{id}`, written in the batch that deletes the document. The record's shape
//  (`formerPersonRecordFields`) and when one is needed (`formerPersonRecordNeeded`) are the packed script's; Swift only
//  builds the inputs from the stored document, exactly as web does, and reads the answer.
//

import Foundation

extension CanonicalBusinessEngine {
    /// RULEBOOK 1.59.0 `DELETED_PEOPLE_COLLECTION` ("deletedPeople").
    nonisolated static var deletedPeopleCollection: String {
        constant("DELETED_PEOPLE_COLLECTION", as: String.self) ?? "deletedPeople"
    }

    /// RULEBOOK 1.59.0 `FORMER_PERSON_RECORD_SKIPPED_MESSAGE`: told to the deleter when the record could not be kept.
    nonisolated static var formerPersonRecordSkippedMessage: String {
        constant("FORMER_PERSON_RECORD_SKIPPED_MESSAGE", as: String.self)
            ?? "Deleted. Their past bookings could not keep their name, so they will show as \"Unknown person\". An admin can link them to a person in Settings → Data health."
    }

    /// RULEBOOK 1.59.0 `formerPersonRecordNeeded(counts)`: a count of nil means "could not read, may have records".
    /// When the script does not answer the record is kept (it is an optional write; a name is never lost by mistake).
    nonisolated static func formerPersonRecordNeeded(counts: [String: Int?]) -> Bool {
        var input: [String: Any] = [:]
        for (key, value) in counts { input[key] = value.map { $0 as Any } ?? NSNull() }
        return (callJSON("formerPersonRecordNeeded", arguments: [input]) as? Bool) ?? true
    }

    /// RULEBOOK 1.59.0 `formerPersonRecordFields({ person, deletedBy })` → `{ fields, serverTimestampFields }`, or nil when
    /// the id is unusable, the deleter is unknown or the script did not answer.
    nonisolated static func formerPersonRecordFields(person: [String: Any], deletedBy: String) -> [String: Any]? {
        guard let record = callJSON("formerPersonRecordFields", arguments: [["person": person, "deletedBy": deletedBy]]) as? [String: Any],
              record["fields"] is [String: Any] else { return nil }
        return record
    }

    /// Read as the rules read them (web `str`): anything that is not text is "" (a stored null is never "null").
    nonisolated private static func formerText(_ value: Any?) -> String { value as? String ?? "" }

    nonisolated private static func formerIdList(_ value: Any?) -> [String] {
        (value as? [Any])?.compactMap { $0 as? String } ?? []
    }

    /// The `FormerPersonSource` of a deleted users document, as web `deleteUser` builds it (only what the document
    /// itself carries — review of #370 M1 — so the rules can check it against that document).
    nonisolated static func formerPersonUserSource(id: String, data: [String: Any]) -> [String: Any] {
        let displayName = formerText(data["displayName"])
        let name = formerText(data["name"])
        return [
            "id": id,
            "firstName": formerText(data["firstName"]),
            "surname": formerText(data["surname"]),
            "lastName": formerText(data["lastName"]),
            "displayName": displayName.isEmpty ? NSNull() : displayName,
            "name": name.isEmpty ? NSNull() : name,
            "email": formerText(data["email"]),
            "formerUserIds": formerIdList(data["formerUserIds"]),
            "sameEmailUserIds": formerIdList(data["sameEmailUserIds"]),
        ]
    }

    /// The `FormerPersonSource` of a deleted `operatives` / `managers` row: its own names and email, and its account links
    /// (`linkedUserId`, `userId`, `uid`) as `linkedIds`, as web builds it.
    nonisolated static func formerPersonRowSource(id: String, data: [String: Any]) -> [String: Any] {
        let displayName = formerText(data["displayName"])
        let name = formerText(data["name"])
        return [
            "id": id,
            "firstName": formerText(data["firstName"]),
            "lastName": formerText(data["lastName"]),
            "surname": formerText(data["surname"]),
            "displayName": displayName.isEmpty ? NSNull() : displayName,
            "name": name.isEmpty ? NSNull() : name,
            "email": formerText(data["email"]),
            "linkedIds": [data["linkedUserId"], data["userId"], data["uid"]].map { $0 ?? NSNull() },
        ]
    }
}

/// Which `operatives` / `managers` rows a person delete removes with the person (web `lib/people/personRosterRows.ts`,
/// Data health 2 Dec, review of #490). App-level read selection only: `userDeleteWrites` still plans every write.
/// A row is the person's when its email is the person's (without case), or — when its email is blank or the person's —
/// its id or one of its account links is one of the person's ids. A linked row on someone else's email is never removed.
enum PersonRosterRows {
    private static func key(_ value: Any?) -> String {
        ((value as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func belongs(id: String, data: [String: Any], personIds: [String], email: String) -> Bool {
        let personEmail = key(email)
        let rowEmail = key(data["email"])
        if !personEmail.isEmpty && rowEmail == personEmail { return true }
        if !rowEmail.isEmpty && rowEmail != personEmail { return false }
        let ids = Set(personIds.map { key($0) }.filter { !$0.isEmpty })
        return [id, data["linkedUserId"], data["userId"], data["uid"]].contains { ids.contains(key($0)) }
    }

    /// The account link a row carries (`UserDeleteRow.userId`).
    static func link(_ data: [String: Any]) -> String {
        for value in [data["linkedUserId"], data["userId"], data["uid"]] {
            let text = ((value as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { return text }
        }
        return ""
    }

    /// Every spelling of the email to ask Firestore for (exact equality): as stored and lower case.
    static func emailQueryValues(_ emails: [String]) -> [String] {
        var out: [String] = []
        for raw in emails {
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { continue }
            for spelling in [value, value.lowercased()] where !out.contains(spelling) { out.append(spelling) }
        }
        return out
    }

    /// Stored, upper and lower case spellings of each id (stored ids keep their case; queries compare exactly).
    static func idSpellings(_ ids: [String]) -> [String] {
        var out: [String] = []
        for id in ids {
            for spelling in [id, id.uppercased(), id.lowercased()] where !spelling.isEmpty && !out.contains(spelling) {
                out.append(spelling)
            }
        }
        return out
    }
}
