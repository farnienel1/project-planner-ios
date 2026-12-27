//
//  AuthenticationView.swift
//  Project Planner
//
//  Login UI matched to LoginScreen.tsx / login.html brand design.
//

import SwiftUI
import FirebaseAuth
import UIKit

private enum LoginBrand {
    static let bgDeep = Color(red: 0.024, green: 0.055, blue: 0.102) // #060E1A
    static let bgMid = Color(red: 0.043, green: 0.094, blue: 0.157) // #0B1828
    static let bgBottom = Color(red: 0.027, green: 0.078, blue: 0.133) // #071422
    static let cyan = Color(red: 0.133, green: 0.898, blue: 1.0) // #22E5FF
    static let blue = Color(red: 0.102, green: 0.420, blue: 0.961) // #1A6BF5
    static let blueMid = Color(red: 0.055, green: 0.310, blue: 0.847) // #0E4FD8
    static let blueDark = Color(red: 0.039, green: 0.243, blue: 0.769) // #0A3EC4
    static let fieldFill = Color.white.opacity(0.05)
    static let fieldFillFocus = Color.white.opacity(0.08)
    static let borderField = Color.white.opacity(0.10)
    static let textSecondary = Color.white.opacity(0.50)
    static let textMuted = Color.white.opacity(0.25)
    static let textDim = Color.white.opacity(0.18)
}

struct AuthenticationView: View {
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    @EnvironmentObject var userStore: UserStore
    @EnvironmentObject private var smartCache: SmartCacheService
    @State private var email = ""
    @State private var password = ""
    @State private var showingForgotPassword = false
    @State private var showPassword = false
    /// The field with the keyboard. Plain state: the fields are UIKit ones, which SwiftUI's own focus state never reaches.
    @State private var focusedField: Field?
    /// The app's root ignores the safe area (Project_PlannerApp), so the logo is pushed below the status bar /
    /// Dynamic Island by this much, measured as Home does (`StatusBarOverlap`). UI only.
    @State private var statusBarPadding: CGFloat = 0

    private enum Field {
        case email, password
    }

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [LoginBrand.bgDeep, LoginBrand.bgMid, LoginBrand.bgBottom],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            // Ambient glows
            Circle()
                .fill(LoginBrand.cyan.opacity(0.12))
                .frame(width: 300, height: 300)
                .blur(radius: 60)
                .offset(y: -220)
                .allowsHitTesting(false)

            Circle()
                .fill(LoginBrand.blue.opacity(0.15))
                .frame(width: 220, height: 220)
                .blur(radius: 50)
                .offset(x: 100, y: 320)
                .allowsHitTesting(false)

            // Subtle grid texture
            loginGridOverlay
                .opacity(0.5)
                .allowsHitTesting(false)

            ScrollView {
                VStack(spacing: 0) {
                    logoSection
                        .padding(.top, 52 + statusBarPadding)
                        .padding(.bottom, 44)

                    formSection
                }
                .padding(.horizontal, 28)
                .padding(.bottom, 40)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .measuresStatusBarOverlap($statusBarPadding)
        }
        .preferredColorScheme(.dark)
        .onAppear {
            firebaseBackend.isLoading = false
        }
        .onSubmit {
            if focusedField == .email {
                focusedField = .password
            } else {
                signIn()
            }
        }
        .onChange(of: email) { _, _ in
            firebaseBackend.errorMessage = nil
            userStore.errorMessage = nil
        }
        .onChange(of: password) { _, _ in
            firebaseBackend.errorMessage = nil
            userStore.errorMessage = nil
        }
        .sheet(isPresented: $showingForgotPassword) {
            PasswordResetView(email: $email)
                .environmentObject(firebaseBackend)
        }
    }

    private var loginGridOverlay: some View {
        Canvas { context, size in
            let step: CGFloat = 40
            var path = Path()
            var x: CGFloat = 0
            while x <= size.width {
                path.move(to: CGPoint(x: x, y: 0))
                path.addLine(to: CGPoint(x: x, y: size.height))
                x += step
            }
            var y: CGFloat = 0
            while y <= size.height {
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: size.width, y: y))
                y += step
            }
            context.stroke(path, with: .color(Color(red: 0, green: 0.706, blue: 1).opacity(0.04)), lineWidth: 1)
        }
        .ignoresSafeArea()
    }

    private var logoSection: some View {
        VStack(spacing: 0) {
            ZStack {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.051, green: 0.106, blue: 0.180),
                                Color(red: 0.039, green: 0.082, blue: 0.145)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .stroke(Color(red: 0, green: 0.831, blue: 1).opacity(0.25), lineWidth: 1)
                    )
                    .shadow(color: LoginBrand.cyan.opacity(0.18), radius: 18, x: 0, y: 0)

                Image("AppLogo")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 64, height: 64)
            }
            .frame(width: 88, height: 88)
            .padding(.bottom, 28)

            VStack(spacing: 2) {
                Text("PROJECT")
                    .font(.system(size: 30, weight: .black))
                    .foregroundStyle(.white)
                    .tracking(-0.5)
                Text("PLANNER")
                    .font(.system(size: 30, weight: .black))
                    .foregroundStyle(LoginBrand.cyan)
                    .tracking(-0.5)
            }
            .padding(.bottom, 10)

            Text("Built for construction teams")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(LoginBrand.textSecondary)
                .tracking(1.5)
                .textCase(.uppercase)
                .padding(.top, 8)
        }
    }

    private var formSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            fieldGroup(label: "Email") {
                LoginAutofillField(
                    text: $email,
                    isFocused: focus(on: .email),
                    placeholder: "your@email.com",
                    isSecure: false,
                    contentType: .username,
                    keyboardType: .emailAddress,
                    returnKey: .next,
                    onSubmit: { focusedField = .password }
                ,
                    accessibilityIdentifier: "signIn.email")
                    .accessibilityIdentifier("signIn.email")
            }
            .padding(.bottom, 16)

            fieldGroup(label: "Password") {
                HStack(spacing: 0) {
                    LoginAutofillField(
                        text: $password,
                        isFocused: focus(on: .password),
                        placeholder: "Enter your password",
                        isSecure: !showPassword,
                        contentType: .password,
                        keyboardType: .default,
                        returnKey: .done,
                        onSubmit: signIn
                    ,
                        accessibilityIdentifier: "signIn.password")
                        .accessibilityIdentifier("signIn.password")

                    Button {
                        showPassword.toggle()
                    } label: {
                        Image(systemName: showPassword ? "eye" : "eye.slash")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(showPassword ? LoginBrand.cyan : LoginBrand.textMuted)
                            .frame(width: 40, height: 52)
                    }
                    .accessibilityLabel(showPassword ? "Hide password" : "Show password")
                    .accessibilityIdentifier("signIn.button")
                    .buttonStyle(.plain)
                }
            }
            .padding(.bottom, 12)

            if let errorMessage = activeErrorMessage {
                Text(errorMessage)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color(red: 1, green: 0.42, blue: 0.42))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .padding(12)
                    .background(Color(red: 1, green: 0.235, blue: 0.235).opacity(0.10))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(Color(red: 1, green: 0.235, blue: 0.235).opacity(0.20), lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .padding(.bottom, 12)
            }

            HStack {
                Spacer()
                Button("Forgot password?") {
                    showingForgotPassword = true
                }
                .accessibilityIdentifier("signIn.forgotPassword")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(LoginBrand.cyan.opacity(0.8))
            }
            .padding(.bottom, 28)
            .padding(.top, -4)

            Button(action: signIn) {
                ZStack {
                    if firebaseBackend.isLoading {
                        ProgressView()
                            .progressViewStyle(CircularProgressViewStyle(tint: .white))
                    } else {
                        Text("Sign In")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(.white)
                            .tracking(0.3)
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: 56)
                .background(
                    LinearGradient(
                        colors: isFormValid && !firebaseBackend.isLoading
                            ? [LoginBrand.blue, LoginBrand.blueMid, LoginBrand.blueDark]
                            : [LoginBrand.blue.opacity(0.4), LoginBrand.blueDark.opacity(0.4)],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                )
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .shadow(color: LoginBrand.blue.opacity(isFormValid ? 0.45 : 0.15), radius: 16, x: 0, y: 4)
            }
            .accessibilityIdentifier("signIn.signIn")
            .buttonStyle(.plain)
            .disabled(firebaseBackend.isLoading)
            // RULEBOOK §2: sign-in is online only.
            .onlineOnly(isOnline: smartCache.isOnline)
            .padding(.bottom, 24)

            HStack(spacing: 12) {
                Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1)
                Text("New to Project Planner?")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(LoginBrand.textMuted)
                    .fixedSize()
                Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1)
            }
            .padding(.bottom, 20)

            // App Store 3.1.1 / 3.1.3: no link to set up or buy an organisation outside the app.
            Text("New organisations are set up by your company administrator.")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(LoginBrand.textMuted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .accessibilityIdentifier("signIn.organisationSetupNote")

            HStack(spacing: 20) {
                Spacer(minLength: 0)
                Button("Privacy Policy") {
                    AppBranding.openPrivacyPolicy()
                }
                .accessibilityIdentifier("signIn.privacyPolicy")
                .accessibilityAddTraits(.isLink)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(LoginBrand.cyan.opacity(0.8))
                .buttonStyle(.plain)

                Button("Terms of Service") {
                    AppBranding.openTermsOfService()
                }
                .accessibilityIdentifier("signIn.termsOfService")
                .accessibilityAddTraits(.isLink)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(LoginBrand.cyan.opacity(0.8))
                .buttonStyle(.plain)
                Spacer(minLength: 0)
            }
            .padding(.top, 16)

            Text(versionLine)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(LoginBrand.textDim)
                .frame(maxWidth: .infinity)
                .padding(.top, 28)
        }
    }

    /// True while `field` has the keyboard. A field that loses it after the other one got it changes nothing.
    private func focus(on field: Field) -> Binding<Bool> {
        Binding(
            get: { focusedField == field },
            set: { hasKeyboard in
                if hasKeyboard {
                    focusedField = field
                } else if focusedField == field {
                    focusedField = nil
                }
            }
        )
    }

    private func fieldGroup<Content: View>(label: String, @ViewBuilder content: () -> Content) -> some View {
        let isFocused: Bool = {
            switch label {
            case "Email": return focusedField == .email
            case "Password": return focusedField == .password
            default: return false
            }
        }()
        return VStack(alignment: .leading, spacing: 8) {
            Text(label)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(LoginBrand.textSecondary)
                .tracking(0.8)
                .textCase(.uppercase)

            content()
                .padding(.leading, 18)
                .frame(height: 52)
                .background(isFocused ? LoginBrand.fieldFillFocus : LoginBrand.fieldFill)
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(isFocused ? LoginBrand.cyan.opacity(0.5) : LoginBrand.borderField, lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .shadow(color: isFocused ? LoginBrand.cyan.opacity(0.12) : .clear, radius: 12, x: 0, y: 0)
        }
    }

    private var activeErrorMessage: String? {
        if let errorMessage = firebaseBackend.errorMessage, !errorMessage.isEmpty {
            return errorMessage
        }
        if let errorMessage = userStore.errorMessage, !errorMessage.isEmpty {
            return errorMessage
        }
        return nil
    }

    private var versionLine: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
        return "v\(v) · Project Planner"
    }

    private var isFormValid: Bool {
        AuthFormValidation.loginMessages(email: email, password: password).isEmpty
    }

    private func signIn() {
        // RULEBOOK §2: sign-in is online only (covers the keyboard Return path too).
        guard smartCache.isOnline else {
            firebaseBackend.errorMessage = OfflinePolicy.onlineOnlyMessage
            return
        }
        let validationMessages = AuthFormValidation.loginMessages(email: email, password: password)
        if !validationMessages.isEmpty {
            userStore.errorMessage = nil
            firebaseBackend.errorMessage = validationMessages.joined(separator: "\n")
            return
        }

        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        userStore.errorMessage = nil
        Task { @MainActor in
            do {
                try await firebaseBackend.signIn(
                    email: trimmedEmail,
                    // As typed, as on the website: a space at the start or the end is part of the password.
                    password: password
                )
                // Signed in with a password just now: don't lock straight away; offer the app lock instead.
                AppLockService.shared.noteInteractiveSignIn()
                // Feedback guide §2.1 (owner 24 Nov): the sign-in chord, once, for this sign-in only (never when the
                // app reopens an existing session), and only while Sounds is on.
                SignInWelcome.signedIn()
                if let uid = Auth.auth().currentUser?.uid, !uid.isEmpty {
                    NotificationCenter.default.post(name: .firebaseAuthUIDChanged, object: nil, userInfo: ["uid": uid])
                }
                Task { await userStore.loadCurrentUser() }
            } catch {
                if firebaseBackend.errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
                    firebaseBackend.errorMessage = "Sign in failed. Please check your email/password and try again."
                }
            }
        }
    }
}

/// UIKit fields so iOS Passwords / Keychain AutoFill can write into login (SwiftUI TextField + SecureField swaps often swallow the fill).
struct LoginAutofillField: UIViewRepresentable {
    @Binding var text: String
    /// Follows the keyboard; set to true, the field takes it.
    @Binding var isFocused: Bool
    var placeholder: String
    var isSecure: Bool
    var contentType: UITextContentType
    var keyboardType: UIKeyboardType
    var returnKey: UIReturnKeyType
    var onSubmit: () -> Void
    var accessibilityIdentifier: String = "field"

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text, isFocused: $isFocused, onSubmit: onSubmit)
    }

    func makeUIView(context: Context) -> UITextField {
        let field = UITextField()
        field.delegate = context.coordinator
        field.borderStyle = .none
        field.backgroundColor = .clear
        field.textColor = .white
        field.tintColor = UIColor(red: 0.133, green: 0.898, blue: 1.0, alpha: 1)
        field.autocapitalizationType = .none
        field.autocorrectionType = .no
        field.spellCheckingType = .no
        field.smartDashesType = .no
        field.smartQuotesType = .no
        field.keyboardAppearance = .dark
        field.attributedPlaceholder = NSAttributedString(
            string: placeholder,
            attributes: [.foregroundColor: UIColor.white.withAlphaComponent(0.28)]
        )
        field.addTarget(context.coordinator, action: #selector(Coordinator.editingChanged(_:)), for: .editingChanged)
        applyChrome(to: field)
        field.accessibilityIdentifier = accessibilityIdentifier
        return field
    }

    func updateUIView(_ field: UITextField, context: Context) {
        context.coordinator.onSubmit = onSubmit
        context.coordinator.text = $text
        context.coordinator.isFocused = $isFocused
        // Never push the binding back into the field while the person is typing in it: keyboard
        // predictions, autofill and the Simulator keyboard can change the field without an
        // .editingChanged event, and overwriting it then throws away what was typed.
        if !field.isFirstResponder, field.text != text {
            field.text = text
        }
        applyChrome(to: field)
        field.accessibilityIdentifier = accessibilityIdentifier
        if isFocused, !field.isFirstResponder {
            // After this update: taking the keyboard ends editing in the other field, which writes to this screen's state.
            DispatchQueue.main.async { [weak field, coordinator = context.coordinator] in
                guard let field, coordinator.isFocused.wrappedValue, !field.isFirstResponder else { return }
                field.becomeFirstResponder()
            }
        }
    }

    private func applyChrome(to field: UITextField) {
        // Only touch traits that changed: this runs on every SwiftUI update (each keystroke clears the
        // error banner), and re-setting input traits on the field that has the keyboard can reset it.
        if field.isSecureTextEntry != isSecure { field.isSecureTextEntry = isSecure }
        if field.textContentType != contentType { field.textContentType = contentType }
        if field.keyboardType != keyboardType { field.keyboardType = keyboardType }
        if field.returnKeyType != returnKey { field.returnKeyType = returnKey }
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var text: Binding<String>
        var isFocused: Binding<Bool>
        var onSubmit: () -> Void

        init(text: Binding<String>, isFocused: Binding<Bool>, onSubmit: @escaping () -> Void) {
            self.text = text
            self.isFocused = isFocused
            self.onSubmit = onSubmit
        }

        @objc func editingChanged(_ sender: UITextField) {
            sync(sender)
        }

        // Fires for every change, including predictive-bar and autofill insertions.
        func textFieldDidChangeSelection(_ textField: UITextField) {
            sync(textField)
        }

        func textFieldDidBeginEditing(_ textField: UITextField) {
            if !isFocused.wrappedValue { isFocused.wrappedValue = true }
        }

        func textFieldDidEndEditing(_ textField: UITextField) {
            sync(textField)
            if isFocused.wrappedValue { isFocused.wrappedValue = false }
        }

        private func sync(_ field: UITextField) {
            let value = field.text ?? ""
            if text.wrappedValue != value { text.wrappedValue = value }
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            onSubmit()
            return true
        }
    }
}

#Preview {
    AuthenticationView()
        .environmentObject(FirebaseBackend())
        .environmentObject(UserStore())
        .environmentObject(SmartCacheService())
}
