//
//  ReportPeople.swift
//  Project Planner
//
//  RULEBOOK 1.176.0 §7, §8 (owner 24 Dec; web `lib/weekly-report/reportPeople.ts`): the people the Weekly report is made
//  from. Their pay is this company's only (`organizationPayPerson`): somebody in two companies has one users document,
//  and its pay is the other company's while it names that one. Anybody of the company who is not on the roster
//  (`rosterMembersForOrganization` `unreadIds`) is read again when Generate is pressed; who still could not be read, and
//  whether the server refused them, goes to `weeklyReportUnreadNames` (stop) and `weeklyReportUnreadNotice` (a line in
//  the report). Nothing is decided here and nothing is saved.
//

import Foundation
@preconcurrency import FirebaseFirestore

/// Somebody of the company whose own document this phone could not read.
struct UnreadReportPerson {
    let id: String
    /// The server refused their users document (permission denied). Any other failure is not a refusal.
    let refused: Bool
    /// Their stored timesheets; nil when they could not be read either.
    var timesheets: [StoredReportDocument]? = nil
    var timesheetsRefused = false
}

enum ReportPeople {
    /// The reads behind `unread(...)`. Each throws when it could not be made.
    struct Reads {
        /// Everybody on the roster and every users document behind it, as they now stand.
        let roster: () -> [AppUser]
        /// The company's own document; nil when it is not there.
        let organization: () async throws -> [String: Any]?
        /// One users document; nil when it is not there.
        let userDocument: (String) async throws -> [String: Any]?
        /// Reads the roster again, with its pay.
        let reloadRoster: () async -> Void
    }

    /// The company's own document could not be read, or the rulebook did not answer: nobody can be told missing.
    nonisolated struct CompanyNotReadError: LocalizedError {
        var errorDescription: String? { "The company could not be read." }
    }

    /// The company's people who could not be read. Reads no person when everybody is on the roster already.
    @MainActor
    static func unread(organizationId: String, signedInUserId: String?, reads: Reads) async throws -> [UnreadReportPerson] {
        guard let organization = try await reads.organization() else { throw CompanyNotReadError() }
        let members = CanonicalBusinessEngine.peopleDocumentJSON(organization["members"] as? [String: Any] ?? [:])
        let creator = organization["creatorUserId"] as? String
        // A document that is not there is nobody, not somebody missing.
        var gone: [String] = []
        func missing() throws -> [String] {
            let rows: [[String: Any]] = reads.roster().map { user in
                [
                    "id": user.id,
                    "email": user.email,
                    "organizationId": user.storedOrganizationId ?? user.organizationId,
                    "formerUserIds": user.formerUserIds,
                ]
            }
            guard let answer = CanonicalBusinessEngine.rosterAnchors(
                organizationId: organizationId,
                userDocuments: rows,
                members: members,
                creatorUserId: creator,
                signedInUserId: signedInUserId,
                missingIds: gone
            ) else { throw CompanyNotReadError() }
            return answer.unreadIds
        }
        var refusedById: [String: Bool] = [:]
        var readable = false
        for id in try missing() {
            do {
                if try await reads.userDocument(id) == nil { gone.append(id) } else { readable = true }
            } catch {
                refusedById[id] = FirebaseBackend.isPermissionDenied(error)
                NSLog("REPORT_PERSON_READ_FAILED user=%@ %@", id, error.localizedDescription)
            }
        }
        // Somebody the roster missed can be read now: take them in, with their pay. One still not in it counts as not read.
        if readable { await reads.reloadRoster() }
        guard readable || !refusedById.isEmpty else { return [] }
        return try missing().map { UnreadReportPerson(id: $0, refused: refusedById[$0] == true) }
    }

    /// The stored timesheets of people who could not be read: the rulebook names only somebody the period has something of.
    @MainActor
    static func withTimesheets(
        _ people: [UnreadReportPerson],
        read: (String) async throws -> [StoredReportDocument]
    ) async -> [UnreadReportPerson] {
        var out: [UnreadReportPerson] = []
        for var person in people {
            do {
                person.timesheets = try await read(person.id)
            } catch {
                person.timesheetsRefused = FirebaseBackend.isPermissionDenied(error)
                NSLog("REPORT_TIMESHEETS_READ_FAILED user=%@ %@", person.id, error.localizedDescription)
            }
            out.append(person)
        }
        return out
    }

    // MARK: The rulebook's input

    struct UnreadSources {
        var unread: [UnreadReportPerson]
        /// The roster the report uses.
        var users: [AppUser]
        var operatives: [Operative]
        /// `deletedPeople` records (`parseFormerPersonDocument`).
        var formerPeople: [[String: Any]]
        /// The company's own names (`UserStore.memberNames`).
        var memberNames: [String: [String: String]]
        var bookings: [Booking]
        var managerBookings: [ManagerSiteBooking]
        var leave: [HolidayBooking]
        var startDayKey: String
        var endDayKey: String
    }

    /// The plain `WeeklyReportUnreadInput` of `weeklyReportUnreadNames` and `weeklyReportUnreadNotice`.
    static func unreadJSON(_ s: UnreadSources) -> [String: Any] {
        let unread: [[String: Any]] = s.unread.map { person in
            let timesheets: [[String: Any]]? = person.timesheets?.map { WeeklyReportTimesheetFeed.storedSheetJSON($0) }
            return [
                "id": person.id,
                "refused": person.refused,
                "timesheets": RulebookJSON.orNull(timesheets),
                "timesheetsRefused": person.timesheetsRefused,
            ]
        }
        let users: [[String: Any]] = s.users.map { ["id": $0.id, "formerUserIds": $0.formerUserIds] }
        let operatives: [[String: Any]] = s.operatives.map { row in
            [
                "id": row.documentId,
                "linkedUserId": RulebookJSON.orNull(row.linkedUserId),
                "firstName": row.firstName,
                "lastName": row.lastName,
                "email": row.email,
            ]
        }
        var memberNames: [String: Any] = [:]
        for (id, row) in s.memberNames {
            let firstName = row["firstName"] ?? ""
            let surname = row["surname"] ?? ""
            let name: [String: Any] = [
                "userId": row["userId"] ?? id,
                "firstName": firstName,
                "surname": surname,
                "displayName": "\(firstName) \(surname)".trimmingCharacters(in: .whitespaces),
            ]
            memberNames[id] = name
        }
        let bookings: [[String: Any]] = s.bookings.map { booking in
            [
                "operativeId": booking.storedOperativeId,
                "date": OrganizationRulebookContext.dayKey(booking.date),
                "status": booking.status.rawValue,
            ]
        }
        let managerBookings: [[String: Any]] = s.managerBookings.map { booking in
            ["userId": booking.userId, "date": OrganizationRulebookContext.dayKey(booking.date)]
        }
        let range: [String: Any] = ["startDayKey": s.startDayKey, "endDayKey": s.endDayKey]
        return [
            "unread": unread,
            "users": users,
            "operatives": operatives,
            "formerPeople": s.formerPeople,
            "memberNames": memberNames,
            "bookings": bookings,
            "managerSiteBookings": managerBookings,
            "leave": WeeklyReportPayInputs.leaveRecords(s.leave),
            "range": range,
            "timeZone": OrganizationRulebookContext.timeZoneIdentifier,
        ]
    }

    // MARK: This company's pay

    /// Everybody with this company's pay (`organizationPayPerson`): a person whose document names another company loses
    /// that company's pay and gets this company's pay profile, when it has one. Nil when the rulebook did not answer, so
    /// nobody is ever priced at the other company's rate.
    static func withOwnPay(
        _ users: [AppUser],
        organizationId: String,
        payProfiles: [String: [String: Any]]
    ) -> [AppUser]? {
        var out: [AppUser] = []
        out.reserveCapacity(users.count)
        for user in users {
            guard let person = withOwnPay(user, organizationId: organizationId, payProfiles: payProfiles) else { return nil }
            out.append(person)
        }
        return out
    }

    private static func withOwnPay(_ user: AppUser, organizationId: String, payProfiles: [String: [String: Any]]) -> AppUser? {
        var person = user.payProfileFieldsJSON
        person["organizationId"] = user.storedOrganizationId ?? user.organizationId
        // Their own id's pay profile, else a former id's, as the roster picks it (`layingRosterPayProfiles`).
        let profileId = ([user.id] + user.formerUserIds).first { payProfiles[$0] != nil }
        guard let answer = CanonicalBusinessEngine.organizationPayPerson(
            organizationId: organizationId,
            person: person,
            profileId: profileId ?? user.id,
            profile: profileId.flatMap { payProfiles[$0] }
        ) else { return nil }
        // Returned as sent: their document names this company, or none.
        if NSDictionary(dictionary: answer).isEqual(to: person) { return user }
        guard let pay = CanonicalBusinessEngine.parseUserDocument(documentId: user.id, data: answer) else { return nil }
        var out = user
        out.payBasis = pay.optionalText("payBasis")
        out.dayRate = pay.number("dayRate")
        out.hourlyRate = pay.number("hourlyRate")
        out.employmentType = EmploymentType.fromCanonical(pay.optionalText("employmentType"))
        out.employmentTypeTransitionFrom = pay.optionalText("employmentTypeTransitionFrom").map { EmploymentType.fromCanonical($0) }
        out.employmentTypeEffectiveAt = pay.date("employmentTypeEffectiveAtMs")
        return out
    }
}

extension CanonicalBusinessEngine {
    /// `organizationPayPerson({ organizationId, person, payProfile })`: `person` is a users row's pay fields with the
    /// company it names; `profile` the stored `payProfiles/{profileId}` document of `organizationId`, or nil. Nil when the
    /// script did not answer.
    nonisolated static func organizationPayPerson(
        organizationId: String,
        person: [String: Any],
        profileId: String,
        profile: [String: Any]?
    ) -> [String: Any]? {
        var input: [String: Any] = ["organizationId": organizationId, "person": person]
        if let profile {
            guard let parsed = callJSON("parsePayProfileDocument", arguments: [profileId, FirebaseBackend.firestoreJSON(profile)]) else { return nil }
            input["payProfile"] = parsed
        }
        return callJSON("organizationPayPerson", arguments: [input]) as? [String: Any]
    }

    /// `weeklyReportUnreadNames(input)`: who stops the report. Nil when the script did not answer.
    nonisolated static func weeklyReportUnreadNames(_ input: [String: Any]) -> [String]? {
        callJSON("weeklyReportUnreadNames", arguments: [input]) as? [String]
    }

    /// `weeklyReportUnreadNotice(input)`: the line about people the server refuses, or nil.
    nonisolated static func weeklyReportUnreadNotice(_ input: [String: Any]) -> String? {
        callJSON("weeklyReportUnreadNotice", arguments: [input]) as? String
    }
}

extension UserStore {
    /// This company's pay profiles as the roster holds them (`schedulePrivatePayOverlay`), by document id. While
    /// `privatePay` is off they are those of the people whose own company is another one (1.189.0).
    func rosterPayProfiles(organizationId: String) -> [String: [String: Any]] {
        let viewerId = currentUser?.id
        let scope = SecuritySwitchContext.privatePay
            ? Self.rosterPayScopeKey(organizationId: organizationId, viewerId: viewerId)
            : Self.visitorPayScopeKey(organizationId: organizationId, viewerId: viewerId)
        guard let cache = rosterPayProfileCache, cache.scope == scope else { return [:] }
        return cache.profiles
    }

    /// The reads of `ReportPeople.unread` for the open company, each from the server.
    func reportPeopleReads(organizationId: String, firebaseBackend: FirebaseBackend) -> ReportPeople.Reads {
        ReportPeople.Reads(
            roster: { self.organizationUsers + self.rosterDocuments(organizationId: organizationId) },
            organization: { try await firebaseBackend.reportOrganizationDocument(organizationId) },
            userDocument: { try await firebaseBackend.reportUserDocument($0) },
            reloadRoster: {
                await self.loadOrganizationUsers(forceRefresh: true)
                // The pay of whoever was just taken in is read after the roster.
                for _ in 0..<Int(PayInputsLoad.reloadWaitSeconds / 0.1) {
                    guard PrivatePayOverlayReadiness.roster == .loading else { return }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
            }
        )
    }
}

extension FirebaseBackend {
    /// `organizations/{organizationId}` from the server; nil when it is not there. Throws when it could not be read.
    func reportOrganizationDocument(_ organizationId: String) async throws -> [String: Any]? {
        try await db.collection("organizations").document(organizationId).getDocument(source: .server).data()
    }

    /// `users/{userId}` from the server; nil when it is not there. Throws when it could not be read.
    func reportUserDocument(_ userId: String) async throws -> [String: Any]? {
        try await db.collection("users").document(userId).getDocument(source: .server).data()
    }
}
