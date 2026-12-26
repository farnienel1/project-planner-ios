//
//  LocalNotificationService.swift
//  Project Planner
//
//  Created by Assistant on 26/11/2025.
//

import Foundation
import UserNotifications

@MainActor
class LocalNotificationService {
    static let shared = LocalNotificationService()
    nonisolated static let dailyMaterialCutoffIdentifierPrefix = "daily-material-order-cutoff"
    static let qualificationExpiryIdentifierPrefix = "qual-exp-v2-"

    private var lastMaterialCutoffScheduleKey: String?
    /// The person and company the alerts being set are for: a refresh that began before a sign-out or a company switch
    /// sets none after it.
    private(set) var alertSession = 0
    
    private init() {}
    
    // Request notification permissions
    func requestAuthorization() async -> Bool {
        do {
            let granted = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
            return granted
        } catch {
            print("🔥🔥🔥 DEBUG: Error requesting notification authorization: \(error)")
            return false
        }
    }
    
        // Schedule a test notification 3 seconds in the future
    func scheduleTestNotification(type: AppNotification.NotificationType, details: String) async {
        // Request permission first
        let authorized = await requestAuthorization()
        guard authorized else {
            print("🔥🔥🔥 DEBUG: Notification permission not granted")
            return
        }
        
        // Create notification content
        let content = UNMutableNotificationContent()
        
        // Set title and body based on type
        switch type {
        case .operativeCreated:
            content.title = "New Operative Created"
            content.body = details.isEmpty ? "John Smith has been added as a new operative." : details
        case .operativeDeleted:
            content.title = "Operative deleted"
            content.body = details.isEmpty ? "An operative was deleted." : details
        case .jobManagerRemoved:
            content.title = "Manager removed from jobs"
            content.body = details.isEmpty ? "A manager was removed from their jobs." : details
        case .annualLeaveAdjusted:
            content.title = "Annual leave adjusted"
            content.body = details.isEmpty ? "Someone's annual leave was adjusted." : details
        case .managerCreated:
            content.title = "New Manager Created"
            content.body = details.isEmpty ? "Jane Doe has been added as a new manager." : details
        case .clientCreated:
            content.title = "New Client Created"
            content.body = details.isEmpty ? "ABC Company has been added as a new client." : details
        case .projectCreated:
            content.title = "New Project"
            content.body = details.isEmpty ? "A new project was added to your organisation." : details
        case .smallWorksCreated:
            content.title = "New Small Works"
            content.body = details.isEmpty ? "New small works were added to your organisation." : details
        case .bookingCreated:
            content.title = "New Booking Created"
            content.body = details.isEmpty ? "A new booking has been created for Project XYZ on December 1, 2025." : details
        case .bookingCancelled:
            content.title = "Booking cancelled"
            content.body = details.isEmpty ? "A booking was cancelled." : details
        case .taskCreated:
            content.title = "New Task Created"
            content.body = details.isEmpty ? "A new task has been assigned: Complete site inspection." : details
        case .deadlineAssigned:
            content.title = "Deadline assigned"
            content.body = details.isEmpty ? "A deadline has been assigned to you." : details
        case .deadlineReminder:
            content.title = "Deadline reminder"
            content.body = details.isEmpty ? "A deadline is coming up." : details
        case .deadlineDue:
            content.title = "Deadline due today"
            content.body = details.isEmpty ? "A deadline is due today." : details
        case .qualificationExpiry:
            content.title = "Qualification expiring"
            content.body = details.isEmpty ? "A qualification is due to expire." : details
        case .materialOrderCutOff:
            content.title = "Material order cut off"
            content.body = details.isEmpty ? "Material order cut off." : details
        case .taskCompleted:
            content.title = "Task Completed"
            content.body = details.isEmpty ? "Task 'Complete site inspection' has been completed." : details
        case .bookingClash:
            content.title = "Booking Clash Detected"
            content.body = details.isEmpty ? "A booking clash has been detected for John Smith on December 1, 2025." : details
        case .warningRemoved:
            content.title = "Warning dismissed"
            content.body = details.isEmpty ? "An admin dismissed a warning. Dismissed warnings do not reappear." : details
        case .holidayRequestSubmitted:
            content.title = "Annual Leave Request"
            content.body = details.isEmpty ? "An operative has submitted an annual leave request." : details
        case .holidayRequestApproved:
            content.title = "Annual Leave Approved"
            content.body = details.isEmpty ? "An annual leave request has been approved." : details
        case .holidayRequestDeclined:
            content.title = "Annual Leave Declined"
            content.body = details.isEmpty ? "An annual leave request has been declined." : details
        case .holidayCancelledByManager:
            content.title = "Annual Leave Cancelled"
            content.body = details.isEmpty ? "Your annual leave was cancelled." : details
        case .holidayBookedForYou:
            content.title = "Annual Leave Booked"
            content.body = details.isEmpty ? "Annual leave was booked for you." : details
        case .timesheetPendingManagerSignoff:
            content.title = "Timesheet needs sign-off"
            content.body = details.isEmpty ? "A team member submitted a timesheet for your signature." : details
        case .timesheetSignedByManager:
            content.title = "Timesheet signed"
            content.body = details.isEmpty ? "Your line manager signed your timesheet." : details
        case .timesheetBookingsChanged:
            content.title = "Your signed timesheet has changed"
            content.body = details.isEmpty ? CanonicalBusinessEngine.signedTimesheetChangedMessage : details
        case .timesheetRevisionToSign:
            content.title = CanonicalBusinessEngine.timesheetRevisionNoticeTitle
            content.body = details.isEmpty ? CanonicalBusinessEngine.timesheetRevisionNoticeMessage : details
        case .timesheetSignOffReminder:
            // RULEBOOK 1.78.0: the server writes the message (`timesheetSignOffReminderNotice`, which needs the count);
            // the title is the rulebook's constant, the body only a fallback for a row without one.
            content.title = CanonicalBusinessEngine.timesheetSignOffReminderNoticeTitle
            content.body = details.isEmpty ? "Timesheets are waiting for you to sign off before payday." : details
        case .lineManagerPeerUpdate:
            content.title = "Line manager update"
            content.body = details.isEmpty ? "Another line manager actioned a shared request." : details
        case .materialAdded, .materialOrderPlaced:
            content.title = "Material added"
            content.body = details.isEmpty ? "A material was added to a job." : details
        case .toolboxTalkIssued:
            content.title = "Toolbox Talk issued"
            content.body = details.isEmpty ? "A toolbox talk needs your signature." : details
        case .variationAdded, .variation:
            content.title = "New variation added"
            content.body = details.isEmpty ? "A new variation was added." : details
        case .variationFromTracker:
            content.title = "New variation from the QS"
            content.body = details.isEmpty ? "A variation was added from the tracker." : details
        case .variationNumbersUpdated, .variationRenumbered:
            content.title = "Variation numbers updated"
            content.body = details.isEmpty ? "Variation numbers were updated." : details
        case .timesheetSubmissionReminder:
            content.title = "Timesheet submission reminder"
            content.body = details.isEmpty ? "Please submit your timesheet before the payment deadline." : details
        case .hsToolboxReminder:
            content.title = "Toolbox talk reminder"
            content.body = details.isEmpty ? "A toolbox talk still needs your signature." : details
        case .ideaStatus:
            content.title = "Update on your feedback"
            content.body = details.isEmpty ? "An idea you raised or voted for has a new status." : details
        case .ideaShipped:
            content.title = "You asked, we built it"
            content.body = details.isEmpty ? "An idea you raised or voted for has shipped." : details
        case .ideaComment:
            content.title = "New comment on your feedback"
            content.body = details.isEmpty ? "Someone commented on an idea you raised or voted for." : details
        case .ideaMerged:
            content.title = "Feedback merged"
            content.body = details.isEmpty ? "An idea you raised or voted for was merged into another." : details
        case .pushTest:
            content.title = "Test notification"
            content.body = details.isEmpty ? "Push notifications are working on this device." : details
        case .bookedOntoJob:
            content.title = "Booked onto a job"
            content.body = details.isEmpty ? "You have been booked onto a job." : details
        case .materialOrderCreated:
            content.title = "Material order"
            content.body = details.isEmpty ? "A material order was created." : details
        // RULEBOOK 1.29.0: copy only; recipients come from CanonicalBusinessEngine.overtimeRequestRecipients.
        case .overtimeRequestSubmitted:
            content.title = "Overtime request"
            content.body = details.isEmpty ? "Someone sent their overtime for approval." : details
        case .overtimeRequestReviewed:
            content.title = "Overtime update"
            content.body = details.isEmpty ? "Your overtime request was approved." : details
        case .bookingHoursChangedByOwner:
            content.title = "Hours changed"
            content.body = details.isEmpty ? "Someone changed the hours of their booking." : details
        case .unknown:
            content.title = "Notification"
            content.body = details
        }
        
        // Set sound
        content.sound = .default
        
        // Set badge
        content.badge = 1
        
        // Create trigger for 3 seconds from now
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 3, repeats: false)
        
        // Create request with unique identifier
        let identifier = "test_notification_\(UUID().uuidString)"
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)
        
        // Schedule the notification
        do {
            try await UNUserNotificationCenter.current().add(request)
            print("✅ Test notification scheduled: \(content.title) - will appear in 3 seconds")
        } catch {
            print("🔥🔥🔥 DEBUG: Error scheduling notification: \(error)")
        }
    }
    
    // Schedule a test notification with custom title and body
    func scheduleCustomTestNotification(title: String, body: String) async {
        // Request permission first
        let authorized = await requestAuthorization()
        guard authorized else {
            print("🔥🔥🔥 DEBUG: Notification permission not granted")
            return
        }
        
        // Create notification content
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.badge = 1
        
        // Create trigger for 3 seconds from now
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 3, repeats: false)
        
        // Create request with unique identifier
        let identifier = "test_notification_\(UUID().uuidString)"
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)
        
        // Schedule the notification
        do {
            try await UNUserNotificationCenter.current().add(request)
            print("✅ Custom test notification scheduled: \(title) - will appear in 3 seconds")
        } catch {
            print("🔥🔥🔥 DEBUG: Error scheduling notification: \(error)")
        }
    }

    /// Every alert this phone was still going to ring (material cut-off, qualification expiry, deadlines) belongs to the
    /// person and the company it was set for: none stays after a sign-out or a company switch.
    func removeAllPendingAlerts() {
        alertSession += 1
        lastMaterialCutoffScheduleKey = nil
        UNUserNotificationCenter.current().removeAllPendingNotificationRequests()
    }

    /// Removes every pending material cut-off request (current + legacy identifiers).
    func removeAllMaterialCutOffReminders() async {
        lastMaterialCutoffScheduleKey = nil
        let center = UNUserNotificationCenter.current()
        let pending = await center.pendingNotificationRequests()
        let ids = Set(
            MaterialCutOffReminderPlan.identifiersToClear()
            + pending.map(\.identifier).filter { id in
                let lower = id.lowercased()
                return id.hasPrefix(Self.dailyMaterialCutoffIdentifierPrefix)
                    || (lower.contains("material") && (lower.contains("cut") || lower.contains("order")))
            }
        )
        guard !ids.isEmpty else { return }
        center.removePendingNotificationRequests(withIdentifiers: Array(ids))
    }

    func scheduleDailyMaterialCutOffReminder(
        hour: Int,
        minute: Int,
        includeSaturday: Bool,
        includeSunday: Bool
    ) async {
        // A changed organisation time zone sets the reminders again.
        let scheduleKey = "\(hour):\(minute):\(includeSaturday):\(includeSunday):\(OrganizationRulebookContext.timeZoneIdentifier)"
        if lastMaterialCutoffScheduleKey == scheduleKey {
            return
        }

        let session = alertSession
        let authorized = await requestAuthorization()
        guard authorized else {
            print("🔥🔥🔥 DEBUG: Notification permission not granted")
            return
        }

        let center = UNUserNotificationCenter.current()
        await removeAllMaterialCutOffReminders()

        let content = UNMutableNotificationContent()
        content.title = "Material order cut off"
        content.body = "Material order cut off"
        content.sound = .default

        let plan = MaterialCutOffReminderPlan.replacement(
            hour: hour,
            minute: minute,
            includeSaturday: includeSaturday,
            includeSunday: includeSunday
        )
        for slot in plan.slots {
            let trigger = UNCalendarNotificationTrigger(dateMatching: slot.components, repeats: true)
            let request = UNNotificationRequest(
                identifier: slot.identifier,
                content: content,
                trigger: trigger
            )
            guard session == alertSession else { return }
            do {
                try await center.add(request)
            } catch {
                print("🔥🔥🔥 DEBUG: Error scheduling daily material cut off reminder (\(slot.identifier)): \(error)")
            }
        }
        guard session == alertSession else { return }
        lastMaterialCutoffScheduleKey = scheduleKey
        print("✅ Material cut off reminders scheduled for \(plan.slots.count) day(s) at \(hour):\(String(format: "%02d", minute))")
    }

    func removeDailyMaterialCutOffReminder() {
        Task { await removeAllMaterialCutOffReminders() }
    }

    func removeTimesheetSubmissionReminders() async {
        let center = UNUserNotificationCenter.current()
        let pending = await center.pendingNotificationRequests()
        let delivered = await center.deliveredNotifications()
        let ids = (pending.map(\.identifier) + delivered.map(\.request.identifier)).filter { identifier in
            if identifier.hasPrefix("timesheet-submission-") { return true }
            return false
        }
        var timesheetIds = Set(ids)
        for note in delivered {
            let info = note.request.content.userInfo
            let type = (info[NotificationDeepLink.typeKey] as? String) ?? (info["type"] as? String)
            if type == AppNotification.NotificationType.timesheetSubmissionReminder.rawValue {
                timesheetIds.insert(note.request.identifier)
            }
        }
        for request in pending {
            let info = request.content.userInfo
            let type = (info[NotificationDeepLink.typeKey] as? String) ?? (info["type"] as? String)
            if type == AppNotification.NotificationType.timesheetSubmissionReminder.rawValue {
                timesheetIds.insert(request.identifier)
            }
        }
        guard !timesheetIds.isEmpty else { return }
        let list = Array(timesheetIds)
        center.removePendingNotificationRequests(withIdentifiers: list)
        center.removeDeliveredNotifications(withIdentifiers: list)
    }

    /// Clears all pending one-shot qualification expiry reminders (3m / 1m / 1w / 1d) before rescheduling.
    func removeQualificationExpiryReminders() async {
        let center = UNUserNotificationCenter.current()
        let pending = await center.pendingNotificationRequests()
        let ids = pending.map(\.identifier).filter { $0.hasPrefix(Self.qualificationExpiryIdentifierPrefix) }
        center.removePendingNotificationRequests(withIdentifiers: ids)
    }

    /// `session`: `alertSession` as it was when the caller read whose alerts it sets.
    func scheduleQualificationExpiryOneShot(
        identifier: String,
        title: String,
        body: String,
        fireAt: Date,
        session: Int,
        userInfo: [AnyHashable: Any] = [:]
    ) async {
        guard session == alertSession, fireAt > Date() else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        if !userInfo.isEmpty {
            content.userInfo = userInfo
        }

        // `fireAt` is an instant chosen on an organisation business day; keep it in the organisation zone.
        let cal = OrganizationRulebookContext.calendar
        var comps = cal.dateComponents([.year, .month, .day, .hour, .minute], from: fireAt)
        comps.timeZone = cal.timeZone
        let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)
        do {
            try await UNUserNotificationCenter.current().add(request)
        } catch {
            print("🔥🔥🔥 DEBUG: Error scheduling qualification expiry notification \(identifier): \(error.localizedDescription)")
        }
    }
}

/// Pending cut-off requests. A new clock clears every weekday identifier, then writes only the current hour and minute.
enum MaterialCutOffReminderPlan {
    struct Slot: Equatable {
        var identifier: String
        var components: DateComponents
    }

    struct Replacement: Equatable {
        var identifiersToClear: [String]
        var slots: [Slot]
    }

    nonisolated static func identifier(for weekday: Int) -> String {
        "\(LocalNotificationService.dailyMaterialCutoffIdentifierPrefix)-\(weekday)"
    }

    static func identifiersToClear() -> [String] {
        (1...7).map(identifier(for:))
    }

    static func weekdays(includeSaturday: Bool, includeSunday: Bool) -> [Int] {
        var weekdays = [2, 3, 4, 5, 6]
        if includeSaturday { weekdays.append(7) }
        if includeSunday { weekdays.append(1) }
        return weekdays
    }

    static func replacement(
        hour: Int,
        minute: Int,
        includeSaturday: Bool,
        includeSunday: Bool
    ) -> Replacement {
        let slots = weekdays(includeSaturday: includeSaturday, includeSunday: includeSunday).map { weekday in
            var components = DateComponents()
            // The cut-off is the organisation's clock and weekday (RULEBOOK §4.7, §13), wherever the phone is.
            components.timeZone = OrganizationRulebookContext.timeZone
            components.weekday = weekday
            components.hour = hour
            components.minute = minute
            return Slot(identifier: identifier(for: weekday), components: components)
        }
        return Replacement(identifiersToClear: identifiersToClear(), slots: slots)
    }
}


