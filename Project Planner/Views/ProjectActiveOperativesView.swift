//
//  ProjectActiveOperativesView.swift
//  Project Planner
//
//  Everyone booked onto a project or small works site — operatives, staff, subcontractors.
//

import SwiftUI

struct ProjectActiveOperativesView: View {
    let project: Project
    @EnvironmentObject var bookingStore: BookingStore
    @EnvironmentObject var operativeStore: OperativeStore
    @EnvironmentObject var managerScheduleStore: ManagerScheduleStore
    @EnvironmentObject var subcontractorStore: SubcontractorStore
    @EnvironmentObject var userStore: UserStore
    @EnvironmentObject var firebaseBackend: FirebaseBackend

    private var payrollPolicy: OrgPayrollTimePolicy {
        firebaseBackend.currentOrganization?.settings.payrollTimePolicy ?? .default
    }

    /// The organisation's former people, for the name of someone deleted since they were booked.
    @State private var formerPeople: [[String: Any]] = []

    /// RULEBOOK 1.160.0 §21 (owner 23 Dec) `jobActiveUsers`: one row per person, as the job's tile counts them, with each
    /// booking's paid hours under its own day's working hours. Nil when the rulebook did not answer.
    private var activeUsers: [RulebookJobActiveUser]? {
        let people = CanonicalBusinessEngine.jobActiveUsers(JobActiveUsersInput.make(
            jobId: project.id,
            bookings: bookingStore.bookings,
            managerSiteBookings: managerScheduleStore.managerSiteBookings,
            subcontractorBookings: subcontractorStore.bookings,
            people: JobActiveUsersPeople(
                users: userStore.bookingNameUsers,
                operatives: operativeStore.allOperatives,
                managers: operativeStore.allManagers,
                formerPeople: formerPeople
            ),
            subcontractors: subcontractorStore.subcontractors
        ))
        // Nobody on this device has a booked id: read the people lists from the server once (owner report 13 Nov).
        if people?.contains(where: { $0.unresolved && $0.kind != .subcontractor }) == true { UnknownBookedPersonRefresh.report() }
        return people
    }

    var body: some View {
        let answer = activeUsers
        let people = answer ?? []
        ScrollView {
            VStack(spacing: 0) {
                headerCard(count: answer?.count)

                VStack(spacing: 12) {
                    if answer == nil {
                        ContentUnavailableView(
                            "Could not load history",
                            systemImage: "exclamationmark.triangle",
                            description: Text("The rulebook did not answer. Try again.")
                        )
                        .padding(.top, 24)
                    } else if people.isEmpty {
                        ContentUnavailableView(
                            "No booking history",
                            systemImage: "person.3",
                            description: Text("Operatives, staff and subcontractors booked onto \(project.siteName) will appear here.")
                        )
                        .padding(.top, 24)
                    } else {
                        ForEach(people) { person in
                            NavigationLink {
                                ProjectBookedPersonHistoryView(
                                    project: project,
                                    person: person,
                                    payrollPolicy: payrollPolicy
                                )
                                .environmentObject(bookingStore)
                                .environmentObject(managerScheduleStore)
                                .environmentObject(subcontractorStore)
                            } label: {
                                bookedPersonRow(person)
                            }
                            .accessibilityIdentifier("projectActiveOperatives.row.\(person.id)")
                            .buttonStyle(PPPressableButtonStyle())
                        }
                    }
                }
                .padding(.top, 16)
                .padding(.bottom, 28)
                .ppContentSheet()
            }
        }
        .background(PPColor.page.ignoresSafeArea())
        .navigationTitle("Active users")
        .navigationBarTitleDisplayMode(.inline)
        .ppNavyNavigationBar()
        .onAppear {
            managerScheduleStore.loadData()
            Task { await subcontractorStore.loadData() }
            Task {
                guard let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId else { return }
                formerPeople = await firebaseBackend.loadFormerPeople(organizationId: organizationId)
            }
        }
    }

    /// The "previously booked" line; nil (not "0 users") when the list could not be read.
    static func countText(_ count: Int?) -> String? {
        count.map { "\($0) user\($0 == 1 ? "" : "s") previously booked on this job" }
    }

    /// Navy header: job number, site name and the existing "previously booked" line.
    private func headerCard(count: Int?) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            PPNavyPageTitle(
                eyebrow: project.jobNumber,
                title: project.siteName,
                subtitle: Self.countText(count)
            )
        }
        .padding(.horizontal, PPMetrics.screenGutter)
        .padding(.top, 12)
        .padding(.bottom, PPMetrics.headerBottomPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .ppNavyHeader()
    }

    private func bookedPersonRow(_ summary: RulebookJobActiveUser) -> some View {
        HStack(spacing: 13) {
            Text(PlannerUIInitials.from(summary.name))
                .font(.system(size: 15, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background(rowFamily(for: summary.kind).gradient, in: Circle())
                .overlay(Circle().strokeBorder(Color.white.opacity(0.22), lineWidth: 0.5))
            VStack(alignment: .leading, spacing: 3) {
                Text(summary.name)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(summary.subtitle)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Text("\(summary.days) day\(summary.days == 1 ? "" : "s") · \(summary.hoursText)h")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Text("\(summary.firstDate.organizationText(date: .abbreviated, time: .omitted)) – \(summary.lastDate.organizationText(date: .abbreviated, time: .omitted))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(14)
        .background(PPColor.card, in: RoundedRectangle(cornerRadius: PPMetrics.rowCardRadius, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: PPMetrics.rowCardRadius, style: .continuous))
    }

    /// Icon colour family per person kind (operative blue, staff indigo, subcontractor amber).
    private func rowFamily(for kind: RulebookJobActiveUserKind) -> PPFamily {
        switch kind {
        case .operative: return .plan
        case .staff: return .people
        case .subcontractor: return .trade
        }
    }
}

private struct ProjectBookedPersonHistoryView: View {
    let project: Project
    let person: RulebookJobActiveUser
    let payrollPolicy: OrgPayrollTimePolicy

    @EnvironmentObject var bookingStore: BookingStore
    @EnvironmentObject var managerScheduleStore: ManagerScheduleStore
    @EnvironmentObject var subcontractorStore: SubcontractorStore

    /// RULEBOOK 1.19.0 §4.3: each row under the working hours in effect on its own day (history first).
    private func dayPolicy(_ date: Date) -> OrgPayrollTimePolicy {
        CanonicalBusinessEngine.payrollPolicyInEffect(on: date, fallback: payrollPolicy)
    }

    private struct DayRow: Identifiable {
        let id: String
        let date: Date
        let scheduleLabel: String
        /// RULEBOOK 1.20.2 `bookingHoursLabel`: e.g. "13h (6.5h × 2)".
        let hoursLabel: String
    }

    /// The person's bookings on this job (`jobActiveUsers` `dayRows`, newest first), each in this app's own words.
    private var dayRows: [DayRow] {
        person.dayRows.compactMap { day -> DayRow? in
            guard let id = UUID(uuidString: day.bookingId) else { return nil }
            if person.kind == .subcontractor {
                return subcontractorStore.bookings.first(where: { $0.id == id }).map { row($0.payrollMirrorBooking()) }
            }
            if let booking = bookingStore.bookings.first(where: { $0.id == id }) { return row(booking) }
            guard let booking = managerScheduleStore.managerSiteBookings.first(where: { $0.id == id }) else { return nil }
            let policy = dayPolicy(booking.date)
            return DayRow(
                id: booking.id.uuidString,
                date: booking.date,
                scheduleLabel: booking.scheduleLabel(policy: policy),
                hoursLabel: booking.payrollHoursResult(policy: policy).paidHoursLabel
            )
        }
    }

    private func row(_ booking: Booking) -> DayRow {
        let policy = dayPolicy(booking.date)
        return DayRow(
            id: booking.id.uuidString,
            date: booking.date,
            scheduleLabel: booking.scheduleLabel(policy: policy),
            hoursLabel: booking.payrollHoursResult(policy: policy).paidHoursLabel
        )
    }

    var body: some View {
        List {
            Section {
                HStack {
                    Text("Total hours")
                    Spacer()
                    Text("\(person.hoursText)h")
                        .fontWeight(.semibold)
                        .monospacedDigit()
                }
                HStack {
                    Text("Days booked")
                    Spacer()
                    Text("\(person.days)")
                        .fontWeight(.semibold)
                }
                HStack {
                    Text("Job")
                    Spacer()
                    Text("\(project.jobNumber) · \(project.siteName)")
                        .font(.footnote)
                        .multilineTextAlignment(.trailing)
                        .foregroundStyle(.secondary)
                }
            }
            .listRowBackground(PPColor.card)

            Section("Day by day") {
                if dayRows.isEmpty {
                    Text("No bookings recorded.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(dayRows) { row in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(row.date.organizationText(date: .complete, time: .omitted))
                                .font(.subheadline.weight(.semibold))
                            Text(row.scheduleLabel)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(row.hoursLabel)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(PPColor.brand)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
            .listRowBackground(PPColor.card)
        }
        .scrollContentBackground(.hidden)
        .background(PPColor.page.ignoresSafeArea())
        .navigationTitle(person.name)
        .navigationBarTitleDisplayMode(.inline)
        .ppNavyNavigationBar()
    }
}
