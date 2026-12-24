//
//  Rulebook+EditBookingSlot.swift
//  Project Planner
//
//  RULEBOOK 1.160.0 §4.3 (owner 23 Dec; web `lib/canonical/editBookingSlot.ts`): what a save on an Edit booking screen
//  writes for the booking's hours. A booking saved without changing its hours keeps its stored slot, start, finish and
//  "No unpaid break" exactly, so its pay cannot change. Swift passes what is on screen and stored, and writes the answer.
//

import Foundation

/// A booking's hours as stored, for `editSlotSave` / `editHoursOnlySave`.
nonisolated struct RulebookEditSlotStored: Equatable, Sendable {
    /// `bookings` or `managerSiteBookings` (a sub contractor booking has no slot choice and goes as `bookings`).
    let collection: String
    let timeSlot: String
    let workStartTime: String?
    let workEndTime: String?
    let isBreakRemoved: Bool

    fileprivate var json: [String: Any] {
        [
            "collection": collection,
            "timeSlot": timeSlot,
            "workStartTime": workStartTime ?? NSNull(),
            "workEndTime": workEndTime ?? NSNull(),
            "isBreakRemoved": isBreakRemoved,
        ]
    }
}

/// The hours a save writes. `hoursChanged` false: the save leaves these four fields out, nothing about the hours is
/// written. A nil time is a field to remove.
nonisolated struct RulebookEditSlotSave: Equatable, Sendable {
    let timeSlot: String
    let workStartTime: String?
    let workEndTime: String?
    let isBreakRemoved: Bool
    let hoursChanged: Bool

    fileprivate init?(_ answer: Any?) {
        guard let row = answer as? [String: Any],
              let timeSlot = row["timeSlot"] as? String,
              let isBreakRemoved = row["isBreakRemoved"] as? Bool,
              let hoursChanged = row["hoursChanged"] as? Bool else { return nil }
        self.timeSlot = timeSlot
        self.workStartTime = row["workStartTime"] as? String
        self.workEndTime = row["workEndTime"] as? String
        self.isBreakRemoved = isBreakRemoved
        self.hoursChanged = hoursChanged
    }
}

extension CanonicalBusinessEngine {
    /// `editSlotSave({ chip, collection, times, fullDayBreakRemoved, timesChanged, openedTimes, stored })`: the slot, times
    /// and break an Edit booking save writes. `openedTimes` is what the screen opened on (nil = the stored times).
    /// Nil when the script did not answer.
    nonisolated static func editSlotSave(
        chip: RulebookBookingSlot,
        stored: RulebookEditSlotStored,
        start: String,
        end: String,
        isBreakRemoved: Bool,
        fullDayBreakRemoved: Bool? = nil,
        timesChanged: Bool? = nil,
        openedTimes: (start: String, end: String)? = nil
    ) -> RulebookEditSlotSave? {
        let times: [String: Any] = [
            "workStartTime": start,
            "workEndTime": end,
            "isBreakRemoved": isBreakRemoved,
        ]
        var input: [String: Any] = [
            "chip": chip.rawValue,
            "collection": stored.collection,
            "times": times,
            "stored": stored.json,
        ]
        if let fullDayBreakRemoved { input["fullDayBreakRemoved"] = fullDayBreakRemoved }
        if let timesChanged { input["timesChanged"] = timesChanged }
        if let openedTimes { input["openedTimes"] = ["start": openedTimes.start, "end": openedTimes.end] }
        return RulebookEditSlotSave(callJSON("editSlotSave", arguments: [input]))
    }

    /// `editHoursOnlySave({ times, openedTimes, stored })`: the hours of an edit on a screen with a start and a finish
    /// only (a sub contractor booking). The times it opened on keep the booking's own hours; other times are custom hours
    /// with no unpaid break. Nil when the script did not answer.
    nonisolated static func editHoursOnlySave(
        start: String,
        end: String,
        openedTimes: (start: String, end: String),
        stored: RulebookEditSlotStored
    ) -> RulebookEditSlotSave? {
        let input: [String: Any] = [
            "times": ["start": start, "end": end],
            "openedTimes": ["start": openedTimes.start, "end": openedTimes.end],
            "stored": stored.json,
        ]
        return RulebookEditSlotSave(callJSON("editHoursOnlySave", arguments: [input]))
    }

    /// `editSlotChoices({ storedTimeSlot, workStartTime, workEndTime, dayKey, timeZone, policyState }).openedTimes`: the
    /// start and finish an Edit booking screen opens on — the booking's own times, else its slot's on that day (the half's
    /// for AM and PM). The working hours are the open organisation's, else `fallbackPolicy`. Nil when the script did not
    /// answer.
    nonisolated static func editSlotOpenedTimes(
        storedTimeSlot: String,
        workStartTime: String?,
        workEndTime: String?,
        on day: Date,
        fallbackPolicy: OrgPayrollTimePolicy
    ) -> (start: String, end: String)? {
        let state: Any? = openOrganizationPayrollPolicyState ?? payrollPolicyJSON(fallbackPolicy)
        let input: [String: Any] = [
            "storedTimeSlot": storedTimeSlot,
            "workStartTime": RulebookJSON.orNull(workStartTime),
            "workEndTime": RulebookJSON.orNull(workEndTime),
            "dayKey": bookingDayKey(day),
            "timeZone": OrganizationRulebookContext.timeZoneIdentifier,
            "policyState": RulebookJSON.orNull(state),
        ]
        guard let answer = callJSON("editSlotChoices", arguments: [input]) as? [String: Any],
              let opened = answer["openedTimes"] as? [String: Any],
              let start = opened["start"] as? String,
              let end = opened["end"] as? String else { return nil }
        return (start, end)
    }
}
