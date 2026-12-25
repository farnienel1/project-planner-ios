//
//  PersonDeleteStopped.swift
//  Project Planner
//
//  Fault 77 (owner 24 Dec): a delete of a person that stopped part-way read as done, while their future bookings could
//  stay on the schedule. The screens now say what was not removed, in the sentence the website uses for the job clean-up
//  (`EditUserProfile`: "<name> was deleted, but removing them from their jobs failed: <reason> Check their jobs' managers.").
//  Which writes a delete makes, and in what order, is `userDeleteWrites`; this only names the steps that did not run.
//

import SwiftUI

/// What a person's delete left behind, or that nothing was deleted. Shown once, with OK.
nonisolated struct PersonDeleteStopped: Equatable, Sendable {
    let title: String
    let message: String

    /// The part of the sentence for each step of `userDeleteWrites` after the account step.
    private static let leftWords = [
        "bookings": "their future bookings",
        "rosterRows": "their row in the Operatives and Managers lists",
        "invitations": "their invitation",
    ]

    /// The steps from the refused one (`index`) to the end were not written. Nil when they held nothing.
    static func after(name: String, steps: [[String: Any]], refusedAt index: Int, error: Error) -> PersonDeleteStopped? {
        var left: [String] = []
        for step in steps.dropFirst(index) where !(step["writes"] as? [Any] ?? []).isEmpty {
            guard let words = leftWords[step["step"] as? String ?? ""], !left.contains(words) else { continue }
            left.append(words)
        }
        guard !left.isEmpty else { return nil }
        let what = left.count == 1 ? left[0] : left.dropLast().joined(separator: ", ") + " and " + left[left.count - 1]
        let check = left.contains(leftWords["bookings"] ?? "") ? " Check the schedule." : ""
        return PersonDeleteStopped(title: "Deleted", message: "\(name) was deleted, but removing \(what) failed: \(sentence(error))\(check)")
    }

    static func bookingsLeft(name: String, error: Error) -> PersonDeleteStopped? {
        after(name: name, steps: [["step": "bookings", "writes": [""]]], refusedAt: 0, error: error)
    }

    /// The website's own sentence.
    static func jobsLeft(name: String, error: Error) -> PersonDeleteStopped {
        PersonDeleteStopped(
            title: "Deleted",
            message: "\(name) was deleted, but removing them from their jobs failed: \(sentence(error)) Check their jobs' managers."
        )
    }

    /// The website's own sentence: nothing was deleted.
    static func notDeleted(name: String, error: Error) -> PersonDeleteStopped {
        PersonDeleteStopped(title: "Could not delete", message: "\(name) was not deleted: \(sentence(error))")
    }

    /// This notice and `other`, as one message.
    func adding(_ other: String?) -> PersonDeleteStopped {
        guard let other, !other.isEmpty else { return self }
        return PersonDeleteStopped(title: title, message: message + " " + other)
    }

    private static func sentence(_ error: Error) -> String {
        let reason = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = reason.last else { return "the server refused it." }
        return ".!?".contains(last) ? reason : reason + "."
    }
}

struct PersonDeleteStoppedAlert: ViewModifier {
    @Binding var stopped: PersonDeleteStopped?
    var onClose: () -> Void = {}

    func body(content: Content) -> some View {
        content.alert(
            stopped?.title ?? "",
            isPresented: Binding(get: { stopped != nil }, set: { if !$0 { stopped = nil } })
        ) {
            Button("OK") {
                stopped = nil
                onClose()
            }
            .accessibilityIdentifier("personDeleteStopped.ok")
        } message: {
            Text(stopped?.message ?? "")
        }
    }
}
