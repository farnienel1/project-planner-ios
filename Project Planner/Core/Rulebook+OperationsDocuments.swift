//
//  Rulebook+OperationsDocuments.swift
//  Project Planner
//
//  Rulebook 1.8.0 (docs/RULEBOOK.md §1 "Document readers", "Partial writes only" and "Job keys", §5, §13): the
//  operations and record collections — `materials`, `materialCatalogue`, `materialSendRecords`, `wholesalers`,
//  `siteAudits`, `tasks`, `settings/jobTypes`, `settings/tradeTypeInventory`, `operativeProfiles`, health & safety
//  settings documents, variations, inbox `notifications` and `warningResolutions` — are read only through the packed
//  script's readers (web `lib/canonical/operationsDocuments.ts`, `recordsDocuments.ts`) and saved only with its
//  partial-write helpers. Ids keep their stored case; a row stored without an id gets the script's derived id.
//  Nothing is decided here: Swift converts Firestore values to JSON, calls the script and reads its answer
//  (`CanonicalDocumentRow`, `CanonicalDocumentWrite`, 1.6.0).
//

import Foundation
import FirebaseFirestore

/// `healthSafetySignatureWriteFields` result: one signer's entry written with a field path
/// (`['signatureRecords', key]`) plus an `arrayUnion` of the same row onto `signatures`, in one `update`.
nonisolated struct CanonicalHealthSafetySignatureWrite {
    let fieldPath: [String]
    let value: [String: Any]
    let arrayRow: [String: Any]

    init?(_ raw: Any?) {
        guard let row = raw as? [String: Any],
              let path = row["fieldPath"] as? [Any],
              let value = row["value"] as? [String: Any],
              let arrayRow = row["arrayRow"] as? [String: Any] else { return nil }
        fieldPath = path.compactMap { $0 as? String }
        self.value = value
        self.arrayRow = arrayRow
        guard fieldPath.count == 2 else { return nil }
    }
}

/// One `warningResolutionWriteFields` / `warningResolutionMigrationWrites` row: the document id and its fields.
nonisolated struct CanonicalWarningResolutionWrite {
    let documentId: String
    let fields: [String: Any]

    init?(_ raw: Any?) {
        guard let row = raw as? [String: Any],
              let documentId = row["documentId"] as? String, !documentId.isEmpty,
              let fields = row["fields"] as? [String: Any] else { return nil }
        self.documentId = documentId
        self.fields = fields
    }
}

/// Stored job keys (RULEBOOK 1.8.0 §1 "Job keys"): job-scoped records store the job's document id as stored.
nonisolated enum JobKeys {
    /// The job's stored document id for an in-app job UUID (`Project.documentId` when the job was read).
    static func storedJobId(for projectId: UUID) -> String {
        WorkDocumentKeys.storedId(for: projectId)
    }

    /// Values a `projectId` filter must match: the stored id, and the upper-case UUID older iOS builds wrote when it
    /// differs (so lines saved before 1.8.0 on a lower-case job are still found).
    static func queryValues(for projectId: UUID) -> [String] {
        let stored = storedJobId(for: projectId)
        return stored == projectId.uuidString ? [stored] : [stored, projectId.uuidString]
    }

    /// A stored id as an in-app UUID, remembering its stored spelling.
    static func inAppId(_ raw: String) -> UUID {
        WorkDocumentKeys.inAppId(for: raw)
    }
}

/// Script JSON back to Firestore values: a `{ seconds, nanoseconds }` map (what `FirebaseBackend.firestoreJSON` makes
/// of a Timestamp) becomes a `Timestamp` again; maps and lists are converted recursively; `NSNull` stays.
nonisolated enum ScriptFirestoreValue {
    static func native(_ value: Any) -> Any {
        if let map = value as? [String: Any] {
            if map.count == 2,
               let seconds = (map["seconds"] as? NSNumber)?.int64Value,
               let nanos = (map["nanoseconds"] as? NSNumber)?.int32Value {
                return Timestamp(seconds: seconds, nanoseconds: nanos)
            }
            return map.mapValues { native($0) }
        }
        if let list = value as? [Any] {
            return list.map { native($0) }
        }
        return value
    }

    /// Epoch milliseconds as a Timestamp (what a script `…Ms` / `date` instant field stores). Whole seconds and whole
    /// milliseconds, never through `Date`: .123 s would be stored as 122,999,906 ns, which the script reads back as
    /// 122 ms, so a time would move back 1 ms at a save. Nil outside the years 1 to 9999, which Firestore refuses.
    static func timestamp(ms value: Any?) -> Timestamp? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let ms = number.doubleValue.rounded()
        guard ms.isFinite, ms >= -62_135_596_800_000, ms <= 253_402_300_799_999 else { return nil }
        let seconds = (ms / 1000).rounded(.down)
        return Timestamp(seconds: Int64(seconds), nanoseconds: Int32(ms - seconds * 1000) * 1_000_000)
    }
}

extension CanonicalBusinessEngine {
    private nonisolated static func opsRow(_ function: String, _ arguments: [Any]) -> CanonicalDocumentRow? {
        CanonicalDocumentRow(callJSON(function, arguments: arguments))
    }

    private nonisolated static func zoneOptions(_ timeZone: String) -> [String: Any] {
        ["timeZone": timeZone]
    }

    // MARK: Shared

    /// `organizationDayStartMs(dayKey, timeZone)` as a `Date`: organisation-zone midnight of a day key.
    nonisolated static func organizationDayStart(
        _ dayKey: String,
        timeZone: String = OrganizationRulebookContext.timeZoneIdentifier
    ) -> Date? {
        guard let ms = (callJSON("organizationDayStartMs", arguments: [dayKey, timeZone]) as? NSNumber)?.doubleValue else { return nil }
        return Date(timeIntervalSince1970: ms / 1000)
    }

    /// `storedJobIdForKey(key, jobIds)`: the stored job id a key names, compared without case.
    nonisolated static func storedJobIdForKey(_ key: String, jobIds: [String]) -> String? {
        callJSON("storedJobIdForKey", arguments: [key, jobIds]) as? String
    }

    /// `deadlineAssignedProjectIds(data, personIds, jobIds)`: keys mapped back to stored job ids (1.8.0).
    nonisolated static func deadlineAssignedProjectIds(_ data: [String: Any], personIds: [String], jobIds: [String]) -> [String]? {
        guard let rows = callJSON("deadlineAssignedProjectIds", arguments: [peopleDocumentJSON(data), personIds, jobIds]) as? [Any] else { return nil }
        return rows.compactMap { $0 as? String }
    }

    /// `mergeStoredRows(stored, next)`: each next row laid over its stored row by id, unknown keys kept.
    nonisolated static func mergeStoredRows(stored: Any?, next: [[String: Any]]) -> [[String: Any]]? {
        let storedJSON: Any = stored.map { FirebaseBackend.firestoreJSON($0) } ?? NSNull()
        let nextJSON = next.map { peopleDocumentJSON($0) }
        return callJSON("mergeStoredRows", arguments: [storedJSON, nextJSON]) as? [[String: Any]]
    }

    // MARK: Materials

    /// `parseMaterialLineDocument(docId, data, { timeZone })`. Nil without an id, a job id or a name.
    nonisolated static func parseMaterialLineDocument(
        documentId: String,
        data: [String: Any],
        timeZone: String = OrganizationRulebookContext.timeZoneIdentifier
    ) -> CanonicalDocumentRow? {
        opsRow("parseMaterialLineDocument", [documentId, peopleDocumentJSON(data), zoneOptions(timeZone)])
    }

    /// `materialLineFields(input, timeZone)`: the stored shape of a line (`date` as organisation-zone midnight ms).
    nonisolated static func materialLineFields(
        _ input: [String: Any],
        timeZone: String = OrganizationRulebookContext.timeZoneIdentifier
    ) -> [String: Any]? {
        callJSON("materialLineFields", arguments: [peopleDocumentJSON(input), timeZone]) as? [String: Any]
    }

    /// `materialSendStatusWriteFields(currentStatus, requestType)`: `{ status, lastSentRequestType }`.
    nonisolated static func materialSendStatusWriteFields(currentStatus: String, requestType: String) -> (status: String, lastSentRequestType: String)? {
        guard let row = callJSON("materialSendStatusWriteFields", arguments: [currentStatus, requestType]) as? [String: Any],
              let status = row["status"] as? String,
              let type = row["lastSentRequestType"] as? String else { return nil }
        return (status, type)
    }

    /// RULEBOOK 1.58.0 §28 `materialBrandStored(brand)`: the brand as the app holds and saves it — trimmed, '' for none
    /// (a blank brand, or the legacy placeholder "Custom" in any case). Never rewrites what is stored. When the script
    /// does not answer, the trimmed value as given.
    nonisolated static func materialBrandStored(_ brand: String?) -> String {
        if let value = callJSON("materialBrandStored", arguments: [brand ?? ""]) as? String { return value }
        return (brand ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// RULEBOOK 1.58.0 §28 `materialBrandText(brand)`: the brand shown in a brand slot (catalogue list, pickers, the
    /// email's Manufacturer) — "N/A" (`MATERIAL_BRAND_MISSING_TEXT`) when there is none.
    nonisolated static func materialBrandText(_ brand: String?) -> String {
        if let value = callJSON("materialBrandText", arguments: [brand ?? ""]) as? String { return value }
        let stored = (brand ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return stored.isEmpty ? (constant("MATERIAL_BRAND_MISSING_TEXT", as: String.self) ?? "") : stored
    }

    /// `parseMaterialCatalogueDocument(docId, data)`. Nil without an id or a name. RULEBOOK 1.58.0: a missing or
    /// "Custom" brand reads '' (shown "N/A" with `materialBrandText`).
    nonisolated static func parseMaterialCatalogueDocument(documentId: String, data: [String: Any]) -> CanonicalDocumentRow? {
        opsRow("parseMaterialCatalogueDocument", [documentId, peopleDocumentJSON(data)])
    }

    /// `materialCatalogueItemFields(item)`: the stored shape of one catalogue item (blank optionals null, missing
    /// brand '' (1.58.0; was "Custom"), missing category "Other", `length` mirrored to `sizeOrLength`). JSON values.
    nonisolated static func materialCatalogueItemFields(_ item: [String: Any]) -> [String: Any]? {
        callJSON("materialCatalogueItemFields", arguments: [peopleDocumentJSON(item)]) as? [String: Any]
    }

    /// `materialCatalogueWrites({ stored, next, loaded })`: items to write (`{ id, create, set, remove }`) and ids to
    /// delete. Nothing is deleted unless `loaded` and `next` is not empty. `next` rows are
    /// `MaterialCatalogueItemInput` maps (native values; `createdAt` passes through).
    nonisolated static func materialCatalogueWrites(
        stored: [(id: String, data: [String: Any])],
        next: [[String: Any]],
        loaded: Bool
    ) -> (write: [(id: String, create: Bool, set: [String: Any], remove: [String])], remove: [String])? {
        let input: [String: Any] = [
            "stored": stored.map { ["id": $0.id, "data": peopleDocumentJSON($0.data)] as [String: Any] },
            "next": next.map { peopleDocumentJSON($0) },
            "loaded": loaded,
        ]
        guard let result = callJSON("materialCatalogueWrites", arguments: [input]) as? [String: Any],
              let write = result["write"] as? [[String: Any]],
              let remove = result["remove"] as? [Any] else { return nil }
        let writes = write.compactMap { row -> (id: String, create: Bool, set: [String: Any], remove: [String])? in
            guard let id = row["id"] as? String, let set = row["set"] as? [String: Any] else { return nil }
            let removed = (row["remove"] as? [Any])?.compactMap { $0 as? String } ?? []
            return (id, (row["create"] as? Bool) ?? false, set, removed)
        }
        return (writes, remove.compactMap { $0 as? String })
    }

    /// `parseMaterialSendRecordDocument(docId, data, { timeZone })`. Nil without an id, a job id or `sentAt`.
    nonisolated static func parseMaterialSendRecordDocument(
        documentId: String,
        data: [String: Any],
        timeZone: String = OrganizationRulebookContext.timeZoneIdentifier
    ) -> CanonicalDocumentRow? {
        opsRow("parseMaterialSendRecordDocument", [documentId, peopleDocumentJSON(data), zoneOptions(timeZone)])
    }

    /// `materialSendRecordCreateFields(input)`: the stored shape of a new send record. Instants are passed as
    /// epoch ms and come back as given (the caller swaps in Timestamps).
    nonisolated static func materialSendRecordCreateFields(_ input: [String: Any]) -> [String: Any]? {
        callJSON("materialSendRecordCreateFields", arguments: [peopleDocumentJSON(input)]) as? [String: Any]
    }

    // MARK: Wholesalers, site audits, tasks

    /// `wholesalerFields(input, storedContacts, { nowIso, wholesalerId })` (1.156.0): the fields of a wholesaler save, or
    /// the message to show. `storedContacts` is the stored `contacts` list as it is; one stored without a created time
    /// takes the wholesaler's, as the reader shows it. Nil when the script did not answer.
    /// RULEBOOK 1.174.0 §28: `opened` is the wholesaler as the editor opened it (nil for a new one) and
    /// `storedPrimaryContactId` the stored one. `fields` then holds the name, address, trade and account number only when
    /// this person changed them, and a contact a colleague added stays. `contactsOptional`: this app's screens save a
    /// wholesaler with no usable contact, and have no place to say it was refused.
    @MainActor static func wholesalerFields(
        _ wholesaler: Wholesaler,
        opened: Wholesaler?,
        storedContacts: Any?,
        storedPrimaryContactId: Any?,
        now: Date
    ) -> (fields: [String: Any]?, contactTimestampFields: [String], error: String?)? {
        func input(_ wholesaler: Wholesaler) -> [String: Any] {
            [
                "name": wholesaler.name,
                "address": wholesaler.address ?? "",
                "trade": wholesaler.trade ?? "",
                "accountNumber": wholesaler.accountNumber ?? "",
                "contacts": wholesaler.contacts.map { contact -> [String: Any] in
                    [
                        "id": WorkDocumentKeys.storedId(for: contact.id),
                        "name": contact.name,
                        "email": contact.email,
                        "phone": contact.phone ?? "",
                        "isPrimary": contact.isPrimary,
                    ]
                },
            ]
        }
        let created = FirebaseBackend.firestoreJSON(wholesaler.createdAt)
        let stored = ((storedContacts as? [Any]) ?? []).map { entry -> Any in
            let plain = FirebaseBackend.firestoreJSON(entry)
            guard var row = plain as? [String: Any] else { return plain }
            if row["createdAt"] == nil || row["createdAt"] is NSNull { row["createdAt"] = created }
            return row
        }
        let context: [String: Any] = [
            "nowIso": isoString(from: now),
            "wholesalerId": WorkDocumentKeys.storedId(for: wholesaler.id),
            "opened": opened.map { input($0) as Any } ?? NSNull(),
            "storedPrimaryContactId": storedPrimaryContactId.map { FirebaseBackend.firestoreJSON($0) } ?? NSNull(),
            "contactsOptional": true,
        ]
        guard let answer = callJSON("wholesalerFields", arguments: [input(wholesaler), stored, context]) as? [String: Any] else { return nil }
        return (
            answer["fields"] as? [String: Any],
            (answer["contactTimestampFields"] as? [Any])?.compactMap { $0 as? String } ?? [],
            answer["error"] as? String
        )
    }

    /// `parseWholesalerDocument(docId, data)`. Nil without an id or a name. Contacts without an id get
    /// `wholesalerContactId`; exactly one contact is primary.
    nonisolated static func parseWholesalerDocument(documentId: String, data: [String: Any]) -> CanonicalDocumentRow? {
        opsRow("parseWholesalerDocument", [documentId, peopleDocumentJSON(data)])
    }

    /// `parseSiteAuditDocument(docId, data, { timeZone })`. Nil without an id, a job id or a type.
    nonisolated static func parseSiteAuditDocument(
        documentId: String,
        data: [String: Any],
        timeZone: String = OrganizationRulebookContext.timeZoneIdentifier
    ) -> CanonicalDocumentRow? {
        opsRow("parseSiteAuditDocument", [documentId, peopleDocumentJSON(data), zoneOptions(timeZone)])
    }

    /// `parseTaskDocument(docId, data, { timeZone })`. Nil without an id or a title; a task with no job id is kept.
    nonisolated static func parseTaskDocument(
        documentId: String,
        data: [String: Any],
        timeZone: String = OrganizationRulebookContext.timeZoneIdentifier
    ) -> CanonicalDocumentRow? {
        opsRow("parseTaskDocument", [documentId, peopleDocumentJSON(data), zoneOptions(timeZone)])
    }

    /// `taskFields(input)`: the stored shape of a task (blank optionals and empty lists null).
    nonisolated static func taskFields(_ input: [String: Any]) -> [String: Any]? {
        callJSON("taskFields", arguments: [peopleDocumentJSON(input)]) as? [String: Any]
    }

    /// RULEBOOK 1.174.0 §34 `taskEditFields({ stored, opened, next })`: the native fields of an edit of a task two people may
    /// have open. `opened` and `next` are `taskFields` of the task as this person's screen opened it and as they save it;
    /// only what they changed is in `fields`, laid over what is stored now (`NSNull`: they emptied it). `message` tells
    /// them their PDF replaced a colleague's. `refusal` (1.190.0): they complete a task whose checklist, as stored now, still has
    /// something to tick; nothing may be written then. Nil when the script did not answer.
    nonisolated static func taskEditFields(
        stored: [String: Any],
        opened: [String: Any],
        next: [String: Any]
    ) -> (fields: [String: Any], message: String?, refusal: String?)? {
        let input: [String: Any] = [
            "stored": peopleDocumentJSON(stored),
            "opened": peopleDocumentJSON(opened),
            "next": peopleDocumentJSON(next),
        ]
        guard let answer = callJSON("taskEditFields", arguments: [input]) as? [String: Any],
              let fields = answer["fields"] as? [String: Any],
              let native = ScriptFirestoreValue.native(fields) as? [String: Any] else { return nil }
        return (native, answer["message"] as? String, answer["refusal"] as? String)
    }

    // MARK: settings/jobTypes, settings/tradeTypeInventory, operativeProfiles

    /// `parseJobTypesDocument(data, organization)`: canonical names, de-duplicated, sorted.
    nonisolated static func parseJobTypesDocument(_ data: [String: Any]?, organization: [String: Any]? = nil) -> [String]? {
        let args: [Any] = [data.map { peopleDocumentJSON($0) as Any } ?? NSNull(), organization.map { peopleDocumentJSON($0) as Any } ?? NSNull()]
        return ((callJSON("parseJobTypesDocument", arguments: args) as? [String: Any])?["jobTypes"] as? [Any])?.compactMap { $0 as? String }
    }

    /// `mergeJobTypeCatalogues(stored, recovered)`: the stored list with recovered names and the restored defaults.
    nonisolated static func mergeJobTypeCatalogues(stored: [String], recovered: [String]) -> [String]? {
        (callJSON("mergeJobTypeCatalogues", arguments: [stored, recovered]) as? [Any])?.compactMap { $0 as? String }
    }

    /// RULEBOOK 1.197.0 `jobTypeDeleteRefusal(name, onJobs)` (point 132): why a job type is not deleted, because it would only
    /// come back (a standard one, or one a job has: `onJobs`), as the title and the message to show; nil when it can be.
    nonisolated static func jobTypeDeleteRefusal(_ name: String, onJobs: [String]) -> (title: String, message: String)? {
        guard let refusal = callJSON("jobTypeDeleteRefusal", arguments: [name, onJobs]) as? [String: Any],
              let title = refusal["title"] as? String, let message = refusal["message"] as? String else { return nil }
        return (title, message)
    }

    /// RULEBOOK 1.175.0 `jobTypeNameRefusal(typed, shown)`: why the typed name cannot be added to the list shown, or nil.
    nonisolated static func jobTypeNameRefusal(_ typed: String, shown: [String]) -> String? {
        callJSON("jobTypeNameRefusal", arguments: [typed, shown]) as? String
    }

    /// `jobTypesWriteFields(stored, next, { removed })`: the names to write, or nil when the list is unchanged, or
    /// empty without every stored name in `removed` (1.9.0: deleting the last job types is written). The outer
    /// optional is nil when the script did not answer.
    nonisolated static func jobTypesWriteFields(stored: [String]?, next: [String], removed: [String] = []) -> [String]?? {
        let options: [String: Any] = ["removed": removed]
        guard let value = callJSON("jobTypesWriteFields", arguments: [stored.map { $0 as Any } ?? NSNull(), next, options]) else { return nil }
        if value is NSNull { return .some(nil) }
        guard let names = ((value as? [String: Any])?["set"] as? [String: Any])?["jobTypes"] as? [Any] else { return nil }
        return .some(names.compactMap { $0 as? String })
    }

    /// RULEBOOK 1.10.0 §1 `jobTypesChangeWriteFields(stored, { add, remove })`: the stored list plus the user's explicit
    /// adds, minus their removes — never the display list merged with names recovered from jobs. Same result shape as
    /// `jobTypesWriteFields` (inner nil: nothing to write). Outer nil when the script did not answer.
    nonisolated static func jobTypesChangeWriteFields(stored: [String]?, add: [String], remove: [String]) -> [String]?? {
        guard let value = callJSON(
            "jobTypesChangeWriteFields",
            arguments: [stored.map { $0 as Any } ?? NSNull(), ["add": add, "remove": remove]]
        ) else { return nil }
        if value is NSNull { return .some(nil) }
        guard let names = ((value as? [String: Any])?["set"] as? [String: Any])?["jobTypes"] as? [Any] else { return nil }
        return .some(names.compactMap { $0 as? String })
    }

    /// `parseTradeTypeInventory(data)`: trimmed, de-duplicated without case, stored order.
    nonisolated static func parseTradeTypeInventory(_ data: [String: Any]?) -> [String]? {
        let arg: Any = data.map { peopleDocumentJSON($0) as Any } ?? NSNull()
        return ((callJSON("parseTradeTypeInventory", arguments: [arg]) as? [String: Any])?["trades"] as? [Any])?.compactMap { $0 as? String }
    }

    /// `tradeTypeInventoryWriteFields(stored, incoming)`: the trades to write, `.some(nil)` when nothing is new.
    nonisolated static func tradeTypeInventoryWriteFields(stored: [String: Any]?, incoming: [String]) -> [String]?? {
        let arg: Any = stored.map { peopleDocumentJSON($0) as Any } ?? NSNull()
        guard let value = callJSON("tradeTypeInventoryWriteFields", arguments: [arg, incoming]) else { return nil }
        if value is NSNull { return .some(nil) }
        guard let trades = ((value as? [String: Any])?["set"] as? [String: Any])?["trades"] as? [Any] else { return nil }
        return .some(trades.compactMap { $0 as? String })
    }

    /// `parseOperativeProfileDocument(docId, data)`: the pay mirror (an hourly mirror stays hourly).
    nonisolated static func parseOperativeProfileDocument(documentId: String, data: [String: Any]) -> CanonicalDocumentRow? {
        opsRow("parseOperativeProfileDocument", [documentId, peopleDocumentJSON(data)])
    }

    // MARK: Health & safety

    /// `healthSafetyDocumentId(jobId, isSmallWorks)`: `healthSafety_{projects|smallWorks}_{KEY}`.
    nonisolated static func healthSafetyDocumentId(jobId: String, isSmallWorks: Bool) -> String? {
        callJSON("healthSafetyDocumentId", arguments: [jobId, isSmallWorks]) as? String
    }

    /// `healthSafetyDocumentIds(jobId, isSmallWorks)`: the shared id first, then an older stored-case id.
    nonisolated static func healthSafetyDocumentIds(jobId: String, isSmallWorks: Bool) -> [String]? {
        (callJSON("healthSafetyDocumentIds", arguments: [jobId, isSmallWorks]) as? [Any])?.compactMap { $0 as? String }
    }

    /// RULEBOOK 1.82.0 §13 `healthSafetyIssueJob`: the job an older toolbox notice (the talk's issue id) belongs to —
    /// the first candidate one of whose health & safety documents holds an issue with that id. Only the issue ids are
    /// passed (Firestore data is not JSON). Nil when none holds it or the script did not answer.
    nonisolated static func healthSafetyIssueJob(issueId: String, candidates: [(jobId: String, collection: String, documents: [[String: Any]?])]) -> (jobId: String, collection: String)? {
        let rows: [[String: Any]] = candidates.map { candidate in
            let documents: [Any] = candidate.documents.map { data -> Any in
                guard let data else { return NSNull() }
                let issues = (data["issues"] as? [[String: Any]] ?? []).map { ["id": ($0["id"] as? String) ?? ""] }
                return ["issues": issues]
            }
            return ["jobId": candidate.jobId, "collection": candidate.collection, "documents": documents]
        }
        guard let row = callJSON("healthSafetyIssueJob", arguments: [["issueId": issueId, "candidates": rows]]) as? [String: Any],
              let jobId = row["jobId"] as? String, let collection = row["collection"] as? String else { return nil }
        return (jobId, collection)
    }

    /// `healthSafetySignatureKey(issueId, userId)`: `{issue}__{user}`, lower case.
    nonisolated static func healthSafetySignatureKey(issueId: String, userId: String) -> String? {
        callJSON("healthSafetySignatureKey", arguments: [issueId, userId]) as? String
    }

    /// `parseHealthSafetyDocument(data, { projectId, timeZone })`: talks, issues, folded signatures, RAMS and other docs.
    nonisolated static func parseHealthSafetyDocument(
        _ data: [String: Any],
        projectId: String,
        timeZone: String = OrganizationRulebookContext.timeZoneIdentifier
    ) -> CanonicalDocumentRow? {
        opsRow("parseHealthSafetyDocument", [peopleDocumentJSON(data), ["projectId": projectId, "timeZone": timeZone] as [String: Any]])
    }

    /// `mergeHealthSafetyRowCopies(primary, secondary)` (1.16.1): one row per id (ids compared without case), the
    /// primary copy first; when only the later copy of a row has a non-blank `fileURL`, that copy is kept. Returns the
    /// chosen rows as they were passed in (native values untouched): the script only sees `id`, `fileURL` and a
    /// position marker, and Swift picks the original row the answer names. Nil when the script did not answer.
    nonisolated static func mergeHealthSafetyRowCopies(
        primary: [[String: Any]],
        secondary: [[String: Any]]
    ) -> [[String: Any]]? {
        let all = primary + secondary
        let marker = "__hsCopyIndex"
        let probes: [[String: Any]] = all.enumerated().map { index, row in
            var probe: [String: Any] = [marker: index]
            if let id = row["id"] as? String { probe["id"] = id }
            if let fileURL = row["fileURL"] as? String { probe["fileURL"] = fileURL }
            return probe
        }
        let primaryProbes = Array(probes.prefix(primary.count))
        let secondaryProbes = Array(probes.dropFirst(primary.count))
        guard let answer = callJSON("mergeHealthSafetyRowCopies", arguments: [primaryProbes, secondaryProbes]) as? [Any] else {
            return nil
        }
        return answer.compactMap { item in
            guard let index = ((item as? [String: Any])?[marker] as? NSNumber)?.intValue, all.indices.contains(index) else {
                return nil
            }
            return all[index]
        }
    }

    /// `healthSafetyDocumentWriteFields(stored, next, { removedIds })`: `{ set, remove }` for the five arrays only.
    /// `next` rows are native maps; the merged rows come back as JSON (instants as `{ seconds, nanoseconds }` or ms),
    /// so the caller converts them with `ScriptFirestoreValue.native(_:)`. `removedIds` (1.9.0) names, per array, the
    /// rows the user deliberately removed, so removing the last one is written (an empty list otherwise never is).
    nonisolated static func healthSafetyDocumentWriteFields(
        stored: [String: Any]?,
        next: [String: [[String: Any]]],
        removedIds: [String: [String]] = [:]
    ) -> (set: [String: Any], remove: [String])? {
        let storedJSON: Any = stored.map { peopleDocumentJSON($0) as Any } ?? NSNull()
        let nextJSON = next.mapValues { $0.map { peopleDocumentJSON($0) } }
        let options: [String: Any] = ["removedIds": removedIds]
        guard let row = callJSON("healthSafetyDocumentWriteFields", arguments: [storedJSON, nextJSON, options]) as? [String: Any],
              let set = row["set"] as? [String: Any],
              let remove = row["remove"] as? [Any] else { return nil }
        return (set, remove.compactMap { $0 as? String })
    }

    /// `healthSafetySignatureRemovalWrites(stored, removals)` (1.9.0): removing a recipient (`userId`) or a whole issue
    /// (`userId` nil) removes the matching signatures — field paths `['signatureRecords', key]` to delete and the
    /// `signatures` array without those rows (nil: do not write the array). `deletePaths` (1.198.0): their pictures that
    /// are documents of their own, under `organizations/{orgId}/`, deleted in the same write. `.some(nil)` when nothing
    /// matches; nil when the script did not answer.
    nonisolated static func healthSafetySignatureRemovalWrites(
        stored: [String: Any]?,
        removals: [(issueId: String, userId: String?)]
    ) -> (removeFieldPaths: [[String]], signatures: [[String: Any]]?, deletePaths: [String])?? {
        let storedJSON: Any = stored.map { peopleDocumentJSON($0) as Any } ?? NSNull()
        let rows: [[String: Any]] = removals.map { removal in
            var row: [String: Any] = ["issueId": removal.issueId]
            if let userId = removal.userId { row["userId"] = userId }
            return row
        }
        guard let value = callJSON("healthSafetySignatureRemovalWrites", arguments: [storedJSON, rows]) else { return nil }
        if value is NSNull { return .some(nil) }
        guard let result = value as? [String: Any], let paths = result["removeFieldPaths"] as? [Any] else { return nil }
        let fieldPaths = paths.compactMap { ($0 as? [Any])?.compactMap { $0 as? String } }.filter { $0.count == 2 }
        let signatures = result["signatures"] as? [[String: Any]]
        let deletePaths = result["deletePaths"] as? [String] ?? []
        return .some(.some((removeFieldPaths: fieldPaths, signatures: signatures, deletePaths: deletePaths)))
    }

    /// `healthSafetySignaturePicture(signature)` (1.198.0): the document under `organizations/{orgId}/` a picture has to be
    /// loaded from, nil when it is in the record or there is none.
    nonisolated static func healthSafetySignaturePicturePath(
        issueId: String, status: String, signatureImageBase64: String?, signatureImageId: String?
    ) -> String? {
        let row: [String: Any] = [
            "issueId": issueId,
            "status": status,
            "signatureImageBase64": RulebookJSON.orNull(signatureImageBase64),
            "signatureImageId": RulebookJSON.orNull(signatureImageId),
        ]
        guard let answer = callJSON("healthSafetySignaturePicture", arguments: [row]) as? [String: Any],
              answer["state"] as? String == "elsewhere" else { return nil }
        return answer["path"] as? String
    }

    /// `healthSafetySignatureImageSpec()` (1.198.0): the limits of the picture of a toolbox talk or RAMS signature.
    nonisolated static func healthSafetySignatureImageSpec() -> HealthSafetySignatureImage.Spec? {
        guard let answer = callJSON("healthSafetySignatureImageSpec", arguments: []) as? [String: Any],
              let maxWidth = (answer["maxWidth"] as? NSNumber)?.intValue,
              let maxHeight = (answer["maxHeight"] as? NSNumber)?.intValue,
              let levels = (answer["levels"] as? NSNumber)?.intValue,
              let maxBase64Length = (answer["maxBase64Length"] as? NSNumber)?.intValue else { return nil }
        return .init(maxWidth: maxWidth, maxHeight: maxHeight, levels: levels, maxBase64Length: maxBase64Length)
    }

    /// `healthSafetySignatureWriteFields(input)`. Instants are passed as epoch ms.
    nonisolated static func healthSafetySignatureWriteFields(
        issueId: String,
        userId: String,
        signatureId: String?,
        status: String,
        readConfirmed: Bool,
        signatureImageBase64: String?,
        signedAt: Date?,
        reminderSentAt: Date?
    ) -> CanonicalHealthSafetySignatureWrite? {
        var input: [String: Any] = [
            "issueId": issueId,
            "userId": userId,
            "status": status,
            "readConfirmed": readConfirmed,
        ]
        if let signatureId { input["signatureId"] = signatureId }
        if let signatureImageBase64 { input["signatureImageBase64"] = signatureImageBase64 }
        if let signedAt { input["signedAt"] = signedAt.timeIntervalSince1970 * 1000 }
        if let reminderSentAt { input["reminderSentAt"] = reminderSentAt.timeIntervalSince1970 * 1000 }
        return CanonicalHealthSafetySignatureWrite(callJSON("healthSafetySignatureWriteFields", arguments: [input]))
    }

    /// `healthSafetyIssueStatus(issue, signatures)`: `complete` when every recipient signed, else `scheduled` /
    /// `awaiting`.
    nonisolated static func healthSafetyIssueStatus(
        issueId: String,
        status: String,
        recipientUserIds: [String],
        signatures: [(issueId: String, userId: String, status: String)]
    ) -> String? {
        let issue: [String: Any] = ["id": issueId, "status": status, "recipientUserIds": recipientUserIds]
        let rows = signatures.map { ["issueId": $0.issueId, "userId": $0.userId, "status": $0.status] }
        return callJSON("healthSafetyIssueStatus", arguments: [issue, rows]) as? String
    }

    /// `HS_ISSUE_STATUS_STORED[normalizeHSIssueStatus(status)]`: the word written for an issue status.
    nonisolated static func healthSafetyStoredIssueStatus(_ status: String) -> String? {
        guard let token = callJSON("normalizeHSIssueStatus", arguments: [status]) as? String,
              let map = constant("HS_ISSUE_STATUS_STORED", as: [String: String].self) else { return nil }
        return map[token]
    }

    // MARK: Variations

    /// `parseVariationDocument(docId, data)`. Nil without an id. Lines with any content are kept; a line without an
    /// id gets `variationLineId`.
    nonisolated static func parseVariationDocument(documentId: String, data: [String: Any]) -> CanonicalDocumentRow? {
        opsRow("parseVariationDocument", [documentId, peopleDocumentJSON(data)])
    }

    /// `variationEvidenceRemovalWriteFields(stored, { evidenceId, removedBy, removedAt, variationId })` (rulebook 1.27.0
    /// §24): the `set` map that unlinks one evidence file and records `{ path, name, removedBy, removedAt }` on
    /// `removedEvidence` — exactly `evidence`, `evidenceCount` and `removedEvidence`, built from the STORED document,
    /// in Firestore values (`removedAt` and every stored instant back as a `Timestamp`). `.some(nil)` when the evidence
    /// is not on the variation; nil when the script did not answer.
    nonisolated static func variationEvidenceRemovalWriteFields(
        stored: [String: Any],
        evidenceId: String,
        removedBy: String,
        removedAt: Timestamp,
        variationId: String
    ) -> [String: Any]?? {
        let input: [String: Any] = [
            "evidenceId": evidenceId,
            "removedBy": removedBy,
            "removedAt": FirebaseBackend.firestoreJSON(removedAt),
            "variationId": variationId,
        ]
        guard let value = callJSON("variationEvidenceRemovalWriteFields", arguments: [peopleDocumentJSON(stored), input]) else { return nil }
        if value is NSNull { return .some(nil) }
        guard let set = (value as? [String: Any])?["set"] as? [String: Any] else { return nil }
        var fields: [String: Any] = [:]
        for (key, entry) in set { fields[key] = ScriptFirestoreValue.native(entry) }
        return .some(fields)
    }

    /// `canViewRemovedEvidence(role)` (rulebook 1.27.0 §24): admins and super admins outside operative mode.
    nonisolated static func canViewRemovedEvidence(role: CanonicalStaffAccountRole) -> Bool {
        let input: [String: Any] = [
            "isSuperAdmin": role.isSuperAdmin,
            "isAdmin": role.isAdmin,
            "isOperativeMode": role.isOperativeMode,
        ]
        return callJSON("canViewRemovedEvidence", arguments: [input]) as? Bool ?? false
    }

    /// `removedEvidenceHeading(count)`: "Removed evidence (n)".
    nonisolated static func removedEvidenceHeading(_ count: Int) -> String {
        callJSON("removedEvidenceHeading", arguments: [count]) as? String ?? "Removed evidence (\(max(0, count)))"
    }

    /// `parseVariationTrackerDocument(parentId, data)`: a missing document is an enabled tracker (1.63.0).
    nonisolated static func parseVariationTrackerDocument(parentId: String, data: [String: Any]?) -> CanonicalDocumentRow? {
        let arg: Any = data.map { peopleDocumentJSON($0) as Any } ?? NSNull()
        return opsRow("parseVariationTrackerDocument", [parentId, arg])
    }

    /// `variationTrackerWriteFields(stored, action)` (1.9.0): `{ set, remove }` for one tracker change (`enable`,
    /// `disable`, `lock`, `unlock`, `mode`, `renumbered`). `action` is the script's action map (instants as epoch ms).
    /// `.some(nil)` when nothing changes; nil when the script did not answer. iOS reads trackers only today.
    nonisolated static func variationTrackerWriteFields(stored: [String: Any]?, action: [String: Any]) -> CanonicalDocumentWrite?? {
        let storedJSON: Any = stored.map { peopleDocumentJSON($0) as Any } ?? NSNull()
        guard let value = callJSON("variationTrackerWriteFields", arguments: [storedJSON, action]) else { return nil }
        if value is NSNull { return .some(nil) }
        guard let write = CanonicalDocumentWrite(value) else { return nil }
        return .some(write)
    }

    /// `VARIATION_TRADES_DOCUMENT_ID` ("variationTrades").
    nonisolated static var variationTradesDocumentId: String {
        constant("VARIATION_TRADES_DOCUMENT_ID", as: String.self) ?? "variationTrades"
    }

    /// `parseVariationTrades(data).customTrades`: trimmed, de-duplicated without case, stored order.
    nonisolated static func parseVariationTrades(_ data: [String: Any]?) -> [String]? {
        let arg: Any = data.map { peopleDocumentJSON($0) as Any } ?? NSNull()
        return ((callJSON("parseVariationTrades", arguments: [arg]) as? [String: Any])?["customTrades"] as? [Any])?
            .compactMap { $0 as? String }
    }

    /// `variationTradesWriteFields(stored, { add, remove })`: the `customTrades` list to write, `.some(nil)` when
    /// nothing changes, nil when the script did not answer.
    nonisolated static func variationTradesWriteFields(stored: [String: Any]?, add: [String], remove: [String] = []) -> [String]?? {
        let arg: Any = stored.map { peopleDocumentJSON($0) as Any } ?? NSNull()
        guard let value = callJSON("variationTradesWriteFields", arguments: [arg, ["add": add, "remove": remove]]) else { return nil }
        if value is NSNull { return .some(nil) }
        guard let trades = ((value as? [String: Any])?["set"] as? [String: Any])?["customTrades"] as? [Any] else { return nil }
        return .some(trades.compactMap { $0 as? String })
    }

    /// `variationLogItems(parentId, data)`: each settings-log entry with its id (stored `id`, map key, or the derived
    /// `variationLogItemId` — never random) and its stored row (script JSON). Nil when the script did not answer.
    nonisolated static func variationLogItems(parentId: String, data: [String: Any]?) -> [(id: String, idStored: Bool, row: [String: Any])]? {
        let arg: Any = data.map { peopleDocumentJSON($0) as Any } ?? NSNull()
        guard let rows = callJSON("variationLogItems", arguments: [parentId, arg]) as? [[String: Any]] else { return nil }
        return rows.compactMap { item in
            guard let id = item["id"] as? String, let row = item["row"] as? [String: Any] else { return nil }
            return (id: id, idStored: item["idStored"] as? Bool ?? false, row: row)
        }
    }

    /// `parseVariationLogDocument(parentId, data)`: every variation in a settings log, read with
    /// `parseVariationDocument`. Nil when the script did not answer.
    nonisolated static func parseVariationLogDocument(parentId: String, data: [String: Any]?) -> [CanonicalDocumentRow]? {
        let arg: Any = data.map { peopleDocumentJSON($0) as Any } ?? NSNull()
        return (callJSON("parseVariationLogDocument", arguments: [parentId, arg]) as? [Any])?.compactMap { CanonicalDocumentRow($0) }
    }

    /// `variationLogWriteFields(stored, entry, { parentId, parentType, organizationId })`: the `set` map (`items`,
    /// and on a new log `parentId` / `parentType` / `organizationId` / `recordType`) as script JSON — convert with
    /// `ScriptFirestoreValue.native`. Nil when the entry has no id or the script did not answer.
    nonisolated static func variationLogWriteFields(
        stored: [String: Any]?,
        entry: [String: Any],
        parentId: String,
        parentType: String,
        organizationId: String
    ) -> [String: Any]? {
        let arg: Any = stored.map { peopleDocumentJSON($0) as Any } ?? NSNull()
        let context: [String: Any] = ["parentId": parentId, "parentType": parentType, "organizationId": organizationId]
        let result = callJSON("variationLogWriteFields", arguments: [arg, peopleDocumentJSON(entry), context]) as? [String: Any]
        return result?["set"] as? [String: Any]
    }

    // MARK: Notifications

    /// `parseNotificationDocument(docId, data, { timeZone, organizationId })`. Nil only without an id or a type.
    nonisolated static func parseNotificationDocument(
        documentId: String,
        data: [String: Any],
        organizationId: String?,
        timeZone: String = OrganizationRulebookContext.timeZoneIdentifier
    ) -> CanonicalDocumentRow? {
        let options: [String: Any] = ["timeZone": timeZone, "organizationId": organizationId ?? NSNull()]
        return opsRow("parseNotificationDocument", [documentId, peopleDocumentJSON(data), options])
    }

    /// `KNOWN_NOTIFICATION_TYPES`.
    nonisolated static var knownNotificationTypes: [String] {
        constant("KNOWN_NOTIFICATION_TYPES", as: [String].self) ?? []
    }

    // MARK: Warning resolutions

    /// `sharedWarningResolutionKey(key, timeZone)`: a legacy iOS key in its shared form; any other key as stored.
    nonisolated static func sharedWarningResolutionKey(
        _ key: String,
        timeZone: String = OrganizationRulebookContext.timeZoneIdentifier
    ) -> String? {
        callJSON("sharedWarningResolutionKey", arguments: [key, timeZone]) as? String
    }

    /// `parseWarningResolutionDocument(docId, data, { timeZone })`.
    nonisolated static func parseWarningResolutionDocument(
        documentId: String,
        data: [String: Any],
        timeZone: String = OrganizationRulebookContext.timeZoneIdentifier
    ) -> CanonicalDocumentRow? {
        opsRow("parseWarningResolutionDocument", [documentId, peopleDocumentJSON(data), zoneOptions(timeZone)])
    }

    /// `warningResolutionMigrationWrites({ docs, legacyKeyForms, resolvedByUserId, timeZone })`: shared-key documents
    /// to write for legacy keys (never deletes). Nil when the script did not answer.
    nonisolated static func warningResolutionMigrationWrites(
        documents: [(id: String, data: [String: Any])],
        legacyKeyForms: [String: [String]],
        resolvedByUserId: String,
        timeZone: String = OrganizationRulebookContext.timeZoneIdentifier
    ) -> [CanonicalWarningResolutionWrite]? {
        let input: [String: Any] = [
            "docs": documents.map { ["id": $0.id, "data": peopleDocumentJSON($0.data)] as [String: Any] },
            "legacyKeyForms": legacyKeyForms,
            "resolvedByUserId": resolvedByUserId,
            "timeZone": timeZone,
        ]
        guard let rows = callJSON("warningResolutionMigrationWrites", arguments: [input]) as? [Any] else { return nil }
        return rows.compactMap { CanonicalWarningResolutionWrite($0) }
    }
}
