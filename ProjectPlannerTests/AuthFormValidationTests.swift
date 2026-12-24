import XCTest
@testable import Project_Planner

final class AuthFormValidationTests: XCTestCase {
    func testEmptyEmailAsksForTheAddress() {
        XCTAssertEqual(AuthFormValidation.emailMessage(for: ""), AuthFormValidation.emailRequiredMessage)
        XCTAssertEqual(AuthFormValidation.emailMessage(for: " \n\t"), AuthFormValidation.emailRequiredMessage)
    }

    func testMissingAtIsInvalid() {
        XCTAssertEqual(AuthFormValidation.emailMessage(for: "userexample.com"), AuthFormValidation.emailInvalidMessage)
    }

    func testMissingDotIsInvalid() {
        XCTAssertEqual(AuthFormValidation.emailMessage(for: "user@example"), AuthFormValidation.emailInvalidMessage)
    }

    func testInternalSpacesAreInvalid() {
        XCTAssertEqual(AuthFormValidation.emailMessage(for: "user name@example.com"), AuthFormValidation.emailInvalidMessage)
        XCTAssertEqual(AuthFormValidation.emailMessage(for: "user@example .com"), AuthFormValidation.emailInvalidMessage)
    }

    func testTypicalEmailIsAcceptedAfterTrim() {
        XCTAssertNil(AuthFormValidation.emailMessage(for: "  planner@example.com  "))
    }

    func test254CharacterEmailMatchingThePatternIsAccepted() {
        let email = "a@" + String(repeating: "b", count: 250) + ".c"
        XCTAssertEqual(email.count, 254)
        XCTAssertNil(AuthFormValidation.emailMessage(for: email))
    }

    func test255CharacterEmailIsRejected() {
        let email = "a@" + String(repeating: "b", count: 251) + ".c"
        XCTAssertEqual(email.count, 255)
        XCTAssertEqual(AuthFormValidation.emailMessage(for: email), AuthFormValidation.emailInvalidMessage)
    }

    func testEmptyLoginShowsBothRequiredMessages() {
        XCTAssertEqual(
            AuthFormValidation.loginMessages(email: "  ", password: ""),
            [
                AuthFormValidation.emailRequiredMessage,
                AuthFormValidation.passwordRequiredMessage
            ]
        )
    }

    func testLoginPasswordIsRequiredAfterTrimAndHasNoMinimumLength() {
        XCTAssertEqual(AuthFormValidation.loginPasswordMessage(for: "   "), AuthFormValidation.passwordRequiredMessage)
        XCTAssertNil(AuthFormValidation.loginPasswordMessage(for: "x"))
        XCTAssertEqual(
            AuthFormValidation.loginMessages(email: "not-an-email", password: "secret"),
            [AuthFormValidation.emailInvalidMessage]
        )
    }

    /// RULEBOOK 1.157.0 §14 `signInFormMessages`: this form keeps its own copy (the sign-in screen does not load the
    /// rulebook script), so the two are compared here, words and all.
    func testTheFormAnswersAsTheRulebook() throws {
        let emails = [
            "", "  ", "ann@x.co", " ann@x.co \n", "ann", "ann@x", "ann@@x.co", "a b@x.co", "ann@x..co", "ann@.x.co",
            "é@x.co", "a@" + String(repeating: "b", count: 250) + ".c", "a@" + String(repeating: "b", count: 251) + ".c",
        ]
        for email in emails {
            for password in ["", " ", "pw"] {
                let answer = CanonicalBusinessEngine.callJSON("signInFormMessages", arguments: [["email": email, "password": password]])
                XCTAssertEqual(AuthFormValidation.loginMessages(email: email, password: password), try XCTUnwrap(answer as? [String]), email)
            }
        }
    }
}
