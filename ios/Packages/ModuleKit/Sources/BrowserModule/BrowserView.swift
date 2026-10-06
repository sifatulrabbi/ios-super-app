import SwiftUI
import ModuleKit

/// The Browser screen: the selected tab's page, its home screen (a search field), or the tabs window, with the Browser's
/// buttons in the shell's navigation bar: "i" (the address to copy or edit), Reload or Stop, Tabs, and New Tab. The page
/// runs behind the floating bar, with a progress line on top of it while loading.
///
/// Everything that must survive a lock is in the model, the tabs window and a search being typed included; the "i" sheet
/// closes when the screen goes away (a lock closes sheets on purpose), and the search field's focus starts over.
struct BrowserView: View {
    /// Owned by the module instance, so a plain property, never `@State`.
    @Bindable var model: BrowserScreenModel
    @FocusState private var searchFocused: Bool

    var body: some View {
        content
            .shellBarButtons(barButtons)
            // Back closes the tabs window, goes back a page, then to the tab's home screen, then (at home) to the shell's
            // Home. A right-edge swipe goes forward, from home back to the page.
            .shellBack(canGoBack: model.canGoBack) { model.goBack() }
            .shellForward(canGoForward: model.canGoForward) { model.goForward() }
            .sheet(isPresented: $model.showingInfo) { BrowserInfoSheet(model: model) }
            // Runs again after every unlock: the load happens once per model, and showing the selected tab is safe to repeat.
            .task(id: ObjectIdentifier(model)) {
                await model.load()
                model.preparePage()
            }
            .onDisappear { model.screenDisappeared() }
    }

    @ViewBuilder private var content: some View {
        if model.showingTabs {
            BrowserTabsWindow(model: model)
        } else if model.isAtHome {
            homeScreen
        } else {
            pageScreen
        }
    }

    /// In the tabs window only New Tab (D16); elsewhere "i", Reload or Stop, Tabs and New Tab.
    private var barButtons: [ShellBarButton] {
        let model = model
        let newTab = ShellBarButton(id: "browserNewTab", systemImage: "plus", label: "New Tab", isEnabled: model.canOpenTab) { model.openTab() }
        if model.showingTabs { return [newTab] }
        let count = model.tabs.count
        return [
            ShellBarButton(id: "browserInfo", systemImage: "info.circle", label: "Page address", isEnabled: model.canShowInfo) { model.showInfo() },
            model.showsLoading
                ? ShellBarButton(id: "browserStop", systemImage: "xmark", label: "Stop") { model.stopLoading() }
                : ShellBarButton(id: "browserReload", systemImage: "arrow.clockwise", label: "Reload", isEnabled: model.canReload) { model.reload() },
            ShellBarButton(
                id: "browserTabs", systemImage: "square.on.square", label: "Tabs", isEnabled: model.canShowTabs,
                count: count, accessibilityValue: count == 1 ? "1 tab" : "\(count) tabs"
            ) { model.showTabs() },
            newTab,
        ]
    }

    // MARK: The page

    /// The page fills the screen down to its bottom edge (or the keyboard's top), behind the shell's floating bar. The strip
    /// the bar covers, from the safe area's bottom to the page's, is handed to the page as its bottom cover. It is measured
    /// as the gap between the two frames: a reader that ignores the safe area reads its inset as 0, and the safe area's own
    /// inset also counts a keyboard the page doesn't reach under. The progress line sits at the bottom of the safe area,
    /// right on top of the bar.
    private var pageScreen: some View {
        ZStack(alignment: .bottom) {
            GeometryReader { safe in
                let safeBottom = safe.frame(in: .global).maxY
                GeometryReader { full in
                    if let page = model.page {
                        WebPageHost(page: page, bottomCover: max(0, full.frame(in: .global).maxY - safeBottom))
                    }
                }
                .ignoresSafeArea(.container, edges: .bottom)
            }
            if let failure = model.failure {
                failureView(failure)
            } else if model.loadState == .unreadable {
                message("Your tabs couldn't be opened.", identifier: "browserTabsUnreadable")
            } else if model.pageUnavailable {
                message("The browser isn't available right now.", identifier: "browserUnavailable")
            }
            if model.showsLoading {
                ProgressView(value: model.state.progress)
                    .progressViewStyle(.linear)
                    .accessibilityLabel("Loading")
                    .accessibilityIdentifier("browserProgress")
            }
        }
    }

    private func message(_ text: String, identifier: String) -> some View {
        Text(text)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityIdentifier(identifier)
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

    // MARK: The home screen

    /// A search field and nothing else. Go submits; Cancel (while it has focus) puts the keyboard away and empties it;
    /// dragging the screen puts the keyboard away and keeps what was typed (AUTHORING: text input must let the user
    /// dismiss the keyboard). A new tab asks for its focus (`wantsAddressFocus`).
    private var homeScreen: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    TextField("Search or enter address", text: $model.addressDraft)
                        .addressInput()
                        .focused($searchFocused)
                        .onSubmit {
                            model.submitAddress()
                            // A refused address keeps the keyboard, to be fixed.
                            searchFocused = model.refusedAddress
                        }
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("Search or address")
                        .accessibilityIdentifier("browserSearch")
                    if searchFocused {
                        Button("Cancel") {
                            model.cancelEditingAddress()
                            searchFocused = false
                        }
                        .accessibilityIdentifier("browserSearchCancel")
                    }
                }
                if model.refusedAddress { refusedLine }
            }
            .padding()
            .containerRelativeFrame(.vertical)
        }
        .scrollDismissesKeyboard(.interactively)
        .onChange(of: searchFocused) { _, focused in model.addressFocusChanged(focused) }
        // On appear (a new tab from the page or the tabs window) and on a new tab opened while home already shows.
        .task(id: model.wantsAddressFocus) {
            guard model.wantsAddressFocus else { return }
            model.wantsAddressFocus = false
            searchFocused = true
        }
    }
}

/// "Only web addresses can be opened.", under a field whose address was refused.
private var refusedLine: some View {
    Text("Only web addresses can be opened.")
        .font(.footnote)
        .foregroundStyle(.red)
        .accessibilityIdentifier("browserRefused")
}

/// The "i" sheet: the page's full address, to copy or to edit and open. Go opens what was typed and closes the sheet; a
/// refused address keeps it open with the reason. Done, or dragging the sheet down, closes it and puts the page's address
/// back. The bar is under the sheet, so the sheet carries its own buttons.
struct BrowserInfoSheet: View {
    @Bindable var model: BrowserScreenModel
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Page address")
                    .font(.headline)
                Spacer()
                Button("Done") { dismiss() }
                    .accessibilityIdentifier("browserInfoDone")
            }
            HStack {
                TextField("Search or enter address", text: $model.addressDraft)
                    .addressInput()
                    .focused($focused)
                    .onSubmit {
                        model.submitAddress()
                        if model.refusedAddress { focused = true } else { dismiss() }
                    }
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Address")
                    .accessibilityIdentifier("browserInfoURL")
                if focused, !model.addressDraft.isEmpty {
                    Button {
                        model.addressDraft = ""
                    } label: {
                        Label("Clear address", systemImage: "xmark.circle.fill")
                            .labelStyle(.iconOnly)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("browserInfoClear")
                }
            }
            if model.refusedAddress { refusedLine }
            Button {
                copyAddress()
            } label: {
                Label(copied ? "Copied" : "Copy address", systemImage: copied ? "checkmark" : "doc.on.doc")
            }
            .disabled(model.pageAddress.isEmpty)
            .accessibilityIdentifier("browserInfoCopy")
            Spacer()
        }
        .padding()
        .presentationDetents([.medium])
        .onAppear { model.cancelEditingAddress() }
        .onDisappear { model.cancelEditingAddress() }
        .onChange(of: focused) { _, focused in model.addressFocusChanged(focused) }
    }

    private func copyAddress() {
        #if os(iOS)
        UIPasteboard.general.string = model.pageAddress
        #endif
        copied = true
    }
}

/// The tabs window: a Browser screen in place of the page, not a sheet. Every tab in order, each row its title and full
/// address with a close button at the far end; the selected row has the selected trait. A tap selects the tab and goes
/// back to it. "Close all tabs" asks first. Rows are named by position (`browserTab.0`, `browserTabClose.0`), since UI
/// tests can't know the tabs' IDs. No swipe-to-close and no reordering (D16).
struct BrowserTabsWindow: View {
    let model: BrowserScreenModel
    @State private var confirmingCloseAll = false

    var body: some View {
        List {
            Section {
                ForEach(Array(model.tabs.enumerated()), id: \.element.id) { index, tab in
                    row(tab, at: index)
                }
            } header: {
                ScreenTitle("Tabs")
            } footer: {
                if !model.canOpenTab, model.loadState == .ready {
                    Text("Close a tab to open another.")
                        .accessibilityIdentifier("browserTabLimit")
                }
            }
            Section {
                Button("Close all tabs", role: .destructive) { confirmingCloseAll = true }
                    .accessibilityIdentifier("browserCloseAll")
            }
        }
        .confirmationDialog(closeAllTitle, isPresented: $confirmingCloseAll, titleVisibility: .visible) {
            Button("Close all tabs", role: .destructive) { model.closeAllTabs() }
                .accessibilityIdentifier("browserConfirmCloseAll")
            Button("Cancel", role: .cancel) {}
        }
    }

    private var closeAllTitle: String {
        model.tabs.count == 1 ? "Close 1 tab?" : "Close all \(model.tabs.count) tabs?"
    }

    private func row(_ tab: BrowserTab, at index: Int) -> some View {
        let selected = tab.id == model.selectedTabID
        let address = tab.isAtHome ? nil : (tab.state.url ?? tab.saved.url)
        return HStack {
            Button {
                model.selectTab(id: tab.id)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(tab.displayTitle)
                        .lineLimit(1)
                    if let address {
                        Text(address.absoluteString)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("browserTab.\(index)")
            Button {
                model.closeTab(id: tab.id)
            } label: {
                Label("Close \(tab.displayTitle)", systemImage: "xmark")
                    .labelStyle(.iconOnly)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityIdentifier("browserTabClose.\(index)")
        }
        .listRowBackground(selected ? Color.accentColor.opacity(0.12) : nil)
    }
}

/// Shows the page's web view inside a container of its own. The container is SwiftUI's; the web view is the page's, so
/// closing the page takes it out and lets it go even while SwiftUI still holds the container. The container hands the
/// page its bottom cover on every layout, since the web view's own safe area (which the page subtracts) is settled then.
#if os(iOS)
struct WebPageHost: UIViewRepresentable {
    let page: any BrowserPage
    var bottomCover: CGFloat = 0

    func makeUIView(context: Context) -> PageContainer {
        let container = PageContainer()
        container.clipsToBounds = true
        return container
    }

    func updateUIView(_ container: PageContainer, context: Context) {
        container.page = page
        container.bottomCover = bottomCover
        guard let view = page.hostView, view.superview !== container else { return }
        for old in container.subviews { old.removeFromSuperview() }
        view.frame = container.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(view)
        container.setNeedsLayout()
    }
}

final class PageContainer: UIView {
    weak var page: (any BrowserPage)?
    var bottomCover: CGFloat = 0 {
        didSet { if bottomCover != oldValue { setNeedsLayout() } }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        page?.setBottomCover(bottomCover)
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        setNeedsLayout()
    }
}
#else
/// The package also builds for macOS, only to run its tests; the Browser runs on iOS.
struct WebPageHost: View {
    let page: any BrowserPage
    var bottomCover: CGFloat = 0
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
}
