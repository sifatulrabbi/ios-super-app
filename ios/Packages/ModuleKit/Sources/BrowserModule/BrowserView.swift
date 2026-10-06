import SwiftUI
import ModuleKit

/// The Browser screen: the address bar, the selected tab's page, and back, forward, reload and the tab switcher below it.
/// Everything that must survive a lock is in the model; only whether the address bar has focus and whether the switcher
/// shows start over (a lock closes sheets on purpose).
struct BrowserView: View {
    /// Owned by the module instance, so a plain property, never `@State`.
    @Bindable var model: BrowserScreenModel
    @FocusState private var addressFocused: Bool
    @State private var showingTabs = false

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
                } else if model.loadState == .unreadable {
                    Text("Your tabs couldn't be opened.")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("browserTabsUnreadable")
                } else if model.pageUnavailable {
                    Text("The browser isn't available right now.")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("browserUnavailable")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            navigationBar
        }
        // The shell's Back and a left-edge swipe go back a page; at the first page, Back goes to the shell's Home. A
        // right-edge swipe goes forward.
        .shellBack(canGoBack: model.state.canGoBack) { model.goBack() }
        .shellForward(canGoForward: model.state.canGoForward) { model.goForward() }
        .sheet(isPresented: $showingTabs, onDismiss: focusAddressIfAsked) {
            BrowserTabSwitcher(model: model) { showingTabs = false }
        }
        // A new tab asks for the address bar. From the switcher the focus waits for the sheet to go (`onDismiss`).
        .onChange(of: model.wantsAddressFocus) { _, wants in
            if wants, !showingTabs { focusAddressIfAsked() }
        }
        // Runs again after every unlock: the load happens once per model, and showing the selected tab is safe to repeat.
        .task(id: ObjectIdentifier(model)) {
            await model.load()
            model.preparePage()
        }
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

    private func focusAddressIfAsked() {
        guard model.wantsAddressFocus else { return }
        model.wantsAddressFocus = false
        addressFocused = true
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
            Spacer()
            Button { showingTabs = true } label: {
                Label("Tabs", systemImage: "square.on.square")
                    .overlay(alignment: .bottomTrailing) {
                        Text("\(model.tabs.count)")
                            .font(.caption2.bold())
                            .offset(x: 6, y: 6)
                    }
            }
            .disabled(model.loadState != .ready)
            .accessibilityValue(model.tabs.count == 1 ? "1 tab" : "\(model.tabs.count) tabs")
            .accessibilityIdentifier("browserTabs")
        }
        .labelStyle(.iconOnly)
        .font(.title3)
        .padding(.horizontal, 24)
        .padding(.vertical, 10)
    }
}

/// The tab switcher: every tab in order, the selected one checked. A tap selects a tab and closes the switcher; each row
/// has a close button and swipes to close. Rows are named by position (`browserTab.0`, `browserTabClose.0`), since UI tests
/// can't know the tabs' IDs.
struct BrowserTabSwitcher: View {
    let model: BrowserScreenModel
    let done: () -> Void

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(Array(model.tabs.enumerated()), id: \.element.id) { index, tab in
                        row(tab, at: index)
                    }
                    .onDelete { offsets in
                        for id in offsets.map({ model.tabs[$0].id }) { model.closeTab(id: id) }
                    }
                } footer: {
                    if !model.canOpenTab, model.loadState == .ready {
                        Text("Close a tab to open another.")
                            .accessibilityIdentifier("browserTabLimit")
                    }
                }
            }
            .navigationTitle("Tabs")
            .inlineTitle()
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        model.openTab()
                        done()
                    } label: {
                        Label("New Tab", systemImage: "plus")
                    }
                    .disabled(!model.canOpenTab)
                    .accessibilityIdentifier("browserNewTab")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: done)
                        .accessibilityIdentifier("browserTabsDone")
                }
            }
        }
    }

    private func row(_ tab: BrowserTab, at index: Int) -> some View {
        let selected = tab.id == model.selectedTabID
        return HStack {
            Button {
                model.selectTab(id: tab.id)
                done()
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(tab.displayTitle)
                            .lineLimit(1)
                        if let host = tab.state.url?.host(), !host.isEmpty {
                            Text(host)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer()
                    if selected {
                        Image(systemName: "checkmark")
                            .foregroundStyle(.tint)
                            .accessibilityHidden(true)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("browserTab.\(index)")
            Button {
                model.closeTab(id: tab.id)
            } label: {
                Label("Close \(tab.displayTitle)", systemImage: "xmark.circle.fill")
                    .labelStyle(.iconOnly)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityIdentifier("browserTabClose.\(index)")
        }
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
