//
//  BookingListReads.swift
//  Project Planner
//
//  What a read of the bookings does to the list on screen and to the copy on this phone (`BookingStore.loadData`), and
//  when a list is read again. Pure, for tests.
//

import Foundation

/// The list after a read, as `ManagerScheduleStore.loadData` decides it: the server's "none" is the answer.
enum BookingListReads {
    enum Shown: Equatable {
        /// The rows read, also when there are none.
        case answer
        /// What is on screen: the live connection gave the server's whole list while this read was out.
        case screen
        /// The server did not answer: `withoutAnswer`.
        case noAnswer
    }

    /// `newCompany`: another company was just opened, so nothing kept on this phone may be shown.
    static func shown(
        answerIsEmpty: Bool,
        authoritative: Bool,
        newCompany: Bool,
        listenerAnsweredSince: Bool
    ) -> Shown {
        if newCompany || !answerIsEmpty { return .answer }
        guard authoritative else { return .noAnswer }
        return listenerAnsweredSince ? .screen : .answer
    }

    /// The list while the server does not answer. Once a read has filled the list on screen (`loaded`: its company and
    /// first day) that list is newer than the copy on this phone, which then only gives the days before it. Before that,
    /// the copy.
    static func withoutAnswer(
        screen: [Booking],
        loaded: BookingServerCoverage?,
        organizationId: String?,
        phoneCopy: [Booking]
    ) -> [Booking] {
        guard let loaded, loaded.organizationId == organizationId else {
            return phoneCopy.isEmpty ? screen : phoneCopy
        }
        guard let start = loaded.fromDate else { return screen }
        let shown = Set(screen.map(\.id))
        return screen + phoneCopy.filter { $0.date < start && !shown.contains($0.id) }
    }

    /// The copy on this phone once the server said that there are no bookings from `start` on (nil: none at all). It was
    /// not asked about the days before.
    static func phoneCopyAfterNone(_ copy: [Booking], askedFrom start: Date?) -> [Booking] {
        guard let start else { return [] }
        return copy.filter { $0.date < start }
    }
}

/// What follows a load that was asked for again while it ran.
enum BookingFollowUpLoad: Equatable {
    case none
    case now
    /// Once the launch is over.
    case afterLaunch

    /// `askedDuringLaunch`: several screens ask for the same days then, so only other days are read again. `read`: the
    /// company and first day this load got an answer for; `wanted`: the ones wanted now.
    static func decide(
        askedMeanwhile: Bool,
        askedDuringLaunch: Bool,
        launched: Bool,
        launching: Bool,
        read: BookingServerCoverage?,
        wanted: BookingServerCoverage?
    ) -> BookingFollowUpLoad {
        // Not launched yet: the launch loads the bookings itself, from the day wanted then.
        guard launched else { return .none }
        if askedMeanwhile, !launching { return .now }
        guard askedMeanwhile || askedDuringLaunch, wanted != nil, read != wanted else { return .none }
        return launching ? .afterLaunch : .now
    }
}

/// What the return of the signal does to a booking list. Asked once per return, so it never goes round.
enum BookingSignalReturn: Equatable {
    case nothing
    case readAgain
    /// The read that is out started without a signal: read again only if it fails.
    case readAgainIfThisFails

    /// `listens`: the live connection was asked for, which only a read that went well does.
    static func decide(launched: Bool, isLoading: Bool, lastLoadFailed: Bool, listens: Bool) -> BookingSignalReturn {
        guard launched else { return .nothing }
        if isLoading { return .readAgainIfThisFails }
        return lastLoadFailed || !listens ? .readAgain : .nothing
    }
}
