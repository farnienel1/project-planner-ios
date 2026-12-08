//
//  WarningsFirstOpenPolicy.swift
//  Project Planner
//
//  1.33.1 (owner report: Warnings took a while on first open and needed Refresh tapped a few times). Screen flow only:
//  which warnings are listed is the rulebook's (`unbookedLabourRows`, `operativeClashGroups`, …), unchanged.
//
//  Before: the first-open loop stopped for good as soon as one scan was skipped for incomplete data (a booking read
//  that failed at launch), its pause grew to 5 s, and the organisation re-read every scan makes had no time limit, so
//  a slow server answer held the scan with nothing on screen. Now the loop keeps going while the screen is open until a
//  scan of loaded inputs publishes, asks a failed booking store to load again, pauses at most 2 s, and the re-read of
//  the organisation document is bounded (the live organisation listener's settings stand in when it times out).
//

import Foundation

enum WarningsFirstOpenPolicy {
    /// The first pause between tries.
    static let firstPauseNanoseconds: UInt64 = 300_000_000
    /// The longest pause between tries while the screen is open.
    static let maxPauseNanoseconds: UInt64 = 2_000_000_000
    /// The bound on the organisation re-read a scan makes (`refreshWarningDetectionFromServer`).
    static let organizationReadSeconds: Double = 5

    /// Keep trying while the screen is open and no scan of loaded inputs has published. Incomplete data (a failed
    /// booking read) does not stop the loop: the store is asked to load again and the next try scans.
    static func keepWaiting(cancelled: Bool, hasCompletedLiveDetection: Bool) -> Bool {
        !cancelled && !hasCompletedLiveDetection
    }

    static func nextPause(after pause: UInt64) -> UInt64 {
        min(pause.multipliedReportingOverflow(by: 2).partialValue, maxPauseNanoseconds)
    }

    /// Whether the inputs count as loaded for ending the pause early (`pauseUntilInputsLoad`). A booking or manager
    /// booking read that failed ends with `isLoading` false, so `storeInputsReady` alone would end the pause at once and
    /// the failing read would be asked again every few hundred milliseconds (review of #353). A store whose last read
    /// failed is not loaded here: the pause then runs its full length, as before 8 Dec.
    static func inputsCountAsLoaded(
        storeInputsReady: Bool,
        bookingsLoadFailed: Bool,
        managerBookingsLoadFailed: Bool
    ) -> Bool {
        storeInputsReady && !bookingsLoadFailed && !managerBookingsLoadFailed
    }

    /// How often the pause looks at whether the inputs have just loaded (`pauseUntilInputsLoad`).
    static let readinessPollNanoseconds: UInt64 = 100_000_000

    /// Owner, 8 Dec (Warnings load speed): the pause between tries ends as soon as the inputs that were still loading
    /// when it began have all loaded, instead of sleeping out the whole pause (up to 2 s) first. When the inputs were
    /// already loaded at the start (the scan was tried and is waiting on the server), the whole pause is kept, so a
    /// failing server read is not asked again any faster than before. Returns whether it ended early.
    @MainActor
    @discardableResult
    static func pauseUntilInputsLoad(
        pause: UInt64,
        inputsLoadedAtStart: Bool,
        inputsLoaded: @MainActor () -> Bool,
        poll: UInt64 = readinessPollNanoseconds
    ) async -> Bool {
        guard !inputsLoadedAtStart, poll > 0 else {
            try? await Task.sleep(nanoseconds: pause)
            return false
        }
        var waited: UInt64 = 0
        while waited < pause, !Task.isCancelled {
            let step = min(poll, pause - waited)
            try? await Task.sleep(nanoseconds: step)
            waited += step
            if inputsLoaded() { return waited < pause }
        }
        return false
    }

    /// A store whose last load failed is asked to load again (at most once per try, never while it is loading).
    static func shouldReload(lastLoadFailed: Bool, isLoading: Bool) -> Bool {
        lastLoadFailed && !isLoading
    }

    /// Owner report 23 Nov: whether the launch quiet (`FirebaseBackend.launchQuietUntil`, 30 s after the organisation's
    /// data starts loading) holds a booking-driven or readiness-gated scan. It used to hold every such scan, which kept
    /// Home on "Checking…" for about 30 seconds. Now, inside the quiet, a scan waits only until both clash-approval
    /// listeners have answered (`WarningResolutionStore.clashApprovalsLoaded`), so a clash approved on another device is
    /// never counted as open; every input still has to have loaded (`WarningInputsReadiness`), and later input changes
    /// rescan as they arrive (debounced by `WarningsBookingScanScheduler`). After the quiet nothing waits, as before.
    static func launchQuietHoldsScan(quietUntil: Date?, now: Date, clashApprovalsLoaded: Bool) -> Bool {
        guard let quietUntil, now < quietUntil else { return false }
        return !clashApprovalsLoaded
    }

    /// Whether the scan may use the organisation's warning settings and payment runs: the server re-read answered, or
    /// it did not (timed out or failed) but the live organisation listener has already delivered this organisation's
    /// settings (`warningSettingsLoadedOrganizationId`), which it keeps current.
    static func settingsUsable(serverReadAnswered: Bool, listenerLoadedThisOrganization: Bool) -> Bool {
        serverReadAnswered || listenerLoadedThisOrganization
    }
}
