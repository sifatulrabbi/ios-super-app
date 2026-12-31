import Foundation
import Testing
import ModuleKit
@testable import TerminalModule

@MainActor struct TerminalConfigurationTests {
    @Test(.timeLimit(.minutes(1))) func theSavedSettingsShapeIsPinned() async throws {
        let storage = MemorySettingsStorage()
        let configuration = TerminalConfiguration(settings: ModuleSettings(storage: storage), tokens: MemoryTokenStore())
        try await configuration.save(serverURL: testEndpoint.url, token: "secret")

        let stored = try #require(storage.current)
        #expect(stored.schemaVersion == 1)
        #expect(json(String(decoding: stored.payload, as: UTF8.self)) == ["serverURL": "ws://127.0.0.1:8436/v1/terminal"], "The token is never in the settings")
    }

    @Test func onlyWebSocketAddressesWithAHostAreTaken() {
        for good in ["ws://127.0.0.1:8436/v1/terminal", " wss://shell.example.com/v1/terminal \n", "WSS://host"] {
            #expect(TerminalInput.serverURL(good) != nil, "\(good)")
        }
        for bad in ["", "127.0.0.1:8436", "http://127.0.0.1", "ws://", "ws:///v1", "wss://user:pass@host/v1", "wss://host/#x", "ws://a b"] {
            #expect(TerminalInput.serverURL(bad) == nil, "\(bad)")
        }
    }

    /// iOS doesn't stop these, and the token would cross the internet in the clear.
    @Test func unencryptedAddressesAreTakenOnPrivateNetworksOnly() {
        for good in ["ws://localhost:8436/v1", "ws://127.0.0.1/v1", "ws://10.0.0.7/v1", "ws://172.31.0.1/v1", "ws://192.168.1.5/v1", "ws://169.254.3.4/v1",
                     "ws://100.101.102.103:8436/v1", "ws://[::1]:8436/v1", "ws://[fe80::1]/v1", "ws://[fd7a:115c:a1e0::1]:8436/v1", "ws://mac:8436/v1", "ws://mac.local/v1", "ws://mac.tail1234.ts.net/v1"] {
            #expect(TerminalInput.serverURL(good) != nil, "\(good)")
        }
        for bad in ["ws://shell.example.com/v1/terminal", "WS://Example.COM", "ws://mac.local.example.com", "ws://1.2.3.4.example.com",
                    "ws://8.8.8.8/v1", "ws://134744072/v1", "ws://172.32.0.1/v1", "ws://100.128.0.1/v1", "ws://[2606:4700::1111]/v1", "ws://[::ffff:8.8.8.8]/v1"] {
            #expect(TerminalInput.serverURL(bad) == nil, "\(bad)")
        }
    }

    @Test func aTokenIsVisibleASCII() {
        #expect(TerminalInput.token(" abc-_1 \n") == "abc-_1")
        for bad in ["", "  ", "a b", "a\r\nX-Evil: 1", "tökén"] { #expect(TerminalInput.token(bad) == nil, "\(bad)") }
    }

    private func setup(_ settings: MemorySettingsStorage = MemorySettingsStorage(), _ tokens: MemoryTokenStore, onSaved: @escaping @MainActor () async -> Void = {}) -> TerminalSetupModel {
        TerminalSetupModel(configuration: TerminalConfiguration(settings: ModuleSettings(storage: settings), tokens: tokens), onSaved: onSaved)
    }

    @Test(.timeLimit(.minutes(1))) func savingNeedsAnAddressAndAToken() async {
        let settings = MemorySettingsStorage(), tokens = MemoryTokenStore()
        let form = setup(settings, tokens) { Issue.record("saved") }

        form.serverURL = "http://127.0.0.1"
        form.token = "secret"
        await form.save()
        #expect(form.problem != nil)
        form.serverURL = testEndpoint.url.absoluteString
        form.token = ""
        await form.save()
        #expect(form.problem == "Enter the access token.")
        #expect(settings.current == nil && tokens.current == nil)
    }

    @Test(.timeLimit(.minutes(1))) func aSaveKeepsBothEmptiesTheFieldAndTellsTheTerminal() async {
        let tokens = MemoryTokenStore()
        var told = 0
        let form = setup(MemorySettingsStorage(), tokens) { told += 1 }
        form.serverURL = testEndpoint.url.absoluteString
        form.token = "secret"

        await form.save()

        #expect(tokens.current == TerminalToken("secret", for: testEndpoint.url))
        #expect(form.token.isEmpty && form.hasSavedToken && form.problem == nil && told == 1)
    }

    @Test(.timeLimit(.minutes(1))) func leavingTheTokenEmptyKeepsTheSavedOneForTheSameServer() async {
        let old = TerminalToken("old", for: URL(string: "wss://shell.example.com/v1/terminal")!)
        let tokens = MemoryTokenStore(old)
        let form = setup(MemorySettingsStorage(), tokens)
        await form.load()
        for address in ["wss://shell.example.com/v1/terminal", "wss://Shell.example.com:443/v2"] {
            form.serverURL = address
            await form.save()
            #expect(form.problem == nil && tokens.current == old && form.hasSavedToken, "\(address)")
        }
    }

    @Test(.timeLimit(.minutes(1))) func aKeychainThatRefusesIsSaidAndNothingElseIsSaved() async {
        let settings = MemorySettingsStorage(), tokens = MemoryTokenStore()
        tokens.setFails(true)
        let form = setup(settings, tokens) { Issue.record("saved") }
        form.serverURL = testEndpoint.url.absoluteString
        form.token = "secret"

        await form.save()

        #expect(form.problem == "Could not save. Try again.")
        #expect(form.token == "secret", "What was typed is kept")
        #expect(settings.current == nil)
    }

    /// `URLSession` decodes the host before it connects, so an encoded dot reaches a public name with the token in the clear.
    @Test func aPercentEncodedHostIsNotTakenUnencrypted() {
        for bad in ["ws://evil%2Ecom", "ws://shell%2Eexample%2Ecom:8436/v1/terminal", "ws://evil.com%23.local"] {
            #expect(TerminalInput.serverURL(bad) == nil, "\(bad)")
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["wss://elsewhere.example/v1/terminal", "ws://127.0.0.1:9999/v1/terminal", "wss://127.0.0.1:8436/v1/terminal"])
    func theSavedTokenIsNotSentToAnotherServer(_ address: String) async throws {
        let settings = MemorySettingsStorage(), tokens = MemoryTokenStore()
        let form = setup(settings, tokens)
        form.serverURL = testEndpoint.url.absoluteString
        form.token = "old"
        await form.save()

        form.serverURL = address
        await form.save()

        let saved = try await TerminalConfiguration(settings: ModuleSettings(storage: settings), tokens: tokens).load()
        #expect(saved.endpoint == TerminalEndpoint(url: testEndpoint.url, token: "old"), "Nothing changed")
        #expect(form.problem != nil && form.serverURL == address, "The form asks for a token and keeps what was typed")
        #expect(!form.hasSavedToken, "The field doesn't say a token is saved for this address")
        form.token = "new"
        await form.save()
        #expect(form.problem == nil && tokens.current == TerminalToken("new", for: URL(string: address)!))
    }

    /// The token is saved first, then the address fails: the old server must not get the new one's token.
    @Test(.timeLimit(.minutes(1))) func aSaveThatFailsHalfwayPairsNoTokenWithAnotherServer() async throws {
        let settings = FailingSettingsStorage(), tokens = MemoryTokenStore(testToken)
        let configuration = TerminalConfiguration(settings: ModuleSettings(storage: settings), tokens: tokens)
        try await configuration.save(serverURL: testEndpoint.url, token: nil)
        let form = TerminalSetupModel(configuration: configuration) {}
        await form.load()
        let other = URL(string: "wss://other.example/v1/terminal")!
        form.serverURL = other.absoluteString
        form.token = "other-token"
        settings.setFails(true)

        await form.save()

        #expect(form.problem == "Could not save. Try again.")
        #expect(try await configuration.load().endpoint == nil)
        settings.setFails(false)
        await form.save()
        #expect(try await configuration.load().endpoint == TerminalEndpoint(url: other, token: "other-token"))
    }

    /// After a Clear Data that removed the address but not the token.
    @Test(.timeLimit(.minutes(1))) func aTokenLeftWithoutItsAddressGoesToItsOwnServerOnly() async throws {
        let configuration = TerminalConfiguration(settings: ModuleSettings(storage: MemorySettingsStorage()), tokens: MemoryTokenStore(testToken))
        let form = TerminalSetupModel(configuration: configuration) {}
        await form.load()
        #expect(form.serverURL.isEmpty && !form.hasSavedToken)

        form.serverURL = "wss://other.example/v1/terminal"
        await form.save()

        #expect(form.problem != nil)
        #expect(try await configuration.load().endpoint == nil)
        // Whatever saved the address, the token doesn't follow it.
        try await configuration.save(serverURL: URL(string: "wss://other.example/v1/terminal")!, token: nil)
        #expect(try await configuration.load().endpoint == nil)
    }

    @Test(.timeLimit(.minutes(1))) func theFormSaysWhatIsNotSavedAndCanDiscardIt() async {
        let form = setup(MemorySettingsStorage(), MemoryTokenStore())
        #expect(!form.hasEdits)
        form.serverURL = testEndpoint.url.absoluteString
        form.token = "secret"
        #expect(form.hasEdits && form.hasEditedURL)
        await form.save()
        #expect(!form.hasEdits)

        form.token = "typed"
        #expect(form.hasEdits && !form.hasEditedURL)
        form.serverURL = "wss://abandoned.example"
        #expect(form.hasEditedURL && form.savedURL == testEndpoint.url.absoluteString)
        await form.discardChanges()

        #expect(!form.hasEdits && form.token.isEmpty && form.hasSavedToken)
        #expect(form.serverURL == testEndpoint.url.absoluteString)
    }

    /// The first read failed, so the form never showed what is saved: what is typed into it stays through the next read.
    @Test(.timeLimit(.minutes(1))) func whatIsTypedAfterAFailedReadSurvivesTheNextOne() async throws {
        let settings = MemorySettingsStorage(), tokens = MemoryTokenStore(testToken)
        try await TerminalConfiguration(settings: ModuleSettings(storage: settings), tokens: tokens).save(serverURL: testEndpoint.url, token: nil)
        let form = setup(settings, tokens)
        tokens.setFails(true)
        await form.load()
        #expect(form.problem != nil)
        form.serverURL = "wss://typed.example/v1/terminal"
        form.token = "typed"

        tokens.setFails(false)
        await form.load()

        #expect(form.serverURL == "wss://typed.example/v1/terminal")
        #expect(form.token == "typed")
        #expect(form.savedURL == testEndpoint.url.absoluteString)
    }

    @Test(.timeLimit(.minutes(1))) func aReadThatSucceedsTakesBackTheFailedOnesProblem() async throws {
        let settings = MemorySettingsStorage(), tokens = MemoryTokenStore(testToken)
        try await TerminalConfiguration(settings: ModuleSettings(storage: settings), tokens: tokens).save(serverURL: testEndpoint.url, token: nil)
        let form = setup(settings, tokens)
        await form.load()
        form.token = "typed"
        tokens.setFails(true)
        await form.load()
        #expect(form.problem != nil)

        tokens.setFails(false)
        await form.load()

        #expect(form.token == "typed")
        #expect(form.problem == nil)
    }
}
