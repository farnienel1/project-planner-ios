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
    /// The row's own id, the same when the press is tried again. Nil on a reminder.
    var id: UUID? = nil

    /// The row through a Firestore transaction's answer, which holds plain values only.
    var json: [String: Any] {
        ["userId": userId, "title": title, "message": message, "relatedId": relatedId ?? "", "id": id?.uuidString ?? ""]
    }

    init(userId: String, title: String, message: String, relatedId: String?, id: UUID? = nil) {
        self.userId = userId
        self.title = title
        self.message = message
        self.relatedId = relatedId
        self.id = id
    }

    /// A row of the script's `notices`. Nil without a person, a title or a message.
    init?(_ row: [String: Any]) {
        guard let userId = row["userId"] as? String, !userId.isEmpty,
              let title = row["title"] as? String, let message = row["message"] as? String else { return nil }
        let related = row["relatedId"] as? String ?? ""
        self.init(
            userId: userId, title: title, message: message, relatedId: related.isEmpty ? nil : related,
            id: (row["id"] as? String).flatMap { UUID(uuidString: $0) }
        )
    }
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

    /// `toolboxTalkAddRecipientsWrite`. `earlierTry` (1.166.0): only when an earlier try got no answer, so it may be
    /// stored: when it was first made and everyone its tries added. Whoever of them is on the talk by now is told too.
    static func addRecipients(
        issueId: String,
        addedUserIds: [String],
        sender: [String: Any],
        job: [String: Any],
        now: Date,
        earlierTry: ToolboxAddTry? = nil
    ) -> RulebookToolboxChange {
        var input = job
        input["issueId"] = issueId
        input["addedUserIds"] = addedUserIds
        input["sender"] = sender
        input["nowMs"] = (now.timeIntervalSince1970 * 1000).rounded()
        if let earlierTry { input["earlierTry"] = earlierTry.json }
        return RulebookToolboxChange(function: "toolboxTalkAddRecipientsWrite", input: RulebookJSONBox(object: input))
    }

    /// `ramsSignatureWrite` (1.184.0, P710), only for a press of "Send for signatures": a RAMS has one request. The first
    /// press makes it with `issueId`, a later one adds the people it does not hold yet. 1.188.0 (point 69): one notice for
    /// each person newly asked. `earlierTry`: as for `addRecipients`.
    static func ramsSignatures(
        issueId: String,
        ramsDocumentId: String,
        recipientUserIds: [String],
        sender: [String: Any],
        job: [String: Any],
        now: Date,
        earlierTry: ToolboxAddTry? = nil
    ) -> RulebookToolboxChange {
        var input = job
        input["issueId"] = issueId
        input["ramsDocument"] = ["id": ramsDocumentId]
        input["recipientUserIds"] = recipientUserIds
        input["sender"] = sender
        input["nowMs"] = CanonicalBusinessEngine.epochMilliseconds(now)
        if let earlierTry { input["earlierTry"] = earlierTry.json }
        return RulebookToolboxChange(function: "ramsSignatureWrite", input: RulebookJSONBox(object: input))
    }

    /// The job's part of each input.
    static func job(id: String, isSmallWorks: Bool, siteName: String, roster: [[String: Any]]) -> [String: Any] {
        ["jobId": id, "jobCollection": isSmallWorks ? "smallWorks" : "projects", "siteName": siteName, "roster": roster]
    }
}

/// Sending an issued talk to more people when no answer came back: the save may have gone through.
nonisolated struct ToolboxAddTry: Equatable, Sendable {
    /// When it was first tried.
    let at: Date
    /// Everyone its tries added.
    let userIds: [String]

    /// `earlierTry` of the script.
    var json: [String: Any] {
        ["nowMs": (at.timeIntervalSince1970 * 1000).rounded(), "addedUserIds": userIds]
    }

    /// What is kept after a try that ended with `error`: this one with the earlier ones when the connection was lost, so
    /// that nobody knows whether it was stored. A refusal is an answer: then only the earlier tries are kept.
    static func kept(_ earlier: ToolboxAddTry?, at: Date, userIds: [String], after error: Error) -> ToolboxAddTry? {
        let failure = error as NSError
        // Firestore's cancelled, unknown, deadline-exceeded, internal and unavailable.
        let lostAnswer = failure.domain == NSURLErrorDomain
            || (failure.domain == "FIRFirestoreErrorDomain" && [1, 2, 4, 13, 14].contains(failure.code))
        guard lostAnswer else { return earlier }
        let before = earlier?.userIds ?? []
        return ToolboxAddTry(at: earlier?.at ?? at, userIds: before + userIds.filter { !before.contains($0) })
    }
}

/// `ramsRecipientChoices`' answer: who can be asked to sign a RAMS.
nonisolated struct RulebookRamsRecipients: Equatable, Sendable {
    nonisolated struct Person: Equatable, Sendable {
        let userId: String
        let name: String
        let trade: String
    }

    /// "All", "Live" (booked on the job), then the trades.
    let trades: [String]
    /// The people the search and the chosen chip leave, trade by trade.
    let people: [Person]
}

/// The answer of a function that writes a talk or a RAMS request (`toolboxTalkIssueWrite`, …).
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

/// The order the website lists talks in (owner, 24 Dec): trades in its fixed order, A to Z inside each.
nonisolated struct RulebookToolboxOrder: Sendable {
    /// Trade names in order. A trade it does not name comes after these.
    var trades: [String] = []
    /// Where each talk id comes in the whole list.
    var position: [String: Int] = [:]

    /// `talks` in this order; one the rulebook does not list keeps its place after the rest.
    func sorted<Talk>(_ talks: [Talk], id: (Talk) -> String) -> [Talk] {
        let places = talks.map { position[id($0)] ?? Int.max }
        return talks.indices.sorted { first, second in
            places[first] == places[second] ? first < second : places[first] < places[second]
        }.map { talks[$0] }
    }
}

extension CanonicalBusinessEngine {
    /// `toolboxTalkPicker`'s order for the built-in talks (they are in the packed script) and the job's own `talks`.
    /// `trade` is the section a talk is listed under: one an iPhone stored says only "general" or "trade" as its category.
    nonisolated static func toolboxTalkOrder(_ talks: [(id: String, title: String, trade: String, uploaded: Bool)]) -> RulebookToolboxOrder {
        let rows = talks.map { talk -> [String: Any] in
            [
                "id": talk.id,
                "title": talk.title,
                "category": talk.trade,
                "isGeneral": talk.trade == "General",
                "trades": talk.trade == "General" ? [String]() : [talk.trade],
                "purpose": "",
                "keyPoints": [String](),
                "source": talk.uploaded ? "uploaded" : "library",
                "status": "approved",
                "version": 1,
            ]
        }
        let input: [String: Any] = ["platformTalks": [Any](), "storedTalks": rows]
        guard let answer = callJSON("toolboxTalkPicker", arguments: [input]) as? [String: Any],
              let groups = answer["groups"] as? [[String: Any]] else { return RulebookToolboxOrder() }
        var order = RulebookToolboxOrder()
        for group in groups {
            if let trade = group["category"] as? String { order.trades.append(trade) }
            for row in group["talks"] as? [[String: Any]] ?? [] {
                if let id = row["id"] as? String { order.position[id] = order.position.count }
            }
        }
        return order
    }

    /// `toolboxTalksToSign`: how many talks one person still has to sign on a job (`bannerCount`), and the id of their
    /// signature on each issued talk by issue id, the signed one when they are on it under two of their ids. Nil when the
    /// script did not answer.
    nonisolated static func toolboxTalksToSign(
        issues: [(id: String, publishAt: Date?, issuedAt: Date)],
        signatures: [(id: String, issueId: String, userId: String, status: String)],
        personIds: [String],
        now: Date,
        timeZone: String
    ) -> (count: Int, signatureIds: [String: String])? {
        let input: [String: Any] = [
            "issues": toolboxIssueRows(issues),
            "signatures": toolboxSignatureRows(signatures),
            "personIds": personIds,
            "nowMs": (now.timeIntervalSince1970 * 1000).rounded(),
            "timeZone": timeZone,
        ]
        guard let answer = callJSON("toolboxTalksToSign", arguments: [input]) as? [String: Any],
              let count = (answer["bannerCount"] as? NSNumber)?.intValue,
              let rows = answer["assigned"] as? [[String: Any]] else { return nil }
        var signatureIds: [String: String] = [:]
        for row in rows {
            if let issueId = row["issueId"] as? String { signatureIds[issueId] = row["signatureId"] as? String }
        }
        return (count: count, signatureIds: signatureIds)
    }

    /// `toolboxTalksToSign` `whenText` of one RAMS document that was sent: "Sent 14 Dec 2026", the day in `timeZone`
    /// (RULEBOOK §39). The rulebook writes it on the row of a person who signed, so it is asked for one such row. Nil when
    /// the script did not answer.
    nonisolated static func ramsSentText(issueId: String, ramsDocumentId: String, issuedAt: Date, timeZone: String) -> String? {
        let issues = toolboxIssueRows([(id: issueId, publishAt: nil, issuedAt: issuedAt)]).map { row in
            row.merging(["ramsDocumentId": ramsDocumentId]) { _, new in new }
        }
        let input: [String: Any] = [
            "issues": issues,
            "signatures": toolboxSignatureRows([(id: "row", issueId: issueId, userId: "signer", status: "signed")]),
            "personIds": ["signer"],
            "nowMs": (issuedAt.timeIntervalSince1970 * 1000).rounded(),
            "timeZone": timeZone,
        ]
        let answer = callJSON("toolboxTalksToSign", arguments: [input]) as? [String: Any]
        let text = (answer?["assigned"] as? [[String: Any]])?.first?["whenText"] as? String
        return text?.isEmpty == false ? text : nil
    }

    /// `toolboxTalkAwaitingCount`: the signatures still waited for on the job's issued talks and RAMS, never on one that is
    /// not published yet (RULEBOOK 1.188.0 §39, point 135). Nil when the script did not answer.
    nonisolated static func toolboxTalkAwaitingCount(
        issues: [(id: String, publishAt: Date?, issuedAt: Date)],
        signatures: [(id: String, issueId: String, userId: String, status: String)],
        roster: [[String: Any]],
        now: Date
    ) -> Int? {
        let input: [String: Any] = [
            "issues": toolboxIssueRows(issues), "signatures": toolboxSignatureRows(signatures), "roster": roster,
            "nowMs": (now.timeIntervalSince1970 * 1000).rounded(),
        ]
        return (callJSON("toolboxTalkAwaitingCount", arguments: [input]) as? NSNumber)?.intValue
    }

    nonisolated private static func toolboxIssueRows(_ issues: [(id: String, publishAt: Date?, issuedAt: Date)]) -> [[String: Any]] {
        issues.map { issue -> [String: Any] in
            [
                "id": issue.id,
                "publishAtMs": issue.publishAt.map { ($0.timeIntervalSince1970 * 1000).rounded() as Any } ?? NSNull(),
                "issuedAtMs": (issue.issuedAt.timeIntervalSince1970 * 1000).rounded(),
            ]
        }
    }

    nonisolated private static func toolboxSignatureRows(
        _ signatures: [(id: String, issueId: String, userId: String, status: String)]
    ) -> [[String: Any]] {
        signatures.map { ["id": $0.id, "issueId": $0.issueId, "userId": $0.userId, "status": $0.status] }
    }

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
            notices: (answer["notices"] as? [[String: Any]] ?? []).compactMap { RulebookToolboxNotice($0) }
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
            "signatures": toolboxSignatureRows(signatures),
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
            notices: notices.compactMap { RulebookToolboxNotice($0) }
        )
    }

    /// `ramsRecipientChoices` (1.184.0, P710): the people who can sign, "Live" after "All", without those already asked.
    /// Nil when the script did not answer.
    nonisolated static func ramsRecipientChoices(_ input: [String: Any]) -> RulebookRamsRecipients? {
        guard let answer = callJSON("ramsRecipientChoices", arguments: [input]) as? [String: Any],
              let trades = answer["trades"] as? [String],
              let groups = answer["groups"] as? [[String: Any]] else { return nil }
        let people = groups.flatMap { $0["people"] as? [[String: Any]] ?? [] }
        return RulebookRamsRecipients(
            trades: trades,
            people: people.compactMap { row -> RulebookRamsRecipients.Person? in
                guard let userId = row["userId"] as? String else { return nil }
                return RulebookRamsRecipients.Person(
                    userId: userId,
                    name: row["name"] as? String ?? "",
                    trade: row["trade"] as? String ?? ""
                )
            }
        )
    }

    /// `ramsSignatureRequest`: the id of the request a RAMS has already; nil when it has none.
    nonisolated static func ramsSignatureRequestId(
        _ issues: [(id: String, ramsDocumentId: String?)],
        ramsDocumentId: String
    ) -> String? {
        let rows = issues.compactMap { issue in issue.ramsDocumentId.map { ["id": issue.id, "ramsDocumentId": $0] } }
        return (callJSON("ramsSignatureRequest", arguments: [rows, ramsDocumentId]) as? [String: Any])?["id"] as? String
    }

}

/// The rulebook's answers about the people a toolbox talk goes to, kept so a redraw does not ask again. Not a rule.
enum ToolboxRecipients {
    private static let memo = RulebookAnswerMemo<String, Bool>(limit: 2048)
    private static let stillToSignMemo = RulebookAnswerMemo<[String], Int>(limit: 16)

    /// `toolboxTalkAwaitingCount`: how many signatures are still waited for on what has been issued.
    static func stillToSign(_ signatures: [HSToolboxSignature], issues: [HSToolboxIssue], users: [AppUser], now: Date = Date()) -> Int {
        let unsigned = signatures.filter { $0.status == .pending }.count
        guard unsigned > 0 else { return 0 }
        // Asked again at least every minute: a scheduled talk may have been published since.
        let key: [String] = ["\(Int(now.timeIntervalSince1970 / 60))"]
            + issues.map { "\($0.id)|\($0.publishAt?.timeIntervalSince1970 ?? 0)" }
            + signatures.map { "\($0.issueId)|\($0.userId)|\($0.status.rawValue)" }
            + users.map { ([$0.id, $0.email] + $0.formerUserIds + $0.sameEmailUserIds).joined(separator: "|") }
        return stillToSignMemo.value(for: key) {
            CanonicalBusinessEngine.toolboxTalkAwaitingCount(
                issues: issues.map { (id: $0.id, publishAt: $0.publishAt, issuedAt: $0.issuedAt) },
                signatures: signatures.map { (id: $0.id, issueId: $0.issueId, userId: $0.userId, status: $0.status.rawValue) },
                roster: RulebookPeople.roster(users),
                now: now
            )
        } ?? unsigned
    }

    /// `toolboxTalkRecipientEligible`: never somebody who has not finished signing up (owner, 24 Dec) or has no app login
    /// (owner, 7 Nov); neither could sign. Listed when the script does not answer.
    static func canBeSentATalk(_ user: AppUser) -> Bool {
        let row = personRow(user)
        guard let data = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]),
              let key = String(data: data, encoding: .utf8) else { return true }
        return memo.value(for: key) {
            CanonicalBusinessEngine.callJSON("toolboxTalkRecipientEligible", arguments: [row]) as? Bool
        } ?? true
    }

    private static func personRow(_ user: AppUser) -> [String: Any] {
        var row = BookablePeople.row(user).merging(RulebookPeople.person(user)) { _, person in person }
        // As stored, by name: `operative` alone is enough, without the "operative mode" permission.
        row["role"] = user.role.rawValue
        // A person with no access level at all reads as manager level (RULEBOOK §11, 1.23.1), so they stay listed.
        if user.rosterListKind == .managers { row["manager"] = true }
        return row
    }

    // MARK: A RAMS to be signed

    private static let ramsMemo = RulebookAnswerMemo<String, RulebookRamsRecipients>(limit: 16)

    /// Who is booked on the job, for `ramsChoices`.
    static func ramsJob(
        id: UUID,
        bookings: [Booking],
        managerSiteBookings: [ManagerSiteBooking],
        operatives: [Operative],
        managers: [Manager]
    ) -> RulebookJSONBox {
        let jobId = id.uuidString
        return RulebookJSONBox(object: [
            "jobId": jobId,
            "bookings": bookings.filter { $0.projectId == id }.map { booking -> [String: Any] in
                ["projectId": jobId, "operativeId": booking.storedOperativeId, "status": booking.status.rawValue]
            },
            "managerSiteBookings": managerSiteBookings.filter { $0.locationId == id }.map { booking -> [String: Any] in
                ["locationId": jobId, "locationType": booking.locationType.rawValue, "userId": booking.userId]
            },
            "operatives": operatives.map { ["id": $0.documentId, "email": $0.email] as [String: Any] },
            "managers": managers.map { ["id": $0.id.uuidString, "email": $0.email] as [String: Any] },
        ])
    }

    /// `ramsRecipientChoices` for the "Send RAMS for signatures" list. Empty when the script does not answer.
    static func ramsChoices(
        users: [AppUser],
        job: RulebookJSONBox,
        alreadySentUserIds: Set<String>,
        search: String,
        trade: String
    ) -> RulebookRamsRecipients {
        var input = job.object
        input["users"] = users.map { user -> [String: Any] in
            var row = personRow(user)
            row["tradeTypePreset"] = RulebookJSON.orNull(user.tradeTypePreset)
            row["tradeTypeCustom"] = RulebookJSON.orNull(user.tradeTypeCustom)
            return row
        }
        input["alreadySentUserIds"] = alreadySentUserIds.sorted()
        input["search"] = search
        input["trade"] = trade
        let none = RulebookRamsRecipients(trades: ["All", "Live"], people: [])
        guard let data = try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys]),
              let key = String(data: data, encoding: .utf8) else { return none }
        return ramsMemo.value(for: key) { CanonicalBusinessEngine.ramsRecipientChoices(input) } ?? none
    }
}
