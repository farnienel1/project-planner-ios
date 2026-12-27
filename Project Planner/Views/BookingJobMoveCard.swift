//
//  BookingJobMoveCard.swift
//  Project Planner
//
//  Point 168: moving a booking to another job from Daily Overview's Edit booking, as the website's booking sheet does.
//

import SwiftUI

/// The booking on the job it moves to. Everything else on the booking stays; the stores then write only the job fields
/// that differ (`BookingWritePatch`: `projectId`, or `locationType` / `locationId`, with `jobCollection`).
enum BookingJobMove {
    static func moved(_ booking: Booking, to job: Project) -> Booking {
        guard job.id != booking.projectId else { return booking }
        var moved = booking
        moved.projectId = job.id
        moved.projectKey = job.documentId
        return moved
    }

    static func moved(_ booking: ManagerSiteBooking, to job: Project) -> ManagerSiteBooking {
        guard job.id != booking.locationId else { return booking }
        var moved = booking
        moved.locationType = job.isSmallWorksDocument ? .smallWork : .project
        moved.locationId = job.id
        moved.locationKey = job.documentId
        moved.customLocationName = nil
        return moved
    }
}

/// The Job card on Edit booking: where the booking is, and "Move to another job". The job picked is saved with Save.
struct BookingJobMoveCard: View {
    /// The job or place the booking is on now.
    let currentTitle: String
    let currentJobId: UUID?
    /// The jobs this person may book onto (`bookableJobs`), asked when the list opens.
    let jobs: () -> [Project]
    /// Why the move cannot be used now (no signal); nil while it can.
    let disabledReason: String?
    @Binding var chosen: Project?

    @State private var listed: [Project] = []
    @State private var showingJobs = false
    @State private var filter: SiteAuditProjectFilter = .active

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(chosen.map { "\($0.jobNumber) \($0.siteName)" } ?? currentTitle)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                if chosen != nil {
                    Text("Moves here from \(currentTitle) when you save.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("bookingJobMove.job")
            Button("Move to another job") {
                listed = jobs()
                showingJobs = true
            }
            .font(.subheadline.weight(.semibold))
            .disabled(disabledReason != nil)
            .accessibilityIdentifier("bookingJobMove.choose")
            if let disabledReason {
                Label(disabledReason, systemImage: "wifi.slash")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .ppBookingCard(padding: 12)
        .sheet(isPresented: $showingJobs) {
            SiteAuditProjectPickerView(
                selectedProject: Binding(
                    get: { chosen },
                    // The job it is on already is no move.
                    set: { picked in chosen = picked?.id == currentJobId ? nil : picked }
                ),
                selectedFilter: $filter,
                availableProjects: listed
            )
        }
    }
}
