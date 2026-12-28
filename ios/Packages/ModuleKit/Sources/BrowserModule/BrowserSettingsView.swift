import Observation
import SwiftUI
import ModuleKit

/// Settings > Browser. Its state is the saved setting and the module's live connection.
@MainActor @Observable final class BrowserSettingsModel {
    private let settings: ModuleSettings
    let connection: BrowserConnection
    private(set) var value = BrowserSettings.defaultValue
    private(set) var problem: String?

    init(settings: ModuleSettings, connection: BrowserConnection) {
        self.settings = settings
        self.connection = connection
    }

    func load() async {
        connection.check()
        do {
            value = try await settings.value(BrowserSettings.self)
            problem = nil
        } catch {
            problem = "Could not read Browser settings."
        }
    }

    /// The running module hears the save and switches.
    func setVPN(_ on: Bool) async {
        do {
            value = try await settings.update(BrowserSettings.self) { $0.vpnEnabled = on }
            problem = nil
        } catch {
            problem = "Could not save Browser settings."
        }
    }

    var status: String {
        switch connection.state {
        case .direct: "Off"
        case .connecting: "Connecting…"
        case .vpn: "Connected"
        case .failed(.notAllowed): "Not available for this account"
        case .failed(.unavailable): "Unavailable"
        }
    }

    var region: String? {
        if case let .vpn(region) = connection.state, !region.isEmpty { return region }
        return nil
    }
}

struct BrowserSettingsView: View {
    @State var model: BrowserSettingsModel

    var body: some View {
        Form {
            Section {} header: { ScreenTitle("Browser") }
            Section {
                Toggle("VPN", isOn: Binding(get: { model.value.vpnEnabled }, set: { on in Task { await model.setVPN(on) } }))
                    .accessibilityIdentifier("browserSettingsVPN")
                LabeledContent("Status", value: model.status)
                    .accessibilityIdentifier("browserSettingsVPNStatus")
                if let region = model.region {
                    LabeledContent("Region", value: region)
                        .accessibilityIdentifier("browserSettingsVPNRegion")
                }
            } footer: {
                Text("Sends the Browser's pages through a VPN; the rest of the app is not affected. VPN browsing keeps its own logins, and switching reloads your open tabs. While it's on, pages that can't reach the VPN don't load. Some sites are slower or missing features.")
            }
            if let problem = model.problem {
                Text(problem).foregroundStyle(.red).accessibilityIdentifier("browserSettingsProblem")
            }
        }
        .task { await model.load() }
    }
}
