//
//  BookingReplaceQuestionAlert.swift
//  Project Planner
//
//  Point 4: the question before a Replace takes a booking off a signed timesheet. Both booking stores ask it, from
//  whichever booking screen is open, so it is shown over that screen and no screen has a question of its own. The words
//  are the rulebook's (`bookingReplaceSignedTimesheetQuestion`).
//

import UIKit

@MainActor
enum BookingReplaceQuestionAlert {
    /// True only when the person confirms. Cancel, or a question that could not be shown, is no.
    static func ask(_ question: BookingReplaceQuestion) async -> Bool {
        guard let screen = await screenToAskOn() else { return false }
        return await withCheckedContinuation { continuation in
            let answer = Answer(continuation)
            let alert = UIAlertController(title: nil, message: question.message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: question.cancelLabel, style: .cancel) { _ in answer.give(false) })
            alert.addAction(UIAlertAction(title: question.confirmLabel, style: .default) { _ in answer.give(true) })
            alert.view.accessibilityIdentifier = "bookingReplace.signedTimesheet"
            screen.present(alert, animated: true)
        }
    }

    /// The screen on top. One that is still closing (the clash question before a Replace) cannot show anything: wait.
    private static func screenToAskOn() async -> UIViewController? {
        for _ in 0..<30 {
            let windows = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .filter { $0.activationState == .foregroundActive }
                .flatMap { $0.windows }
                .filter { $0.windowLevel == .normal && !$0.isHidden && $0.rootViewController != nil }
            if var top = (windows.first(where: { $0.isKeyWindow }) ?? windows.first)?.rootViewController {
                while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
                if top.presentedViewController == nil, !top.isBeingPresented { return top }
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return nil
    }

    /// Answers once. Held by the two buttons only: an alert that goes away without a tap answers no.
    private nonisolated final class Answer {
        private var continuation: CheckedContinuation<Bool, Never>?

        init(_ continuation: CheckedContinuation<Bool, Never>) { self.continuation = continuation }

        func give(_ yes: Bool) {
            continuation?.resume(returning: yes)
            continuation = nil
        }

        deinit { continuation?.resume(returning: false) }
    }
}
