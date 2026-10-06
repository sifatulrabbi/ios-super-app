import SwiftUI

/// One of a module's buttons in the shell's navigation bar: an icon only, with a label for VoiceOver.
///
/// Equality ignores `action`, because closures can't be compared; the shell takes a new value only when something it draws
/// changed. So an action must call the model and capture nothing that changes: anything that changes is a field here, or
/// is read from the model when the action runs.
public struct ShellBarButton: Identifiable, Equatable {
    /// The accessibility identifier, unique on the screen (`notesNew`).
    public let id: String
    /// An SF Symbol.
    public let systemImage: String
    /// What VoiceOver says.
    public let label: String
    /// A disabled button shows dimmed and does nothing.
    public var isEnabled: Bool
    /// A small number on the icon (the Browser's tab count); nil shows none.
    public var count: Int?
    /// What VoiceOver says after the label ("3 tabs"); nil says nothing more.
    public var accessibilityValue: String?
    public let action: @MainActor () -> Void

    public init(
        id: String,
        systemImage: String,
        label: String,
        isEnabled: Bool = true,
        count: Int? = nil,
        accessibilityValue: String? = nil,
        action: @escaping @MainActor () -> Void
    ) {
        self.id = id
        self.systemImage = systemImage
        self.label = label
        self.isEnabled = isEnabled
        self.count = count
        self.accessibilityValue = accessibilityValue
        self.action = action
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.systemImage == rhs.systemImage && lhs.label == rhs.label && lhs.isEnabled == rhs.isEnabled
            && lhs.count == rhs.count && lhs.accessibilityValue == rhs.accessibilityValue
    }
}

/// What a screen does for the shell's Back (the bar's button and a left-edge swipe) or forward (a right-edge swipe).
/// Equality ignores `perform`, like `ShellBarButton`'s.
public struct ShellNavigationHandler: Equatable {
    public let isEnabled: Bool
    public let perform: @MainActor () -> Void

    public init(isEnabled: Bool, perform: @escaping @MainActor () -> Void) {
        self.isEnabled = isEnabled
        self.perform = perform
    }

    /// Runs `perform` when enabled. Returns whether it ran.
    @MainActor @discardableResult
    public func performIfEnabled() -> Bool {
        guard isEnabled else { return false }
        perform()
        return true
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.isEnabled == rhs.isEnabled }
}

/// Everything the screen on show hands the shell's navigation bar. Set through the view modifiers below; each sets one
/// field, so a parent view can set the buttons while a child sets Back.
public struct ShellControls: Equatable {
    /// The bar has room for this many module buttons; more are never shown.
    public static let maxButtons = 4

    /// Empty means "not set".
    public var buttons: [ShellBarButton] = []
    /// nil means "not set": at a module's root, Back goes to the shell's Home.
    public var back: ShellNavigationHandler?
    /// nil means "not set": a right-edge swipe does nothing.
    public var forward: ShellNavigationHandler?
    /// The screen these controls came from. The shell sets it around each screen; a module never does. Equality sees it,
    /// so a new screen whose buttons look the same as the old screen's is still a change, and its own actions arrive.
    public var owner: AnyHashable?

    public init() {}

    /// The buttons the bar shows.
    public var visibleButtons: [ShellBarButton] { Array(buttons.prefix(Self.maxButtons)) }

    /// Takes every field `other` sets; fields it leaves unset keep their value. A value from a whole screen (one with an
    /// `owner`) replaces everything instead: while one screen slides out and another in, both are on screen, and their
    /// controls must never mix.
    public mutating func merge(_ other: ShellControls) {
        if other.owner != nil {
            self = other
            return
        }
        if !other.buttons.isEmpty { buttons = other.buttons }
        if let back = other.back { self.back = back }
        if let forward = other.forward { self.forward = forward }
    }
}

/// A screen's title, for the shell's screens and a module's settings screen: the first thing in the scrolling content
/// (the first section's header in a `Form` or `List`), so it scrolls away with it. There is no fixed header.
public struct ScreenTitle: View {
    let text: String
    public init(_ text: String) { self.text = text }

    public var body: some View {
        Text(text)
            .font(.largeTitle.bold())
            // `Color.primary`, not `.primary`: in a section header `.primary` means the header's own grey.
            .foregroundStyle(Color.primary)
            .textCase(nil)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("screenTitle")
    }
}

/// How the controls travel from the screen up to the shell.
public struct ShellControlsKey: PreferenceKey {
    public static var defaultValue: ShellControls { ShellControls() }
    public static func reduce(value: inout ShellControls, nextValue: () -> ShellControls) { value.merge(nextValue()) }
}

public extension View {
    /// The screen's own buttons in the shell's navigation bar, at most `ShellControls.maxButtons`. They show while this view
    /// is on screen and leave with it; set them on each sub-screen (Notes' list and editor set different ones). When a view
    /// and one inside it both set buttons, the outer one wins.
    func shellBarButtons(_ buttons: [ShellBarButton]) -> some View {
        transformPreference(ShellControlsKey.self) { $0.buttons = buttons }
    }

    /// What the shell's Back does on this screen while `canGoBack`: go back inside the module (the editor to the list, say).
    /// The action moves the screen itself. When it can't go back (the module's root), the shell's Back goes Home.
    func shellBack(canGoBack: Bool, perform: @escaping @MainActor () -> Void) -> some View {
        transformPreference(ShellControlsKey.self) { $0.back = ShellNavigationHandler(isEnabled: canGoBack, perform: perform) }
    }

    /// What a right-edge swipe does on this screen while `canGoForward`.
    func shellForward(canGoForward: Bool, perform: @escaping @MainActor () -> Void) -> some View {
        transformPreference(ShellControlsKey.self) { $0.forward = ShellNavigationHandler(isEnabled: canGoForward, perform: perform) }
    }
}
