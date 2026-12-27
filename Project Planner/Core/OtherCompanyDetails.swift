//
//  OtherCompanyDetails.swift
//  Project Planner
//
//  RULEBOOK 1.195.0 §11, §14 (owner, 26 Dec): the mobile number, photo, trade, start date, annual leave settings and
//  Timesheets switch of somebody whose own company is another one are the open company's, on its own record
//  `organizations/{orgId}/memberDetails/{uid}`. They are laid over the people once, where the people list and the
//  signed-in person are made (`UserStore`), so every page, picker, report and leave figure reads the same ones, and no
//  value of the account of another company is shown or saved here. Nobody whose own company is the open one, or whose
//  account names no company, is touched: every way in asks `OtherCompanyPay.isVisitor` first, and no record is read for
//  them.
//
//  Rules: `CanonicalBusinessEngine.ownCompanyIsAnother`, `organizationDetailsPerson`, `memberDetailText`,
//  `MEMBER_DETAILS_NOT_LOADED_MESSAGE`; the answer is read as any account document (`parseUserDocument`).
//

import Foundation
import FirebaseFirestore

/// Whether this company's record of somebody was read (web `MemberDetailsRead`). No record is `loaded` with nothing in it.
nonisolated enum MemberDetailsRead: String, Hashable, Sendable {
    case loading, loaded, failed
}

/// What `memberDetails` holds of a person, by the names the fields have on `AppUser`.
struct PersonDetails: Hashable {
    var mobileNumber: String?
    var profilePhotoURL: String?
    var profilePhotoUpdatedAt: Date?
    var tradeTypePreset: String?
    var tradeTypeCustom: String?
    var employmentStartDate: String?
    var annualLeaveEnabled: Bool
    var annualLeaveDaysPerYear: Double
    var annualLeaveYearStartMonth: Int
    var annualLeaveYearEndMonth: Int
    var annualLeaveCarriesOver: Bool
    var annualLeaveYearAllowance: Double?
    var annualLeaveYearAllowanceKey: String?
    var annualLeaveDefaultsPending: Bool
    var annualLeaveStoredKeys: [String]
    var timesheetsEnabled: Bool

    init(_ user: AppUser) {
        mobileNumber = user.mobileNumber
        profilePhotoURL = user.profilePhotoURL
        profilePhotoUpdatedAt = user.profilePhotoUpdatedAt
        tradeTypePreset = user.tradeTypePreset
        tradeTypeCustom = user.tradeTypeCustom
        employmentStartDate = user.employmentStartDate
        annualLeaveEnabled = user.annualLeaveEnabled
        annualLeaveDaysPerYear = user.annualLeaveDaysPerYear
        annualLeaveYearStartMonth = user.annualLeaveYearStartMonth
        annualLeaveYearEndMonth = user.annualLeaveYearEndMonth
        annualLeaveCarriesOver = user.annualLeaveCarriesOver
        annualLeaveYearAllowance = user.annualLeaveYearAllowance
        annualLeaveYearAllowanceKey = user.annualLeaveYearAllowanceKey
        annualLeaveDefaultsPending = user.annualLeaveDefaultsPending
        annualLeaveStoredKeys = user.annualLeaveStoredKeys
        timesheetsEnabled = user.timesheetsEnabled
    }
}

extension PersonDetails {
    /// The details Edit user can hold, by their names on the record, that are not the same in both.
    func fields(differingFrom other: PersonDetails) -> Set<String> {
        func same(_ a: String?, _ b: String?) -> Bool { (a ?? "") == (b ?? "") }
        let equal: [String: Bool] = [
            "mobileNumber": same(mobileNumber, other.mobileNumber),
            "tradeTypePreset": same(tradeTypePreset, other.tradeTypePreset),
            "tradeTypeCustom": same(tradeTypeCustom, other.tradeTypeCustom),
            "employmentStartDate": same(employmentStartDate, other.employmentStartDate),
            "annualLeaveEnabled": annualLeaveEnabled == other.annualLeaveEnabled,
            "annualLeaveDaysPerYear": annualLeaveDaysPerYear == other.annualLeaveDaysPerYear,
            "annualLeaveYearStartMonth": annualLeaveYearStartMonth == other.annualLeaveYearStartMonth,
            "annualLeaveYearEndMonth": annualLeaveYearEndMonth == other.annualLeaveYearEndMonth,
            "annualLeaveCarriesOver": annualLeaveCarriesOver == other.annualLeaveCarriesOver,
            "timesheetsEnabled": timesheetsEnabled == other.timesheetsEnabled,
        ]
        return Set(equal.filter { !$0.value }.keys)
    }
}

/// Beside the open company's details on an `AppUser`: those of the account, for laying them over again and for this phone's
/// saved copy.
struct OtherCompanyDetailsMark: Hashable {
    var account: PersonDetails
    var read: MemberDetailsRead
}

/// The open company's records as last heard, by lower-case users id.
struct HeldMemberDetails {
    struct Record {
        var data: [String: Any]
        /// The record as text, for remembering what the script made of it.
        var text: String

        init(_ data: [String: Any]) {
            self.data = CanonicalBusinessEngine.peopleDocumentJSON(data)
            text = (try? JSONSerialization.data(withJSONObject: self.data, options: [.sortedKeys]))
                .flatMap { String(data: $0, encoding: .utf8) } ?? UUID().uuidString
        }
    }

    private(set) var organizationId = ""
    private(set) var records: [String: Record] = [:]
    /// Everybody who had a record at the server's last answer to this phone; nil when it never had one.
    private(set) var knownIds: Set<String>?
    /// The server answered since this company was opened, so what the phone holds is everything there is.
    private(set) var serverAnswered = false
    private(set) var failed = false

    init(organizationId: String = "") {
        self.organizationId = organizationId
    }

    /// One answer of the listener. `remembered`: whom this phone knew to have a record when the server last answered it, in
    /// an earlier session: a copy without one of them is not the whole of it. `offline`: nothing more comes for now.
    mutating func answered(_ documents: [(id: String, data: [String: Any])], fromCache: Bool, remembered: Set<String>?, offline: Bool) {
        records = Dictionary(documents.map { ($0.id.lowercased(), Record($0.data)) }, uniquingKeysWith: { first, _ in first })
        if !fromCache { serverAnswered = true }
        knownIds = serverAnswered ? Set(records.keys) : remembered
        failed = !serverAnswered && offline
    }

    /// The listener stopped. A refusal takes what was heard away; after any other failure it stays.
    mutating func stopped(refused: Bool) {
        if refused {
            records = [:]
            knownIds = nil
            serverAnswered = false
        }
        failed = true
    }

    mutating func wentOffline() {
        if !serverAnswered { failed = true }
    }

    func answer(organizationId: String, userId: String) -> (read: MemberDetailsRead, record: Record?) {
        guard organizationIdsMatch(self.organizationId, organizationId) else { return (.loading, nil) }
        let id = userId.lowercased()
        if let record = records[id] { return (.loaded, record) }
        if let knownIds, !knownIds.contains(id) { return (.loaded, nil) }
        return (failed ? .failed : .loading, nil)
    }
}

@MainActor
enum OtherCompanyDetails {
    /// The records of the open company; those of another company go when it is opened, and with the sign-out.
    static var held = HeldMemberDetails()

    private nonisolated struct Key: Hashable {
        var organizationId: String
        var home: String
        var operativeMode: Bool
        var employmentType: String?
        var read: MemberDetailsRead
        var record: String?
        var leaveDefaults: OrganizationAnnualLeaveDefaults?
    }

    private static let memo = RulebookAnswerMemo<Key, PersonDetails>()

    /// `organizationDetailsPerson`: this person with the details the open company has of them. As given when their own
    /// company is this one, or none is stored. While the record is not read, and without an answer, none of the account's
    /// is there either. Doing it again changes nothing, so it runs after their pay and level here.
    static func lay(_ user: AppUser, organizationId: String?, home: String?) -> AppUser {
        guard let organizationId, let home, OtherCompanyPay.isVisitor(home: home, organizationId: organizationId) else {
            return user.withAccountDetails
        }
        let answer = held.answer(organizationId: organizationId, userId: user.id)
        let key = memoKey(for: user, organizationId: organizationId, home: home, read: answer.read, record: answer.record?.text)
        let details = memo.value(for: key) { here(user.id, key: key, record: answer.record?.data) }
        var out = user
        out.otherCompanyDetails = OtherCompanyDetailsMark(
            account: PersonDetails(user.withAccountDetails), read: details == nil ? .failed : answer.read
        )
        out.details = details ?? PersonDetails(AppUser(id: user.id, email: "", organizationId: home, role: user.role))
        return out
    }

    private static func memoKey(for user: AppUser, organizationId: String, home: String, read: MemberDetailsRead, record: String?) -> Key {
        // Timesheets not set follows the employment type here: none while this company chose none.
        let typeHere = user.otherCompanyPay.map { $0.read == .known && !$0.typeNotChosen } ?? false
        return Key(
            organizationId: organizationId, home: home, operativeMode: user.permissions.operativeMode,
            employmentType: typeHere ? user.employmentType.rawValue : nil, read: read, record: record,
            leaveDefaults: OrganizationRulebookContext.annualLeaveDefaults
        )
    }

    /// The details of `user` here with `record` as this company's record of them; nil when the script did not answer.
    static func details(of user: AppUser, organizationId: String, home: String, record: [String: Any]?) -> PersonDetails? {
        here(user.id, key: memoKey(for: user, organizationId: organizationId, home: home, read: .loaded, record: nil), record: record)
    }

    private static func here(_ userId: String, key: Key, record: [String: Any]?) -> PersonDetails? {
        guard let person = CanonicalBusinessEngine.organizationDetailsPerson(
            organizationId: key.organizationId,
            person: [
                "organizationId": key.home,
                "operativeMode": key.operativeMode,
                "employmentType": RulebookJSON.orNull(key.employmentType),
            ],
            homeOrganizationId: key.home,
            record: record,
            read: key.read
        ) else { return nil }
        let parsed = FirebaseBackend.parseAppUserDocument(userId: userId, data: person)
        guard !parsed.parsedWithoutRulebook else { return nil }
        var details = PersonDetails(parsed)
        if let carriesOver = CanonicalBusinessEngine.memberLeaveCarriesOver(
            stored: person["annualLeaveCarriesOver"], companyDefault: key.leaveDefaults?.carriesOver
        ) { details.annualLeaveCarriesOver = carriesOver }
        return details
    }

    /// The people with the open company's details laid over the ones whose own company is another one; nil when nothing
    /// changes. Before the company is open the company of each row (`organizationId`, filled by the reader) counts.
    static func lay(_ users: [AppUser], organizationId: String?) -> [AppUser]? {
        let open = (organizationId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var out: [AppUser]?
        for (index, user) in users.enumerated() {
            let organizationId = open.isEmpty ? user.organizationId : open
            guard user.otherCompanyDetails != nil
                || OtherCompanyPay.isVisitor(user, organizationId: organizationId) else { continue }
            let laid = lay(user, organizationId: organizationId, home: user.storedOrganizationId)
            guard laid != user else { continue }
            if out == nil { out = users }
            out?[index] = laid
        }
        return out
    }
}

/// The one listener on the open company's `memberDetails`, held by `UserStore`. A failed one is attached again as the
/// listener on `memberLineManagers` is.
@MainActor
final class MemberDetailsLive {
    private var listener: ListenerRegistration?
    private var organizationId = ""
    private var failures = 0
    /// Bumped on every attach, so a late answer or retry of an earlier listener is ignored.
    private var generation = UUID()
    /// `held` changed.
    var answered: () -> Void = {}
    var isOffline: () -> Bool = { false }
    /// Whether this company is still the open one and somebody is signed in.
    var mayRetry: (_ organizationId: String) -> Bool = { _ in false }

    /// Whom this phone knew to have a record there when the server last answered `userId`.
    static func rememberedKey(userId: String, organizationId: String) -> String {
        "memberDetails.ids.\(userId).\(organizationId)"
    }

    func listen(organizationId: String, userId: String) {
        let org = organizationId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard org != self.organizationId || listener == nil else { return }
        listener?.remove()
        listener = nil
        if org != self.organizationId {
            self.organizationId = org
            failures = 0
            OtherCompanyDetails.held = HeldMemberDetails(organizationId: org)
            answered()
        }
        let generation = UUID()
        self.generation = generation
        guard !org.isEmpty, !userId.isEmpty else { return }
        let key = Self.rememberedKey(userId: userId, organizationId: org)
        listener = Firestore.firestore()
            .collection("organizations").document(org).collection(CanonicalBusinessEngine.memberDetailsCollection)
            // With them the server's answer is told apart from this phone's own copy, also when both say the same.
            .addSnapshotListener(includeMetadataChanges: true) { [weak self] snapshot, error in
                if let error {
                    NSLog("LIVE_LISTENER_FAILED key=memberDetails org=%@ error=%@", org, error.localizedDescription)
                    let refused = LiveListenerAttachPolicy.isPermissionDenied(error)
                    Task { @MainActor [weak self] in self?.stopped(org, userId: userId, generation: generation, refused: refused) }
                    return
                }
                guard let snapshot else { return }
                let documents = snapshot.documents.map { (id: $0.documentID, data: $0.data(with: .estimate)) }
                let fromCache = snapshot.metadata.isFromCache
                Task { @MainActor [weak self] in
                    guard let self, self.generation == generation else { return }
                    let remembered = (UserDefaults.standard.array(forKey: key) as? [String]).map { Set($0) }
                    OtherCompanyDetails.held.answered(documents, fromCache: fromCache, remembered: remembered, offline: self.isOffline())
                    if !fromCache {
                        self.failures = 0
                        let ids = OtherCompanyDetails.held.records.keys.sorted()
                        if remembered != Set(ids) { UserDefaults.standard.set(ids, forKey: key) }
                    }
                    self.answered()
                }
            }
    }

    private func stopped(_ org: String, userId: String, generation: UUID, refused: Bool) {
        guard self.generation == generation else { return }
        listener?.remove()
        listener = nil
        failures += 1
        OtherCompanyDetails.held.stopped(refused: refused)
        if refused { UserDefaults.standard.removeObject(forKey: Self.rememberedKey(userId: userId, organizationId: org)) }
        answered()
        guard let delay = LiveListenerAttachPolicy.retryDelay(afterFailures: failures, permissionDenied: refused) else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, self.generation == generation, self.listener == nil, self.mayRetry(org) else { return }
            self.listen(organizationId: org, userId: userId)
        }
    }

    /// Nothing more comes for now: "Not loaded" where this phone has no copy, instead of "…".
    func wentOffline() {
        guard !organizationId.isEmpty else { return }
        OtherCompanyDetails.held.wentOffline()
        answered()
    }
}

extension AppUser {
    /// The details `memberDetails` can hold, together.
    var details: PersonDetails {
        get { PersonDetails(self) }
        set {
            mobileNumber = newValue.mobileNumber
            profilePhotoURL = newValue.profilePhotoURL
            profilePhotoUpdatedAt = newValue.profilePhotoUpdatedAt
            tradeTypePreset = newValue.tradeTypePreset
            tradeTypeCustom = newValue.tradeTypeCustom
            employmentStartDate = newValue.employmentStartDate
            annualLeaveEnabled = newValue.annualLeaveEnabled
            annualLeaveDaysPerYear = newValue.annualLeaveDaysPerYear
            annualLeaveYearStartMonth = newValue.annualLeaveYearStartMonth
            annualLeaveYearEndMonth = newValue.annualLeaveYearEndMonth
            annualLeaveCarriesOver = newValue.annualLeaveCarriesOver
            annualLeaveYearAllowance = newValue.annualLeaveYearAllowance
            annualLeaveYearAllowanceKey = newValue.annualLeaveYearAllowanceKey
            annualLeaveDefaultsPending = newValue.annualLeaveDefaultsPending
            annualLeaveStoredKeys = newValue.annualLeaveStoredKeys
            timesheetsEnabled = newValue.timesheetsEnabled
        }
    }

    /// The person as their account holds them: another company's details back in place.
    var withAccountDetails: AppUser {
        guard let mark = otherCompanyDetails else { return self }
        var out = self
        out.details = mark.account
        out.otherCompanyDetails = nil
        return out
    }

    /// The open company keeps its own details of this person and they are not read: nothing of them is known, or saved.
    /// Always false for people of the open company.
    var detailsNotReadHere: Bool { otherCompanyDetails.map { $0.read != .loaded } ?? false }

    /// `MEMBER_DETAILS_NOT_LOADED_MESSAGE` once reading them failed, for a page that needs them; nil for everybody else.
    var detailsHereError: String? {
        otherCompanyDetails?.read == .failed ? CanonicalBusinessEngine.memberDetailsNotLoadedMessage : nil
    }

    /// One detail as a page shows it (`memberDetailText`); `empty` for somebody of the open company who has none.
    func detailShown(_ value: String?, empty: String) -> String {
        if let mark = otherCompanyDetails { return CanonicalBusinessEngine.memberDetailText(value, read: mark.read) }
        let text = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? empty : text
    }
}

extension CanonicalBusinessEngine {
    /// `MEMBER_DETAILS_COLLECTION` (same text as the rulebook constant; `OtherCompanyDetailsTests` checks it).
    static let memberDetailsCollection = "memberDetails"

    /// `MEMBER_DETAILS_NOT_LOADED_MESSAGE`.
    static let memberDetailsNotLoadedMessage: String = constant("MEMBER_DETAILS_NOT_LOADED_MESSAGE", as: String.self)
        ?? "This person's details here could not be loaded. Check your connection and try again."

    /// `organizationDetailsPerson({ organizationId, person, homeOrganizationId, record, read })`: `person` by the field
    /// names of the account in, the same out. Nil when the script did not answer.
    nonisolated static func organizationDetailsPerson(
        organizationId: String,
        person: [String: Any],
        homeOrganizationId: String?,
        record: [String: Any]?,
        read: MemberDetailsRead
    ) -> [String: Any]? {
        let input: [String: Any] = [
            "organizationId": organizationId,
            "person": person,
            "homeOrganizationId": RulebookJSON.orNull(homeOrganizationId),
            "record": RulebookJSON.orNull(record),
            "read": read.rawValue,
        ]
        return callJSON("organizationDetailsPerson", arguments: [input]) as? [String: Any]
    }

    /// `memberLeaveCarriesOver({ keptHere, stored, companyDefault })` of somebody whose details are kept here: what is
    /// stored, else as this company's own setting. Nil when the script did not answer.
    nonisolated static func memberLeaveCarriesOver(stored: Any?, companyDefault: Bool?) -> Bool? {
        let input: [String: Any] = [
            "keptHere": true, "stored": RulebookJSON.orNull(stored), "companyDefault": RulebookJSON.orNull(companyDefault),
        ]
        return callJSON("memberLeaveCarriesOver", arguments: [input]) as? Bool
    }

    /// `memberDetailText(value, read)`: "…", "Not loaded", "Not set" or the value.
    nonisolated static func memberDetailText(_ value: String?, read: MemberDetailsRead) -> String {
        (callJSON("memberDetailText", arguments: [RulebookJSON.orNull(value), read.rawValue]) as? String) ?? "Not loaded"
    }
}
