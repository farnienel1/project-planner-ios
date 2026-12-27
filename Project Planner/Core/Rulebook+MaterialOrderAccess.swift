//
//  Rulebook+MaterialOrderAccess.swift
//  Project Planner
//
//  Rulebook 1.15.0 (docs/RULEBOOK.md §16): who sends material quotes and orders (`canSendMaterialOrders`: admins and
//  super admins outside operative mode, and managers; never an operative) and to whom (`materialOrderRecipientCheck`:
//  saved wholesaler contacts, the sender's own copy, at most `MATERIAL_ORDER_TYPED_RECIPIENTS_MAX` typed addresses).
//  Answers come from the packed script; nothing is decided here.
//

import Foundation

/// `materialOrderRecipientCheck` result.
nonisolated struct MaterialOrderRecipientCheckResult: Equatable, Sendable {
    let ok: Bool
    /// `invalid`, `none` or `too_many_typed` when refused.
    let reason: String?
    let message: String?
    let saved: [String]
    let typed: [String]
}

extension CanonicalBusinessEngine {
    /// `canSendMaterialOrders(viewer)` for a staff role. False when the script did not answer.
    nonisolated static func canSendMaterialOrders(_ role: CanonicalStaffAccountRole) -> Bool {
        let viewer: [String: Any] = [
            "isSuperAdmin": role.isSuperAdmin,
            "isAdmin": role.isAdmin,
            "isManager": role.isManager,
            "isOperativeMode": role.isOperativeMode,
        ]
        return callJSON("canSendMaterialOrders", arguments: [viewer]) as? Bool ?? false
    }

    /// RULEBOOK 1.33.0 §16 `canManageMaterialCatalogue(viewer)`: who adds, edits and deletes Materials catalogue items
    /// and prices — admins and super admins outside operative mode only. False when the script did not answer.
    nonisolated static func canManageMaterialCatalogue(_ role: CanonicalStaffAccountRole) -> Bool {
        let viewer: [String: Any] = [
            "isSuperAdmin": role.isSuperAdmin,
            "isAdmin": role.isAdmin,
            "isManager": role.isManager,
            "isOperativeMode": role.isOperativeMode,
        ]
        return callJSON("canManageMaterialCatalogue", arguments: [viewer]) as? Bool ?? false
    }

    /// `MATERIAL_ORDER_TYPED_RECIPIENTS_MAX` (3).
    nonisolated static var materialOrderTypedRecipientsMax: Int {
        constant("MATERIAL_ORDER_TYPED_RECIPIENTS_MAX", as: Int.self) ?? 3
    }

    /// `MATERIAL_ORDER_TYPED_RECIPIENTS_MESSAGE`.
    nonisolated static var materialOrderTypedRecipientsMessage: String {
        constant("MATERIAL_ORDER_TYPED_RECIPIENTS_MESSAGE", as: String.self)
            ?? "Add at most 3 email addresses that are not saved on a wholesaler. Save a regular supplier as a wholesaler contact."
    }

    /// `materialOrderRecipientCheck({ recipients, savedContactEmails, senderEmail })`. Nil when the script did not answer.
    nonisolated static func materialOrderRecipientCheck(
        recipients: [String],
        savedContactEmails: [String],
        senderEmail: String?
    ) -> MaterialOrderRecipientCheckResult? {
        var input: [String: Any] = ["recipients": recipients, "savedContactEmails": savedContactEmails]
        if let senderEmail, !senderEmail.isEmpty { input["senderEmail"] = senderEmail }
        guard let row = callJSON("materialOrderRecipientCheck", arguments: [input]) as? [String: Any],
              let ok = row["ok"] as? Bool else { return nil }
        return MaterialOrderRecipientCheckResult(
            ok: ok,
            reason: row["reason"] as? String,
            message: row["message"] as? String,
            saved: (row["saved"] as? [Any])?.compactMap { $0 as? String } ?? [],
            typed: (row["typed"] as? [Any])?.compactMap { $0 as? String } ?? []
        )
    }

    /// RULEBOOK 1.147.0 §28 `materialOneOffRecipient(name, email)`: a typed recipient, trimmed; nil until there is a name
    /// and an email with an "@".
    nonisolated static func materialOneOffRecipient(name: String, email: String) -> (name: String, email: String)? {
        guard let row = callJSON("materialOneOffRecipient", arguments: [name, email]) as? [String: Any],
              let cleanName = row["name"] as? String, let cleanEmail = row["email"] as? String else { return nil }
        return (cleanName, cleanEmail)
    }

    /// `materialOneOffNeedsName(name, email)`: an email typed without a name.
    nonisolated static func materialOneOffNeedsName(name: String, email: String) -> Bool {
        callJSON("materialOneOffNeedsName", arguments: [name, email]) as? Bool ?? false
    }

    /// `MATERIAL_ONE_OFF_NEEDS_NAME_MESSAGE`.
    nonisolated static var materialOneOffNeedsNameMessage: String {
        constant("MATERIAL_ONE_OFF_NEEDS_NAME_MESSAGE", as: String.self) ?? "Add a name to include this email."
    }

    /// RULEBOOK 1.160.0 §28 (owner 23 Dec) `materialOneOffRecipientsWith(rows, recipient, known)`: the one-off list once
    /// `typed` is added. `order` holds places in `listed`, and `listed.count` for the typed address: it replaces the row
    /// with the same address and goes last. With `message` (a fourth typed address) the list is unchanged and nothing is
    /// added or sent. Nil when the script did not answer.
    nonisolated static func materialOneOffRecipientsWith(
        listed: [String],
        typed: String,
        savedContactEmails: [String],
        senderEmail: String?
    ) -> (order: [Int], message: String?)? {
        let rows = listed.enumerated().map { ["email": $0.element, "place": $0.offset] as [String: Any] }
        var known: [String: Any] = ["savedContactEmails": savedContactEmails]
        if let senderEmail, !senderEmail.isEmpty { known["senderEmail"] = senderEmail }
        let recipient: [String: Any] = ["email": typed, "place": listed.count]
        guard let answer = callJSON("materialOneOffRecipientsWith", arguments: [rows, recipient, known]) as? [String: Any],
              let kept = answer["rows"] as? [[String: Any]] else { return nil }
        let order = kept.compactMap { ($0["place"] as? NSNumber)?.intValue }.filter { (0...listed.count).contains($0) }
        return (order, answer["message"] as? String)
    }

    /// RULEBOOK 1.156.0 §28 `materialCatalogueItemFromLine(input)`: the stored shape of the catalogue item a typed line adds
    /// (JSON values, `createdAt` in milliseconds). Nil when nothing is added: a line picked from the catalogue, a row with
    /// that name or code already there, or a viewer who may not manage the catalogue.
    nonisolated static func materialCatalogueItemFromLine(
        _ line: [String: Any],
        catalogue: [[String: Any]],
        viewer: CanonicalStaffAccountRole,
        newId: String,
        createdAt: Date,
        createdByUserId: String,
        createdByName: String
    ) -> [String: Any]? {
        let input: [String: Any] = [
            "line": line,
            "catalogue": catalogue,
            "viewer": [
                "isSuperAdmin": viewer.isSuperAdmin,
                "isAdmin": viewer.isAdmin,
                "isManager": viewer.isManager,
                "isOperativeMode": viewer.isOperativeMode,
            ],
            "newId": newId,
            "nowMs": createdAt.timeIntervalSince1970 * 1000,
            "createdByUserId": createdByUserId,
            "createdByName": createdByName,
        ]
        let answer = callJSON("materialCatalogueItemFromLine", arguments: [input]) as? [String: Any]
        return answer?["set"] as? [String: Any]
    }

    /// RULEBOOK 1.156.0 §28 `wholesalerHistoryMatches(record, filter)` for the picked materials day: the company's day of the
    /// materials list, or of the send when the record has none.
    nonisolated static func wholesalerSendIsOnDay(
        requestType: String,
        sentAt: Date,
        materialsDate: Date?,
        dayKey: String,
        timeZone: String = OrganizationRulebookContext.timeZoneIdentifier
    ) -> Bool {
        let record: [String: Any] = [
            "requestType": requestType,
            "sentAtMs": sentAt.timeIntervalSince1970 * 1000,
            "materialsDateMs": RulebookJSON.orNull(materialsDate.map { $0.timeIntervalSince1970 * 1000 }),
            "lines": [[String: Any]](),
        ]
        let filter: [String: Any] = ["requestType": requestType, "dayKey": dayKey, "timeZone": timeZone]
        return callJSON("wholesalerHistoryMatches", arguments: [record, filter]) as? Bool ?? false
    }

    /// RULEBOOK 1.147.0 §16 `materialSendRetryStep(input)`: what follows a failed send. `afterSeconds` is the wait before the
    /// next quick retry, nil to stop; `reason` is why it stopped (`offline`, `unconfirmed`, `stillSending`, `refused`).
    /// Nil when the script did not answer: never retried.
    nonisolated static func materialSendRetryStep(
        failure: String,
        isOnline: Bool,
        retriesSoFar: Int,
        hasRequestId: Bool
    ) -> (afterSeconds: Double?, reason: String?)? {
        let input: [String: Any] = [
            "failure": failure,
            "isOnline": isOnline,
            "retriesSoFar": retriesSoFar,
            "hasRequestId": hasRequestId,
        ]
        guard let step = callJSON("materialSendRetryStep", arguments: [input]) as? [String: Any] else { return nil }
        guard step["action"] as? String == "retry" else { return (nil, step["reason"] as? String) }
        return ((step["afterSeconds"] as? NSNumber)?.doubleValue ?? 0, nil)
    }

    /// `materialSendFailureMessage(message)`: a permission refusal in plain words, any other message as it is.
    nonisolated static func materialSendFailureMessage(_ message: String) -> String {
        callJSON("materialSendFailureMessage", arguments: [message]) as? String ?? message
    }

    /// RULEBOOK 1.156.0 §16 `canManageMaterialLine(viewer, line)` for an operative: the lines they added
    /// (`addedByUserId`), and an older line without one when its `addedBy` is their name or email. `fullName` is the name
    /// this app writes as `addedBy`. No answer: false.
    nonisolated static func operativeCanManageMaterialLine(
        userId: String,
        fullName: String,
        email: String,
        accountName: String?,
        accountEmail: String?,
        addedByUserId: String?,
        addedBy: String
    ) -> Bool {
        let person: [String: Any] = ["operativeMode": true, "firstName": fullName, "surname": "", "email": email]
        let viewer: [String: Any] = [
            "userId": userId, "person": person,
            "accountName": RulebookJSON.orNull(accountName), "accountEmail": RulebookJSON.orNull(accountEmail),
        ]
        let line: [String: Any] = ["addedByUserId": RulebookJSON.orNull(addedByUserId), "addedBy": addedBy]
        return callJSON("canManageMaterialLine", arguments: [viewer, line]) as? Bool ?? false
    }

    /// RULEBOOK 1.156.0 §28 `materialCatalogueDuplicate(item, catalogue)`: the catalogue item that is already this
    /// material (same name and product code, ignoring case and extra spaces; the brand is not compared).
    nonisolated static func materialCatalogueDuplicateId(
        name: String,
        productCode: String?,
        catalogue: [(id: String, name: String, productCode: String?)]
    ) -> String? {
        let item: [String: Any] = ["name": name, "productCode": RulebookJSON.orNull(productCode)]
        let rows: [[String: Any]] = catalogue.map { row in
            ["id": row.id, "name": row.name, "productCode": RulebookJSON.orNull(row.productCode)]
        }
        return (callJSON("materialCatalogueDuplicate", arguments: [item, rows]) as? [String: Any])?["id"] as? String
    }

    /// RULEBOOK 1.157.0 §16 `materialStatusLabel(raw)`: "Draft", "Sent for quote" or "Ordered".
    nonisolated static func materialStatusLabel(_ raw: String) -> String {
        callJSON("materialStatusLabel", arguments: [raw]) as? String ?? "Draft"
    }
}

extension CanonicalBusinessEngine {
    /// `materialDraftSend` (RULEBOOK 1.187.0 §16, point 133): "Draft ready to send" goes to `dayKey`, the nearest day with a
    /// draft, and ticks that day's drafts only. `lines`: every line of the job. Nil when the script did not answer.
    nonisolated static func materialDraftSend(
        lines: [(id: String, dayKey: String, status: String)], selectedDayKey: String
    ) -> (dayKey: String, lineIds: [String])? {
        let rows = lines.map { ["id": $0.id, "dayKey": $0.dayKey, "status": $0.status] }
        let input: [String: Any] = ["lines": rows, "selectedDayKey": selectedDayKey]
        guard let answer = callJSON("materialDraftSend", arguments: [input]) as? [String: Any],
              let dayKey = answer["dayKey"] as? String, let lineIds = answer["lineIds"] as? [String] else { return nil }
        return (dayKey, lineIds)
    }
}
