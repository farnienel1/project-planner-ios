//
//  OvertimeViews.swift
//  Project Planner
//
//  RULEBOOK 1.29.0 §25: Timesheets → "Overtime, Expenses & Price Work" — the same screens and flow as web
//  `components/overtime/OvertimeScreen.tsx`: the hub (My… / Users'…), Users' list with search and filter, the person's
//  Overtime / Expenses / Price work tiles (Expenses and Price work: `PayeClaimsViews.swift`, 1.30.0), Current PAYE payrun / Past PAYE payruns / Custom date range, the lines with
//  tick / X / cog, Send for approval, Approve (1.32.0: one button, partial approval with per-line outcomes), Generate
//  overtime report. Every figure, state,
//  permission and write shape comes from `CanonicalBusinessEngine` (`Rulebook+PayeOvertime.swift`); these views only pass
//  inputs and show results. Online only.
//  RULEBOOK 1.33.0 (§25): Send → Return. ✓ ✕ ⚙ through `overtimeChoiceAfter` / `overtimeChoiceView` (person and decider);
//  Send for approval (`overtimeSubmitReady`, `overtimeSubmitLines`), Return overtime (`overtimeReturnReady`,
//  `overtimeReturnWrites`) and Generate overtime report (`overtimeGenerateReady`); saved reports marked Out of date
//  (`overtimeReportCheck`); a notice opens the payrun it names (`overtimeNotificationRange`).
//

import Combine
import SwiftUI
import UIKit
import FirebaseAuth

// MARK: - Shared helpers (inputs only, no rule)

extension UserStore {
    /// RULEBOOK 1.29.0 §25 `overtimeHubAccess({ viewer, roster })` for the signed-in (display) user.
    func overtimeHubAccess() -> OvertimeHubAccess {
        CanonicalBusinessEngine.overtimeHubAccess(
            viewer: displayUser.map { RulebookPeople.person($0) },
            roster: RulebookPeople.roster(organizationUsers)
        )
    }
}

/// Whose overtime a screen shows: the signed-in PAYE person's own (`mine`) or a person under Users' (`review`).
enum OvertimeScope: Hashable {
    case mine
    case review
}

/// An inclusive range of organisation-zone day keys.
struct OvertimeDayRange: Hashable {
    var start: String
    var end: String
}

/// A deep link into the Overtime screens (`notificationDestination` kinds `overtimeMine` / `overtimeUser`). 1.33.0: the
/// notice's request id and `dayKey` pick the payrun to open (`overtimeNotificationRange`).
enum OvertimeDeepLink: Hashable {
    case mine(requestId: String?, dayKey: String?)
    case user(String, requestId: String?, dayKey: String?)
}

/// The request id and day of an overtime notice tap, held while Timesheets opens (`NotificationDeepLink` sets it,
/// `InvoicingView` takes it). Plumbing only.
@MainActor
enum OvertimeDeepLinkContext {
    static var pending: (requestId: String?, dayKey: String?)?

    static func take() -> (requestId: String?, dayKey: String?) {
        defer { pending = nil }
        return pending ?? (nil, nil)
    }
}

@MainActor
enum OvertimeScreenSupport {
    static func todayKey() -> String { OrganizationRulebookContext.dayKey(Date()) }

    static func name(_ user: AppUser?) -> String {
        guard let user else { return "Unknown person" }
        let full = user.fullName.trimmingCharacters(in: .whitespacesAndNewlines)
        return full.isEmpty ? (user.email.isEmpty ? "Unknown person" : user.email) : full
    }

    /// RULEBOOK 1.32.0 `overtimePersonIds({ person, roster, operatives })`: all records for this person (every id they
    /// go by plus every operatives row on their email), for overtime loading, sending and approving, as web.
    /// Only the person's own id when the script did not answer.
    static func personIds(for user: AppUser, users: [AppUser], operatives: [Operative]) -> [String] {
        let rows: [[String: Any]] = operatives.map { ["id": $0.documentId, "email": $0.email] as [String: Any] }
        let ids = CanonicalBusinessEngine.overtimePersonIds(
            person: RulebookPeople.person(user),
            roster: RulebookPeople.roster(users),
            operatives: rows
        )
        return ids.isEmpty ? [user.id] : ids
    }

    /// The ids their manager site bookings are read under. RULEBOOK 1.183.0 §25: somebody at operative level has them too,
    /// from when they were a manager (web `OvertimeScreen`, `subjectIsOperative`).
    static func managerSiteIds(for user: AppUser, users: [AppUser]) -> [String] {
        RulebookPeople.ownerIds(for: user, users: users)
    }

    /// `permissionLevelOf`: their manager site bookings are from when they were a manager, and count as none when those
    /// cannot be read.
    static func isAtOperativeLevel(_ user: AppUser) -> Bool {
        user.permissionLevel == .operative
    }

    static func hours(_ value: Double) -> String { "\(ScheduleCoverageFormat.hours(value))h" }

    static func rangeTitle(_ range: OvertimeDayRange) -> String {
        "\(CanonicalBusinessEngine.formatPayePayrunDay(range.start)) – \(CanonicalBusinessEngine.formatPayePayrunDay(range.end))"
    }

    /// The generator's name from the roster (the report's `generatedBy`), for `reportGeneratedText`.
    static func generatorName(_ generatedBy: String?, users: [AppUser]) -> String? {
        guard let id = generatedBy, !id.isEmpty, let user = users.first(where: { $0.id.caseInsensitiveCompare(id) == .orderedSame }) else { return nil }
        return name(user)
    }

    /// 1.33.0 `reportGeneratedText`: "6 Nov 2026, 14:05 by Sam Smith" in the organisation zone; "saving…" until the saved
    /// time is back.
    static func generatedText(_ report: OvertimeReportRecord, users: [AppUser]) -> String {
        guard report.generatedAtMs != nil else { return "saving…" }
        let generatedBy = report.raw["generatedBy"] as? String
        return CanonicalBusinessEngine.reportGeneratedText(
            generatedAtMs: report.generatedAtMs,
            generatedBy: generatedBy,
            userId: report.raw["userId"] as? String,
            userName: report.userName,
            generatedByName: generatorName(generatedBy, users: users),
            now: nil
        ).generated
    }

    /// Whose overtime to read, and under which ids. `own`: the person is looking at their own.
    static func readingTarget(
        subjectId: String,
        subject: AppUser?,
        own: Bool,
        organization: Organization?,
        users: [AppUser],
        operatives: [Operative]
    ) -> PersonOvertimeTarget {
        PersonOvertimeTarget(
            organizationId: organization?.firestoreDocumentId ?? "",
            subjectId: subjectId,
            personIds: subject.map { personIds(for: $0, users: users, operatives: operatives) } ?? [subjectId],
            managerSiteIds: subject.map { managerSiteIds(for: $0, users: users) } ?? [],
            managerBookingsMayBeNone: subject.map { isAtOperativeLevel($0) } ?? false,
            timeZone: OrganizationRulebookContext.timeZoneIdentifier,
            unreadMessage: subject.flatMap {
                CanonicalBusinessEngine.employmentTypeChangeUnread($0) ? PrivatePayOverlayReadiness.typeUnreadMessage($0, own: own) : nil
            }
        )
    }

    /// `overtimeReportCheck` `reads`: the working hours of the open company and the lists that tell a person's ids, as
    /// the server gave them.
    static func companyReads(
        firebaseBackend: FirebaseBackend,
        userStore: UserStore,
        operativeStore: OperativeStore
    ) -> OvertimeReportReads {
        var reads = OvertimeReportReads()
        guard let open = firebaseBackend.currentOrganization?.firestoreDocumentId, !open.isEmpty else { return reads }
        let clock = LiveListenerClock.shared
        if organizationIdsMatch(firebaseBackend.warningSettingsLoadedOrganizationId, open),
           clock.serverHasAnswered(key: "organization", organizationId: open) {
            reads.workingHours = .read
        }
        if operativeStore.operativesConfirmedByServer,
           userStore.organizationUsersListenerAttached(organizationId: open),
           clock.serverHasAnswered(key: "users", organizationId: open) {
            reads.people = .read
        }
        return reads
    }
}

/// Whose overtime is read: the answers for one never count for another person, company or set of ids.
struct PersonOvertimeTarget: Equatable {
    var organizationId: String
    var subjectId: String
    /// `overtimePersonIds`.
    var personIds: [String]
    var managerSiteIds: [String]
    var managerBookingsMayBeNone: Bool
    var timeZone: String
    /// RULEBOOK 1.190.0 §1: which type a day had is not known, so no overtime is read, worked out or sent.
    var unreadMessage: String?

    func isSamePerson(as other: PersonOvertimeTarget?) -> Bool {
        organizationId == other?.organizationId && subjectId == other?.subjectId
    }
}

/// One person's live overtime (bookings on every id they go by, requests, reviews) while a page is open, and whether their
/// saved reports still match it (web `usePersonOvertime`): for the page of one range and for Past PAYE payruns.
@MainActor
final class PersonOvertimeReads: ObservableObject {
    /// How long a saved report waits for its reads before the page says it could not be checked (web `READ_WAIT_MS`).
    private static let waitSeconds = 10

    @Published private(set) var bookings: [OvertimeBookingInput] = [] { didSet { checked = [:] } }
    @Published private(set) var reviews: [OvertimeReviewRecord] = [] { didSet { checked = [:] } }
    @Published private(set) var requests: [OvertimeRequestRecord] = [] { didSet { checked = [:] } }
    @Published private(set) var loadError: String?
    @Published private var own = OvertimeReportReads()
    @Published private var waited = false

    private var target: PersonOvertimeTarget?
    private var isOpen = false
    private var round = 0
    private let listeners = OvertimeListeners()
    private var wait: Task<Void, Never>?
    /// The answers for the rows above, so that a redraw does not work every report out again.
    private var checked: [String: OvertimeReportCheck] = [:]
    private var checkedWith: NSDictionary?

    /// The page opened. Nil: there is nothing to read for (no saved reports).
    func open(_ next: PersonOvertimeTarget?, firebaseBackend: FirebaseBackend, jobs: @escaping () -> [Project] = { [] }) {
        isOpen = true
        start(next, firebaseBackend: firebaseBackend, jobs: jobs)
    }

    /// The person, the company or their ids changed; a page that is not open waits for `open`.
    func follow(_ next: PersonOvertimeTarget?, firebaseBackend: FirebaseBackend, jobs: @escaping () -> [Project] = { [] }) {
        guard isOpen else { return }
        start(next, firebaseBackend: firebaseBackend, jobs: jobs)
    }

    func close() {
        isOpen = false
        round += 1
        listeners.stop()
        wait?.cancel()
        wait = nil
    }

    private func start(_ next: PersonOvertimeTarget?, firebaseBackend: FirebaseBackend, jobs: @escaping () -> [Project]) {
        listeners.stop()
        round += 1
        own = OvertimeReportReads()
        loadError = nil
        checked = [:]
        let samePerson = next?.isSamePerson(as: target) ?? false
        target = next
        if !samePerson {
            bookings = []
            reviews = []
            requests = []
        }
        // Once per person, never again when their ids arrive.
        if !samePerson || wait == nil {
            wait?.cancel()
            wait = nil
            waited = false
            if next != nil {
                wait = Task { [weak self] in
                    // Every second, because an answer about the company that changes nothing on the page
                    // (`companyReads`) does not draw the page again by itself.
                    for _ in 0..<Self.waitSeconds {
                        try? await Task.sleep(nanoseconds: 1_000_000_000)
                        guard !Task.isCancelled else { return }
                        self?.objectWillChange.send()
                    }
                    self?.waited = true
                }
            }
        }
        guard let next, !next.organizationId.isEmpty else { return }
        if let message = next.unreadMessage {
            loadError = message
            own = own.afterWaiting
            return
        }
        // An answer still on its way for the person, company or ids before is not taken.
        let mine = round
        let take: (@escaping (PersonOvertimeReads) -> Void) -> Void = { [weak self] change in
            guard let self, self.round == mine else { return }
            change(self)
        }
        let onError: (Error) -> Void = { error in take { $0.loadError = error.localizedDescription } }
        firebaseBackend.listenPersonOvertimeBookings(
            operativeIds: next.personIds,
            userIds: next.managerSiteIds,
            managerBookingsMayBeNone: next.managerBookingsMayBeNone,
            jobs: jobs,
            into: listeners,
            onChange: { rows in take { $0.bookings = rows } },
            onReads: { bookings, managerSiteBookings in
                take {
                    $0.own.bookings = bookings
                    $0.own.managerSiteBookings = managerSiteBookings
                }
            },
            onError: onError
        )
        if let registration = firebaseBackend.listenOvertimeReviews(
            userId: next.subjectId,
            onChange: { rows in take { $0.reviews = rows } },
            onRead: { state in take { $0.own.reviews = state } },
            onError: onError
        ) {
            listeners.add(registration)
        }
        if let registration = firebaseBackend.listenOvertimeRequests(
            userId: next.subjectId,
            onChange: { rows in take { $0.requests = rows } },
            onRead: { state in take { $0.own.requests = state } },
            onError: onError
        ) {
            listeners.add(registration)
        }
    }

    /// How far everything has come. `company`: `OvertimeScreenSupport.companyReads`. A later answer still counts.
    func reads(for asked: PersonOvertimeTarget, company: OvertimeReportReads) -> OvertimeReportReads {
        guard asked == target else { return OvertimeReportReads() }
        var reads = own
        reads.workingHours = company.workingHours
        reads.people = company.people
        return waited ? reads.afterWaiting : reads
    }

    /// `overtimeReportCheck` for one saved report, over that report's own range.
    func check(
        _ report: OvertimeReportRecord,
        for asked: PersonOvertimeTarget,
        company: OvertimeReportReads,
        organization: [String: Any]
    ) -> OvertimeReportCheck {
        let reads = self.reads(for: asked, company: company)
        // Until everything is read the rule answers from `reads` and the report alone.
        guard reads.allRead else {
            return CanonicalBusinessEngine.overtimeReportCheck(
                report, reads: reads, personIds: [], bookings: [], reviews: [], requests: [], organization: [:]
            )
        }
        let with = organization as NSDictionary
        if checkedWith != with {
            checkedWith = with
            checked = [:]
        }
        if let answer = checked[report.id] { return answer }
        let answer = CanonicalBusinessEngine.overtimeReportCheck(
            report, reads: reads, personIds: asked.personIds, bookings: bookings, reviews: reviews, requests: requests, organization: organization
        )
        checked[report.id] = answer
        return answer
    }
}

private extension View {
    /// `live` reads `target`'s overtime while the page is open, and again when the person, the company or their ids change.
    func readsOvertime(
        _ live: PersonOvertimeReads,
        of target: PersonOvertimeTarget?,
        firebaseBackend: FirebaseBackend,
        jobs: @escaping () -> [Project] = { [] }
    ) -> some View {
        onAppear { live.open(target, firebaseBackend: firebaseBackend, jobs: jobs) }
            .onChange(of: target) { _, next in live.follow(next, firebaseBackend: firebaseBackend, jobs: jobs) }
            .onDisappear { live.close() }
    }
}

/// Saved overtime reports under `heading`: when each was made and Share PDF, "Out of date" when the rule says so
/// (`overtimeReportCheck`); while the bookings are being read Share waits (web `savedReportLine`, `OutOfDatePill`).
struct OvertimeSavedReports: View {
    let heading: String
    let reports: [OvertimeReportRecord]
    let title: (OvertimeReportRecord) -> String
    let details: (OvertimeReportRecord) -> String
    let check: (OvertimeReportRecord) -> OvertimeReportCheck
    let share: (OvertimeReportRecord) -> Void

    var body: some View {
        let rows = reports.map { (report: $0, check: check($0)) }
        Text(heading)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.top, 8)
        if rows.contains(where: { $0.check == .unread }) {
            Text(CanonicalBusinessEngine.payePagesText(
                "savedReportsUnchecked",
                fallback: "We could not check whether bookings have changed since these reports were made. You can still download them."
            ))
            .font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("overtime.report.unchecked")
        }
        ForEach(rows, id: \.report.id) { row in
            Button {
                share(row.report)
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    OvertimeTile(title: title(row.report), subtitle: "\(details(row.report)) · \(action(row.check))")
                    if row.check == .outOfDate {
                        OvertimePill(
                            text: CanonicalBusinessEngine.overtimeText("OVERTIME_REPORT_OUT_OF_DATE_LABEL", fallback: "Out of date"),
                            color: .orange
                        )
                        .padding(.leading, 14)
                        .accessibilityIdentifier("overtime.report.outOfDate")
                    }
                }
            }
            .buttonStyle(.plain)
            .disabled(row.check == .checking)
        }
    }

    private func action(_ check: OvertimeReportCheck) -> String {
        check == .checking ? CanonicalBusinessEngine.payePagesText("savedReportChecking", fallback: "Checking for changes…") : "Share PDF"
    }
}

/// A tappable card row used across the Overtime screens.
struct OvertimeTile: View {
    let title: String
    var subtitle: String? = nil
    var disabled: Bool = false

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                if let subtitle {
                    Text(subtitle)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(PPColor.card, in: RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
        .opacity(disabled ? 0.55 : 1)
        .contentShape(Rectangle())
    }
}

struct OvertimeScreenScaffold<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                content()
            }
            .padding(16)
        }
        .background(PPColor.page.ignoresSafeArea())
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .ppNavyNavigationBar()
    }
}

// MARK: - Hub

/// "Overtime, Expenses & Price Work" (`overtimeHubAccess`): My… for a PAYE person, Users'… for admins and line managers.
struct OvertimeHubView: View {
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    @EnvironmentObject var userStore: UserStore

    private var hubAccess: OvertimeHubAccess {
        CanonicalBusinessEngine.overtimeHubAccess(
            viewer: userStore.displayUser.map { RulebookPeople.person($0) },
            roster: RulebookPeople.roster(userStore.organizationUsers)
        )
    }

    /// RULEBOOK 1.32.0 §4.5 `payePaydayBanner`, as web's Overtime hub: shown while no PAYE payday is set; the admin
    /// wording for an admin outside operative mode (`isAdminOutsideOperativeMode`).
    private var payePaydayBanner: String? {
        CanonicalBusinessEngine.payePaydayBanner(
            organization: OvertimeOrganizationDocument.document(firebaseBackend.currentOrganization),
            loaded: firebaseBackend.currentOrganization != nil,
            viewerIsAdmin: userStore.displayUser.map { CanonicalBusinessEngine.overtimeDeciderIsAdmin(RulebookPeople.person($0)) } ?? false
        )
    }

    var body: some View {
        let access = hubAccess
        OvertimeScreenScaffold(title: CanonicalBusinessEngine.overtimeText("OVERTIME_HUB_LABEL", fallback: "Overtime, Expenses & Price Work")) {
            if let banner = payePaydayBanner {
                PayePaydayBannerText(text: banner)
                    .accessibilityIdentifier("overtime.hub.payePaydayBanner")
            }
            if !access.showButton {
                Text("This section is for PAYE staff, admins and line managers.")
                    .foregroundStyle(.secondary)
            }
            if access.mine, let me = userStore.displayUser {
                NavigationLink {
                    OvertimePersonView(subjectId: me.id, scope: .mine)
                } label: {
                    OvertimeTile(
                        title: CanonicalBusinessEngine.overtimeText("OVERTIME_MINE_LABEL", fallback: "My Overtime, Expenses & Price Work"),
                        subtitle: "Your overtime, expenses and price work as PAYE."
                    )
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("overtime.hub.mine")
            }
            if access.users {
                NavigationLink {
                    OvertimeUsersListView()
                } label: {
                    OvertimeTile(
                        title: CanonicalBusinessEngine.overtimeText("OVERTIME_USERS_LABEL", fallback: "Users' Overtime, Expenses & Price Work"),
                        subtitle: access.mine ? "The people you manage." : "Everyone you can see. Read-only except approvals."
                    )
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("overtime.hub.users")
            }
        }
    }
}

/// A deep link's landing (1.33.0): the payrun the notice names (`overtimeNotificationRange` over the request's range or the
/// notice's day) on the person's Overtime page (`overtimeMine`) or Users' → that person → Overtime (`overtimeUser`); the
/// person's Overtime ranges when nothing usable is given.
struct OvertimeDeepLinkView: View {
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    @EnvironmentObject var userStore: UserStore
    let link: OvertimeDeepLink

    @State private var requests: [OvertimeRequestRecord]?
    @State private var listener = OvertimeListeners()

    /// Explicit, so other files (`InvoicingView`) can open it while the screen's state stays private.
    init(link: OvertimeDeepLink) {
        self.link = link
    }

    private var target: (subjectId: String?, scope: OvertimeScope, requestId: String?, dayKey: String?) {
        switch link {
        case .mine(let requestId, let dayKey): return (userStore.displayUser?.id, .mine, requestId, dayKey)
        case .user(let id, let requestId, let dayKey): return (id, .review, requestId, dayKey)
        }
    }

    var body: some View {
        let target = self.target
        Group {
            if let subjectId = target.subjectId {
                if let requests {
                    let request = target.requestId.flatMap { id in requests.first { $0.id.caseInsensitiveCompare(id) == .orderedSame } }
                    if let range = CanonicalBusinessEngine.overtimeNotificationRange(
                        organization: OvertimeOrganizationDocument.document(firebaseBackend.currentOrganization),
                        todayKey: OvertimeScreenSupport.todayKey(),
                        rangeStart: request?.rangeStart,
                        rangeEnd: request?.rangeEnd,
                        dayKey: target.dayKey
                    ) {
                        OvertimeLinesView(subjectId: subjectId, scope: target.scope, range: OvertimeDayRange(start: range.start, end: range.end))
                    } else {
                        OvertimeRangesView(subjectId: subjectId, scope: target.scope)
                    }
                } else {
                    ProgressView("Opening overtime…")
                }
            } else {
                ProgressView()
            }
        }
        .onAppear {
            listener.stop()
            guard let subjectId = target.subjectId else { return }
            if let registration = firebaseBackend.listenOvertimeRequests(
                userId: subjectId,
                onChange: { requests = $0 },
                onError: { _ in requests = [] }
            ) {
                listener.add(registration)
            } else {
                requests = []
            }
        }
        .onDisappear { listener.stop() }
    }
}

// MARK: - Users' list

/// Users' Overtime, Expenses & Price Work: `overtimeUserSubjects` with search and a PAYE / self-employed filter.
struct OvertimeUsersListView: View {
    @EnvironmentObject var userStore: UserStore
    @State private var search = ""
    @State private var filter = 0

    /// RULEBOOK 1.189.0 §8: "Not set" while nobody has chosen a type here for somebody whose own company is another one.
    private func subtitle(_ user: AppUser) -> String {
        if CanonicalBusinessEngine.employmentTypeChangeUnread(user) { return "Not loaded" }
        if user.isPayeEmployment { return "PAYE" }
        return user.isSelfEmployedHere ? "Self-employed" : user.employmentTypeTitle()
    }

    private var subjects: [AppUser] {
        guard let viewer = userStore.displayUser else { return [] }
        let ids = Set(CanonicalBusinessEngine.overtimeUserSubjects(
            viewer: RulebookPeople.person(viewer),
            roster: RulebookPeople.roster(userStore.organizationUsers)
        ).map { $0.lowercased() })
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return userStore.organizationUsers
            .filter { ids.contains($0.id.lowercased()) }
            // 1.190.0: somebody whose stored change of type has a day no calendar has is under Everyone only.
            .filter { filter == 0 || (filter == 1 ? $0.isPayeEmployment : $0.isSelfEmployedHere) && !CanonicalBusinessEngine.employmentTypeChangeUnread($0) }
            .filter { query.isEmpty || OvertimeScreenSupport.name($0).lowercased().contains(query) }
            .sorted { OvertimeScreenSupport.name($0).localizedCaseInsensitiveCompare(OvertimeScreenSupport.name($1)) == .orderedAscending }
    }

    var body: some View {
        OvertimeScreenScaffold(title: CanonicalBusinessEngine.overtimeText("OVERTIME_USERS_LABEL", fallback: "Users' Overtime, Expenses & Price Work")) {
            TextField("Search people", text: $search)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("overtime.users.search")
            Picker("Filter", selection: $filter) {
                Text("Everyone").tag(0)
                Text("PAYE").tag(1)
                Text("Self-employed").tag(2)
            }
            .pickerStyle(.segmented)
            let rows = subjects
            if rows.isEmpty {
                Text("Nobody to show.").foregroundStyle(.secondary)
            }
            ForEach(rows, id: \.id) { user in
                NavigationLink {
                    OvertimePersonView(subjectId: user.id, scope: .review)
                } label: {
                    OvertimeTile(title: OvertimeScreenSupport.name(user), subtitle: subtitle(user))
                }
                .buttonStyle(.plain)
            }
        }
    }
}

// MARK: - Person: Overtime / Expenses / Price work

struct OvertimePersonView: View {
    @EnvironmentObject var userStore: UserStore
    let subjectId: String
    let scope: OvertimeScope

    private var subject: AppUser? { userStore.organizationUsers.first { $0.id == subjectId } ?? (userStore.displayUser?.id == subjectId ? userStore.displayUser : nil) }

    var body: some View {
        OvertimeScreenScaffold(title: scope == .mine
            ? CanonicalBusinessEngine.overtimeText("OVERTIME_MINE_LABEL", fallback: "My Overtime, Expenses & Price Work")
            : OvertimeScreenSupport.name(subject)) {
            NavigationLink {
                OvertimeRangesView(subjectId: subjectId, scope: scope)
            } label: {
                OvertimeTile(title: "Overtime")
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("overtime.person.overtime")
            NavigationLink {
                PayeClaimsSectionView(kind: .expense, subjectId: subjectId, scope: scope)
            } label: {
                OvertimeTile(title: "Expenses")
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("overtime.person.expenses")
            NavigationLink {
                PayeClaimsSectionView(kind: .priceWork, subjectId: subjectId, scope: scope)
            } label: {
                OvertimeTile(title: "Price work")
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("overtime.person.priceWork")
        }
    }
}

// MARK: - Ranges

/// Overtime: Current PAYE payrun / Past PAYE payruns / Custom date range, and the person's pending requests.
struct OvertimeRangesView: View {
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    @EnvironmentObject var userStore: UserStore
    let subjectId: String
    let scope: OvertimeScope

    @State private var requests: [OvertimeRequestRecord] = []
    @State private var listener = OvertimeListeners()

    private var subject: AppUser? { userStore.organizationUsers.first { $0.id == subjectId } ?? (userStore.displayUser?.id == subjectId ? userStore.displayUser : nil) }
    private var organization: [String: Any] { OvertimeOrganizationDocument.document(firebaseBackend.currentOrganization) }

    private var visible: Bool {
        guard scope == .review else { return true }
        guard let viewer = userStore.displayUser else { return false }
        return CanonicalBusinessEngine.overtimeUserSubjects(
            viewer: RulebookPeople.person(viewer),
            roster: RulebookPeople.roster(userStore.organizationUsers)
        ).contains { $0.caseInsensitiveCompare(subjectId) == .orderedSame }
    }

    var body: some View {
        let today = OvertimeScreenSupport.todayKey()
        let org = organization
        let current = CanonicalBusinessEngine.payePayrunPeriod(org, dayKey: today)
        let past = CanonicalBusinessEngine.payePastPayruns(org, todayKey: today)
        OvertimeScreenScaffold(title: "Overtime") {
            if let subject, visible {
                if CanonicalBusinessEngine.employmentTypeChangeUnread(subject) {
                    // RULEBOOK 1.190.0 §1: which type a day had is not known, so no overtime is worked out.
                    Text(PrivatePayOverlayReadiness.typeUnreadMessage(subject, own: scope == .mine))
                } else if scope == .review && !subject.isPayeEmployment {
                    Text(subject.selfEmployedSentence(
                        name: OvertimeScreenSupport.name(subject), "their overtime is on their timesheet. Open User Timesheets."
                    ))
                } else {
                    Text(current.map { CanonicalBusinessEngine.payePayrunLabel($0) }
                        ?? CanonicalBusinessEngine.overtimeText("PAYE_PAYDAY_NOT_SET_MESSAGE", fallback: "Ask an admin to set the PAYE payday"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if let current {
                        NavigationLink {
                            OvertimeLinesView(subjectId: subjectId, scope: scope, range: OvertimeDayRange(start: current.start, end: current.end))
                        } label: {
                            OvertimeTile(title: "Current PAYE payrun")
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("overtime.range.current")
                    } else {
                        OvertimeTile(title: "Current PAYE payrun", disabled: true)
                    }
                    NavigationLink {
                        OvertimePastPayrunsView(subjectId: subjectId, scope: scope)
                    } label: {
                        OvertimeTile(title: "Past PAYE payruns", disabled: current == nil && past.isEmpty)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("overtime.range.past")
                    NavigationLink {
                        OvertimeCustomRangeView(subjectId: subjectId, scope: scope)
                    } label: {
                        OvertimeTile(title: "Custom date range")
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("overtime.range.custom")
                    let pending = CanonicalBusinessEngine.overtimePendingRequests(requests)
                    if !pending.isEmpty {
                        Text("WAITING FOR APPROVAL")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.top, 8)
                        ForEach(pending) { request in
                            NavigationLink {
                                OvertimeLinesView(
                                    subjectId: subjectId,
                                    scope: scope,
                                    range: OvertimeDayRange(start: request.rangeStart, end: request.rangeEnd)
                                )
                            } label: {
                                OvertimeTile(
                                    title: "Overtime request · \(OvertimeScreenSupport.rangeTitle(OvertimeDayRange(start: request.rangeStart, end: request.rangeEnd)))",
                                    subtitle: "\(request.lines.count) line(s)"
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            } else {
                Text(userStore.organizationUsers.isEmpty ? "Loading…" : "This person is not one you can see here.")
                    .foregroundStyle(.secondary)
            }
        }
        .onAppear {
            listener.stop()
            if let registration = firebaseBackend.listenOvertimeRequests(
                userId: subjectId,
                onChange: { requests = $0 },
                onError: { _ in requests = [] }
            ) {
                listener.add(registration)
            }
        }
        .onDisappear { listener.stop() }
    }
}

/// Past PAYE payruns (`payePastPayruns`, newest first) and the saved overtime reports (`overtimeReports`, read on open).
struct OvertimePastPayrunsView: View {
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    @EnvironmentObject var userStore: UserStore
    @EnvironmentObject var operativeStore: OperativeStore
    let subjectId: String
    let scope: OvertimeScope

    @State private var reports: [OvertimeReportRecord] = []
    /// The person and company `reports` are of.
    @State private var reportsOf: String?
    @State private var reportsError = false
    @State private var shareURL: URL?
    /// What tells whether the saved reports still match the bookings: read once for all of them, and only when there are any.
    @StateObject private var live = PersonOvertimeReads()

    private var subject: AppUser? { userStore.organizationUsers.first { $0.id == subjectId } ?? (userStore.displayUser?.id == subjectId ? userStore.displayUser : nil) }
    private var reportsKey: String { "\(firebaseBackend.currentOrganization?.firestoreDocumentId ?? "")/\(subjectId)" }
    private var companyReads: OvertimeReportReads {
        OvertimeScreenSupport.companyReads(firebaseBackend: firebaseBackend, userStore: userStore, operativeStore: operativeStore)
    }
    private var target: PersonOvertimeTarget {
        OvertimeScreenSupport.readingTarget(
            subjectId: subjectId, subject: subject, own: scope == .mine, organization: firebaseBackend.currentOrganization,
            users: userStore.organizationUsers, operatives: operativeStore.allOperatives
        )
    }

    var body: some View {
        let saved = reportsOf == reportsKey ? reports : []
        let target = saved.isEmpty ? nil : self.target
        let company = companyReads
        let today = OvertimeScreenSupport.todayKey()
        let org = OvertimeOrganizationDocument.document(firebaseBackend.currentOrganization)
        let past = CanonicalBusinessEngine.payePastPayruns(org, todayKey: today)
        let current = CanonicalBusinessEngine.payePayrunPeriod(org, dayKey: today)
        OvertimeScreenScaffold(title: "Past PAYE payruns") {
            if past.isEmpty {
                Text(current != nil
                    ? "No past PAYE payruns yet."
                    : CanonicalBusinessEngine.overtimeText("PAYE_PAYDAY_NOT_SET_MESSAGE", fallback: "Ask an admin to set the PAYE payday"))
                    .foregroundStyle(.secondary)
            }
            ForEach(past) { run in
                NavigationLink {
                    OvertimeLinesView(subjectId: subjectId, scope: scope, range: OvertimeDayRange(start: run.start, end: run.end))
                } label: {
                    OvertimeTile(
                        title: OvertimeScreenSupport.rangeTitle(OvertimeDayRange(start: run.start, end: run.end)),
                        subtitle: "Paid \(CanonicalBusinessEngine.formatPayePayrunDay(run.payDate))"
                    )
                }
                .buttonStyle(.plain)
            }
            if reportsError {
                Text("Saved reports could not be loaded.").font(.footnote).foregroundStyle(.secondary)
            }
            if let target {
                OvertimeSavedReports(
                    heading: "SAVED OVERTIME REPORTS",
                    reports: saved,
                    title: { OvertimeScreenSupport.rangeTitle(OvertimeDayRange(start: $0.rangeStart, end: $0.rangeEnd)) },
                    details: {
                        "\(OvertimeScreenSupport.hours($0.overtimeHours)) overtime · \(OvertimeScreenSupport.generatedText($0, users: userStore.organizationUsers))"
                    },
                    check: { live.check($0, for: target, company: company, organization: org) },
                    share: { report in Task { await share(report) } }
                )
            }
        }
        .readsOvertime(live, of: target, firebaseBackend: firebaseBackend)
        .task(id: reportsKey) { await loadReports() }
        .sheet(item: Binding(get: { shareURL.map(OvertimeShareItem.init) }, set: { shareURL = $0?.url })) { item in
            HSDocumentActivityView(activityItems: [item.url])
        }
    }

    private func loadReports() async {
        let key = reportsKey
        if reportsOf != key {
            reports = []
            reportsOf = key
            reportsError = false
        }
        let loaded = try? await firebaseBackend.loadOvertimeReports(userId: subjectId)
        guard key == reportsKey else { return }
        if let loaded { reports = loaded.rows }
        reportsError = loaded == nil
    }

    private func share(_ report: OvertimeReportRecord) async {
        // As the list said when it was pressed.
        let outOfDate = live.check(
            report, for: target, company: companyReads, organization: OvertimeOrganizationDocument.document(firebaseBackend.currentOrganization)
        ) == .outOfDate
        let logo = await OvertimeReportPDF.loadLogo(firebaseBackend.currentOrganization?.companyLogoURL)
        shareURL = OvertimeReportPDF.makeFile(
            report: report, logo: logo, users: userStore.organizationUsers, organization: firebaseBackend.currentOrganization,
            outOfDate: outOfDate
        )
    }
}

/// A share sheet item.
struct OvertimeShareItem: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}

/// Custom date range (`payeCustomRange`): reaches records older than the first payrun.
struct OvertimeCustomRangeView: View {
    let subjectId: String
    let scope: OvertimeScope
    @State private var start = Date()
    @State private var end = Date()
    @State private var picked: OvertimeDayRange?

    var body: some View {
        OvertimeScreenScaffold(title: "Custom date range") {
            DatePicker("Start", selection: $start, displayedComponents: .date)
                .closesCalendarOnDayPick(start)
                .environment(\.calendar, OrganizationRulebookContext.calendar)
                .environment(\.timeZone, OrganizationRulebookContext.timeZone)
            DatePicker("End", selection: $end, displayedComponents: .date)
                .closesCalendarOnDayPick(end)
                .environment(\.calendar, OrganizationRulebookContext.calendar)
                .environment(\.timeZone, OrganizationRulebookContext.timeZone)
            Button {
                if let range = CanonicalBusinessEngine.payeCustomRange(
                    start: OrganizationRulebookContext.dayKey(start),
                    end: OrganizationRulebookContext.dayKey(end)
                ) {
                    picked = OvertimeDayRange(start: range.start, end: range.end)
                }
            } label: {
                Text("View Overtime")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(Color.green, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .foregroundStyle(.white)
            }
            .accessibilityIdentifier("overtime.custom.view")
        }
        .navigationDestination(item: $picked) { range in
            OvertimeLinesView(subjectId: subjectId, scope: scope, range: range)
        }
    }
}

// MARK: - The lines

struct OvertimeLinesView: View {
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    @EnvironmentObject var userStore: UserStore
    @EnvironmentObject var projectStore: ProjectStore
    @EnvironmentObject var operativeStore: OperativeStore
    @EnvironmentObject var notificationService: NotificationService
    @EnvironmentObject var smartCache: SmartCacheService

    let subjectId: String
    let scope: OvertimeScope
    let range: OvertimeDayRange

    @StateObject private var live = PersonOvertimeReads()
    @State private var reports: [OvertimeReportRecord] = []
    /// The person and company `reports` are of, and how far they have come (`overtimeGenerateReady`).
    @State private var reportsOf: String?
    @State private var reportsState = OvertimeReportsState.reading
    /// RULEBOOK 1.33.0 (Q-A7): the person's ✓ ✕ ⚙ before sending, and the decider's before returning, stay on this
    /// screen only (`overtimeChoiceAfter`).
    @State private var choices: [String: OvertimeChoice] = [:]
    @State private var deciderChoices: [String: OvertimeChoice] = [:]
    @State private var busy = false
    @State private var message: String?
    @State private var cog: OvertimeCogTarget?
    @State private var confirmDelete: OvertimeDeletePrompt?
    /// RULEBOOK 1.194.2: the question before a report of a range still running. The words stay while the alert closes.
    @State private var earlyWarning: OvertimeReportEarlyWarning?
    @State private var asksEarly = false
    @State private var shareURL: URL?

    private var bookings: [OvertimeBookingInput] { live.bookings }
    private var reviews: [OvertimeReviewRecord] { live.reviews }
    private var requests: [OvertimeRequestRecord] { live.requests }

    /// Explicit, so other files (`PayrunSnapshotView`) can open it while the screen's state stays private.
    init(subjectId: String, scope: OvertimeScope, range: OvertimeDayRange) {
        self.subjectId = subjectId
        self.scope = scope
        self.range = range
    }

    private var subject: AppUser? {
        userStore.organizationUsers.first { $0.id == subjectId } ?? (userStore.displayUser?.id == subjectId ? userStore.displayUser : nil)
    }
    private var viewerUser: AppUser? { userStore.displayUser }
    private var organization: [String: Any] { OvertimeOrganizationDocument.document(firebaseBackend.currentOrganization) }
    private var jobs: [Project] { projectStore.projects + projectStore.smallWorks }
    private var target: PersonOvertimeTarget {
        OvertimeScreenSupport.readingTarget(
            subjectId: subjectId, subject: subject, own: scope == .mine, organization: firebaseBackend.currentOrganization,
            users: userStore.organizationUsers, operatives: operativeStore.allOperatives
        )
    }
    private var personIds: [String] { target.personIds }
    private var companyReads: OvertimeReportReads {
        OvertimeScreenSupport.companyReads(firebaseBackend: firebaseBackend, userStore: userStore, operativeStore: operativeStore)
    }
    private var roster: [[String: Any]] { RulebookPeople.roster(userStore.organizationUsers) }
    private var isOnline: Bool { smartCache.isOnline }
    /// 1.33.0 `payeOvertimeLines` names: the decider's name on a returned line ("Changed by {name}").
    private var names: [String: String] {
        Dictionary(userStore.organizationUsers.map { ($0.id, OvertimeScreenSupport.name($0)) }, uniquingKeysWith: { first, _ in first })
    }
    /// 1.33.0 `payeOvertimeLines` jobs: the job of a deleted line (its booking is gone).
    private var jobRows: [[String: Any]] {
        jobs.map { ["id": $0.documentId, "jobNumber": $0.jobNumber, "jobName": $0.siteName] as [String: Any] }
    }
    /// `hasActiveLineManager(person, roster)`: Generate needs every line returned when there is a line manager.
    private var hasLineManager: Bool {
        guard let subject else { return false }
        return CanonicalBusinessEngine.overtimeHasActiveLineManager(person: RulebookPeople.person(subject), roster: roster)
    }

    var body: some View {
        let org = organization
        let target = self.target
        let ids = target.personIds
        let lines = currentLines(organization: org, personIds: ids)
        let bookingById = Dictionary(bookings.map { ($0.id.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
        let pending = CanonicalBusinessEngine.overtimePendingRequests(requests, range: (range.start, range.end))
        let today = OvertimeScreenSupport.todayKey()
        // RULEBOOK 1.32.0 (option 2): tick, cross and cog up to the end of the current PAYE payrun.
        let editableUntil = CanonicalBusinessEngine.overtimeEditableUntil(org, todayKey: today)
        let modes = Dictionary(
            lines.map { ($0.id, editMode($0, todayKey: today, editableUntilKey: editableUntil)) },
            uniquingKeysWith: { first, _ in first }
        )
        let requestLines = lines.filter { modes[$0.id] == .request }
        // RULEBOOK 1.33.0 button readiness: Send for approval and Generate overtime report.
        let submit = CanonicalBusinessEngine.overtimeSubmitReady(lines: requestLines, choices: choices)
        let generate = generateReadiness(lines)

        OvertimeScreenScaffold(title: "Overtime · \(OvertimeScreenSupport.rangeTitle(range))") {
            if let loadError = live.loadError {
                Text("Some overtime data could not be loaded: \(loadError)")
                    .font(.footnote)
                    .foregroundStyle(PPColor.danger)
            }
            if !isOnline {
                Text(OfflinePolicy.onlineOnlyMessage).font(.footnote).foregroundStyle(.secondary)
            }
            if lines.isEmpty {
                emptyNote(target)
            }
            ForEach(lines) { line in
                lineCard(
                    line,
                    booking: bookingById[line.bookingId.lowercased()],
                    mode: modes[line.id] ?? .readOnly,
                    organization: org,
                    pendingSend: submit.bookingIds ?? []
                )
            }
            if !lines.isEmpty {
                Text("\(CanonicalBusinessEngine.overtimeText("OVERTIME_REPORT_TOTAL_LABEL", fallback: "Total overtime")): \(OvertimeScreenSupport.hours(CanonicalBusinessEngine.overtimeLinesTotal(lines)))")
                    .font(.subheadline.weight(.bold))
            }

            if scope == .review {
                ForEach(pending) { request in
                    requestReviewCard(request, bookingById: bookingById, organization: org, requesterIds: ids)
                }
            }

            if scope == .mine {
                if !requestLines.isEmpty {
                    Button {
                        Task { await sendForApproval(lines: requestLines, organization: org, fallback: submit.message) }
                    } label: {
                        primaryLabel(
                            CanonicalBusinessEngine.overtimeText("OVERTIME_SEND_FOR_APPROVAL_LABEL", fallback: "Send for approval"),
                            color: submit.ready ? .green : .gray
                        )
                    }
                    .disabled(busy || !submit.ready || !isOnline)
                    .accessibilityIdentifier("overtime.sendForApproval")
                    if !submit.ready, let note = submit.message, !lines.isEmpty {
                        Text(note).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                generateButton(ready: generate.ready)
                generateNote(generate, lines: lines)
                ForEach(pending) { request in
                    Button("Withdraw request (\(OvertimeScreenSupport.rangeTitle(OvertimeDayRange(start: request.rangeStart, end: request.rangeEnd))))") {
                        Task {
                            let withdrawn = await run { try await firebaseBackend.withdrawOvertimeRequest(request) }
                            Feedback.saved(withdrawn)
                        }
                    }
                    .disabled(busy || !isOnline)
                }
            }
            if let message {
                Text(message).font(.footnote)
            }
            if !rangeReports.isEmpty {
                savedReports(target, organization: org)
            }
        }
        .readsOvertime(live, of: target, firebaseBackend: firebaseBackend, jobs: currentJobs)
        .task(id: reportsKey) { await loadReports() }
        .reloadsOnForeground { await loadReports() }
        .sheet(item: $cog) { target in
            OvertimeCogSheet(booking: target.booking, requestLine: target.requestLine, organization: org) { start, end, multiplier in
                cog = nil
                let event = OvertimeChoiceEvent.cog(
                    booking: target.booking, requestLine: target.requestLine, start: start, end: end, multiplier: multiplier
                )
                switch target.kind {
                case .direct:
                    Task { await direct(target.booking, action: .edit(start: start, end: end, multiplier: multiplier), organization: org) }
                case .choice:
                    if let line = lines.first(where: { $0.bookingId.caseInsensitiveCompare(target.booking.id) == .orderedSame }) {
                        choose(line, event: event)
                    }
                case .decision:
                    if let next = CanonicalBusinessEngine.overtimeChoiceAfter(deciderChoices[target.booking.id], event: event) {
                        deciderChoices[target.booking.id] = next
                    }
                }
            } onCancel: {
                cog = nil
            }
        }
        .alert(
            confirmDelete?.warning.title ?? "Remove this booking?",
            isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }),
            presenting: confirmDelete
        ) { prompt in
            Button(prompt.warning.back, role: .cancel) { confirmDelete = nil }
            Button(prompt.warning.confirm, role: .destructive) {
                confirmDelete = nil
                prompt.apply()
            }
        } message: { prompt in
            Text("\(prompt.warning.summary)\n\n\(prompt.warning.body)\n\n\(prompt.warning.footnote)")
        }
        .sheet(item: Binding(get: { shareURL.map(OvertimeShareItem.init) }, set: { shareURL = $0?.url })) { item in
            HSDocumentActivityView(activityItems: [item.url])
        }
    }

    private var rangeReports: [OvertimeReportRecord] {
        reports.filter { $0.rangeStart == range.start && $0.rangeEnd == range.end }
    }

    /// `payeOvertimeLines` of this person and range from what has been read so far.
    private func currentLines(organization: [String: Any], personIds: [String]) -> [OvertimeLine] {
        CanonicalBusinessEngine.payeOvertimeLines(
            personIds: personIds,
            bookings: bookings,
            organization: organization,
            range: (range.start, range.end),
            reviews: reviews,
            requests: requests,
            names: names,
            jobs: jobRows
        )
    }

    private func generateReadiness(_ lines: [OvertimeLine]) -> OvertimeButtonReadiness {
        CanonicalBusinessEngine.overtimeGenerateReady(
            lines: lines,
            hasLineManager: hasLineManager,
            choices: choices,
            reports: rangeReports,
            reportsState: reportsOf == reportsKey ? reportsState : .reading
        )
    }

    /// Generate overtime report, with the question asked while the range is still running (1.194.2).
    private func generateButton(ready: Bool) -> some View {
        Button {
            pressGenerate()
        } label: {
            primaryLabel(
                CanonicalBusinessEngine.overtimeText("OVERTIME_GENERATE_REPORT_LABEL", fallback: "Generate overtime report"),
                color: ready ? .green : .gray
            )
        }
        .disabled(busy || !ready || !isOnline)
        .accessibilityIdentifier("overtime.generateReport")
        .onChange(of: isOnline) { _, online in
            if online, reportsState == .failed { Task { await loadReports() } }
        }
        .alert(earlyWarning?.title ?? "", isPresented: $asksEarly, presenting: earlyWarning) { warning in
            Button(warning.cancel, role: .cancel) {}
            Button(warning.confirm) { Task { await generateReport() } }
        } message: { warning in
            Text(warning.message)
        }
    }

    /// Why Generate is grey, and "Try again" while the saved reports could not be read.
    @ViewBuilder
    private func generateNote(_ generate: OvertimeButtonReadiness, lines: [OvertimeLine]) -> some View {
        if !generate.ready, let note = generate.message, !lines.isEmpty {
            Text(note).font(.footnote).foregroundStyle(.secondary)
        }
        if generate.retry == true {
            Button("Try again") { Task { await loadReports() } }
                .accessibilityIdentifier("overtime.savedReports.retry")
        }
    }

    // MARK: Line card

    @ViewBuilder
    private func lineCard(
        _ line: OvertimeLine,
        booking: OvertimeBookingInput?,
        mode: OvertimeEditMode,
        organization: [String: Any],
        pendingSend: [String]
    ) -> some View {
        let choice: OvertimeChoice? = mode == .request ? CanonicalBusinessEngine.overtimeLineChoice(line, choices: choices) : nil
        let look: OvertimeChoiceLook? = (booking != nil && choice != nil)
            ? CanonicalBusinessEngine.overtimeChoiceView(choice, booking: booking, organization: organization, role: "person")
            : nil
        let locked = line.state == "waiting"
        let gone = line.state == "cancelled" || line.state == "deleted"
        let struck = gone || line.state == "returnedDeclined"
        let returned = ["returnedApproved", "returnedChanged", "returnedDeclined"].contains(line.state)
        let unsent = look.map { !$0.label.isEmpty && !locked && (!returned || pendingSend.contains(line.bookingId)) } ?? false
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(line.title)
                        .font(.body.weight(.semibold))
                        .strikethrough(gone)
                    Text(lineDetail(line))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    // RULEBOOK 1.194.2: the overtime before and after the normal day, one line each.
                    ForEach(CanonicalBusinessEngine.overtimePartLines(line.figures), id: \.self) { part in
                        Text(part)
                            .font(.footnote.monospacedDigit())
                            .strikethrough(struck || (look?.figureStruck ?? false))
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("overtime.line.part")
                    }
                }
                Spacer(minLength: 8)
                // The old figure struck through on its own line, the new one under it (`overtimeChoiceView`).
                OvertimeLineFigureStack(
                    current: line.figures?.text ?? "0h",
                    struck: struck || (look?.figureStruck ?? false) || line.figures == nil,
                    replacement: look?.newFigure
                )
                .accessibilityIdentifier("overtime.line.figure")
            }
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    OvertimePill(text: line.stateLabel, color: stateColor(line.state))
                    if unsent, let look {
                        Text("\(look.label) (not sent)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
                if let booking, mode == .direct {
                    OvertimeLineDecisionButtons(
                        look: CanonicalBusinessEngine.overtimeChoiceView(nil, booking: booking, organization: organization, role: "person"),
                        crossLabel: "I didn't work these overtime hours",
                        tickLabel: "Confirm this line",
                        cogLabel: "Change start, finish or rate",
                        identifierPrefix: "overtime.line",
                        onCross: { onCross(line, booking: booking, mode: mode, organization: organization) },
                        onTick: { onTick(line, booking: booking, mode: mode, organization: organization) },
                        onCog: { cog = OvertimeCogTarget(booking: booking, kind: .direct) }
                    )
                    .disabled(busy || !isOnline)
                } else if let booking, mode == .request, let look {
                    OvertimeLineDecisionButtons(
                        look: look,
                        crossLabel: "I didn't work these overtime hours",
                        tickLabel: "Confirm this line",
                        cogLabel: "Change start, finish or rate",
                        identifierPrefix: "overtime.line",
                        onCross: { onCross(line, booking: booking, mode: mode, organization: organization) },
                        onTick: { onTick(line, booking: booking, mode: mode, organization: organization) },
                        onCog: { cog = OvertimeCogTarget(booking: booking, kind: .choice) }
                    )
                    .disabled(busy || locked || !isOnline)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(PPColor.card, in: RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
        .opacity(gone ? 0.6 : 1)
    }

    /// The day, the overtime's own times, the booked times and the working day (`overtimeLineDetailText`, 1.194.2).
    private func lineDetail(_ line: OvertimeLine) -> String {
        // Point 160 (26 Dec): a booking with no times reads "Full day", as on the website (`bookingShiftLabel`).
        CanonicalBusinessEngine.overtimeLineDetailText(line, slotText: CanonicalBusinessEngine.bookingShiftLabel(line.timeSlot))
    }

    /// The pill colour of a line state (as web `stateHue`): look only.
    private func stateColor(_ state: String) -> Color {
        switch state {
        case "returnedApproved", "returnedChanged", "confirmed": return .green
        case "returnedDeclined", "deleted", "cancelled": return PPColor.danger
        case "needsReview", "reopened", "changedSinceRequest": return .orange
        default: return .blue
        }
    }

    private func primaryLabel(_ title: String, color: Color) -> some View {
        Text(title)
            .font(.headline)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(color, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .foregroundStyle(.white)
    }

    /// That there is none is said only once everything has answered; after the wait what is missing is said, and beside
    /// an error nothing.
    @ViewBuilder
    private func emptyNote(_ target: PersonOvertimeTarget) -> some View {
        if live.loadError == nil {
            let reads = live.reads(for: target, company: companyReads)
            Text(reads.emptyMeansNoOvertime
                ? CanonicalBusinessEngine.overtimeText("OVERTIME_NO_LINES_MESSAGE", fallback: "There is no overtime in this range.")
                : reads.stillReading ? "Loading…" : "Some overtime data could not be loaded.")
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Saved reports of this range (1.194.2: Out of date)

    private func savedReports(_ target: PersonOvertimeTarget, organization: [String: Any]) -> some View {
        let company = companyReads
        return OvertimeSavedReports(
            heading: "SAVED REPORTS FOR THIS RANGE",
            reports: rangeReports,
            title: { "\(OvertimeScreenSupport.hours($0.overtimeHours)) overtime" },
            details: { OvertimeScreenSupport.generatedText($0, users: userStore.organizationUsers) },
            check: { live.check($0, for: target, company: company, organization: organization) },
            share: { report in Task { await share(report) } }
        )
    }

    private func share(_ report: OvertimeReportRecord) async {
        // As the list said when it was pressed.
        let outOfDate = live.check(report, for: target, company: companyReads, organization: organization) == .outOfDate
        let logo = await OvertimeReportPDF.loadLogo(firebaseBackend.currentOrganization?.companyLogoURL)
        shareURL = OvertimeReportPDF.makeFile(
            report: report, logo: logo, users: userStore.organizationUsers, organization: firebaseBackend.currentOrganization,
            outOfDate: outOfDate
        )
    }

    // MARK: Request review (Users' → person → Overtime)

    @ViewBuilder
    private func requestReviewCard(
        _ request: OvertimeRequestRecord,
        bookingById: [String: OvertimeBookingInput],
        organization: [String: Any],
        requesterIds: [String]
    ) -> some View {
        let mayDecide = self.canDecide
        let done = Set((request.appliedBookingIds + request.droppedBookingIds).map { $0.lowercased() })
        let openLines = request.lines.filter { !done.contains($0.bookingId.lowercased()) }
        // Bookings this screen cannot read, or that are not theirs, are left out of the Return (named) and never block it.
        let skip = request.lines.filter { line in
            guard let booking = bookingById[line.bookingId.lowercased()] else { return true }
            return !CanonicalBusinessEngine.overtimeBookingIsTheirs(booking, personIds: requesterIds)
        }.map(\.bookingId)
        let decisions = deciderDecisions(request)
        // RULEBOOK 1.33.0: Return overtime is green only once every waiting line is decided.
        let ready = CanonicalBusinessEngine.overtimeReturnReady(request, decisions: decisions, skipBookingIds: skip)
        VStack(alignment: .leading, spacing: 10) {
            Text("Overtime request · \(OvertimeScreenSupport.rangeTitle(OvertimeDayRange(start: request.rangeStart, end: request.rangeEnd)))")
                .font(.body.weight(.semibold))
            ForEach(openLines, id: \.bookingId) { line in
                let booking = bookingById[line.bookingId.lowercased()]
                let theirs = booking.map { CanonicalBusinessEngine.overtimeBookingIsTheirs($0, personIds: requesterIds) } ?? false
                let look: OvertimeChoiceLook? = booking.map {
                    CanonicalBusinessEngine.overtimeChoiceView(deciderChoices[line.bookingId], booking: $0, organization: organization, role: "decider")
                }
                let stale = booking.map { CanonicalBusinessEngine.overtimeLineIsStale(storedFingerprint: line.fingerprint, booking: $0) } ?? false
                let parts = theirs ? CanonicalBusinessEngine.overtimeRequestPartLines(line, booking: booking, organization: organization) : []
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(describe(line) + bookingNote(booking, theirs: theirs))
                                .font(.footnote)
                                .fixedSize(horizontal: false, vertical: true)
                            // RULEBOOK 1.194.2: what they ask for before and after the normal day, one line each.
                            ForEach(parts, id: \.self) { part in
                                Text(part)
                                    .font(.footnote.monospacedDigit())
                                    .fixedSize(horizontal: false, vertical: true)
                                    .accessibilityIdentifier("overtime.review.part")
                            }
                        }
                        Spacer(minLength: 8)
                        if let look, look.cog == "filled", let newFigure = look.newFigure {
                            OvertimeLineFigureStack(current: look.oldFigure, struck: true, replacement: newFigure)
                                .accessibilityIdentifier("overtime.review.figure")
                        }
                    }
                    HStack(spacing: 8) {
                        if let look, !look.label.isEmpty {
                            OvertimePill(
                                text: look.label,
                                color: look.cross == "filled" ? PPColor.danger : (look.tick == "filled" ? .green : .orange)
                            )
                        }
                        if stale && theirs, let label = CanonicalBusinessEngine.overtimeLineOutcomeLabel("stale") {
                            OvertimePill(text: label, color: .orange)
                                .accessibilityIdentifier("overtime.lineOutcome")
                        }
                        Spacer(minLength: 0)
                        if mayDecide, let booking, theirs, let look {
                            OvertimeLineDecisionButtons(
                                look: look,
                                crossLabel: "Decline this line",
                                tickLabel: "Approve this line",
                                cogLabel: "Change start, finish or rate",
                                identifierPrefix: "overtime.review",
                                onCross: { decide(line.bookingId, event: .cross) },
                                onTick: { decide(line.bookingId, event: .tick) },
                                onCog: { cog = OvertimeCogTarget(booking: booking, kind: .decision, requestLine: line) }
                            )
                            .disabled(busy || !isOnline)
                        }
                    }
                }
            }
            if mayDecide {
                if !ready.ready, let note = ready.message {
                    Text(note).font(.footnote).foregroundStyle(.secondary)
                }
                Button {
                    Task { await returnRequest(request, decisions: decisions, organization: organization, requesterIds: requesterIds) }
                } label: {
                    primaryLabel(
                        CanonicalBusinessEngine.overtimeText("OVERTIME_RETURN_LABEL", fallback: "Return overtime"),
                        color: ready.ready ? .green : .gray
                    )
                }
                .disabled(!ready.ready || busy || !isOnline)
                .accessibilityIdentifier("overtime.returnRequest")
            } else {
                Text("Waiting for their line manager or an admin.").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(PPColor.card, in: RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
    }

    /// The decider's finished choices as decisions (`overtimeChoiceDecision`: ✓ approve, ⚙ + ✓ edit, ✕ strike).
    private func deciderDecisions(_ request: OvertimeRequestRecord) -> [String: OvertimeAction] {
        var decisions: [String: OvertimeAction] = [:]
        for line in request.lines {
            if let decision = CanonicalBusinessEngine.overtimeChoiceDecision(deciderChoices[line.bookingId]) {
                decisions[line.bookingId] = decision
            }
        }
        return decisions
    }

    /// The person's request line in words (as web `RequestReview`'s describe): the figures are the stored line's.
    private func describe(_ line: OvertimeRequestLine) -> String {
        let day = CanonicalBusinessEngine.formatPayePayrunDay(line.dayKey)
        let before = OvertimeScreenSupport.hours(line.overtimeHoursBefore)
        let after = OvertimeScreenSupport.hours(line.overtimeHoursAfter)
        if line.cancel { return "\(day) · Not worked — asks to remove the booking" }
        if line.action == "edit" {
            let rate = line.proposedMultiplier.map { " at ×\(ScheduleCoverageFormat.hours($0))" } ?? ""
            return "\(day) · Changed to \(line.proposedStart ?? "")–\(line.proposedEnd ?? "")\(rate): \(before) → \(after)"
        }
        if line.action == "strike" {
            return "\(day) · Not worked — trim to \(line.proposedStart ?? "")–\(line.proposedEnd ?? ""): \(before) → \(after)"
        }
        return "\(day) · Confirmed as booked: \(before)"
    }

    private func bookingNote(_ booking: OvertimeBookingInput?, theirs: Bool) -> String {
        guard booking != nil else {
            return " · " + CanonicalBusinessEngine.overtimeText("OVERTIME_BOOKING_UNREADABLE_MESSAGE", fallback: "Can't read this booking — it is left out of this Return.")
        }
        if !theirs {
            return " · " + CanonicalBusinessEngine.overtimeText("OVERTIME_NOT_THEIR_BOOKING_MESSAGE", fallback: "This booking is not theirs — it is left out.")
        }
        return ""
    }

    // MARK: Who (rulebook answers)

    private func editMode(_ line: OvertimeLine, todayKey: String, editableUntilKey: String) -> OvertimeEditMode {
        guard scope == .mine, line.state != "cancelled", line.state != "deleted", let viewer = viewerUser, let subject else { return .readOnly }
        var booking: [String: Any] = ["collection": line.collection, "dayKey": line.dayKey]
        if line.collection == "managerSiteBookings" {
            booking["userId"] = subjectId
            booking["locationType"] = line.jobId == nil ? "office" : "project"
            booking["locationId"] = RulebookJSON.orNull(line.jobId)
        } else {
            booking["projectId"] = RulebookJSON.orNull(line.jobId)
        }
        return CanonicalBusinessEngine.canEditOwnBookingOvertime(
            viewer: userStore.jobAccessViewer(for: viewer),
            isPaye: true,
            booking: booking,
            job: line.jobId.flatMap { JobAccessContext.jobFieldsById[$0.lowercased()] },
            managers: JobAccessContext.managers,
            todayKey: todayKey,
            editableUntilKey: editableUntilKey,
            // 1.32.0: a request when the person has an active line manager; direct for the Super Admin or none.
            person: RulebookPeople.person(subject),
            roster: roster
        )
    }

    private var canDecide: Bool {
        guard scope == .review, let viewer = viewerUser, let subject else { return false }
        return CanonicalBusinessEngine.canDecideOvertimeRequest(
            viewer: RulebookPeople.person(viewer),
            requester: RulebookPeople.person(subject),
            roster: roster
        )
    }

    // MARK: Actions

    /// The jobs held when the bookings answer, which name their lines.
    private var currentJobs: () -> [Project] {
        let store = projectStore
        return { store.projects + store.smallWorks }
    }

    /// The person in the company that is open: an answer for another one never counts here.
    private var reportsKey: String { "\(firebaseBackend.currentOrganization?.firestoreDocumentId ?? "")/\(subjectId)" }

    private func loadReports() async {
        let key = reportsKey
        if reportsOf != key {
            reports = []
            reportsOf = key
            reportsState = .reading
        } else if reportsState == .failed {
            reportsState = .reading
        }
        let loaded = try? await firebaseBackend.loadOvertimeReports(userId: subjectId)
        guard key == reportsKey else { return }
        if let loaded { reports = loaded.rows }
        reportsState = loaded?.state ?? .failed
    }

    /// Returns false when the work threw (its message is shown), for the feedback sound only.
    @discardableResult
    private func run(_ work: () async throws -> Void) async -> Bool {
        busy = true
        message = nil
        var succeeded = true
        do {
            try await work()
        } catch {
            message = error.localizedDescription
            succeeded = false
        }
        busy = false
        return succeeded
    }

    /// The person's red X: `overtimeStrikeOutcome` — trim, delete after `OVERTIME_DELETE_WARNING` (1.33.0), or not allowed.
    private func strike(_ booking: OvertimeBookingInput, organization: [String: Any], apply: @escaping () -> Void) {
        guard let outcome = CanonicalBusinessEngine.overtimeStrikeOutcome(booking, organization: organization) else { return }
        switch outcome.kind {
        case "notAllowed":
            message = outcome.message
        case "none":
            message = "Nothing on this booking is outside the working day."
        case "delete":
            if let warning = outcome.warning ?? CanonicalBusinessEngine.overtimeDeleteWarning {
                confirmDelete = OvertimeDeletePrompt(warning: warning, apply: apply)
            }
        default:
            apply()
        }
    }

    /// One ✓ ✕ ⚙ event on the person's line (`overtimeChoiceAfter` from `overtimeLineChoice`).
    private func choose(_ line: OvertimeLine, event: OvertimeChoiceEvent) {
        let current = CanonicalBusinessEngine.overtimeLineChoice(line, choices: choices)
        if let next = CanonicalBusinessEngine.overtimeChoiceAfter(current, event: event) {
            choices[line.bookingId] = next
        }
    }

    /// One ✓ ✕ ⚙ event on a decider's line.
    private func decide(_ bookingId: String, event: OvertimeChoiceEvent) {
        if let next = CanonicalBusinessEngine.overtimeChoiceAfter(deciderChoices[bookingId], event: event) {
            deciderChoices[bookingId] = next
        }
    }

    private func onTick(_ line: OvertimeLine, booking: OvertimeBookingInput, mode: OvertimeEditMode, organization: [String: Any]) {
        switch mode {
        case .direct: Task { await direct(booking, action: .approve, organization: organization) }
        case .request: choose(line, event: .tick)
        case .readOnly: break
        }
    }

    private func onCross(_ line: OvertimeLine, booking: OvertimeBookingInput, mode: OvertimeEditMode, organization: [String: Any]) {
        switch mode {
        case .direct:
            strike(booking, organization: organization) { Task { await direct(booking, action: .strike, organization: organization) } }
        case .request:
            // Clearing a ✕ needs no warning; setting one on an all-overtime day does.
            if CanonicalBusinessEngine.overtimeLineChoice(line, choices: choices)?.mark == "cross" {
                choose(line, event: .cross)
            } else {
                strike(booking, organization: organization) { choose(line, event: .cross) }
            }
        case .readOnly: break
        }
    }

    /// A direct change (`overtimeDirectWrites`); `booking_hours_changed_by_owner` when the booking changed or was deleted.
    private func direct(_ booking: OvertimeBookingInput, action: OvertimeAction, organization: [String: Any]) async {
        guard let subject else { return }
        let writtenOrganizationId = firebaseBackend.currentOrganization?.firestoreDocumentId
        let ran = await run {
            guard let plan = try await firebaseBackend.applyDirectOvertime(
                booking: booking,
                action: action,
                person: subject,
                organization: organization
            ) else {
                message = "That change is not allowed on this booking."
                return
            }
            var told: [String] = []
            if plan.hoursChanged {
                let job = booking.jobId.flatMap { JobAccessContext.jobFieldsById[$0.lowercased()] }
                told = await notificationService.notifyBookingHoursChangedByOwner(
                    owner: subject,
                    booking: booking,
                    jobManagerIds: CanonicalBusinessEngine.overtimeJobManagerIds(job),
                    removed: plan.bookingDelete != nil
                )
            }
            // RULEBOOK 1.138.1 §13: the booking was deleted; whoever "Hours changed" told is not told twice.
            if plan.bookingDelete != nil {
                BookingCancelledNotice.send(CancelledBookingInput(booking), organizationId: writtenOrganizationId, alreadyNotified: told)
            }
        }
        // `run` clears `message`; a refused plan ("not allowed") sets it without throwing.
        Feedback.saved(ran && message == nil)
    }

    /// Send for approval (1.33.0): the request lines are `overtimeSubmitLines` (only lines marked or changed since the
    /// Return); then `overtime_request_submitted` to the line managers and admins.
    private func sendForApproval(lines: [OvertimeLine], organization: [String: Any], fallback: String?) async {
        guard let subject else { return }
        let ids = personIds
        let built = CanonicalBusinessEngine.overtimeSubmitLines(
            lines: lines,
            choices: choices,
            bookings: bookings,
            organization: organization,
            personIds: ids
        )
        guard !built.lines.isEmpty else {
            message = fallback ?? CanonicalBusinessEngine.overtimeText("OVERTIME_NO_LINES_MESSAGE", fallback: "There is no overtime in this range.")
            return
        }
        Feedback.prepare()
        let sent = await run {
            guard let requestId = try await firebaseBackend.sendOvertimeRequest(
                requester: subject,
                rangeStart: range.start,
                rangeEnd: range.end,
                lines: built.lines,
                existing: requests,
                personIds: ids,
                bookings: bookings
            ) else {
                message = CanonicalBusinessEngine.overtimeText("OVERTIME_NO_LINES_MESSAGE", fallback: "There is no overtime in this range.")
                return
            }
            choices = [:]
            await notificationService.notifyOvertimeRequestSubmitted(
                requester: subject,
                requestId: requestId,
                rangeStart: range.start,
                rangeEnd: range.end
            )
            message = "Sent for approval."
            // Guide v1.1 §4 (owner decision 2): "Send for approval" plays its own event, the `sent` sound.
            Feedback.play(.overtimeSent)
        }
        if !sent { Feedback.play(.actionRefused) }
    }

    /// Return overtime (1.33.0, one transaction from `overtimeReturnWrites`), then "… has returned your overtime request".
    private func returnRequest(
        _ request: OvertimeRequestRecord,
        decisions: [String: OvertimeAction],
        organization: [String: Any],
        requesterIds: [String]
    ) async {
        guard let viewer = viewerUser else { return }
        Feedback.prepare()
        let writtenOrganizationId = firebaseBackend.currentOrganization?.firestoreDocumentId
        let returned = await run {
            let result = try await firebaseBackend.returnOvertimeRequest(
                requestId: request.id,
                decisions: decisions,
                organization: organization,
                deciderId: firebaseBackend.auth.currentUser?.uid ?? viewer.id,
                requesterIds: requesterIds
            )
            deciderChoices = [:]
            let requesterId = result.requesterUserId.isEmpty ? request.userId : result.requesterUserId
            // RULEBOOK 1.138.1 §13: each booking this Return deleted; the requester hears "… has returned" below.
            for deleted in result.deletedBookings {
                BookingCancelledNotice.send(
                    CancelledBookingInput(deleted), organizationId: writtenOrganizationId, alreadyNotified: [requesterId]
                )
            }
            await notificationService.notifyOvertimeReturned(
                requesterId: requesterId,
                requestId: request.id,
                rangeStart: result.rangeStart.isEmpty ? request.rangeStart : result.rangeStart
            )
            // RULEBOOK 1.33.0 `overtimeReturnMessage`: "Returned 5 lines. …".
            message = result.message
        }
        // Guide v1.1 §4 (owner decision 2): the Return plays its own event, the `approved` sound.
        Feedback.play(returned ? .overtimeReturned : .actionRefused)
    }

    /// Generate: a range still running asks first (`overtimeReportEarlyWarning`, 1.194.2; owner, 26 Dec: "Add the
    /// warning"), with nothing saved until "Generate anyway". It never blocks.
    private func pressGenerate() {
        if let warning = CanonicalBusinessEngine.overtimeReportEarlyWarning(rangeEnd: range.end, todayKey: OvertimeScreenSupport.todayKey()) {
            earlyWarning = warning
            asksEarly = true
        } else {
            Task { await generateReport() }
        }
    }

    /// Generate overtime report: the saved copy (`overtimeReportSnapshot`), then the PDF through the share sheet. The saved
    /// reports are read again first, and the lines are those of now: a booking or a decision may have changed under the
    /// question, and a report of this range may have been made on another device. The server takes every new report, so
    /// this look is what keeps a second one from being saved; the note under the button says why.
    private func generateReport() async {
        // One save at a time: a second press before the first has been answered does nothing.
        guard let subject, isOnline, !busy else { return }
        let generated = await run {
            await loadReports()
            let lines = currentLines(organization: organization, personIds: personIds)
            guard generateReadiness(lines).ready else {
                Feedback.play(.actionRefused)
                return
            }
            guard let report = try await firebaseBackend.saveOvertimeReport(
                person: subject,
                companyName: firebaseBackend.currentOrganization?.name ?? "",
                rangeStart: range.start,
                rangeEnd: range.end,
                lines: lines
            ) else { return }
            reports.insert(report, at: 0)
            let logo = await OvertimeReportPDF.loadLogo(firebaseBackend.currentOrganization?.companyLogoURL)
            shareURL = OvertimeReportPDF.makeFile(
                report: report, logo: logo, users: userStore.organizationUsers, organization: firebaseBackend.currentOrganization,
                outOfDate: live.check(report, for: target, company: companyReads, organization: organization) == .outOfDate
            )
            message = "Report saved. Send it to payroll yourself."
            // Guide §4 `timesheetSaved`: the OT report is saved.
            Feedback.play(.timesheetSaved)
        }
        if !generated { Feedback.play(.actionRefused) }
    }
}

/// A small coloured state pill (look only).
struct OvertimePill: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.15), in: Capsule())
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Which change the cog makes: the person's own booking directly, the person's choice, or the decider's choice.
struct OvertimeCogTarget: Identifiable {
    enum Kind { case direct, choice, decision }
    let booking: OvertimeBookingInput
    let kind: Kind
    /// The request line being decided (`.decision`): the cog opens at the times and the rate the person asked for.
    var requestLine: OvertimeRequestLine?
    var id: String { "\(booking.lookupKey)|\(kind)" }
}

/// The red X delete warning (`OVERTIME_DELETE_WARNING`) waiting for "Remove booking".
struct OvertimeDeletePrompt {
    let warning: OvertimeStrikeOutcome.Warning
    let apply: () -> Void
}

// MARK: - The cog

/// Change start, finish and the overtime rate (1–3 in 0.25 steps) with the live figures (`overtimeCogPreview`): the old
/// figure struck through on its own line, the new one under it.
struct OvertimeCogSheet: View {
    let booking: OvertimeBookingInput
    let requestLine: OvertimeRequestLine?
    let organization: [String: Any]
    /// `overtimeCogStart`. An end left as it opened may be off the quarter hour; the picker offers only quarter hours beside it.
    private let opened: OvertimeChoice.Edit
    let onSave: (String, String, Double?) -> Void
    let onCancel: () -> Void

    @State private var start: String
    @State private var end: String
    @State private var multiplier: Double?

    init(
        booking: OvertimeBookingInput,
        requestLine: OvertimeRequestLine? = nil,
        organization: [String: Any],
        onSave: @escaping (String, String, Double?) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.booking = booking
        self.requestLine = requestLine
        self.organization = organization
        self.onSave = onSave
        self.onCancel = onCancel
        // The script did not answer: the preview does not either, so nothing can be saved.
        let opened = CanonicalBusinessEngine.overtimeCogStart(booking, requestLine: requestLine)
            ?? OvertimeChoice.Edit(start: booking.workStartTime ?? "", end: booking.workEndTime ?? "", multiplier: booking.otMultiplierOverride)
        self.opened = opened
        _start = State(initialValue: opened.start)
        _end = State(initialValue: opened.end)
        _multiplier = State(initialValue: opened.multiplier)
    }

    private static let quarterHours: [String] = (0..<96).map { String(format: "%02d:%02d", $0 / 4, ($0 % 4) * 15) }

    private func clockChoices(including value: String) -> [String] {
        Self.quarterHours.contains(value) ? Self.quarterHours : ([value] + Self.quarterHours)
    }

    private var rateChoices: [Double] {
        var steps = CanonicalBusinessEngine.overtimeMultiplierSteps
        for stored in [booking.otMultiplierOverride, opened.multiplier].compactMap({ $0 }) where !steps.contains(where: { abs($0 - stored) < 0.0001 }) {
            steps.append(stored)
        }
        return steps
    }

    var body: some View {
        let preview = CanonicalBusinessEngine.overtimeCogPreview(booking, requestLine: requestLine, organization: organization, start: start, end: end, multiplier: multiplier)
        let orgRate = CanonicalBusinessEngine.organizationOvertimeMultiplier(organization, dayKey: booking.dayKey) ?? 1.5
        let saveDisabled = preview == nil || preview?.error != nil || preview?.changed != true
        let changed = preview?.changed == true
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    bookingCard
                        .padding(.top, 4)

                    PPGroupLabel(text: "Hours and rate")
                    PPGroupedCard {
                        pickerRow(title: "Start", symbol: "play.fill", family: .plan, identifier: "overtime.cog.start") {
                            Picker("Start", selection: $start) {
                                ForEach(clockChoices(including: opened.start), id: \.self) { Text($0).tag($0) }
                            }
                        }
                        PPRowDivider()
                        pickerRow(title: "Finish", symbol: "stop.fill", family: .plan, identifier: "overtime.cog.finish") {
                            Picker("Finish", selection: $end) {
                                ForEach(clockChoices(including: opened.end), id: \.self) { Text($0).tag($0) }
                            }
                        }
                        PPRowDivider()
                        pickerRow(title: "Overtime rate", symbol: "bolt.fill", family: .trade, identifier: "overtime.cog.rate") {
                            Picker("Overtime rate", selection: $multiplier) {
                                Text("Organisation (×\(ScheduleCoverageFormat.hours(orgRate)))").tag(Double?.none)
                                ForEach(rateChoices, id: \.self) { step in
                                    Text("Custom ×\(ScheduleCoverageFormat.hours(step))").tag(Double?.some(step))
                                }
                            }
                        }
                    }

                    PPGroupLabel(text: "Overtime hours")
                    hoursBlock(preview: preview, changed: changed)
                }
                .padding(.horizontal, PPMetrics.screenGutter)
                .padding(.bottom, 24)
            }
            .background(PPColor.page.ignoresSafeArea())
            .navigationTitle("Change hours or overtime rate")
            .navigationBarTitleDisplayMode(.inline)
            .ppNavyNavigationBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel)
                        .buttonStyle(PPOnNavyPillButtonStyle())
                        .accessibilityIdentifier("overtime.cog.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { onSave(start, end, multiplier) }
                        .buttonStyle(PPOnNavyPillButtonStyle())
                        .disabled(saveDisabled)
                        .opacity(saveDisabled ? 0.5 : 1)
                        .accessibilityIdentifier("overtime.cog.save")
                }
            }
        }
    }

    /// The booking as a heading card: the day, then the job.
    private var bookingCard: some View {
        let job = [booking.jobNumber, booking.jobName].filter { !$0.isEmpty }.joined(separator: " ")
        return HStack(alignment: .top, spacing: 12) {
            PPIconTile(symbol: "clock.fill", family: .trade, size: 40)
            VStack(alignment: .leading, spacing: 3) {
                Text(CanonicalBusinessEngine.formatPayePayrunDay(booking.dayKey))
                    .font(.system(.title3, design: .rounded))
                    .fontWeight(.bold)
                    .foregroundStyle(.primary)
                if !job.isEmpty {
                    Text(job)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(PPColor.card, in: RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("overtime.cog.booking")
    }

    /// One labelled row of the grouped card: icon, label, and the menu picker on the right.
    private func pickerRow<Control: View>(
        title: String,
        symbol: String,
        family: PPFamily,
        identifier: String,
        @ViewBuilder control: () -> Control
    ) -> some View {
        HStack(spacing: 13) {
            PPIconTile(symbol: symbol, family: family, size: PPMetrics.menuIcon)
            Text(title)
                .font(.body)
                .foregroundStyle(.primary)
            Spacer(minLength: 8)
            control()
                .pickerStyle(.menu)
                .labelsHidden()
                .tint(PPColor.brand)
                .accessibilityIdentifier(identifier)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(minHeight: 52)
    }

    /// The hours before and after: old struck through, new in bold. Unchanged shows the current figure only.
    private func hoursBlock(preview: OvertimeCogPreview?, changed: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let error = preview?.error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(PPColor.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("overtime.cog.error")
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(changed ? "Before" : "Now")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(preview?.beforeText ?? "")
                    .font(.body.monospacedDigit())
                    .strikethrough(changed)
                    .foregroundStyle(changed ? Color.secondary : Color.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("overtime.cog.before")
            }
            if changed {
                Rectangle()
                    .fill(Color(.separator))
                    .frame(height: 0.5)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("After")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(PPColor.brand)
                    Text(preview?.afterText ?? "")
                        .font(.body.weight(.bold).monospacedDigit())
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("overtime.cog.after")
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(PPColor.card, in: RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
    }
}

// MARK: - Report PDF

/// The overtime report PDF, rebuilt from the saved copy: RULEBOOK 1.33.0 every text is `overtimeReportRows` (header,
/// generated by / at, columns, rows, a declined line's note, total, footer, out-of-date note). Drawn by
/// `OvertimeReportPDFBuilder` in the invoice / timesheet PDF style. 1.194.2: with the organisation the rows read the
/// overtime's own times, before and after the normal day as two rows.
enum OvertimeReportPDF {
    static func loadLogo(_ urlString: String?) async -> UIImage? {
        await CompanyLogoLoader.logo(urlString: urlString)
    }

    @MainActor
    static func makeFile(
        report: OvertimeReportRecord,
        logo: UIImage?,
        users: [AppUser],
        organization: Organization?,
        outOfDate: Bool
    ) -> URL? {
        let generatorName = OvertimeScreenSupport.generatorName(report.raw["generatedBy"] as? String, users: users)
        // Nil while the organisation is not open yet, never an empty document (`overtimeReportRows`).
        let document = organization.map { OvertimeOrganizationDocument.document($0) }
        guard let rows = CanonicalBusinessEngine.overtimeReportRows(
            report.raw, generatedByName: generatorName, organization: document, outOfDate: outOfDate
        ) else { return nil }
        let data = OvertimeReportPDFBuilder.makeData(OvertimeReportPDFBuilder.Content(rows, logo: logo))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("overtime-\(report.rangeStart)-\(report.rangeEnd).pdf")
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }
}
