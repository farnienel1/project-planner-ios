//
//  Rulebook+MenuLabels.swift
//  Project Planner
//
//  RULEBOOK 1.133.0 §35 (P155, owner decision 20 Dec): one set of menu words for every platform, the iPhone's
//  (web `lib/canonical/menuLabels.ts`: `MENU_ITEM_LABELS`, `NAVIGATION_PAGE_LABELS`, `menuItemLabel`). A company's
//  stored `settings.uiLabels.navigationLabels` are no longer read for the menu and never written.
//

import Foundation

extension CanonicalBusinessEngine {
    /// `MENU_ITEM_LABELS`, keyed by the web menu id (`dashboard_*`, and `site_audit`). Read once.
    nonisolated static let menuItemLabels: [String: String] =
        constant("MENU_ITEM_LABELS", as: [String: String].self) ?? [:]

    /// `NAVIGATION_PAGE_LABELS`, keyed by the §35 page keys (`RulebookNavigationPage.rawValue`). Read once.
    nonisolated static let navigationPageLabels: [String: String] =
        constant("NAVIGATION_PAGE_LABELS", as: [String: String].self) ?? [:]

    /// `menuItemLabel(key, fallback)`: the menu entry's words, or `fallback` for an id the menu does not know (or
    /// when the script does not answer).
    nonisolated static func menuItemLabel(_ key: String, fallback: String) -> String {
        if let label = menuItemLabels[key], !label.isEmpty { return label }
        return (callJSON("menuItemLabel", arguments: [key, fallback]) as? String) ?? fallback
    }

    /// The words of a main page (`NAVIGATION_PAGE_LABELS[page]`), or `fallback`.
    nonisolated static func navigationPageLabel(_ page: RulebookNavigationPage, fallback: String) -> String {
        if let label = navigationPageLabels[page.rawValue], !label.isEmpty { return label }
        return fallback
    }

    /// The iPhone main-menu row ids (`MainMenuCatalog`) mapped onto the rulebook's menu ids. Rows not listed here
    /// (edit tab bar, sign out) keep their own words.
    nonisolated static let mainMenuRowMenuKeys: [String: String] = [
        "clients": "dashboard_clients",
        "projects": "dashboard_projects",
        "small_works": "dashboard_small_works",
        "operatives": "dashboard_operatives",
        "managers": "dashboard_managers",
        "holiday": "dashboard_annual_leave",
        "site_map": "dashboard_site_map",
        "site_audit": "site_audit",
        "invoicing": "dashboard_timesheets",
        "qualifications": "dashboard_qualifications",
        "my_qualifications": "dashboard_my_qualifications",
        "job_types": "dashboard_job_types",
        "wholesalers": "dashboard_wholesalers",
        "material_catalogue": "dashboard_materials",
        "subcontractors": "dashboard_sub_contractors",
        "add_user": "dashboard_add_user",
        "manage_users": "dashboard_manage_users",
        "settings": "dashboard_settings",
        "help": "dashboard_help",
        "reset_password": "dashboard_reset_password",
    ]
}
