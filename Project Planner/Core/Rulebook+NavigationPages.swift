import Foundation

/// RULEBOOK 1.119.0 §35 `NAVIGATION_PAGE_KEYS`: the main pages, in the iPhone's order. The tab bar shows the keys
/// `navigationPages` returns; which page a key opens (and its title, icon and tab tag) stays in SwiftUI.
enum RulebookNavigationPage: String, CaseIterable, Sendable {
    case home, projects, smallWorks, operatives, annualLeave, managers, wholesalers, subContractors, settings, help
}

extension CanonicalBusinessEngine {
    /// The pages everyone gets plus Help: §35 "not known yet". Used only when the script does not answer, so a failure
    /// never shows more than a person who is not known yet would get.
    nonisolated static let navigationPagesNotKnownYet: [RulebookNavigationPage] = [
        .home, .projects, .smallWorks, .annualLeave, .settings, .help,
    ]

    /// RULEBOOK 1.119.0 §35 `navigationPages(user, { profileLoading })`: which main pages this person gets, in
    /// `NAVIGATION_PAGE_KEYS` order. `subject` is `AppUser.permissionSubject` (or a users document as stored), nil
    /// before the profile is read. Owner decisions 8 Dec 2026 Q1–Q6.
    nonisolated static func navigationPages(_ subject: [String: Any]?, profileLoading: Bool) -> [RulebookNavigationPage] {
        let user: Any = subject.map { $0 as Any } ?? NSNull()
        guard let raw = callJSON("navigationPages", arguments: [user, ["profileLoading": profileLoading]]) as? [String] else {
            return navigationPagesNotKnownYet
        }
        return raw.compactMap(RulebookNavigationPage.init(rawValue:))
    }

    /// RULEBOOK 1.141.0 §35 `canOpenClients(user)`: everyone above operative level, and yes before the profile is read.
    nonisolated static func canOpenClients(_ subject: [String: Any]?) -> Bool? {
        callJSON("canOpenClients", arguments: [subject.map { $0 as Any } ?? NSNull()]) as? Bool
    }

    /// RULEBOOK 1.141.0 §35 `canOpenJobTypes(user)`: the Job types page, admins and super admins. Not the gate of a job
    /// form's own "Manage job types".
    nonisolated static func canOpenJobTypes(_ subject: [String: Any]?) -> Bool? {
        callJSON("canOpenJobTypes", arguments: [subject.map { $0 as Any } ?? NSNull()]) as? Bool
    }

    /// RULEBOOK 1.141.0 §38 `homeQuickActionOrderStorageKey(uid)`: the device key of the saved Home tile order.
    nonisolated static func homeQuickActionOrderStorageKey(_ uid: String) -> String {
        callJSON("homeQuickActionOrderStorageKey", arguments: [uid]) as? String ?? "homeQuickActionOrder.\(uid)"
    }

    /// RULEBOOK 1.141.0 §38 `homeQuickActionHintStorageKey(uid)`: the device key that says the tile hint was shown.
    nonisolated static func homeQuickActionHintStorageKey(_ uid: String) -> String {
        callJSON("homeQuickActionHintStorageKey", arguments: [uid]) as? String ?? "homeQuickActionCustomizeHint.\(uid)"
    }
}
