//
//  OrganizationDayWatch.swift
//  Project Planner
//
//  The company's day while the app stays open. The pages that show "today" move on at midnight in the company's zone and
//  when the app comes back to the front, and "Material order not placed" comes at the cut-off (web `useOrganizationDayKey`,
//  `useWarningClockKey`). It only says that the time has come: what a page shows is still worked out by the rulebook.
//

import SwiftUI

/// The company's day, and whether the material order cut-off of that day has come.
nonisolated struct OrganizationClockReading: Equatable {
    let dayKey: String
    let cutOffPassed: Bool

    /// `cutOffMinutes`: `materialCutOffClockMinutes`, nil until the organisation is loaded.
    init(at now: Date, cutOffMinutes: Int?) {
        dayKey = OrganizationRulebookContext.dayKey(now)
        let parts = OrganizationRulebookContext.calendar.dateComponents([.hour, .minute], from: now)
        let minutes = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
        cutOffPassed = cutOffMinutes.map { minutes >= $0 } ?? false
    }

    /// A new day, or the cut-off that has just come: the warnings read the time, so they are scanned again.
    func needsWarningScan(after previous: OrganizationClockReading) -> Bool {
        dayKey != previous.dayKey || (cutOffPassed && !previous.cutOffPassed)
    }
}

nonisolated enum OrganizationDayWatch {
    static let checkEveryNanoseconds: UInt64 = 30_000_000_000
    static let previousDayKeyInfoKey = "previousDayKey"

    /// The day a page shows after midnight: one that showed today moves on to the new day, a day the person chose stays.
    static func shownDay(_ shown: Date, whenTodayWas previousDayKey: String, now: Date = Date()) -> Date {
        guard OrganizationRulebookContext.dayKey(shown) == previousDayKey else { return shown }
        return OrganizationRulebookContext.calendar.startOfDay(for: now)
    }

    /// The same for a page of one week: the week that held today moves on, another week stays.
    static func shownWeek(_ shown: Date, whenTodayWas previousDayKey: String, now: Date = Date()) -> Date {
        let days = OrganizationWeekSupport.weekDays(containing: shown).map { OrganizationRulebookContext.dayKey($0) }
        return days.contains(previousDayKey) ? now : shown
    }
}

extension Notification.Name {
    /// The company's day has moved on while the app was open or in the background (`OrganizationDayWatch`).
    static let organizationDayDidChange = Notification.Name("organizationDayDidChange")
}

/// Looks at the clock while the app is in front, at once when it comes back to the front. One of these, in ContentView.
struct OrganizationDayWatchModifier: ViewModifier {
    let cutOffMinutes: @MainActor () -> Int?
    let onNewDay: @MainActor () -> Void
    let onWarningsDue: @MainActor () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @State private var last: OrganizationClockReading?

    func body(content: Content) -> some View {
        content.task(id: scenePhase) {
            guard scenePhase == .active else { return }
            while !Task.isCancelled {
                check()
                try? await Task.sleep(nanoseconds: OrganizationDayWatch.checkEveryNanoseconds)
            }
        }
    }

    @MainActor
    private func check() {
        let reading = OrganizationClockReading(at: Date(), cutOffMinutes: cutOffMinutes())
        guard let previous = last else {
            last = reading
            return
        }
        guard reading != previous else { return }
        last = reading
        if reading.dayKey != previous.dayKey {
            onNewDay()
            NotificationCenter.default.post(
                name: .organizationDayDidChange,
                object: nil,
                userInfo: [OrganizationDayWatch.previousDayKeyInfoKey: previous.dayKey]
            )
        }
        if reading.needsWarningScan(after: previous) { onWarningsDue() }
    }
}

extension View {
    /// Runs `action` with the day key that was today until now, when the company's day moves on.
    func onOrganizationDayChange(_ action: @escaping @MainActor (_ previousDayKey: String) -> Void) -> some View {
        onReceive(NotificationCenter.default.publisher(for: .organizationDayDidChange)) { notification in
            guard let previous = notification.userInfo?[OrganizationDayWatch.previousDayKeyInfoKey] as? String else { return }
            action(previous)
        }
    }
}
