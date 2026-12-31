import SwiftUI

/// The access token's field: a secure one, so it shows dots and iOS allows no third-party keyboard in it, that iOS doesn't
/// take for a password form. iOS offers to save what a secure field holds when the field leaves the screen, whatever its
/// content type (checked on iOS 27), and that copy, in the synced Passwords, is out of the module's cleanup's reach. So this
/// one leaves empty, which `SecureField` can't do. What is typed stays in the binding.
struct TerminalTokenField {
    let placeholder: String
    @Binding var token: String
}

#if os(iOS)
extension TerminalTokenField: UIViewRepresentable {
    func makeUIView(context: Context) -> TokenTextField { TokenTextField() }

    func updateUIView(_ field: TokenTextField, context: Context) {
        field.placeholder = placeholder
        field.onType = { token = $0 }
        field.token = token
    }
}

final class TokenTextField: UITextField {
    var onType: (String) -> Void = { _ in }
    var token = "" {
        didSet { if window != nil, text != token { text = token } }
    }

    init() {
        super.init(frame: .zero)
        // Not a password to fill in; see `addressInput`.
        textContentType = .oneTimeCode
        keyboardType = .asciiCapable
        autocapitalizationType = .none
        autocorrectionType = .no
        font = .preferredFont(forTextStyle: .body)
        adjustsFontForContentSizeCategory = true
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addAction(UIAction { [weak self] _ in self?.typed() }, for: .editingChanged)
        addAction(UIAction { [weak self] _ in self?.resignFirstResponder() }, for: .primaryActionTriggered)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("Made in code only") }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        text = newWindow == nil ? "" : token
        isSecureTextEntry = newWindow != nil
    }

    private func typed() {
        token = text ?? ""
        onType(token)
    }
}
#else
extension TerminalTokenField: View {
    var body: some View { SecureField(placeholder, text: $token) }
}
#endif
