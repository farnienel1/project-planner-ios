import FirebaseFirestore
import Foundation

// RULEBOOK 1.152.0, 1.162.0 §39 "Toolbox talks". Swift passes the job's talks, issues and signatures to the rulebook
// and shows or saves its answer.

/// One inbox row a toolbox talk write gives (`hs_toolbox_reminder`, `toolbox_talk_issued`).
nonisolated struct RulebookToolboxNotice {
    let userId: String
    let title: String
    let message: String
    let relatedId: String?
}

/// `toolboxTalkReminder`'s answer.
nonisolated struct RulebookToolboxReminder {
    /// The people still to sign, as stored on their rows. The sender's own unsigned row is one of them.
    let pendingUserIds: [String]
    /// Values to write at their own field paths inside each person's `signatureRecords` entry. Never the whole entry,
    /// its status, read mark, signature or time, so somebody who has just signed stays signed.
    let fieldWrites: [(path: [String], value: Any)]
    /// The same rows, for one `arrayUnion` onto `signatures`.
    let arrayRows: [[String: Any]]
    let notices: [RulebookToolboxNotice]
}

/// One press that issues a talk or sends an issued one to more people: the rulebook function that plans it and what it is
/// given. The stored document is added inside the transaction (`toolboxTalkWrite`).
nonisolated struct RulebookToolboxChange: Sendable {
    let function: String
    let input: RulebookJSONBox

    /// `toolboxTalkIssueWrite`. `talk`: the chosen talk as a job stores it.
    static func issue(
        issueId: String,
        talk: [String: Any],
        weekCommencing: Date,
        recipientUserIds: [String],
        issuer: [String: Any],
        job: [String: Any],
        now: Date,
        timeZone: String
    ) -> RulebookToolboxChange {
        var input = job
        input["issueId"] = issueId
        input["talk"] = CanonicalBusinessEngine.peopleDocumentJSON(talk)
        input["weekCommencing"] = (weekCommencing.timeIntervalSince1970 * 1000).rounded()
        input["recipientUserIds"] = recipientUserIds
        input["issuer"] = issuer
        input["nowMs"] = (now.timeIntervalSince1970 * 1000).rounded()
        input["timeZone"] = timeZone
        return RulebookToolboxChange(function: "toolboxTalkIssueWrite", input: RulebookJSONBox(object: input))
    }

    /// `toolboxTalkAddRecipientsWrite`.
    static func addRecipients(
        issueId: String,
        addedUserIds: [String],
        sender: [String: Any],
        job: [String: Any],
        now: Date
    ) -> RulebookToolboxChange {
        var input = job
        input["issueId"] = issueId
        input["addedUserIds"] = addedUserIds
        input["sender"] = sender
        input["nowMs"] = (now.timeIntervalSince1970 * 1000).rounded()
        return RulebookToolboxChange(function: "toolboxTalkAddRecipientsWrite", input: RulebookJSONBox(object: input))
    }

    /// The job's part of either input.
    static func job(id: String, isSmallWorks: Bool, siteName: String, roster: [[String: Any]]) -> [String: Any] {
        ["jobId": id, "jobCollection": isSmallWorks ? "smallWorks" : "projects", "siteName": siteName, "roster": roster]
    }
}

/// `toolboxTalkIssueWrite` / `toolboxTalkAddRecipientsWrite`'s answer.
nonisolated struct RulebookToolboxWrite {
    /// False: there is nothing to save (nobody new, or refused).
    let writes: Bool
    /// The fields to write, every time as a Firestore time.
    let set: [String: Any]
    let deleteKeys: [String]
    /// Why nothing may be written (`missingIssue`, …) and the words for the person.
    let refusal: String?
    let message: String?
    let notices: [RulebookToolboxNotice]
}

extension CanonicalBusinessEngine {
    /// What one press writes, from the job's Health & Safety document as it is stored now (nil: none yet). Nil when the
    /// script did not answer: write nothing.
    nonisolated static func toolboxTalkWrite(_ change: RulebookToolboxChange, stored: [String: Any]?) -> RulebookToolboxWrite? {
        let storedJSON: Any = stored.map { peopleDocumentJSON($0) as Any } ?? NSNull()
        var input = change.input.object
        input["stored"] = storedJSON
        guard let answer = callJSON(change.function, arguments: [input]) as? [String: Any],
              let action = answer["action"] as? String,
              let update = answer["update"] as? [String: Any] else { return nil }
        let instants = Set(answer["timestampFields"] as? [String] ?? [])
        var set: [String: Any] = [:]
        for (key, value) in update { set[key] = toolboxValue(value, path: key, instants: instants) }
        return RulebookToolboxWrite(
            writes: action == "create" || action == "update",
            set: set,
            deleteKeys: answer["deleteKeys"] as? [String] ?? [],
            refusal: answer["refusal"] as? String,
            message: answer["message"] as? String,
            notices: (answer["notices"] as? [[String: Any]] ?? []).compactMap { toolboxNotice($0) }
        )
    }

    /// `value` with each instant named in `instants` ("issues.0.issuedAt") as a Firestore time; a stored one keeps its
    /// exact seconds and nanoseconds.
    nonisolated private static func toolboxValue(_ value: Any, path: String, instants: Set<String>) -> Any {
        if instants.contains(path) {
            return ScriptFirestoreValue.timestamp(ms: value) ?? ScriptFirestoreValue.native(value)
        }
        if let map = value as? [String: Any] {
            var out: [String: Any] = [:]
            for (key, entry) in map { out[key] = toolboxValue(entry, path: "\(path).\(key)", instants: instants) }
            return out
        }
        if let list = value as? [Any] {
            return list.enumerated().map { toolboxValue($0.element, path: "\(path).\($0.offset)", instants: instants) }
        }
        return value
    }

    /// `toolboxReminderTalkTitle`: the talk's stored title, else the RAMS document's, else "H&S sign-off".
    nonisolated static func toolboxReminderTalkTitle(
        talkId: String,
        ramsDocumentId: String?,
        talks: [(id: String, title: String)],
        ramsDocuments: [(id: String, title: String)]
    ) -> String? {
        let issue: [String: Any] = ["talkId": talkId, "ramsDocumentId": ramsDocumentId.map { $0 as Any } ?? NSNull()]
        let input: [String: Any] = [
            "issue": issue,
            "talks": talks.map { ["id": $0.id, "title": $0.title] },
            "ramsDocuments": ramsDocuments.map { ["id": $0.id, "title": $0.title] },
        ]
        return callJSON("toolboxReminderTalkTitle", arguments: [input]) as? String
    }

    /// `toolboxTalkReminder`: who is still to sign one issued talk, the stamps to save and the notices to send, in the
    /// phone's words. Nobody is pending for a scheduled talk. Nil when the script did not answer: write nothing.
    nonisolated static func toolboxTalkReminder(
        issueId: String,
        publishAt: Date?,
        signatures: [(id: String, issueId: String, userId: String, status: String)],
        talkTitle: String,
        sender: Any,
        roster: [[String: Any]],
        jobId: String,
        isSmallWorks: Bool,
        now: Date
    ) -> RulebookToolboxReminder? {
        let issue: [String: Any] = [
            "id": issueId,
            "publishAtMs": publishAt.map { ($0.timeIntervalSince1970 * 1000).rounded() as Any } ?? NSNull(),
        ]
        let input: [String: Any] = [
            "issue": issue,
            "signatures": signatures.map { ["id": $0.id, "issueId": $0.issueId, "userId": $0.userId, "status": $0.status] },
            "talkTitle": talkTitle,
            "sender": sender,
            "roster": roster,
            "jobId": jobId,
            "jobCollection": isSmallWorks ? "smallWorks" : "projects",
            "nowMs": (now.timeIntervalSince1970 * 1000).rounded(),
        ]
        guard let answer = callJSON("toolboxTalkReminder", arguments: [input]) as? [String: Any],
              let pendingUserIds = answer["pendingUserIds"] as? [String],
              let fieldWrites = answer["fieldWrites"] as? [[String: Any]],
              let arrayRows = answer["arrayRows"] as? [[String: Any]],
              let notices = answer["notices"] as? [[String: Any]] else { return nil }
        let instants = Set(answer["timestampFields"] as? [String] ?? [])
        func native(_ value: Any, field: String?) -> Any {
            guard let field, instants.contains(field) else { return value }
            return ScriptFirestoreValue.timestamp(ms: value) ?? value
        }
        var writes: [(path: [String], value: Any)] = []
        for write in fieldWrites {
            guard let path = write["fieldPath"] as? [String], path.count == 3, let value = write["value"] else { return nil }
            writes.append((path: path, value: native(value, field: path.last)))
        }
        return RulebookToolboxReminder(
            pendingUserIds: pendingUserIds,
            fieldWrites: writes,
            arrayRows: arrayRows.map { row in
                var out = row
                for (key, value) in row { out[key] = native(value, field: key) }
                return out
            },
            notices: notices.compactMap { toolboxNotice($0) }
        )
    }

    nonisolated private static func toolboxNotice(_ row: [String: Any]) -> RulebookToolboxNotice? {
        guard let userId = row["userId"] as? String, !userId.isEmpty,
              let title = row["title"] as? String, let message = row["message"] as? String else { return nil }
        return RulebookToolboxNotice(userId: userId, title: title, message: message, relatedId: row["relatedId"] as? String)
    }
}
