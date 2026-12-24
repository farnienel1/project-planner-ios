//
//  Rulebook+Clients.swift
//  Project Planner
//
//  RULEBOOK 1.158.0 (web `lib/canonical/clients.ts` and `navigationPages.ts`): clients. Every answer comes from the
//  packed script through `CanonicalBusinessEngine.callJSON`; nothing is decided here.
//

import Foundation

extension CanonicalBusinessEngine {
    /// `canDeleteClient(user)` (§35, owner 23 Dec: "Only admins see Delete client."): admin level, never before the
    /// person is known. `subject` is `AppUser.permissionSubject`. False when the script did not answer.
    nonisolated static func canDeleteClient(_ subject: [String: Any]?) -> Bool {
        let user: Any = subject.map { $0 as Any } ?? NSNull()
        return callJSON("canDeleteClient", arguments: [user]) as? Bool ?? false
    }
}
