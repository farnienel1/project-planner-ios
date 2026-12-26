//
//  Rulebook+Variations.swift
//  Project Planner
//
//  RULEBOOK 1.52.0 §22 (owner decisions 15 Nov; web `lib/canonical/variations.ts`): variation line shapes (labour crew,
//  numeric material quantity with its unit, custom and subcontractor lines), their checks, line totals and a
//  variation's totals, who sees costs, the list text (labour, quantity, dates, previous numbers), the workbook rows,
//  the tracker's renumber plan (pinned rows, the locked order) and the evidence link write. Every answer comes from the
//  packed script through `CanonicalBusinessEngine.callJSON`; Swift only renders it.
//

import Foundation
import FirebaseFirestore

/// `variationTotals` / `variationListTotals` (`count` only on a list).
nonisolated struct RulebookVariationTotals: Hashable, Sendable {
    var labourHours: Double
    var materialsCount: Int
    var customCount: Int
    var subcontractorCount: Int
    var customTotal: Double
    var subcontractorTotal: Double
    var costTotal: Double
    var evidenceCount: Int
    var count: Int

    static let zero = RulebookVariationTotals(
        labourHours: 0, materialsCount: 0, customCount: 0, subcontractorCount: 0,
        customTotal: 0, subcontractorTotal: 0, costTotal: 0, evidenceCount: 0, count: 0
    )

    init(labourHours: Double, materialsCount: Int, customCount: Int, subcontractorCount: Int,
         customTotal: Double, subcontractorTotal: Double, costTotal: Double, evidenceCount: Int, count: Int) {
        self.labourHours = labourHours
        self.materialsCount = materialsCount
        self.customCount = customCount
        self.subcontractorCount = subcontractorCount
        self.customTotal = customTotal
        self.subcontractorTotal = subcontractorTotal
        self.costTotal = costTotal
        self.evidenceCount = evidenceCount
        self.count = count
    }

    init?(_ value: Any?) {
        guard let row = value as? [String: Any] else { return nil }
        func num(_ key: String) -> Double { (row[key] as? NSNumber)?.doubleValue ?? 0 }
        labourHours = num("labourHours")
        materialsCount = Int(num("materialsCount"))
        customCount = Int(num("customCount"))
        subcontractorCount = Int(num("subcontractorCount"))
        customTotal = num("customTotal")
        subcontractorTotal = num("subcontractorTotal")
        costTotal = num("costTotal")
        evidenceCount = Int(num("evidenceCount"))
        count = Int(num("count"))
    }
}

/// One cell of the variations workbook: a number, a text or empty.
nonisolated enum RulebookVariationExportCell: Hashable, Sendable {
    case number(Double)
    case text(String)
    case empty

    init(_ value: Any?) {
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            self = .number(number.doubleValue)
        } else if let text = value as? String {
            self = text.isEmpty ? .empty : .text(text)
        } else {
            self = .empty
        }
    }
}

/// `variationExportRows(...)`: the columns (key, label) and the rows of both sheets, keyed by column key.
nonisolated struct RulebookVariationExport: Sendable {
    let currency: String
    let includeCost: Bool
    let summaryColumns: [(key: String, label: String)]
    let lineColumns: [(key: String, label: String)]
    let summaryRows: [[String: RulebookVariationExportCell]]
    let summaryTotals: [String: RulebookVariationExportCell]
    let lineRows: [[String: RulebookVariationExportCell]]
    /// `VARIATION_EXPORT_COST_KEYS`: the money columns (drawn in the currency; left out when costs are hidden).
    let costKeys: Set<String>
}

/// One row of `variationRenumberPlan(...).rows`.
nonisolated struct RulebookVariationPlanRow: Hashable, Sendable {
    let id: String
    let from: String
    let to: String
    let changed: Bool
    let pinned: Bool
    let sequence: Int
}

/// RULEBOOK 1.107.0 / 1.109.0 `variationNumberChangeChoice(...)`: the number to write, with the question to ask first
/// when it reuses a number no live variation holds now but a removed or renumbered variation once had (sent to the
/// client or not: the rulebook words the question), or the refusal to show.
nonisolated enum RulebookVariationNumberChoice: Hashable, Sendable {
    case allowed(number: String, needsConfirm: String?)
    case refused(String)
}

/// `variationEvidenceAddWriteFields(stored, entries)`.
nonisolated struct RulebookVariationEvidenceAdd {
    /// `{ evidence, evidenceCount }` (script JSON) to write, or nil when nothing is added.
    let set: [String: Any]?
    let added: [String]
    let alreadyLinked: [String]
    let refused: [String]
}

extension CanonicalBusinessEngine {
    // MARK: - Line shapes

    /// `variationLabourLineFields({ id, trade, operatives, hoursEach })` → `{ id, trade, hours, operatives, hoursEach }`.
    nonisolated static func variationLabourLineFields(id: String, trade: String, operatives: Int, hoursEach: Double) -> [String: Any]? {
        callJSON("variationLabourLineFields", arguments: [["id": id, "trade": trade, "operatives": operatives, "hoursEach": hoursEach]]) as? [String: Any]
    }

    /// `variationMaterialLineFields({ id, name, quantity, unit })` → `{ id, name, quantity, quantityValue, unit }`.
    nonisolated static func variationMaterialLineFields(id: String, name: String, quantity: Double, unit: String) -> [String: Any]? {
        callJSON("variationMaterialLineFields", arguments: [["id": id, "name": name, "quantity": quantity, "unit": unit]]) as? [String: Any]
    }

    /// `variationCustomLineFields({ id, name, description, quantity, cost })`.
    nonisolated static func variationCustomLineFields(id: String, name: String, description: String, quantity: Double, cost: Double) -> [String: Any]? {
        callJSON("variationCustomLineFields", arguments: [[
            "id": id, "name": name, "description": description, "quantity": quantity, "cost": cost,
        ]]) as? [String: Any]
    }

    /// `variationSubcontractorLineFields({ id, subcontractorId, name, quoteNumber, quantity, cost })`.
    nonisolated static func variationSubcontractorLineFields(
        id: String, subcontractorId: String, name: String, quoteNumber: String, quantity: Double, cost: Double
    ) -> [String: Any]? {
        callJSON("variationSubcontractorLineFields", arguments: [[
            "id": id, "subcontractorId": subcontractorId, "name": name, "quoteNumber": quoteNumber,
            "quantity": quantity, "cost": cost,
        ]]) as? [String: Any]
    }

    /// RULEBOOK 1.181.0 §22 `variationHourShortcuts({ policy, dayKey })`: the buttons under "Hours each" ("Half day",
    /// "Full day", "Day + 2") from the working hours in effect on `dayKey`. None when no paid day can be worked out or the
    /// script did not answer.
    nonisolated static func variationHourShortcuts(policy: OrgPayrollTimePolicy, dayKey: String) -> [(label: String, hours: Double)] {
        guard let policyJSON = payrollPolicyJSON(policy),
              let rows = callJSON("variationHourShortcuts", arguments: [["policy": policyJSON, "dayKey": dayKey] as [String: Any]]) as? [[String: Any]] else {
            return []
        }
        return rows.compactMap { row in
            guard let label = row["label"] as? String, let hours = (row["hours"] as? NSNumber)?.doubleValue else { return nil }
            return (label, hours)
        }
    }

    // MARK: - Checks

    /// `variationMaterialQuantityError(value)`: `VARIATION_QUANTITY_MESSAGE`, or nil when the quantity is fine.
    /// The typed text is passed as typed (a "2,5" reads as 2.5 in the rule).
    nonisolated static func variationMaterialQuantityError(_ value: String) -> String? {
        callJSON("variationMaterialQuantityError", arguments: [value]) as? String
    }

    /// `variationCustomLineError({ name, quantity, cost })`. 1.181.0: `cost` is `moneyFieldValue` (§4.2), so a comma is a
    /// thousands comma there; in the quantity "2,5" stays 2.5.
    nonisolated static func variationCustomLineError(name: String, quantity: String, cost: RulebookMoneyValue) -> String? {
        callJSON("variationCustomLineError", arguments: [["name": name, "quantity": quantity, "cost": cost.json]]) as? String
    }

    /// `variationSubcontractorLineError({ name, quantity, cost })`.
    nonisolated static func variationSubcontractorLineError(name: String, quantity: String, cost: RulebookMoneyValue) -> String? {
        callJSON("variationSubcontractorLineError", arguments: [["name": name, "quantity": quantity, "cost": cost.json]]) as? String
    }

    /// `VARIATION_MATERIAL_UNITS` (`no`, `m`, `box`, `kg`).
    nonisolated static var variationMaterialUnits: [String] {
        constant("VARIATION_MATERIAL_UNITS", as: [String].self) ?? []
    }

    /// `VARIATION_ORDER_LOCKED_MESSAGE`.
    nonisolated static var variationOrderLockedMessage: String {
        constant("VARIATION_ORDER_LOCKED_MESSAGE", as: String.self) ?? ""
    }

    // MARK: - Figures and text

    /// `variationLineTotal({ quantity, cost })`: quantity (missing or 0 → 1) × cost, rounded to pennies. 1.181.0: a cost
    /// given as a text is read as typed money (§4.2), so a stored cost is given as `.stored`, never as its text.
    nonisolated static func variationLineTotal(quantity: String, cost: RulebookMoneyValue) -> Double? {
        (callJSON("variationLineTotal", arguments: [["quantity": quantity, "cost": cost.json]]) as? NSNumber)?.doubleValue
    }

    /// `variationTotals(variation)`.
    nonisolated static func variationTotals(_ variation: [String: Any]) -> RulebookVariationTotals? {
        RulebookVariationTotals(callJSON("variationTotals", arguments: [variation]))
    }

    /// `variationListTotals(variations)` (deleted ones left out).
    nonisolated static func variationListTotals(_ variations: [[String: Any]]) -> RulebookVariationTotals? {
        RulebookVariationTotals(callJSON("variationListTotals", arguments: [variations]))
    }

    /// `canSeeVariationCosts(role)`: admins, super admins and managers; never operative mode.
    nonisolated static func canSeeVariationCosts(_ role: CanonicalStaffAccountRole) -> Bool {
        let input: [String: Any] = [
            "isSuperAdmin": role.isSuperAdmin, "isAdmin": role.isAdmin,
            "isManager": role.isManager, "isOperativeMode": role.isOperativeMode,
        ]
        return (callJSON("canSeeVariationCosts", arguments: [input]) as? Bool) ?? false
    }

    /// `variationLabourText({ operatives, hoursEach, hours })` — "2 × 4h = 8h", or "8h".
    nonisolated static func variationLabourText(operatives: Int, hoursEach: Double, hours: Double) -> String? {
        callJSON("variationLabourText", arguments: [["operatives": operatives, "hoursEach": hoursEach, "hours": hours]]) as? String
    }

    /// RULEBOOK 1.190.0 §22 `variationHoursText(hours)`: labour hours as every app shows them, two decimals at most
    /// ("7.25", "7.5", "8").
    nonisolated static func variationHoursText(_ hours: Double) -> String {
        callJSON("variationHoursText", arguments: [hours.isFinite ? hours : 0]) as? String ?? String(format: "%.2f", hours)
    }

    /// RULEBOOK 1.190.0 §22 `variationMaterialQuantityTyped(typed, notANumber)`: left blank it is "1", but not on an old line
    /// whose stored quantity is no number (`notANumber`, "1-"): that one is refused until a number is typed.
    nonisolated static func variationMaterialQuantityTyped(_ typed: String, notANumber: String?) -> String {
        callJSON("variationMaterialQuantityTyped", arguments: [typed, RulebookJSON.orNull(notANumber)]) as? String ?? typed
    }

    /// RULEBOOK 1.190.0 §22 `variationMaterialSuggestions({ typed, catalogue })`: best match first, each name once, with the
    /// unit it starts with. `catalogue`: rows of `name`, `brand`, `productCode`, `category`, `size`, `length`, `defaultUnit`.
    nonisolated static func variationMaterialSuggestions(typed: String, catalogue: [[String: Any]]) -> [(name: String, unit: String)] {
        let rows = callJSON("variationMaterialSuggestions", arguments: [["typed": typed, "catalogue": catalogue]]) as? [[String: Any]] ?? []
        return rows.compactMap { row in
            guard let name = row["name"] as? String else { return nil }
            return (name: name, unit: row["unit"] as? String ?? "no")
        }
    }

    /// `variationMaterialQuantityText(value, unit)` — "100m", "9".
    nonisolated static func variationMaterialQuantityText(_ value: Double, unit: String) -> String? {
        callJSON("variationMaterialQuantityText", arguments: [value, unit]) as? String
    }

    /// `variationDateText(ms, timeZone)` — "15 Nov 2026" in the organisation zone.
    nonisolated static func variationDateText(_ date: Date?, timeZone: String) -> String {
        guard let date else { return "" }
        return (callJSON("variationDateText", arguments: [date.timeIntervalSince1970 * 1000, timeZone]) as? String) ?? ""
    }

    /// `variationPreviousNumbers({ voNumber, numberHistory })` — the numbers it had before, oldest first.
    nonisolated static func variationPreviousNumbers(voNumber: String, history: [String]) -> [String] {
        let input: [String: Any] = ["voNumber": voNumber, "numberHistory": history.map { ["from": $0] }]
        return (callJSON("variationPreviousNumbers", arguments: [input]) as? [Any])?.compactMap { $0 as? String } ?? []
    }

    // MARK: - Workbook

    /// `variationExportRows(variations, { timeZone, currency, includeCost })`. Nil when the script did not answer.
    nonisolated static func variationExportRows(
        _ variations: [[String: Any]],
        timeZone: String,
        currency: String,
        includeCost: Bool
    ) -> RulebookVariationExport? {
        let options: [String: Any] = ["timeZone": timeZone, "currency": currency, "includeCost": includeCost]
        guard let result = callJSON("variationExportRows", arguments: [variations, options]) as? [String: Any] else { return nil }
        func columns(_ key: String) -> [(key: String, label: String)] {
            ((result[key] as? [Any]) ?? []).compactMap { entry in
                guard let row = entry as? [String: Any], let key = row["key"] as? String else { return nil }
                return (key: key, label: row["label"] as? String ?? key)
            }
        }
        func cells(_ value: Any?) -> [String: RulebookVariationExportCell] {
            var out: [String: RulebookVariationExportCell] = [:]
            for (key, cell) in (value as? [String: Any]) ?? [:] { out[key] = RulebookVariationExportCell(cell) }
            return out
        }
        let costKeys = constant("VARIATION_EXPORT_COST_KEYS", as: [String].self) ?? []
        return RulebookVariationExport(
            currency: result["currency"] as? String ?? currency,
            includeCost: (result["includeCost"] as? Bool) ?? includeCost,
            summaryColumns: columns("summaryColumns"),
            lineColumns: columns("lineColumns"),
            summaryRows: ((result["summaryRows"] as? [Any]) ?? []).map(cells),
            summaryTotals: cells(result["summaryTotals"]),
            lineRows: ((result["lineRows"] as? [Any]) ?? []).map(cells),
            costKeys: Set(costKeys)
        )
    }

    /// `variationExportFileName(jobNumber)` — "{job number}-variations.xlsx".
    nonisolated static func variationExportFileName(jobNumber: String) -> String {
        (callJSON("variationExportFileName", arguments: [jobNumber]) as? String) ?? "variations.xlsx"
    }

    /// The time on the workbook's Generated line (`variationWorkbookText`, header row 3): "15 Nov 2026, 14:05". The job,
    /// company, name and count are not part of it, so they are left blank. '' when the script did not answer.
    nonisolated static func variationWorkbookGeneratedAtText(timeZone: String, now: Date) -> String {
        let input: [String: Any] = [
            "jobNumber": "", "jobName": "", "companyName": "", "generatedBy": "", "count": 0,
            "generatedAtMs": Int64((now.timeIntervalSince1970 * 1000).rounded()), "timeZone": timeZone,
        ]
        let answer = callJSON("variationWorkbookText", arguments: [input]) as? [String: Any]
        let header = answer?["header"] as? [[String: Any]] ?? []
        return header.last?["value"] as? String ?? ""
    }

    // MARK: - Tracker

    /// RULEBOOK 1.63.0 §22 `variationTrackerOrder(rows)`: the live ids in the one tracker order — stored `sequence`, then
    /// the VO number, then the id — the order `variationRenumberPlan` reads, so the list and the tracker agree.
    nonisolated static func variationTrackerOrder(rows: [[String: Any]]) -> [String]? {
        (callJSON("variationTrackerOrder", arguments: [rows]) as? [Any])?.compactMap { $0 as? String }
    }

    /// `variationRenumberPlan({ rows, order, prefix, padding, orderLocked })`: the tracker's order and numbers, pinned
    /// rows in their places. `refused` is `VARIATION_ORDER_LOCKED_MESSAGE` when the order is locked.
    nonisolated static func variationRenumberPlan(
        rows: [[String: Any]],
        order: [String] = [],
        prefix: String,
        padding: Int,
        orderLocked: Bool
    ) -> (rows: [RulebookVariationPlanRow], refused: String?)? {
        let input: [String: Any] = ["rows": rows, "order": order, "prefix": prefix, "padding": padding, "orderLocked": orderLocked]
        guard let result = callJSON("variationRenumberPlan", arguments: [input]) as? [String: Any] else { return nil }
        let planRows: [RulebookVariationPlanRow] = ((result["rows"] as? [Any]) ?? []).compactMap { entry in
            guard let row = CanonicalDocumentRow(entry) else { return nil }
            return RulebookVariationPlanRow(
                id: row.id,
                from: row.text("from"),
                to: row.text("to"),
                changed: row.bool("changed"),
                pinned: row.bool("pinned"),
                sequence: Int(row.number("sequence") ?? 0)
            )
        }
        return (planRows, result["refused"] as? String)
    }

    /// RULEBOOK 1.63.0 §22 `variationStatusWriteFields(status)`: the number lock written with a status change —
    /// Submitted and Closed lock it, Open unlocks it in the same write (a reopened variation is unpinned). The status is
    /// read with `normalizeVariationStatus`, the reader `variationIsPinned` uses, so a legacy `sent` / `complete` /
    /// `done` locks and pins alike. Falls back to the same reading when the script does not answer.
    nonisolated static func variationStatusLocksNumber(status: String) -> Bool {
        let result = callJSON("variationStatusWriteFields", arguments: [status]) as? [String: Any]
        if let locked = result?["voNumberLocked"] as? Bool { return locked }
        let word = status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ["submitted", "sent", "closed", "complete", "completed", "done"].contains(word)
    }

    /// `variationIsPinned(row)`: Submitted and Closed keep their place and number (1.63.0: the status decides; a lock
    /// left on a reopened Open variation no longer pins it).
    nonisolated static func variationIsPinned(status: String, voNumberLocked: Bool) -> Bool {
        (callJSON("variationIsPinned", arguments: [["status": status, "voNumberLocked": voNumberLocked]]) as? Bool) ?? false
    }

    // MARK: - Tracker drag (owner decision 23 Nov: the iPhone tracker reorders as web does)

    /// `variationRenumberPlan(...)` with its `changes` (the rows whose number or position changes) — what a save writes.
    nonisolated static func variationRenumberPlanChanges(
        rows: [[String: Any]],
        order: [String],
        prefix: String,
        padding: Int,
        orderLocked: Bool
    ) -> (rows: [RulebookVariationPlanRow], changes: [RulebookVariationPlanRow], refused: String?)? {
        let input: [String: Any] = ["rows": rows, "order": order, "prefix": prefix, "padding": padding, "orderLocked": orderLocked]
        guard let result = callJSON("variationRenumberPlan", arguments: [input]) as? [String: Any] else { return nil }
        func planRows(_ key: String) -> [RulebookVariationPlanRow] {
            ((result[key] as? [Any]) ?? []).compactMap { entry in
                guard let row = CanonicalDocumentRow(entry) else { return nil }
                return RulebookVariationPlanRow(
                    id: row.id,
                    from: row.text("from"),
                    to: row.text("to"),
                    changed: row.bool("changed"),
                    pinned: row.bool("pinned"),
                    sequence: Int(row.number("sequence") ?? 0)
                )
            }
        }
        return (planRows("rows"), planRows("changes"), result["refused"] as? String)
    }

    /// `variationRenumberConflict(base, live)`: the variations changed since the tracker loaded them. Nil when the
    /// script did not answer (the caller refuses the save).
    nonisolated static func variationRenumberConflict(base: [[String: Any]], live: [[String: Any]]) -> Bool? {
        callJSON("variationRenumberConflict", arguments: [base, live]) as? Bool
    }

    /// `variationStaleNumberLocks(rows)` (1.63.0): Open variations still storing `voNumberLocked: true`.
    nonisolated static func variationStaleNumberLocks(rows: [[String: Any]]) -> [String]? {
        (callJSON("variationStaleNumberLocks", arguments: [rows]) as? [Any])?.compactMap { $0 as? String }
    }

    /// `variationRenumberMissingRefusal(changes, storedIds)`: `.some(nil)` when every changed row has its
    /// `variations/{id}` document, `.some(message)` otherwise, nil when the script did not answer.
    nonisolated static func variationRenumberMissingRefusal(changes: [RulebookVariationPlanRow], storedIds: [String]) -> String?? {
        let rows: [[String: Any]] = changes.map { ["id": $0.id, "from": $0.from] }
        guard let value = callJSON("variationRenumberMissingRefusal", arguments: [rows, storedIds]) else { return nil }
        if value is NSNull { return .some(nil) }
        guard let message = value as? String else { return nil }
        return .some(message)
    }

    /// `variationRenumberWriteFields({ stored, to, sequence, at, byUid })`: the fields to update on one variation (or its
    /// settings copy), Firestore values; `.some(nil)` when nothing changes; nil when the script did not answer.
    nonisolated static func variationRenumberWriteFields(
        stored: [String: Any],
        to: String,
        sequence: Int,
        at: Timestamp,
        byUid: String
    ) -> [String: Any]?? {
        let input: [String: Any] = [
            "stored": peopleDocumentJSON(stored),
            "to": to,
            "sequence": sequence,
            "at": FirebaseBackend.firestoreJSON(at),
            "byUid": byUid,
        ]
        guard let value = callJSON("variationRenumberWriteFields", arguments: [input]) else { return nil }
        if value is NSNull { return .some(nil) }
        guard let set = (value as? [String: Any])?["set"] as? [String: Any] else { return nil }
        var fields: [String: Any] = [:]
        for (key, entry) in set { fields[key] = ScriptFirestoreValue.native(entry) }
        return .some(fields)
    }

    /// `variationTrackerWriteFields(stored, { kind: 'renumbered' })` with its values: the version one up, the old
    /// 5-minute lock removed. `.some(nil)` when nothing changes; nil when the script did not answer.
    nonisolated static func variationTrackerRenumberedFields(stored: [String: Any]) -> [String: Any]?? {
        variationTrackerActionFields(stored: stored, action: ["kind": "renumbered"])
    }

    /// `variationTrackerWriteFields(stored, { kind: 'unlockOrder' })` with its values: `orderLocked: false` and the
    /// lock's who / when removed. `.some(nil)` when nothing changes; nil when the script did not answer.
    nonisolated static func variationTrackerUnlockOrderFields(stored: [String: Any]) -> [String: Any]?? {
        variationTrackerActionFields(stored: stored, action: ["kind": "unlockOrder"])
    }

    /// `variationTrackerWriteFields(stored, action)` as Firestore update fields (removed keys as `FieldValue.delete()`).
    nonisolated private static func variationTrackerActionFields(stored: [String: Any], action: [String: Any]) -> [String: Any]?? {
        guard let value = callJSON("variationTrackerWriteFields", arguments: [peopleDocumentJSON(stored), action]) else { return nil }
        if value is NSNull { return .some(nil) }
        guard let row = value as? [String: Any], let set = row["set"] as? [String: Any] else { return nil }
        var fields: [String: Any] = [:]
        for (key, entry) in set { fields[key] = ScriptFirestoreValue.native(entry) }
        for key in ((row["remove"] as? [Any]) ?? []).compactMap({ $0 as? String }) { fields[key] = FieldValue.delete() }
        return .some(fields)
    }

    /// `canRenumberVariations(role, { managesJob })`: admins and super admins outside operative mode, and a manager
    /// who is one of the job's managers (`isJobManager`). Operatives never.
    nonisolated static func canRenumberVariations(_ role: CanonicalStaffAccountRole, managesJob: Bool) -> Bool {
        let input: [String: Any] = [
            "isSuperAdmin": role.isSuperAdmin, "isAdmin": role.isAdmin,
            "isManager": role.isManager, "isOperativeMode": role.isOperativeMode,
        ]
        return (callJSON("canRenumberVariations", arguments: [input, ["managesJob": managesJob]]) as? Bool) ?? false
    }

    /// `isJobManager(viewer, job, managers)`: the viewer is one of the job's managers (any id, or a managers row on
    /// their email).
    nonisolated static func isJobManager(_ viewer: JobAccessViewer, job: [String: Any], managers: [[String: Any]]) -> Bool {
        (callJSON("isJobManager", arguments: [viewer.json, job, managers]) as? Bool) ?? false
    }

    /// `VARIATION_RENUMBER_STALE_MESSAGE`.
    nonisolated static var variationRenumberStaleMessage: String {
        constant("VARIATION_RENUMBER_STALE_MESSAGE", as: String.self) ?? "Someone else changed the variations — reload"
    }

    /// `VARIATION_PINNED_MESSAGE`.
    nonisolated static var variationPinnedMessage: String {
        constant("VARIATION_PINNED_MESSAGE", as: String.self) ?? ""
    }

    /// RULEBOOK 1.105.0 §22 `variationPinnedMoveText(row, { mayReopen })`: "VO-003 is submitted and locked. " +
    /// `VARIATION_PINNED_MESSAGE`, then the reopen help when `mayReopen` is given (true: how to reopen it; false: who can).
    nonisolated static func variationPinnedMoveText(voNumber: String, status: String, mayReopen: Bool? = nil) -> String {
        let row: [String: Any] = ["voNumber": voNumber, "status": status]
        var options: [String: Any] = [:]
        if let mayReopen { options["mayReopen"] = mayReopen }
        return (callJSON("variationPinnedMoveText", arguments: [row, options]) as? String) ?? variationPinnedMessage
    }

    /// RULEBOOK 1.105.0 `VARIATION_REOPEN_BUTTON_LABEL` ("Reopen").
    nonisolated static var variationReopenButtonLabel: String {
        constant("VARIATION_REOPEN_BUTTON_LABEL", as: String.self) ?? "Reopen"
    }

    /// RULEBOOK 1.105.0 `VARIATION_UNLOCK_ORDER_BUTTON_LABEL` ("Unlock order").
    nonisolated static var variationUnlockOrderButtonLabel: String {
        constant("VARIATION_UNLOCK_ORDER_BUTTON_LABEL", as: String.self) ?? "Unlock order"
    }

    /// RULEBOOK 1.105.0 `VARIATION_ORDER_UNLOCKED_MESSAGE`.
    nonisolated static var variationOrderUnlockedMessage: String {
        constant("VARIATION_ORDER_UNLOCKED_MESSAGE", as: String.self) ?? ""
    }

    /// RULEBOOK 1.105.0 `variationReopenedMessage(voNumber)`: "VO-003 is open again. Drag it to its new place."
    nonisolated static func variationReopenedMessage(voNumber: String) -> String {
        (callJSON("variationReopenedMessage", arguments: [voNumber]) as? String) ?? ""
    }

    /// RULEBOOK 1.105.0 `variationRenumberSavedMessage(changed, copiesFailed)`.
    nonisolated static func variationRenumberSavedMessage(changed: [(from: String, to: String)], copiesFailed: Bool) -> String {
        let rows: [[String: Any]] = changed.map { ["from": $0.from, "to": $0.to] }
        return (callJSON("variationRenumberSavedMessage", arguments: [rows, copiesFailed]) as? String) ?? ""
    }

    /// RULEBOOK 1.105.0 `variationRenumberFailedMessage(reason)`: "Nothing was renumbered: …" or "Nothing was renumbered."
    nonisolated static func variationRenumberFailedMessage(_ reason: String) -> String {
        (callJSON("variationRenumberFailedMessage", arguments: [reason]) as? String) ?? ""
    }

    // MARK: - Change the number of an open variation (RULEBOOK 1.107.0 §22, owner decision 7 Dec "Build it now")

    /// `variationNumberChangeChoice({ typed, variationId, variations, tracker, role, managesJob })`. `variations` are
    /// every stored variation of the job, removed ones included (`Variation.rulebookInput`: `numberHistory`, `status`,
    /// `statusHistory`, `submittedAt`, `closedAt`, `voNumberLocked`). Nil when the script did not answer.
    nonisolated static func variationNumberChangeChoice(
        typed: String,
        variationId: String,
        variations: [[String: Any]],
        prefix: String,
        padding: Int,
        orderLocked: Bool,
        role: CanonicalStaffAccountRole,
        managesJob: Bool
    ) -> RulebookVariationNumberChoice? {
        let input: [String: Any] = [
            "typed": typed,
            "variationId": variationId,
            "variations": variations,
            "tracker": ["prefix": prefix, "padding": padding, "orderLocked": orderLocked],
            "role": [
                "isSuperAdmin": role.isSuperAdmin, "isAdmin": role.isAdmin,
                "isManager": role.isManager, "isOperativeMode": role.isOperativeMode,
            ],
            "managesJob": managesJob,
        ]
        guard let result = callJSON("variationNumberChangeChoice", arguments: [input]) as? [String: Any] else { return nil }
        if (result["ok"] as? Bool) == true, let number = result["number"] as? String {
            return .allowed(number: number, needsConfirm: result["needsConfirm"] as? String)
        }
        guard let message = result["message"] as? String else { return nil }
        return .refused(message)
    }

    /// `normalizeVariationNumberInput(typed, prefix, padding)`: "4" → "VO-004"; `error` is "blank" or "format".
    nonisolated static func normalizeVariationNumberInput(_ typed: String, prefix: String, padding: Int) -> (number: String, error: String?)? {
        guard let result = callJSON("normalizeVariationNumberInput", arguments: [typed, prefix, padding]) as? [String: Any] else { return nil }
        return (result["number"] as? String ?? "", result["error"] as? String)
    }

    /// `variationNumberChangeWriteFields({ stored, variationId, variations, tracker, number, at, byUid, platform: "ios" })`
    /// as Firestore values: `set` (`voNumber`, `numberHistory`, `updatedAt`, `updatedByUid`, `updatedBy`, `updatedFrom`
    /// and, from 1.108.0, `sequence` — the place its new number belongs, written as an Int) and `clearStaleLockFirst`.
    /// `variations` are every stored variation of the job, removed included (`Variation.rulebookInput`); `prefix` /
    /// `padding` are the tracker's. `.some(nil)` when nothing is written (pinned, blank, already its number); nil when
    /// the script did not answer.
    nonisolated static func variationNumberChangeWriteFields(
        stored: [String: Any],
        variationId: String,
        variations: [[String: Any]],
        prefix: String,
        padding: Int,
        number: String,
        at: Timestamp,
        byUid: String
    ) -> (set: [String: Any], clearStaleLockFirst: Bool)?? {
        let input: [String: Any] = [
            "stored": peopleDocumentJSON(stored),
            "variationId": variationId,
            "variations": variations,
            "tracker": ["prefix": prefix, "padding": padding],
            "number": number,
            "at": FirebaseBackend.firestoreJSON(at),
            "byUid": byUid,
            "platform": "ios",
        ]
        guard let value = callJSON("variationNumberChangeWriteFields", arguments: [input]) else { return nil }
        if value is NSNull { return .some(nil) }
        guard let row = value as? [String: Any], let set = row["set"] as? [String: Any] else { return nil }
        var fields: [String: Any] = [:]
        for (key, entry) in set { fields[key] = ScriptFirestoreValue.native(entry) }
        // 1.108.0: `sequence` is a whole place; a JS number arrives as a double-backed NSNumber, so it is written as Int.
        if let place = fields["sequence"] as? NSNumber { fields["sequence"] = place.intValue }
        return .some((fields, (row["clearStaleLockFirst"] as? Bool) ?? false))
    }

    /// `variationNumberChangeTrackerWriteFields(stored, { parentId, parentType, actorUid, at })`: the tracker write that
    /// goes in the same transaction as every number change. `create` true: write `fields` with a transaction set;
    /// otherwise a partial update (removed keys as `FieldValue.delete()`). Nil when the script did not answer.
    nonisolated static func variationNumberChangeTrackerWriteFields(
        stored: [String: Any]?,
        parentId: String,
        parentType: String,
        actorUid: String,
        at: Timestamp
    ) -> (fields: [String: Any], create: Bool)? {
        let options: [String: Any] = [
            "parentId": parentId, "parentType": parentType, "actorUid": actorUid, "at": FirebaseBackend.firestoreJSON(at),
        ]
        let storedJSON: Any = stored.map { peopleDocumentJSON($0) as Any } ?? NSNull()
        guard let row = callJSON("variationNumberChangeTrackerWriteFields", arguments: [storedJSON, options]) as? [String: Any],
              let set = row["set"] as? [String: Any] else { return nil }
        let create = (row["create"] as? Bool) ?? false
        var fields: [String: Any] = [:]
        for (key, entry) in set { fields[key] = ScriptFirestoreValue.native(entry) }
        if !create {
            for key in ((row["remove"] as? [Any]) ?? []).compactMap({ $0 as? String }) { fields[key] = FieldValue.delete() }
        }
        return (fields, create)
    }

    /// `VARIATION_NUMBER_CHANGE_BUTTON_LABEL` ("Change number").
    nonisolated static var variationNumberChangeButtonLabel: String {
        constant("VARIATION_NUMBER_CHANGE_BUTTON_LABEL", as: String.self) ?? "Change number"
    }

    /// `VARIATION_NUMBER_REUSE_CONFIRM_BUTTON_LABEL` ("Use it again").
    nonisolated static var variationNumberReuseConfirmButtonLabel: String {
        constant("VARIATION_NUMBER_REUSE_CONFIRM_BUTTON_LABEL", as: String.self) ?? "Use it again"
    }

    /// `VARIATION_REMOVE_NUMBER_TEXT`: what happens to a removed variation's number.
    nonisolated static var variationRemoveNumberText: String {
        constant("VARIATION_REMOVE_NUMBER_TEXT", as: String.self) ?? ""
    }

    /// `variationRemoveConfirmText(voNumber)`: the Remove question.
    nonisolated static func variationRemoveConfirmText(voNumber: String) -> String {
        (callJSON("variationRemoveConfirmText", arguments: [voNumber]) as? String) ?? ""
    }

    /// `VARIATION_TRACKER_NUMBER_NOTE`: the tracker's note on numbers.
    nonisolated static var variationTrackerNumberNote: String {
        constant("VARIATION_TRACKER_NUMBER_NOTE", as: String.self) ?? ""
    }

    /// `VARIATION_NUMBER_HELP_TEXT`: the help sentence on VO numbers.
    nonisolated static var variationNumberHelpText: String {
        constant("VARIATION_NUMBER_HELP_TEXT", as: String.self) ?? ""
    }

    // MARK: - Evidence

    /// `variationEvidenceKeys(stored)`: the storage paths (else ids) of the evidence on a stored variation.
    nonisolated static func variationEvidenceKeys(stored: [String: Any]?) -> [String]? {
        (callJSON("variationEvidenceKeys", arguments: [peopleDocumentJSON(stored ?? [:])]) as? [Any])?.compactMap { $0 as? String }
    }

    /// `variationEvidenceAddWriteFields(stored, entries)`. Entries are script JSON (no Timestamps: `uploadedAt` in ms is
    /// replaced by the caller's native value before writing).
    nonisolated static func variationEvidenceAddWriteFields(stored: [String: Any]?, entries: [[String: Any]]) -> RulebookVariationEvidenceAdd? {
        guard let result = callJSON("variationEvidenceAddWriteFields", arguments: [peopleDocumentJSON(stored ?? [:]), entries]) as? [String: Any] else {
            return nil
        }
        func strings(_ key: String) -> [String] { ((result[key] as? [Any]) ?? []).compactMap { $0 as? String } }
        return RulebookVariationEvidenceAdd(
            set: result["set"] as? [String: Any],
            added: strings("added"),
            alreadyLinked: strings("alreadyLinked"),
            refused: strings("refused")
        )
    }
}
