//
//  HolidayChrome.swift
//  Project Planner
//
//  Shared colour tokens for personal and managed annual leave screens.
//

import SwiftUI

enum HolidayChrome {
    static let canvas = ProjectWorksRevampColors.canvas
    static let ink = ProjectWorksRevampColors.ink
    static let muted = ProjectWorksRevampColors.muted
    static let border = ProjectWorksRevampColors.border
    static let accent = ProjectWorksRevampColors.blue
    static let taken = Color(red: 0.133, green: 0.545, blue: 0.318)
    static let pending = Color(red: 0.89, green: 0.22, blue: 0.22)
    /// Pending request count in summary hero (distinct from calendar request red).
    static let pendingMetric = Color(red: 0.98, green: 0.62, blue: 0.09)
    /// Approved half-day on the booking calendar (distinct from pending request orange).
    static let halfDayBooked = Color(red: 0.95, green: 0.52, blue: 0.12)
}

struct AnnualLeaveRemoveBookingConfirm: View {
    /// RULEBOOK 1.137.0 §9 `OTHER_LEAVE_REMOVE_COPY`: this confirm is only for someone else's leave.
    private let copy = CanonicalBusinessEngine.otherLeaveRemoveCopy
    let onYes: () -> Void
    let onNo: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.title3)
                    .foregroundStyle(HolidayChrome.pendingMetric)
                Text(copy.confirmTitle)
                    .font(.headline)
                    .foregroundStyle(HolidayChrome.ink)
            }
            Text(copy.confirmMessage)
                .font(.subheadline)
                .foregroundStyle(HolidayChrome.ink)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button(action: onNo) {
                    Text(copy.keepLabel)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(HolidayChrome.ink)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(ProjectWorksRevampColors.surface)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(HolidayChrome.border, lineWidth: 1)
                        )
                }
                .accessibilityIdentifier("annualLeaveRemoveBookingConfirm.keepIt")
                .buttonStyle(.plain)
                Button(action: onYes) {
                    Text(copy.confirmLabel)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(AnnualLeavePalette.red)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .accessibilityIdentifier("annualLeaveRemoveBookingConfirm.remove")
                .buttonStyle(.plain)
            }
        }
        .padding(18)
        .background(ProjectWorksRevampColors.surface)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(HolidayChrome.border, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.12), radius: 18, y: 8)
    }
}

extension View {
    /// Why someone else's leave was not removed (offline, refused by the server, or no answer).
    func leaveRemovalErrorAlert(_ message: Binding<String?>) -> some View {
        alert(
            "Error",
            isPresented: Binding(get: { message.wrappedValue != nil }, set: { if !$0 { message.wrappedValue = nil } }),
            presenting: message.wrappedValue
        ) { _ in
            Button("OK") { message.wrappedValue = nil }
                .accessibilityIdentifier("leaveRemovalError.ok")
        } message: { text in
            Text(text)
        }
    }
}
