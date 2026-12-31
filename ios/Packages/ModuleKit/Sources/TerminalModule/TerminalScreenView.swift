import SwiftUI
import ModuleKit

/// The Terminal screen: a status line over the terminal, or the setup form. Everything that must survive a lock is in the
/// model, the connection and what is typed in the form included.
struct TerminalScreenView: View {
    /// Owned by the module instance, so a plain property, never `@State`.
    let model: TerminalScreenModel

    /// The shell's floating bar and the gap under it, measured from the safe area or the keyboard. The Terminal is the one
    /// screen that makes room for the bar (Sifatul, ISA-107; see AUTHORING.md): the prompt is on the last rows, which can't
    /// be scrolled out from under it. A UI test compares the two on screen.
    private static let shellBarHeight: CGFloat = 56

    var body: some View {
        content
            .shellBack(canGoBack: model.canLeaveSetup) { model.leaveSetup() }
            .task(id: ObjectIdentifier(model)) { await model.appear() }
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .loading:
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        case .setup:
            Form {
                Section {} header: { ScreenTitle("Terminal") }
                TerminalSetupSections(model: model.setup)
            }
            .scrollDismissesKeyboard(.interactively)
        case .terminal:
            terminal
        case .unreadable:
            VStack(spacing: 12) {
                Text("The Terminal's settings couldn't be read.").accessibilityIdentifier("terminalUnreadable")
                Button("Try again") { Task { await model.appear() } }.buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var terminal: some View {
        VStack(spacing: 0) {
            TerminalStatusLine(status: model.link.status, reconnect: { model.reconnect() }, edit: { model.editConnection() })
            TerminalHost(display: model.display)
                .padding(.bottom, Self.shellBarHeight)
        }
        .background(Color.black)
        .environment(\.colorScheme, .dark)
        .shellBarButtons([
            ShellBarButton(id: "terminalKeyboard", systemImage: "keyboard", label: "Show or hide the keyboard") { [model] in model.toggleKeyboard() },
        ])
    }
}

/// Connecting, Connected, or Disconnected and why, with what the user can do about it.
private struct TerminalStatusLine: View {
    let status: TerminalLink.Status
    let reconnect: () -> Void
    let edit: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(color).frame(width: 8, height: 8).accessibilityHidden(true)
            Text(text)
                .font(.footnote)
                .lineLimit(2)
                .accessibilityIdentifier("terminalStatus")
            Spacer(minLength: 8)
            if case .disconnected = status {
                Button("Reconnect", action: reconnect)
                    .font(.footnote.bold())
                    .accessibilityIdentifier("terminalReconnect")
            }
            Button(action: edit) { Label("Change the server or token", systemImage: "slider.horizontal.3").labelStyle(.iconOnly) }
                .accessibilityIdentifier("terminalEditConnection")
        }
        .padding(.horizontal)
        .padding(.vertical, 6)
    }

    private var text: String {
        switch status {
        case .idle: "Not connected"
        case .connecting: "Connecting…"
        case .connected: "Connected"
        case .disconnected(let reason): "Disconnected. \(reason.message)"
        }
    }

    private var color: Color {
        switch status {
        case .connected: .green
        case .connecting: .yellow
        case .idle, .disconnected: .red
        }
    }
}

/// The address and token fields and Save, for the Terminal's own screen and for Settings > Terminal.
struct TerminalSetupSections: View {
    @Bindable var model: TerminalSetupModel

    private var savedURL: String { model.savedURL ?? "" }

    var body: some View {
        Section {
            TextField(TerminalSetupModel.placeholder, text: $model.serverURL)
                .addressInput()
                .accessibilityLabel("Server address")
                .accessibilityIdentifier("terminalServerURL")
        } header: {
            Text("Server address")
        } footer: {
            // An address left here for days would pass for the one in use, and get the next token typed below it.
            if model.hasEditedURL {
                Text(savedURL.isEmpty ? "Not saved yet." : "Not saved. The Terminal still uses \(savedURL)")
                    .accessibilityIdentifier("terminalNotSaved")
            }
        }
        Section {
            // Not a SecureField: iOS offers to save what is typed in one as a password, whatever its content type (checked on
            // iOS 27), and that copy, in the synced Passwords, is out of the module's cleanup's reach. So the token shows until
            // it is saved, and never after.
            TextField(model.hasSavedToken ? "Saved. Type to replace it." : "Access token", text: $model.token)
                .tokenInput()
                .accessibilityLabel("Access token")
                .accessibilityIdentifier("terminalToken")
        } header: {
            Text("Access token")
        } footer: {
            VStack(alignment: .leading) {
                if !model.token.isEmpty { Text("Not saved yet.").accessibilityIdentifier("terminalTokenNotSaved") }
                Text("Anyone with this token can use the shell. It is kept in this iPhone's Keychain.")
            }
        }
        Section {
            Button("Save and connect") { Task { await model.save() } }
                .disabled(model.isSaving)
                .accessibilityIdentifier("terminalSave")
            if model.hasEdits {
                Button("Discard changes", role: .destructive) { Task { await model.discardChanges() } }
                    .disabled(model.isSaving)
                    .accessibilityIdentifier("terminalDiscard")
            }
        } footer: {
            if let problem = model.problem {
                Text(problem).foregroundStyle(.red).accessibilityIdentifier("terminalProblem")
            }
        }
    }
}

struct TerminalSettingsView: View {
    /// Owned by the module instance, so a plain property, never `@State`.
    let model: TerminalSetupModel

    var body: some View {
        Form {
            Section {} header: { ScreenTitle("Terminal") }
            TerminalSetupSections(model: model)
        }
        .scrollDismissesKeyboard(.interactively)
        .task { await model.load() }
    }
}

/// Shows the display's view inside a container of its own, as the Browser shows a page's: the model owns the view, so it
/// moves from one built screen to the next with everything on it.
#if os(iOS)
private struct TerminalHost: UIViewRepresentable {
    let display: any TerminalDisplay

    func makeUIView(context: Context) -> UIView { UIView() }

    func updateUIView(_ container: UIView, context: Context) {
        let view = display.hostView
        guard view.superview !== container else { return }
        view.frame = container.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(view)
    }
}
#else
private struct TerminalHost: View {
    let display: any TerminalDisplay
    var body: some View { Text("The terminal runs on iOS.") }
}
#endif

private extension View {
    /// Without autocorrection the keyboard doesn't learn the token either.
    func tokenInput() -> some View {
        #if os(iOS)
        keyboardType(.asciiCapable)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
        #else
        autocorrectionDisabled()
        #endif
    }

    func addressInput() -> some View {
        #if os(iOS)
        keyboardType(.URL)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
        #else
        autocorrectionDisabled()
        #endif
    }
}
