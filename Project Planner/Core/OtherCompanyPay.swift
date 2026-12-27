//
//  OtherCompanyPay.swift
//  Project Planner
//
//  RULEBOOK 1.189.0 §8 (owner, 26 Dec): the rate and employment type on the account of somebody whose own company is
//  another one are that company's. In the open company their pay is its own pay profile (`payProfiles/{id}`), with
//  `privatePay` on or off, or none: "Rate not set" and "Not set". Laid over the people once, where the roster is made
//  (`UserStore.schedulePrivatePayOverlay`), and over the signed-in person (`UserStore.currentUserWithPay`), so every
//  pay function reads the same pay. Nobody whose own company is the open one is touched here: every way in asks
//  `OtherCompanyPay.isVisitor` first, and it is false for them.
//
//  Rules: `CanonicalBusinessEngine.ownCompanyIsAnother`, `organizationPayPerson`, `payKeptInCompanyProfile`,
//  `employmentTypeNotChosen`, `payProfileReadPlan`.
//

import Foundation

/// The pay on the account of somebody whose own company is another one, kept beside this company's pay on the same
/// `AppUser`: annual leave goes by the account's type (as on the website), and the roster is laid over again from it.
struct OtherCompanyPayMark: Hashable {
    var payBasis: String?
    var dayRate: Double?
    var hourlyRate: Double?
    var employmentType: EmploymentType
    var employmentTypeTransitionFrom: EmploymentType?
    var employmentTypeEffectiveAt: Date?
    /// `employmentTypeNotChosen`: the open company stores no employment type for them. "Not set" on a page; worked out as
    /// self-employed.
    var typeNotChosen = true
    /// Whether this company's pay for them was read.
    var read: Read

    enum Read: Hashable {
        /// Not read yet, or not this viewer's to read.
        case waiting
        /// No connection or another failure: `PAY_NOT_READ_MESSAGE`, and nothing of their pay is saved.
        case failed
        /// The server does not let this viewer see it.
        case refused
        /// Read. Nothing stored is "Rate not set" and "Not set".
        case known
    }

    init(account user: AppUser, read: Read) {
        self.read = read
        payBasis = user.payBasis
        dayRate = user.dayRate
        hourlyRate = user.hourlyRate
        employmentType = user.employmentType
        employmentTypeTransitionFrom = user.employmentTypeTransitionFrom
        employmentTypeEffectiveAt = user.employmentTypeEffectiveAt
    }
}

@MainActor
enum OtherCompanyPay {
    /// `ownCompanyIsAnother`. The text check in front only saves a script call for everybody of the open company.
    static func isVisitor(home: String?, organizationId: String?) -> Bool {
        let own = (home ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let open = (organizationId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !own.isEmpty, !open.isEmpty, own != open else { return false }
        return CanonicalBusinessEngine.ownCompanyIsAnother(organizationId: open, homeOrganizationId: own)
    }

    static func isVisitor(_ user: AppUser, organizationId: String?) -> Bool {
        isVisitor(home: user.storedOrganizationId, organizationId: organizationId)
    }

    /// `payKeptInCompanyProfile`: the answer to give as `privatePay` wherever one person's pay is read or saved.
    static func keptInProfile(home: String?, organizationId: String?, privatePay: Bool) -> Bool {
        let input: [String: Any] = [
            "organizationId": organizationId ?? "",
            "homeOrganizationId": RulebookJSON.orNull(home),
            "privatePay": privatePay,
        ]
        // No answer: never the pay of another company.
        return (CanonicalBusinessEngine.callJSON("payKeptInCompanyProfile", arguments: [input]) as? Bool)
            ?? (privatePay || isVisitor(home: home, organizationId: organizationId))
    }

    static func keptInProfile(_ user: AppUser, organizationId: String?) -> Bool {
        keptInProfile(home: user.storedOrganizationId, organizationId: organizationId, privatePay: SecuritySwitchContext.privatePay)
    }

    /// The people without the pay of another company: a visitor has no rate and no type until this company's pay profile
    /// is laid over them. Everybody else is returned as given.
    static func withoutAccountPay(_ users: [AppUser], organizationId: String) -> [AppUser] {
        users.map { user in
            guard isVisitor(user, organizationId: organizationId) else { return user }
            return user.withCompanyPay(
                organizationId: organizationId, homeOrganizationId: user.storedOrganizationId, profileId: nil, profile: nil, read: .waiting
            )
        }
    }

    /// The people with what the last read says about each visitor's pay (user ids, lower case).
    static func marked(_ users: [AppUser], waitingIds: Set<String>, failedIds: Set<String>) -> [AppUser] {
        users.map { user in
            guard user.otherCompanyPay != nil else { return user }
            let id = user.id.lowercased()
            var out = user
            out.otherCompanyPay?.read = failedIds.contains(id) ? .failed : waitingIds.contains(id) ? .waiting : .known
            return out
        }
    }

    /// The signed-in person as whose pay is read for: `listed`, their row on the people list, with the level and toggles of
    /// their own profile here (`session`, the phone's profile while their own company is another one). The list can have
    /// those of their own company, and a report opened as an admin would then wait for pay nobody asks for.
    static func reader(listed: AppUser, session: AppUser?, organizationId: String) -> AppUser {
        guard let session, session.id == listed.id, !organizationId.isEmpty,
              organizationIdsMatch(session.organizationId, organizationId) else { return listed }
        var out = listed
        out.role = session.role
        out.permissions = session.permissions
        out.isSuperAdmin = session.isSuperAdmin
        return out
    }

    /// Whether the signed-in person's level or toggles changed, so that `payProfileReadPlan` may name others.
    static func levelChanged(from before: AppUser, to now: AppUser) -> Bool {
        before.role != now.role || before.permissions != now.permissions || before.isSuperAdmin != now.isSuperAdmin
    }

    /// Whether the people's pay is read again: the signed-in person's profile in the open company is in (`profile`), and the
    /// pay was last read for them (`last`) at another level than it would be now (`next`). The profile of their own company,
    /// which every reload puts first, decides nothing.
    static func readsAgain(last: AppUser?, next: AppUser?, profile: AppUser, organizationId: String?) -> Bool {
        guard let last, let next, last.id == profile.id, next.id == profile.id,
              organizationIdsMatch(profile.organizationId, organizationId) else { return false }
        return levelChanged(from: last, to: next)
    }

    /// Why a save may not touch their pay in the open company, else nil. Always nil for people of the open company.
    static func saveRefusal(_ record: AppUser) -> String? {
        switch record.otherCompanyPay?.read {
        case .none, .known: return nil
        case .refused: return UserStore.payChangeRefusedMessage
        case .waiting, .failed: return CanonicalBusinessEngine.payNotReadMessage
        }
    }

    /// The whole of somebody's pay here from the reads of their ids, own id first (web `payProfileReadFailures`): a refused
    /// former invite id says nothing; one that could not be reached might hold their pay.
    static func read(
        ids: [String],
        with read: @MainActor (String) async -> PayProfileRead
    ) async -> (state: OtherCompanyPayMark.Read, id: String?, profile: [String: Any]?) {
        var state = OtherCompanyPayMark.Read.known
        for (index, id) in ids.enumerated() where !id.isEmpty {
            let answer = await read(id)
            if answer.read, let data = answer.data { return (.known, id, data) }
            if answer.read { continue }
            if index == 0 || answer.offline { state = answer.offline ? .failed : .refused }
        }
        return (state, nil, nil)
    }

    /// The visitors with this company's pay profiles laid over them (own id, else a former one). Everybody else is
    /// returned as given, whatever `profiles` holds.
    static func layingProfiles(_ users: [AppUser], profiles: [String: [String: Any]]) -> [AppUser] {
        guard !profiles.isEmpty else { return users }
        return users.map { user in
            guard user.otherCompanyPay != nil else { return user }
            return FirebaseBackend.layingRosterPayProfiles([user], profiles: profiles).first ?? user
        }
    }

    /// What the roster holds after a read of the visitors' pay. Somebody who could not be reached keeps the last answer; one
    /// the server refuses never does.
    static func cache(
        after read: VisitorPayRead,
        held: RosterPayProfileCache?,
        visitors: [AppUser],
        key: String,
        scope: String
    ) -> RosterPayProfileCache {
        let before = held?.scope == scope ? held : nil
        let kept = read.unreachedIds.intersection(before?.coveredIds ?? [])
        var profiles = read.profiles
        for user in visitors where kept.contains(user.id.lowercased()) {
            for id in [user.id] + user.formerUserIds where profiles[id] == nil { profiles[id] = before?.profiles[id] }
        }
        let failed = read.failedIds.union(read.unreachedIds).subtracting(kept)
        return RosterPayProfileCache(
            key: key, profiles: profiles, failedIds: failed, scope: scope,
            coveredIds: Set(visitors.map { $0.id.lowercased() }).subtracting(failed).subtracting(read.waitingIds)
        )
    }

    private static var ownMemo: (user: AppUser, organizationId: String, home: String, shown: AppUser)?

    /// The signed-in person without the pay of another company, remembered: it is asked on every redraw.
    static func own(_ user: AppUser, organizationId: String, home: String?) -> AppUser {
        guard let home, isVisitor(home: home, organizationId: organizationId) else { return user.withAccountPay }
        if let ownMemo, ownMemo.organizationId == organizationId, ownMemo.home == home, ownMemo.user == user { return ownMemo.shown }
        let shown = user.withCompanyPay(organizationId: organizationId, homeOrganizationId: home, profileId: nil, profile: nil, read: .waiting)
        ownMemo = (user, organizationId, home, shown)
        return shown
    }
}

/// Visitors whose pay in the open company is not known, whatever `privatePay` says (`PrivatePayOverlayReadiness`). Empty
/// where everybody's own company is the open one.
struct VisitorPayReadiness: Equatable {
    /// Not read yet, or this viewer's plan does not name them: "not loaded", never "no rate" (user ids, lower case).
    var waitingIds: Set<String> = []
    /// Their read failed with no good copy held (user ids, lower case).
    var failedIds: Set<String> = []
    /// The signed-in person is a visitor, so their own pay is waited for with `privatePay` off too.
    var own = false
}

/// What one read of the visitors' pay profiles gave (`FirebaseBackend.readVisitorPay`).
struct VisitorPayRead {
    /// `payProfiles` documents by the id they are stored under.
    var profiles: [String: [String: Any]] = [:]
    /// The server refused it, or another failure (user ids, lower case, as the two below).
    var failedIds: Set<String> = []
    /// No connection.
    var unreachedIds: Set<String> = []
    /// Not named by this viewer's plan.
    var waitingIds: Set<String> = []
}

extension AppUser {
    /// Their pay here was read and nobody has chosen an employment type for them in the open company
    /// (`employmentTypeNotChosen`).
    var employmentTypeNotChosenHere: Bool { otherCompanyPay?.typeNotChosen == true && otherCompanyPay?.read == .known }

    /// The employment type as a page shows it: `EMPLOYMENT_TYPE_NOT_SET_LABEL` while nobody has chosen one here, and no
    /// type while their pay here is not known.
    func employmentTypeTitle(on date: Date? = nil) -> String {
        switch otherCompanyPay?.read {
        case .waiting: return "Loading…"
        case .failed, .refused: return "Not loaded"
        case .none, .known: break
        }
        if employmentTypeNotChosenHere { return CanonicalBusinessEngine.employmentTypeNotSetLabel }
        return (date.map { employmentType(on: $0) } ?? employmentType).title
    }

    /// In the overtime list "Self-employed" means a type of this company: not one nobody chose, nor one not read (yet).
    var isSelfEmployedHere: Bool {
        guard !isPayeEmployment else { return false }
        guard let pay = otherCompanyPay else { return true }
        return pay.read == .known && !pay.typeNotChosen
    }

    /// "Sam Lee is self-employed: …", or "Sam Lee's employment type is not set: …" while nobody has chosen one here.
    func selfEmployedSentence(name: String, _ rest: String) -> String {
        switch otherCompanyPay?.read {
        case .waiting: return PrivatePayOverlayReadiness.loadingMessage
        case .failed, .refused: return CanonicalBusinessEngine.payNotReadMessage
        case .none, .known: break
        }
        return (employmentTypeNotChosenHere ? "\(name)'s employment type is not set: " : "\(name) is self-employed: ") + rest
    }

    /// The person as their account holds them: another company's pay back in place, for laying this company's over it
    /// again and for this phone's saved copy.
    var withAccountPay: AppUser {
        guard let account = otherCompanyPay else { return self }
        var out = self
        out.payBasis = account.payBasis
        out.dayRate = account.dayRate
        out.hourlyRate = account.hourlyRate
        out.employmentType = account.employmentType
        out.employmentTypeTransitionFrom = account.employmentTypeTransitionFrom
        out.employmentTypeEffectiveAt = account.employmentTypeEffectiveAt
        out.otherCompanyPay = nil
        return out
    }

    /// `organizationPayPerson`: this person with the pay `organizationId` gives them. Unchanged when their own company is
    /// this one, or none is stored. Without an answer they have no pay, never another company's.
    func withCompanyPay(
        organizationId: String,
        homeOrganizationId: String?,
        profileId: String?,
        profile: [String: Any]?,
        read: OtherCompanyPayMark.Read = .known
    ) -> AppUser {
        guard OtherCompanyPay.isVisitor(home: homeOrganizationId, organizationId: organizationId) else { return self }
        let account = withAccountPay
        var out = account
        out.payBasis = nil
        out.dayRate = nil
        out.hourlyRate = nil
        out.employmentType = EmploymentType.fromCanonical(nil)
        out.employmentTypeTransitionFrom = nil
        out.employmentTypeEffectiveAt = nil
        out.otherCompanyPay = OtherCompanyPayMark(account: account, read: read)
        var person = account.payProfileFieldsJSON
        person["organizationId"] = homeOrganizationId
        guard let answer = CanonicalBusinessEngine.organizationPayPerson(
            organizationId: organizationId, person: person, profileId: profileId ?? id, profile: profile
        ), let pay = CanonicalBusinessEngine.parseUserDocument(documentId: id, data: answer) else { return out }
        out.payBasis = pay.optionalText("payBasis")
        out.dayRate = pay.number("dayRate")
        out.hourlyRate = pay.number("hourlyRate")
        out.employmentType = EmploymentType.fromCanonical(pay.optionalText("employmentType"))
        out.employmentTypeTransitionFrom = pay.optionalText("employmentTypeTransitionFrom").map { EmploymentType.fromCanonical($0) }
        out.employmentTypeEffectiveAt = pay.date("employmentTypeEffectiveAtMs")
        out.otherCompanyPay?.typeNotChosen = CanonicalBusinessEngine.employmentTypeNotChosen(
            organizationId: organizationId, homeOrganizationId: homeOrganizationId, employmentType: answer["employmentType"] as? String
        )
        return out
    }
}

extension CanonicalBusinessEngine {
    /// `EMPLOYMENT_TYPE_NOT_SET_LABEL` ("Not set").
    static let employmentTypeNotSetLabel: String = constant("EMPLOYMENT_TYPE_NOT_SET_LABEL", as: String.self) ?? "Not set"

    /// `PAY_NOT_READ_MESSAGE`: this company's pay for somebody could not be read, so no editor opens and nothing is saved.
    static let payNotReadMessage: String = constant("PAY_NOT_READ_MESSAGE", as: String.self)
        ?? "This person's pay here could not be read. Check your connection and try again."

    /// `employmentTypeNotChosen({ organizationId, homeOrganizationId, employmentType })`: `employmentType` as this company
    /// stores it, nil when it stores none.
    nonisolated static func employmentTypeNotChosen(
        organizationId: String?,
        homeOrganizationId: String?,
        employmentType: String?
    ) -> Bool {
        let input: [String: Any] = [
            "organizationId": organizationId ?? "",
            "homeOrganizationId": homeOrganizationId.map { $0 as Any } ?? NSNull(),
            "employmentType": employmentType.map { $0 as Any } ?? NSNull(),
        ]
        return (callJSON("employmentTypeNotChosen", arguments: [input]) as? Bool) ?? false
    }
}

extension FirebaseBackend {
    /// The pay profiles of the people whose own company is another one, read while `privatePay` is off too
    /// (`payKeptInCompanyProfile`). `payProfileReadPlan` says whose this viewer may read, by this company's line managers
    /// (`memberLineManagers`, already on the roster rows). A failed read is never "no profile".
    func readVisitorPay(_ visitors: [AppUser], roster: [AppUser], organizationId: String) async -> VisitorPayRead {
        var out = VisitorPayRead()
        let plan = CanonicalBusinessEngine.payProfileReadPlan(
            viewer: payViewerRow, subjects: visitors.map(\.payAccessSubject), roster: roster.map(\.payAccessSubject)
        )
        for user in visitors {
            let key = user.id.lowercased()
            if case .documents(let ids) = plan, !ids.contains(where: { $0.lowercased() == key }) {
                out.waitingIds.insert(key)
                continue
            }
            let answer = await OtherCompanyPay.read(ids: [user.id] + user.formerUserIds) {
                await self.readPayProfile(organizationId: organizationId, subjectId: $0, cacheWhenOffline: false)
            }
            if let id = answer.id, let profile = answer.profile { out.profiles[id] = profile }
            switch answer.state {
            case .known: break
            case .failed: out.unreachedIds.insert(key)
            case .refused, .waiting: out.failedIds.insert(key)
            }
        }
        return out
    }
}
