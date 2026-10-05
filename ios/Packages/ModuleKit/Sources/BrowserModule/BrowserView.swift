import SwiftUI

/// The Browser screen: the address bar, the page, and back, forward and reload below it. Everything that must survive a
/// lock is in the model; only whether the address bar has focus starts over.
struct BrowserView: View {
    /// Owned by the module instance, so a plain property, never `@State`.
    @Bindable var model: BrowserScreenModel
    @FocusState private var addressFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            addressBar
            if model.state.isLoading {
                ProgressView(value: model.state.progress)
                    .progressViewStyle(.linear)
                    .accessibilityLabel("Loading")
                    .accessibilityIdentifier("browserProgress")
            }
            ZStack {
                if let page = model.page {
                    WebPageHost(page: page)
                }
                if let failure = model.failure {
                    failureView(failure)
                } else if model.pageUnavailable {
                    Text("The browser isn't available right now.")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("browserUnavailable")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            navigationBar
        }
        .navigationTitle("Browser")
        .inlineTitle()
        .onAppear { model.preparePage() }
        .onDisappear { model.screenDisappeared() }
        .onChange(of: addressFocused) { _, focused in model.addressFocusChanged(focused) }
    }

    private var addressBar: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                TextField("Search or enter address", text: $model.addressDraft)
                    .addressInput()
                    .focused($addressFocused)
                    .onSubmit {
                        model.submitAddress()
                        if !model.refusedAddress { addressFocused = false }
                    }
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Address")
                    .accessibilityIdentifier("browserAddress")
                if addressFocused, !model.addressDraft.isEmpty {
                    Button {
                        model.addressDraft = ""
                    } label: {
                        Label("Clear address", systemImage: "xmark.circle.fill")
                            .labelStyle(.iconOnly)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("browserClearAddress")
                }
                if addressFocused {
                    // The shell bar hides while the keyboard is up, so the keyboard must be easy to put away (ISA-70).
                    Button("Cancel") {
                        model.cancelEditingAddress()
                        addressFocused = false
                    }
                    .accessibilityIdentifier("browserCancel")
                }
            }
            if model.refusedAddress {
                Text("Only web addresses can be opened.")
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("browserRefused")
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
    }

    private func failureView(_ failure: BrowserLoadFailure) -> some View {
        VStack(spacing: 12) {
            Text(failure.message)
                .multilineTextAlignment(.center)
                .accessibilityIdentifier("browserFailure")
            Button("Try again") { model.retry() }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("browserRetry")
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
    }

    private var navigationBar: some View {
        HStack {
            Button { model.goBack() } label: { Label("Back", systemImage: "chevron.backward") }
                .disabled(!model.state.canGoBack)
                .accessibilityIdentifier("browserBack")
            Spacer()
            Button { model.goForward() } label: { Label("Forward", systemImage: "chevron.forward") }
                .disabled(!model.state.canGoForward)
                .accessibilityIdentifier("browserForward")
            Spacer()
            if model.state.isLoading {
                Button { model.stopLoading() } label: { Label("Stop", systemImage: "xmark") }
                    .accessibilityIdentifier("browserStop")
            } else {
                Button { model.reload() } label: { Label("Reload", systemImage: "arrow.clockwise") }
                    .disabled(model.state.url == nil)
                    .accessibilityIdentifier("browserReload")
            }
        }
        .labelStyle(.iconOnly)
        .font(.title3)
        .padding(.horizontal, 24)
        .padding(.vertical, 10)
    }
}

/// Shows the page's web view inside a container of its own. The container is SwiftUI's; the web view is the page's, so
/// closing the page takes it out and lets it go even while SwiftUI still holds the container.
#if os(iOS)
struct WebPageHost: UIViewRepresentable {
    let page: any BrowserPage

    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        container.clipsToBounds = true
        return container
    }

    func updateUIView(_ container: UIView, context: Context) {
        guard let view = page.hostView, view.superview !== container else { return }
        for old in container.subviews { old.removeFromSuperview() }
        view.frame = container.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(view)
    }
}
#else
/// The package also builds for macOS, only to run its tests; the Browser runs on iOS.
struct WebPageHost: View {
    let page: any BrowserPage
    var body: some View { Text("The browser runs on iOS.") }
}
#endif

private extension View {
    func addressInput() -> some View {
        #if os(iOS)
        keyboardType(.webSearch)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .submitLabel(.go)
        #else
        autocorrectionDisabled()
        #endif
    }

    func inlineTitle() -> some View {
        #if os(iOS)
        navigationBarTitleDisplayMode(.inline)
        #else
        self
        #endif
    }
}
