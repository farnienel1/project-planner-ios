//
//  Rulebook+Clients.swift
//  Project Planner
//
//  RULEBOOK 1.158.0 (web `lib/canonical/clients.ts` and `navigationPages.ts`): clients. Every answer comes from the
//  packed script through `CanonicalBusinessEngine.callJSON`; nothing is decided here.
//

import Foundation

/// `clientEditFields(opened, form)` answer: only what this person changed on Edit client.
nonisolated struct CanonicalClientEdit {
    /// The changed boxes and their trimmed text; '' for an emptied one.
    let set: [String: String]
    let removeKeys: [String]
    /// False: nothing changed, write nothing.
    let changed: Bool

    init?(_ value: Any?) {
        guard let row = value as? [String: Any],
              let set = row["set"] as? [String: String],
              let remove = row["remove"] as? [Any],
              let changed = row["changed"] as? Bool else { return nil }
        self.set = set
        removeKeys = remove.compactMap { $0 as? String }
        self.changed = changed
    }

    /// The change laid over `client` as it is now, never the older copy the form opened. An emptied box reads as nil,
    /// as `parseClientDocument` rows do.
    @MainActor func applied(to client: Client) -> Client {
        func box(_ key: String, _ current: String?) -> String? {
            if removeKeys.contains(key) { return nil }
            guard let value = set[key] else { return current }
            return value.isEmpty ? nil : value
        }
        var next = client
        next.name = set["name"] ?? client.name
        next.email = box("email", client.email)
        next.phone = box("phone", client.phone)
        next.address = box("address", client.address)
        if changed { next.updatedAt = Date() }
        return next
    }
}

extension CanonicalBusinessEngine {
    /// `clientEditFields(opened, form)` (§1): `opened` is the client the boxes were filled from when the form opened,
    /// `form` the client as typed (an emptied box, nil here, is sent as ''). `contactPerson` has no box and is never
    /// written. Nil when the script did not answer.
    @MainActor static func clientEditFields(opened: Client, form: Client) -> CanonicalClientEdit? {
        func boxes(_ client: Client) -> [String: Any] {
            [
                "name": client.name,
                "email": client.email ?? "",
                "phone": client.phone ?? "",
                "address": client.address ?? "",
            ]
        }
        var before = boxes(opened)
        before["id"] = opened.documentId
        before["contactPerson"] = opened.contactPerson ?? ""
        return CanonicalClientEdit(callJSON("clientEditFields", arguments: [before, boxes(form)]))
    }

    /// `clientCreateDocument(form, { id, organizationId, createdAtMs })` (§1): a new `clients/{id}`. `createdAt` is in
    /// epoch milliseconds, for the caller to store as a Timestamp; `updatedAt` and the write metadata are the caller's.
    /// Nil when the script refused or did not answer.
    @MainActor static func clientCreateFields(_ client: Client, organizationId: String) -> [String: Any]? {
        let form: [String: Any] = [
            "name": client.name,
            "contactPerson": client.contactPerson ?? "",
            "email": client.email ?? "",
            "phone": client.phone ?? "",
            "address": client.address ?? "",
        ]
        let context: [String: Any] = [
            "id": client.documentId,
            "organizationId": organizationId,
            "createdAtMs": Int64((client.createdAt.timeIntervalSince1970 * 1000).rounded()),
        ]
        guard let answer = callJSON("clientCreateDocument", arguments: [form, context]) as? [String: Any],
              answer["ok"] as? Bool == true else { return nil }
        return answer["set"] as? [String: Any]
    }

    /// `clientsListOrder(clients)` (owner 23 Dec: "The clients list is in name order, ignoring capitals"): by name, then
    /// by id. The list as given when the script did not answer.
    @MainActor static func clientsListOrder(_ clients: [Client]) -> [Client] {
        let rows: [[String: Any]] = clients.enumerated().map { ["id": $0.element.documentId, "name": $0.element.name, "_i": $0.offset] }
        guard let answer = worksValue("clientsListOrder", [rows]) as? [[String: Any]] else { return clients }
        let ordered = answer.compactMap { row -> Client? in
            guard let index = (row["_i"] as? NSNumber)?.intValue, clients.indices.contains(index) else { return nil }
            return clients[index]
        }
        return ordered.count == clients.count ? ordered : clients
    }

    /// `canDeleteClient(user)` (§35, owner 23 Dec: "Only admins see Delete client."): admin level, never before the
    /// person is known. `subject` is `AppUser.permissionSubject`. False when the script did not answer.
    nonisolated static func canDeleteClient(_ subject: [String: Any]?) -> Bool {
        let user: Any = subject.map { $0 as Any } ?? NSNull()
        return callJSON("canDeleteClient", arguments: [user]) as? Bool ?? false
    }
}
