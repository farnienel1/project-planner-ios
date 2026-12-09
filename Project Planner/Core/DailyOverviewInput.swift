import Foundation

/// RULEBOOK 1.118.0–1.121.3 §6 (P16 / P18): the one place the app builds `dailyOverviewDay`'s input from the open
/// organisation's stores. Transport only: documents go in with their stored ids and spellings, booking instants as
/// `dateMs` (1.121.0: the readers' field, no ISO-8601 conversion), clocks as the readers' "HH:mm". Every row, count,
/// hour and text Daily Overview shows comes back from the rulebook; nothing here decides who is on the day.
nonisolated enum DailyOverviewInput {
    /// The documents of one organisation (AGENTS rule 2: the open organisation's stores only).
    struct Documents {
        var jobs: [Project]
        var bookings: [Booking]
        var managerBookings: [ManagerSiteBooking]
        var holidays: [HolidayBooking]
        /// Every users document the app names bookings from (`UserStore.bookingNameUsers`, web's roster).
        var users: [AppUser]
        /// The roster fold's same-email ids, duplicate id → kept id (`UserStore.organizationUserIdAliases`).
        var userIdAliases: [String: String]
        var operatives: [Operative]
        var subcontractorBookings: [SubcontractorBooking]
        var subcontractors: [Subcontractor]
    }

    nonisolated(unsafe) private static let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()

    /// ISO-8601 UTC with milliseconds ("2026-11-17T09:00:00.000Z"), the input's `now`.
    static func isoInstant(_ date: Date) -> String {
        isoFormatter.string(from: date)
    }

    private static func milliseconds(_ date: Date) -> Double {
        (date.timeIntervalSince1970 * 1000).rounded()
    }

    private static func calendar(_ timeZone: String) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: timeZone) ?? OrganizationRulebookContext.timeZone
        return calendar
    }

    /// The window web proves gives identical output (`dailyOverviewDayContract.test.ts`): stored instants from 00:00 on
    /// `dayKey − 1` to 00:00 on `dayKey + 2` in the organisation zone, end excluded. Only trims what is sent.
    private static func bookingWindow(dayKey: String, timeZone: String) -> Range<Date>? {
        let calendar = calendar(timeZone)
        let parts = dayKey.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3,
              let start = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])),
              let from = calendar.date(byAdding: .day, value: -1, to: start),
              let to = calendar.date(byAdding: .day, value: 2, to: start),
              from < to else { return nil }
        return from..<to
    }

    private static func nonBlank(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : value
    }

    /// `dailyOverviewDay`'s input for `dayKey` (organisation zone `timeZone`).
    static func make(
        dayKey: String,
        now: Date,
        timeZone: String,
        documents: Documents,
        settings: CanonicalDailyOverviewDayInput.Settings,
        viewer: JobAccessViewer?,
        enforcedReads: Bool
    ) -> CanonicalDailyOverviewDayInput {
        let window = bookingWindow(dayKey: dayKey, timeZone: timeZone)
        func near(_ date: Date) -> Bool { window?.contains(date) ?? true }

        let jobs = documents.jobs.map { job in
            CanonicalDailyOverviewDayInput.Job(
                id: job.documentId,
                jobNumber: job.jobNumber,
                siteName: job.siteName,
                jobType: nonBlank(job.customJobType) ?? job.jobType.rawValue,
                collection: job.sourceCollection.rawValue
            )
        }
        let bookings = documents.bookings.filter { near($0.date) }.map { booking in
            CanonicalDailyOverviewDayInput.LabourBooking(
                id: booking.documentKey,
                operativeId: booking.storedOperativeId,
                projectId: booking.storedProjectId,
                dateMs: milliseconds(booking.date),
                status: booking.status.rawValue,
                timeSlot: booking.timeSlot.rawValue,
                workStartTime: nonBlank(booking.workStartTime),
                workEndTime: nonBlank(booking.workEndTime),
                isBreakRemoved: booking.isBreakRemoved,
                otMultiplierOverride: booking.otMultiplierOverride
            )
        }
        let managerBookings = documents.managerBookings.filter { near($0.date) }.map { booking in
            CanonicalDailyOverviewDayInput.PlaceBooking(
                id: booking.documentKey,
                userId: booking.userId,
                dateMs: milliseconds(booking.date),
                timeSlot: booking.timeSlot.rawValue,
                locationType: booking.locationType.rawValue,
                locationId: booking.storedLocationId,
                customLocationName: booking.customLocationName,
                workStartTime: nonBlank(booking.workStartTime),
                workEndTime: nonBlank(booking.workEndTime),
                isBreakRemoved: booking.isBreakRemoved,
                otMultiplierOverride: booking.otMultiplierOverride
            )
        }
        let subcontractorBookings = documents.subcontractorBookings.filter { near($0.date) }.map { booking in
            CanonicalDailyOverviewDayInput.SubcontractorBooking(
                id: booking.documentId,
                subcontractorId: booking.storedSubcontractorId,
                projectId: booking.storedProjectId,
                dateMs: milliseconds(booking.date),
                status: booking.status.rawValue,
                timeSlot: booking.timeSlot.rawValue,
                workStartTime: nonBlank(booking.workStartTime),
                workEndTime: nonBlank(booking.workEndTime),
                isBreakRemoved: booking.isBreakRemoved,
                // Contacts in the app's own ids on both sides (`SubcontractorContact.id`), so they match as stored.
                bookedContactIds: booking.bookedContactIds.map(\.uuidString),
                bookedOperativeNames: booking.storedOperativeNames
            )
        }
        let subcontractors = documents.subcontractors.map { firm in
            CanonicalDailyOverviewDayInput.Subcontractor(
                id: firm.documentId,
                name: firm.name,
                contacts: firm.contacts.map { .init(id: $0.id.uuidString, name: $0.name) }
            )
        }
        // Leave whose day keys cover the day (the window web proves; the rulebook picks the leave days itself).
        let holidays = documents.holidays
            .filter { $0.startDayKey.isEmpty || $0.endDayKey.isEmpty || ($0.startDayKey <= dayKey && $0.endDayKey >= dayKey) }
            .map { holiday in
                CanonicalDailyOverviewDayInput.Holiday(
                    id: holiday.documentId,
                    userId: nonBlank(holiday.userId),
                    operativeId: nonBlank(holiday.operativeIdRaw),
                    status: holiday.status.rawValue,
                    timeSlot: holiday.timeSlot.rawValue,
                    startDayKey: holiday.startDayKey,
                    endDayKey: holiday.endDayKey,
                    dayKeyTimeZone: timeZone,
                    startDate: isoInstant(holiday.startDate),
                    endDate: isoInstant(holiday.endDate)
                )
            }
        let users = documents.users.map { user in
            CanonicalDailyOverviewDayInput.User(
                id: user.id,
                email: user.email,
                firstName: user.firstName,
                surname: user.surname,
                name: nonBlank(user.documentName),
                displayName: nonBlank(user.documentDisplayName),
                isActive: user.isActive,
                passwordSet: user.passwordSet,
                status: user.status,
                role: user.role.rawValue,
                isSuperAdmin: user.isSuperAdmin,
                permissions: .init(
                    adminAccess: user.permissions.adminAccess,
                    manager: user.permissions.manager,
                    operativeMode: user.permissions.operativeMode
                ),
                formerUserIds: user.formerUserIds,
                sameEmailUserIds: user.sameEmailUserIds,
                ghost: user.isGhost,
                mobileNumber: user.mobileNumber,
                assignedManagerUserIds: user.assignedManagerUserIds,
                assignedManagerUserId: user.assignedManagerUserId,
                hasNoLineManager: user.hasNoLineManager
            )
        }
        let operatives = documents.operatives.map { operative in
            CanonicalDailyOverviewDayInput.Operative(
                id: operative.documentId,
                firstName: operative.firstName,
                lastName: operative.lastName,
                email: operative.email,
                isActive: operative.isActive,
                linkedUserId: nonBlank(operative.linkedUserId),
                // Only their counts are read (`labourRosterOperative.profileWeight`).
                qualifications: operative.qualifications.map { .string($0.id) },
                qualificationCertificateURLs: operative.qualificationCertificateURLs.mapValues { .string($0) },
                qualificationExpiryDates: operative.qualificationExpiryDates.mapValues { .number(milliseconds($0)) }
            )
        }
        return CanonicalDailyOverviewDayInput(
            dayKey: dayKey,
            now: isoInstant(now),
            timeZone: timeZone,
            jobs: jobs,
            bookings: bookings,
            managerSiteBookings: managerBookings,
            holidays: holidays,
            users: users,
            userIdAliases: documents.userIdAliases.isEmpty ? nil : documents.userIdAliases,
            operatives: operatives,
            subcontractorBookings: subcontractorBookings,
            subcontractors: subcontractors,
            settings: settings,
            viewer: viewer.map { viewer in
                CanonicalDailyOverviewDayInput.Viewer(
                    role: .init(
                        isSuperAdmin: viewer.role.isSuperAdmin,
                        isAdmin: viewer.role.isAdmin,
                        isManager: viewer.role.isManager,
                        isOperativeMode: viewer.role.isOperativeMode
                    ),
                    toggles: .init(projects: viewer.projectsToggle, smallWorks: viewer.smallWorksToggle),
                    uid: viewer.uid,
                    ids: viewer.ids,
                    email: viewer.email
                )
            },
            enforcedReads: enforcedReads
        )
    }

    /// The day's settings (`dailyOverviewSettings` over the organisation's stored working-hours fields and
    /// `warningDetection`), plus the region's bank holidays. Before the organisation loads: none (the rulebook's
    /// defaults), as web before its document arrives.
    static func settings(
        organization: Organization?,
        dayKey: String,
        now: Date,
        timeZone: String,
        payrollPolicyDocument: [String: Any]?,
        bankHolidayDayKeys: [String]
    ) -> CanonicalDailyOverviewDayInput.Settings {
        var settings = CanonicalDailyOverviewDayInput.Settings(bankHolidayDayKeys: bankHolidayDayKeys)
        guard let organization else { return settings }
        var data: [String: Any] = payrollPolicyDocument ?? [:]
        data["countryCode"] = organization.countryCode
        data["warningDetection"] = organization.settings.warningDetection.asFirestoreDictionary()
        guard let document = CanonicalJSONValue.from(data),
              let read = CanonicalBusinessEngine.dailyOverviewSettings(
                  CanonicalDailyOverviewSettingsInput(
                      organizationId: organization.firestoreDocumentId,
                      liveOrganizationId: organization.firestoreDocumentId,
                      data: document,
                      dayKey: dayKey,
                      timeZone: timeZone,
                      now: isoInstant(now)
                  )
              ) else { return settings }
        settings.payrollPolicy = read.payrollPolicy
        settings.payrollPolicyState = read.payrollPolicyState
        settings.includeWeekendsForUnbookedLabour = read.includeWeekendsForUnbookedLabour
        settings.excludedUserIdsFromUnbookedWarnings = read.excludedUserIdsFromUnbookedWarnings
        settings.weekendCoverage = read.weekendCoverage
        return settings
    }
}
