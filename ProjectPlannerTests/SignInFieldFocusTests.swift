import SwiftUI
import UIKit
import XCTest
@testable import Project_Planner

/// Sign-in: "Next" on the email keyboard goes to the password, the field with the keyboard has its frame, and the eye has
/// a name for VoiceOver.
@MainActor
final class SignInFieldFocusTests: XCTestCase {
    /// What the sign-in page keeps.
    private final class Held {
        var text = ""
        var focused = false
        var submitted = 0
    }

    private func screen() throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("Project Planner/AuthenticationView.swift"), encoding: .utf8)
    }

    func testTheFieldSaysWhenItGetsAndLosesTheKeyboard() {
        let held = Held()
        let coordinator = LoginAutofillField.Coordinator(
            text: Binding(get: { held.text }, set: { held.text = $0 }),
            isFocused: Binding(get: { held.focused }, set: { held.focused = $0 }),
            onSubmit: { held.submitted += 1 }
        )
        let field = UITextField()
        coordinator.textFieldDidBeginEditing(field)
        XCTAssertTrue(held.focused)
        field.text = "test-ann@test.com"
        XCTAssertTrue(coordinator.textFieldShouldReturn(field))
        XCTAssertEqual(held.submitted, 1)
        coordinator.textFieldDidEndEditing(field)
        XCTAssertFalse(held.focused)
        XCTAssertEqual(held.text, "test-ann@test.com")
    }

    func testNextMovesTheKeyboardAndTheEyeHasAName() throws {
        let screen = try screen()
        XCTAssertTrue(screen.contains("isFocused: focus(on: .email),"))
        XCTAssertTrue(screen.contains("isFocused: focus(on: .password),"))
        XCTAssertTrue(screen.contains("onSubmit: { focusedField = .password }"))
        XCTAssertTrue(screen.contains("field.becomeFirstResponder()"))
        XCTAssertFalse(screen.contains("@FocusState"), "never reaches a UIKit field")
        XCTAssertTrue(screen.contains(#".accessibilityLabel(showPassword ? "Hide password" : "Show password")"#))
    }
}
