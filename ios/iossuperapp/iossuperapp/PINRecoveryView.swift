import SwiftUI

/// Forgot PIN's screens, shown in place of the PIN gate. Everything it does goes through the flow or the coordinator.
struct PINRecoveryView: View {
    let flow: PINRecoveryFlow
    let coordinator: RootCoordinator
    @State private var input = ""

    var body: some View {
        VStack(spacing: 20) {
            Text("Forgot PIN").font(.title.bold())
                .accessibilityAddTraits(.isHeader)
            switch flow.step {
            case .confirmSend:
                Text("Send a code to \(recipient)?")
                    .accessibilityIdentifier("pinRecoveryConfirmText")
                Button("Send") { Task { await flow.sendCode() } }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("pinRecoveryConfirmSend")
            case .sending:
                ProgressView("Sending a code to \(recipient)…")
            case .enterCode(let message):
                Text("Enter the six-digit code we emailed to \(recipient).")
                if let expiresAt = flow.codeExpiresAt {
                    Text("The code works until \(expiresAt.formatted(date: .omitted, time: .shortened)).")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                entry("Six-digit code", identifier: "recoveryCodeEntry", contentType: .oneTimeCode)
                feedback(message)
                Button("Continue") { submit { await flow.submitCode($0) } }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("recoveryCodeSubmit")
                sendNewCodeButton
            case .verifying:
                ProgressView("Checking the code…")
            case .newPIN(let message):
                Text("Choose a new app PIN")
                Text("Use exactly six digits. Your workspace and module data stay as they are.").font(.footnote)
                entry("New six-digit PIN", identifier: "recoveryPINEntry", contentType: .newPassword, secure: true)
                feedback(message)
                Button("Continue") { submit { flow.submitNewPIN($0) } }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("recoveryPINSubmit")
            case .confirmPIN(let message):
                Text("Confirm your new app PIN")
                entry("Confirm new six-digit PIN", identifier: "recoveryPINEntry", contentType: .newPassword, secure: true)
                feedback(message)
                Button("Save PIN") { submit { await flow.submitConfirmPIN($0) } }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("recoveryPINSubmit")
            case .saving, .done:
                ProgressView("Saving your new PIN…")
            case .failed(let message):
                feedback(message)
                sendNewCodeButton
            case .signInRequired(let message):
                Text(message).accessibilityIdentifier("recoveryFeedback")
                Button("Sign in") { Task { await coordinator.signInForPINRecovery() } }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("recoverySignIn")
            case .savedButLocked(let message):
                Text(message).accessibilityIdentifier("recoveryFeedback")
                Button("Back to PIN screen") { coordinator.cancelPINRecovery() }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("recoveryBackToGate")
            }
            if !isSaved {
                Button("Cancel") { coordinator.cancelPINRecovery() }
                    .font(.footnote)
                    .disabled(flow.step == .saving || flow.step == .done)
                    .accessibilityIdentifier("recoveryCancel")
            }
        }
        .multilineTextAlignment(.center)
        .padding(28)
        // A step change starts a fresh, empty field.
        .onChange(of: flow.step) { input = "" }
    }

    /// The saved account email, or a plain stand-in when none is saved.
    private var recipient: String { flow.email ?? "your account email" }

    private var isSaved: Bool {
        if case .savedButLocked = flow.step { return true }
        return false
    }

    private var sendNewCodeButton: some View {
        Button("Send a new code") { Task { await flow.sendCode() } }
            .font(.footnote)
            .accessibilityIdentifier("recoverySendNewCode")
    }

    @ViewBuilder private func entry(_ title: String, identifier: String, contentType: UITextContentType, secure: Bool = false) -> some View {
        Group {
            if secure {
                // A new PIN reads as a digit count, like the gate's.
                SecureField(title, text: $input).pinEntryAccessibility(label: title, input: input)
            } else {
                // The emailed code isn't secret on this screen, so VoiceOver reads it back as typed.
                TextField(title, text: $input).accessibilityLabel(title)
            }
        }
        .keyboardType(.numberPad)
        .textContentType(contentType)
        .frame(maxWidth: 240)
        .multilineTextAlignment(.center)
        .accessibilityIdentifier(identifier)
    }

    @ViewBuilder private func feedback(_ message: String?) -> some View {
        if let message {
            Text(message).foregroundStyle(.red).accessibilityIdentifier("recoveryFeedback")
        }
    }

    /// Hands over what was typed and clears the field, so a code or PIN never lingers on screen.
    private func submit(_ action: @escaping (String) async -> Void) {
        let submitted = input
        input = ""
        Task { await action(submitted) }
    }
}
