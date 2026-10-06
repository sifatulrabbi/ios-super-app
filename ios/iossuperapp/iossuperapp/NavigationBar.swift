import SwiftUI
import ModuleKit

/// The shell's one navigation bar (ISA-86): icons only, the open screen's own buttons on the left, a thin divider, then
/// Back, Home and Recents. It sits below the screen, never over it (ISA-70), and its material reaches into the
/// home-indicator area.
struct NavigationBar: View {
    enum Selected { case home, recents, none }

    /// The screen's buttons, already cut to `ShellControls.maxButtons`.
    let moduleButtons: [ShellBarButton]
    let canGoBack: Bool
    let selected: Selected
    let onBack: () -> Void
    let onHome: () -> Void
    let onRecents: () -> Void

    static let height: CGFloat = 44

    var body: some View {
        HStack(spacing: 6) {
            ForEach(moduleButtons) { button in
                barButton(
                    systemImage: button.systemImage, label: button.label, identifier: button.id, isEnabled: button.isEnabled,
                    count: button.count, value: button.accessibilityValue, action: button.action
                )
            }
            if !moduleButtons.isEmpty {
                Divider().frame(height: 24).padding(.horizontal, 4)
            }
            barButton(systemImage: "chevron.backward", label: "Back", identifier: "shellBack", isEnabled: canGoBack, action: onBack)
            barButton(systemImage: "house", label: "Home", identifier: "shellHome", selected: selected == .home, action: onHome)
            barButton(systemImage: "clock", label: "Recents", identifier: "shellRecents", selected: selected == .recents, action: onRecents)
        }
        .frame(maxWidth: .infinity)
        .frame(height: Self.height)
        .background(.bar)
    }

    private func barButton(
        systemImage: String, label: String, identifier: String, isEnabled: Bool = true, selected: Bool = false,
        count: Int? = nil, value: String? = nil, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.title3)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
                .overlay(alignment: .topTrailing) {
                    if let count {
                        Text(count > 99 ? "99+" : "\(count)")
                            .font(.caption2.bold().monospacedDigit())
                            .padding(.top, 4)
                            .accessibilityHidden(true)
                    }
                }
        }
        .buttonStyle(.plain)
        // The accent colour says which shell screen is showing; VoiceOver hears it as "Selected". A disabled button is
        // dimmed here rather than left to the button style, so every button dims the same way.
        .foregroundStyle(selected ? Color.accentColor : Color.primary)
        .opacity(isEnabled ? 1 : 0.3)
        .disabled(!isEnabled)
        .accessibilityLabel(label)
        .accessibilityValue(value ?? "")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(identifier)
    }
}

/// A row in a shell list that opens another shell screen, in place of a `NavigationLink` (there is no navigation stack).
struct ShellLinkRow: View {
    let title: String
    let identifier: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack {
                // `Color.primary`: inside a button `.primary` takes the button's tint, and these rows read as plain rows.
                Text(title).foregroundStyle(Color.primary)
                Spacer()
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .accessibilityLabel(title)
        .accessibilityIdentifier(identifier)
    }
}
