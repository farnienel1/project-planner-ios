//
//  DeferredLeaveNotices.swift
//  Project Planner
//
//  RULEBOOK §2 / §9 / §13: a leave request (or a request to cancel approved leave) made offline is queued in the
//  outbox and shows "Pending sync". Its approvers (`holidayRequestRecipients`) are told only once the server has
//  confirmed the write; a refused write notifies nobody. The pending notices survive an app restart.
//

import Foundation

/// One leave notice waiting for its outbox entry (or held write) to be confirmed: `holiday_request_submitted`, or changed
/// leave (`changedLeave`).
nonisolated struct DeferredLeaveNotice: Codable, Equatable, Sendable {
    /// The outbox entity id: the request's stored document id.
    var entityId: String
    var organizationId: String
    var bookingId: UUID
    var requesterUserId: String
    var requesterName: String
    var startDate: Date
    var endDate: Date
    var assignedManagerUserId: String?
    var cancellation: Bool
    /// When this cancellation was asked for (RULEBOOK 1.188.0 §13, 80); nil for a request, and in a notice kept by an
    /// older version.
    var cancellationRequestedAt: Date? = nil
    /// 1.198.0 §13: leave somebody changed for `requesterUserId` (`holidayBookedForYouNotice`), as changed, and when. Nil
    /// for the notices to approvers.
    var changedLeave: HolidayBooking? = nil
    var changedAt: Date? = nil

    func matches(entityId other: String, organizationId otherOrg: String) -> Bool {
        entityId.uppercased() == other.uppercased() && organizationId == otherOrg
    }
}

@MainActor
final class DeferredLeaveNoticeQueue {
    static let shared = DeferredLeaveNoticeQueue()

    private static let storageKey = "deferred_leave_notices_v1"
    private(set) var notices: [DeferredLeaveNotice] = []
    private weak var service: NotificationService?
    private var observers: [NSObjectProtocol] = []

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([DeferredLeaveNotice].self, from: data) {
            notices = decoded
        }
    }

    /// Sends waiting notices through `service` when the outbox confirms their request.
    func attach(_ service: NotificationService) {
        self.service = service
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .offlineOutboxEntrySynced, object: nil, queue: .main) { note in
            let info = note.userInfo as? [String: String] ?? [:]
            Task { @MainActor in
                await DeferredLeaveNoticeQueue.shared.entryFinished(info: info, confirmed: true)
            }
        })
        observers.append(center.addObserver(forName: .offlineOutboxEntryRefused, object: nil, queue: .main) { note in
            let info = note.userInfo as? [String: String] ?? [:]
            Task { @MainActor in
                await DeferredLeaveNoticeQueue.shared.entryFinished(info: info, confirmed: false)
            }
        })
    }

    func enqueue(_ notice: DeferredLeaveNotice) {
        notices.removeAll { $0.matches(entityId: notice.entityId, organizationId: notice.organizationId) && $0.cancellation == notice.cancellation
            && ($0.changedLeave == nil) == (notice.changedLeave == nil) }
        notices.append(notice)
        persist()
    }

    /// The notices an outbox entry releases, removed from the queue. Pure over the stored list (tests).
    func take(entityId: String, organizationId: String) -> [DeferredLeaveNotice] {
        let released = notices.filter { $0.matches(entityId: entityId, organizationId: organizationId) }
        guard !released.isEmpty else { return [] }
        notices.removeAll { $0.matches(entityId: entityId, organizationId: organizationId) }
        persist()
        return released
    }

    private func entryFinished(info: [String: String], confirmed: Bool) async {
        guard info["operation"] == OfflineOutboxEntry.Operation.saveAnnualLeaveRequest.rawValue,
              let entityId = info["entityId"], let organizationId = info["organizationId"] else { return }
        let released = take(entityId: entityId, organizationId: organizationId)
        guard confirmed, let service else { return }
        for notice in released {
            await service.sendDeferredLeaveNotice(notice)
        }
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(notices) else { return }
        UserDefaults.standard.set(data, forKey: Self.storageKey)
    }
}

extension NotificationService {
    /// The person hears that the day part of their leave was changed: once the server has taken the change, never for one
    /// it refused (owner 26 Dec, point 11).
    /// `organizationId`: the company that was open when it was saved.
    func notifyAnnualLeaveSlotChangedWhenSynced(
        userId: String, booking: HolidayBooking, organizationId: String, pendingSync: Bool
    ) async {
        await notifyHolidayRequestSubmittedWhenSynced(
            DeferredLeaveNotice(
                entityId: booking.documentId,
                organizationId: organizationId,
                bookingId: booking.id,
                requesterUserId: userId,
                requesterName: "",
                startDate: booking.startDate,
                endDate: booking.endDate,
                assignedManagerUserId: nil,
                cancellation: false,
                changedLeave: booking,
                changedAt: Date()
            ),
            pendingSync: pendingSync
        )
    }

    /// `holiday_request_submitted` for a request (or a cancellation request): sent now when the write is on the
    /// server, or held until the outbox confirms it when the request is still Pending sync (RULEBOOK §2).
    func notifyHolidayRequestSubmittedWhenSynced(_ notice: DeferredLeaveNotice, pendingSync: Bool) async {
        if pendingSync {
            DeferredLeaveNoticeQueue.shared.enqueue(notice)
            return
        }
        await sendDeferredLeaveNotice(notice, checksOrganization: false)
    }

    /// Recipients are `holidayRequestRecipients` (inside `notifyHolidayRequestSubmitted`) over the request's own
    /// organisation. The notice is written to `notice.organizationId` explicitly, also when another organisation
    /// is open by the time the outbox confirms the request (never to the open company, never dropped).
    /// `checksOrganization` is kept for callers; the organisation is always the notice's own.
    func sendDeferredLeaveNotice(_ notice: DeferredLeaveNotice, checksOrganization: Bool = true) async {
        if let changed = notice.changedLeave {
            await notifyAnnualLeaveBookingConfirmation(
                userId: notice.requesterUserId,
                booking: changed,
                changedAt: notice.changedAt,
                organizationId: notice.organizationId
            )
            return
        }
        await notifyHolidayRequestSubmitted(
            bookingId: notice.bookingId,
            operativeName: notice.requesterName,
            startDate: notice.startDate,
            endDate: notice.endDate,
            assignedManagerUserId: notice.assignedManagerUserId,
            requesterUserId: notice.requesterUserId,
            excludeUserIdMatchingRequester: notice.requesterUserId,
            cancellation: notice.cancellation,
            cancellationRequestedAt: notice.cancellationRequestedAt,
            organizationId: notice.organizationId
        )
    }
}
