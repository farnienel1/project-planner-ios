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
}
