import FirebaseFirestore
import Foundation

// RULEBOOK 1.155.0 §23 "Saving a job's deadlines": `deadlineListSavePlan` lays one person's change over the list as it
// is stored now, and `deadlineItemWriteFields` is the row both apps store. Swift only changes the shape: dates to
// milliseconds on the way in, Firestore timestamps on the way out.

/// `deadlineListSavePlan`'s answer.
nonisolated struct RulebookDeadlineSavePlan {
    /// False: the list is already as wanted, or everything was refused; write nothing.
    let changed: Bool
    /// The whole `items` list to store, in Firestore values. A row nobody touched is the stored value itself.
    let items: [Any]
    /// "Not saved — changed or deleted on another device: …", nil when everything was applied.
    let message: String?
    /// The document's other fields, written with `items` as a merge.
    let set: [String: Any]
}

extension CanonicalBusinessEngine {
    /// `stored` is the document's `items` read in the same transaction. `base` is what the person had open (nil only
    /// for an entry an older build queued without it) and `next` what they want, both as `DLDeadline.saveDocument`.
    /// `loaded` is the stored rows `base` was read from. Nil when the script did not answer: nothing may be written.
    nonisolated static func deadlineListSavePlan(
        projectId: String,
        stored: [Any],
        base: [[String: Any]]?,
        next: [[String: Any]],
        loaded: [Any]? = nil,
        addOnly: Bool = false
    ) -> RulebookDeadlineSavePlan? {
        let input: [String: Any] = [
            "projectId": projectId,
            "stored": FirebaseBackend.firestoreJSON(stored),
            "base": base.map { $0 as Any } ?? NSNull(),
            "next": next,
            "loaded": loaded.map { FirebaseBackend.firestoreJSON($0) } ?? NSNull(),
            "addOnly": addOnly,
        ]
        guard let answer = callJSON("deadlineListSavePlan", arguments: [input]) as? [String: Any],
              let rows = answer["rows"] as? [[String: Any]] else { return nil }
        var items: [Any] = []
        for row in rows {
            if (row["source"] as? String) == "stored" {
                guard let index = (row["index"] as? NSNumber)?.intValue, stored.indices.contains(index) else { return nil }
                items.append(stored[index])
            } else {
                guard let item = row["item"] as? [String: Any] else { return nil }
                items.append(deadlineRowWithTimestamps(item, fields: row["timestampFields"] as? [String] ?? []))
            }
        }
        return RulebookDeadlineSavePlan(
            changed: (answer["changed"] as? NSNumber)?.boolValue ?? false,
            items: items,
            message: answer["message"] as? String,
            set: answer["set"] as? [String: Any] ?? [:]
        )
    }

    /// `deadlineItemWriteFields(deadline)`: one deadline as both apps store it, in Firestore values.
    nonisolated static func deadlineItemWriteFields(_ document: [String: Any]) -> [String: Any]? {
        guard let write = callJSON("deadlineItemWriteFields", arguments: [document]) as? [String: Any],
              let item = write["item"] as? [String: Any] else { return nil }
        return deadlineRowWithTimestamps(item, fields: write["timestampFields"] as? [String] ?? [])
    }

    /// `deadlineFormSave(...)`: why the New / Edit deadline form can't be saved ("The due date is before the start
    /// date."), nil when it can. `existing` is the deadline opened, as `DLDeadline.saveDocument`; nil for a new one.
    nonisolated static func deadlineFormError(
        existing: [String: Any]?,
        title: String,
        startDayKey: String?,
        dueDayKey: String?
    ) -> String? {
        let form: [String: Any] = [
            "title": title,
            "startDayKey": startDayKey.map { $0 as Any } ?? NSNull(),
            "dueDayKey": dueDayKey.map { $0 as Any } ?? NSNull(),
        ]
        let input: [String: Any] = [
            "existing": existing.map { $0 as Any } ?? NSNull(),
            "form": form,
            "context": ["id": "", "projectId": "", "contextKind": "Project", "userId": ""],
            "by": ["author": "", "atMs": 0] as [String: Any],
            "timeZone": OrganizationRulebookContext.timeZoneIdentifier,
        ]
        guard let answer = callJSON("deadlineFormSave", arguments: [input]) as? [String: Any] else { return nil }
        return answer["message"] as? String
    }

    /// `fields` name the epoch-millisecond values to store as timestamps: `due`, `history.0.at`.
    nonisolated private static func deadlineRowWithTimestamps(_ item: [String: Any], fields: [String]) -> [String: Any] {
        var row: Any = item
        for field in fields {
            row = settingTimestamp(in: row, path: field.split(separator: ".").map(String.init))
        }
        return row as? [String: Any] ?? item
    }

    nonisolated private static func settingTimestamp(in value: Any, path: [String]) -> Any {
        guard let key = path.first else { return exactTimestamp(value) ?? value }
        let rest = Array(path.dropFirst())
        if var map = value as? [String: Any], let inner = map[key] {
            map[key] = settingTimestamp(in: inner, path: rest)
            return map
        }
        if var list = value as? [Any], let index = Int(key), list.indices.contains(index) {
            list[index] = settingTimestamp(in: list[index], path: rest)
            return list
        }
        return value
    }

    /// The exact millisecond. `Timestamp(date:)` cuts the fraction short, so about half of all values read back one
    /// millisecond early, and a person's own second change would look like somebody else's.
    nonisolated private static func exactTimestamp(_ value: Any) -> Timestamp? {
        guard let number = value as? NSNumber, number.doubleValue.isFinite else { return nil }
        let ms = Int64(number.doubleValue.rounded())
        var seconds = ms / 1000
        var rest = ms % 1000
        if rest < 0 {
            seconds -= 1
            rest += 1000
        }
        return Timestamp(seconds: seconds, nanoseconds: Int32(rest * 1_000_000))
    }
}

extension DLDeadline {
    /// This deadline as `parseDeadlineItem` gives it, for `deadlineListSavePlan`.
    var saveDocument: [String: Any] {
        func ms(_ date: Date?) -> Any { date.map { ($0.timeIntervalSince1970 * 1000).rounded() as Any } ?? NSNull() }
        func text(_ value: String?) -> Any { value.map { $0 as Any } ?? NSNull() }
        var document: [String: Any] = [:]
        document["id"] = WorkDocumentKeys.storedId(for: id)
        document["title"] = title
        document["location"] = text(floors.first)
        document["locations"] = floors
        document["trade"] = text(trade)
        document["detail"] = text(detail)
        document["startMs"] = ms(start)
        document["dueMs"] = ms(due)
        document["completedAtMs"] = ms(completedAt)
        document["assignees"] = assignees
        document["assigneeUserIds"] = assigneeUserIds
        document["company"] = text(company)
        document["status"] = status.rawValue
        document["progress"] = progress
        document["isCritical"] = isCritical
        document["dependsOn"] = dependsOn.map { WorkDocumentKeys.storedId(for: $0) }
        document["blockedReason"] = text(blockedReason)
        document["reminderDaysBefore"] = reminderDaysBefore.map { $0 as Any } ?? NSNull()
        document["originalDueMs"] = ms(originalDue)
        document["contextKind"] = contextKind
        document["projectId"] = projectId.map { WorkDocumentKeys.storedId(for: $0) } ?? ""
        document["createdByUserId"] = createdByUserId
        document["fileURL"] = text(fileURL)
        document["fileName"] = text(fileName)
        document["siteAuditId"] = text(siteAuditId.map { WorkDocumentKeys.storedId(for: $0) })
        document["siteAuditTitle"] = text(siteAuditTitle)
        document["history"] = history.map(\.saveDocument)
        return document
    }
}

extension DLChange {
    /// One history line as `parseDeadlineItem` gives it.
    var saveDocument: [String: Any] {
        func ms(_ date: Date?) -> Any { date.map { ($0.timeIntervalSince1970 * 1000).rounded() as Any } ?? NSNull() }
        var line: [String: Any] = [:]
        line["id"] = WorkDocumentKeys.storedId(for: id)
        line["atMs"] = ms(at)
        line["author"] = author
        switch kind {
        case .created(let due):
            line["type"] = "created"
            line["dueMs"] = ms(due)
        case .rescheduled(let from, let to, let reason):
            line["type"] = "rescheduled"
            line["fromMs"] = ms(from)
            line["toMs"] = ms(to)
            line["reason"] = reason
        case .progress(let percent):
            line["type"] = "progress"
            line["progress"] = percent
        case .status(let status):
            line["type"] = "status"
            line["status"] = status.rawValue
        case .note(let text):
            line["type"] = "note"
            line["note"] = text
        case .completed(let on):
            line["type"] = "completed"
            line["completedOnMs"] = ms(on)
        case .assigned(let who):
            line["type"] = "assigned"
            line["assignedTo"] = who
        case .fileAttached(let name):
            line["type"] = "fileAttached"
            line["name"] = name
        case .siteAuditAttached(let name):
            line["type"] = "siteAuditAttached"
            line["name"] = name
        }
        return line
    }
}

extension DLDeadline {
    /// What a form changed (`opened` to this copy), on the person's own newer copy of the deadline.
    func changes(since opened: DLDeadline, on newer: DLDeadline) -> DLDeadline {
        var out = newer
        func carry<Value: Equatable>(_ field: WritableKeyPath<DLDeadline, Value>) {
            if self[keyPath: field] != opened[keyPath: field] { out[keyPath: field] = self[keyPath: field] }
        }
        carry(\.title)
        carry(\.location)
        carry(\.locations)
        carry(\.trade)
        carry(\.detail)
        carry(\.start)
        carry(\.due)
        carry(\.completedAt)
        carry(\.assignees)
        carry(\.assigneeUserIds)
        carry(\.company)
        carry(\.status)
        carry(\.progress)
        carry(\.isCritical)
        carry(\.dependsOn)
        carry(\.blockedReason)
        carry(\.reminderDaysBefore)
        carry(\.originalDue)
        carry(\.contextKind)
        carry(\.projectId)
        carry(\.createdByUserId)
        carry(\.fileURL)
        carry(\.fileName)
        carry(\.siteAuditId)
        carry(\.siteAuditTitle)
        out.history = history.filter { !opened.history.contains($0) } + newer.history
        return out
    }
}

/// One person's own changes on a job's deadlines screen, from one copy to the next.
struct DeadlineOwnEdits {
    /// Not known to be saved: the changed copy, and the copy it was made on.
    private var madeOn: [DLDeadline: DLDeadline] = [:]
    /// A copy, and what this person changed it to.
    private var newer: [DLDeadline: DLDeadline] = [:]
    /// Deadlines this person added that are not known to be stored.
    private var added: Set<UUID> = []

    mutating func made(_ edit: DLDeadlineEdit) {
        guard let from = edit.from else {
            added.insert(edit.to.id)
            return
        }
        guard from != edit.to else { return }
        madeOn[edit.to] = from
        newer[from] = edit.to
        newer[edit.to] = nil
    }

    /// `stored` is the deadline as read back after the save.
    mutating func saved(_ edit: DLDeadlineEdit, as stored: DLDeadline?) {
        added.remove(edit.to.id)
        madeOn[edit.to] = nil
        if let stored, stored != edit.to, newer[edit.to] == nil {
            newer[edit.to] = stored
            newer[stored] = nil
        }
    }

    /// The person is told it was not saved and the screen goes back, so no form may bring it along later: nor the
    /// unsaved changes it was made on. A later change made on top of this one carries it, so the way to that one stays.
    mutating func notSaved(_ edit: DLDeadlineEdit) {
        guard newer[edit.to] == nil else { return }
        var to = edit.to
        var from = edit.from
        while let copy = from, newer[copy] == to {
            newer[copy] = nil
            to = copy
            from = madeOn[copy]
        }
    }

    /// The deadlines as read back from the server: these are stored, so one that is gone later was deleted.
    mutating func readBack(_ stored: [DLDeadline]) {
        added.subtract(stored.map(\.id))
    }

    /// The copy a change was made on, then the copies of the person's own unsaved changes that led to it: when a first
    /// press did not save, the second is compared with the copy before both. Nil comes last when the deadline may never
    /// have been stored, so it is added. Empty for a new deadline.
    func opened(by edit: DLDeadlineEdit) -> [DLDeadline?] {
        var copies: [DLDeadline?] = []
        var next = edit.from
        while let copy = next, copies.count < 20 {
            copies.append(copy)
            next = madeOn[copy]
        }
        if !copies.isEmpty, added.contains(edit.to.id) { copies.append(nil) }
        return copies
    }

    /// What `next` is compared with: `opened` (for a new deadline: not stored, nil), and only then what the same form sent
    /// before and nobody answered for, as one of those may be the stored copy. Never one that is `next` itself: compared
    /// with that nothing was changed, so the form would close as saved while nothing is stored.
    static func withUnanswered(_ earlier: [DLDeadline], opened: [DLDeadline?], next: DLDeadline) -> [DLDeadline?] {
        let sent: [DLDeadline?] = earlier.filter { !($0.saveDocument as NSDictionary).isEqual(to: next.saveDocument) }
        guard !sent.isEmpty else { return opened }
        let first: [DLDeadline?] = opened.isEmpty ? [nil] : opened
        return first + sent
    }

    /// The person's own newest copy of what a form opened; the same copy when they changed nothing since.
    func newest(of opened: DLDeadline) -> DLDeadline {
        var copy = opened
        var seen: Set<DLDeadline> = [opened]
        while let next = newer[copy], seen.insert(next).inserted { copy = next }
        return copy
    }
}
