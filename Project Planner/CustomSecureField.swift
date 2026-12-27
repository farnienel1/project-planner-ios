import SwiftUI

struct CustomSecureField: View {
    let title: String
    @Binding var text: String
    @State private var isSecure: Bool = true
    
    var body: some View {
        HStack {
            if isSecure {
                SecureField(title, text: $text)
                    .accessibilityIdentifier("customSecureField.\(AccessibilityID.token(title))")
                    .textFieldStyle(RoundedBorderTextFieldStyle())
                    .textContentType(.none)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
                    .keyboardType(.default)
                    .submitLabel(.done)
            } else {
                TextField(title, text: $text)
                    .accessibilityIdentifier("customSecureField.\(AccessibilityID.token(title))2")
                    .textFieldStyle(RoundedBorderTextFieldStyle())
                    .textContentType(.none)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
                    .keyboardType(.default)
                    .submitLabel(.done)
            }
            
            Button(action: {
                isSecure.toggle()
            }) {
                Image(systemName: isSecure ? "eye.slash" : "eye")
                    .foregroundColor(.gray)
            }
                .accessibilityLabel(isSecure ? "Show password" : "Hide password")
                .accessibilityIdentifier("customSecureField.\(AccessibilityID.token(title))3")
        }
    }
}

#Preview {
    CustomSecureField(title: "Password", text: .constant(""))
        .padding()
}











