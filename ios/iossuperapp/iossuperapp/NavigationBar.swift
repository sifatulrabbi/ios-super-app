import SwiftUI
import ModuleKit

/// The shell's one navigation bar (ISA-86): a floating glass pill, icons only. The open screen's own buttons on the left,
/// a thin divider, then Back, Home and Recents, and last the button that shrinks the bar to one round button in the
/// bottom-right corner (which expands it again). It floats a little above the home-indicator area, or above the keyboard
/// while one is up, and screens run to the bottom behind it.
struct NavigationBar: View {
    enum Selected { case home, recents, none }

    /// The screen's buttons, already cut to `ShellControls.maxButtons`.
    let moduleButtons: [ShellBarButton]
    let canGoBack: Bool
    let selected: Selected
    @Binding var isCollapsed: Bool
    let onBack: () -> Void
    let onHome: () -> Void
    let onRecents: () -> Void

    /// Each button's square (Sifatul's choice).
    static let buttonSize: CGFloat = 40
    /// The space between the bar and the home-indicator area or the keyboard, so a tap never lands on iOS's own home
    /// gesture (Sifatul's choice).
    static let gap: CGFloat = 8
    /// The shrunk button's distance from the right edge of the screen.
    static let sideInset: CGFloat = 16

    var body: some View {
        Group {
            if isCollapsed {
                barButton(systemImage: "arrow.up.left.and.arrow.down.right", label: "Expand navigation bar", identifier: "shellBarExpand") {
                    isCollapsed = false
                }
                .padding(4)
                .glassEffect(.regular, in: .circle)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.trailing, Self.sideInset)
            } else {
                // Roomy spacing when the row fits; tighter when it doesn't (a full row on a narrow iPhone).
                ViewThatFits(in: .horizontal) {
                    row(spacing: 14)
                    row(spacing: 6)
                }
                .padding(4)
                .glassEffect(.regular, in: .capsule)
                // The pill as one element, so a UI test can measure its edges.
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("shellNavigationBar")
                .frame(maxWidth: .infinity)
            }
        }
        .padding(.bottom, Self.gap)
    }

    private func row(spacing: CGFloat) -> some View {
        HStack(spacing: spacing) {
            ForEach(moduleButtons) { button in
                barButton(
                    systemImage: button.systemImage, label: button.label, identifier: button.id, isEnabled: button.isEnabled,
                    count: button.count, value: button.accessibilityValue, action: button.action
                )
            }
            if !moduleButtons.isEmpty {
                Divider().frame(height: 24).padding(.horizontal, 4)
            }
            // Android's three system buttons (Sifatul): a triangle for Back, a circle for Home, a square for Recents.
            barButton(systemImage: "arrowtriangle.backward", label: "Back", identifier: "shellBack", isEnabled: canGoBack, action: onBack)
            barButton(systemImage: "circle", label: "Home", identifier: "shellHome", selected: selected == .home, action: onHome)
            barButton(systemImage: "square", label: "Recents", identifier: "shellRecents", selected: selected == .recents, action: onRecents)
            barButton(systemImage: "arrow.down.right.and.arrow.up.left", label: "Shrink navigation bar", identifier: "shellBarCollapse") {
                isCollapsed = true
            }
        }
    }

    private func barButton(
        systemImage: String, label: String, identifier: String, isEnabled: Bool = true, selected: Bool = false,
        count: Int? = nil, value: String? = nil, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.title3)
                .frame(minWidth: Self.buttonSize, minHeight: Self.buttonSize)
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
