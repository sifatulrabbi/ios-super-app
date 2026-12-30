import Foundation
import Testing
import ModuleKit
@testable import TerminalModule

@MainActor struct TerminalConfigurationTests {
    @Test func theSavedSettingsShapeIsPinned() async throws {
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
        for good in ["ws://localhost:8436/v1", "ws://100.101.102.103:8436/v1", "ws://[::1]:8436/v1", "ws://mac:8436/v1", "ws://mac.local/v1", "ws://mac.tail1234.ts.net/v1"] {
            #expect(TerminalInput.serverURL(good) != nil, "\(good)")
        }
        for bad in ["ws://shell.example.com/v1/terminal", "WS://Example.COM", "ws://mac.local.example.com", "ws://1.2.3.4.example.com"] {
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

    @Test func savingNeedsAnAddressAndAToken() async {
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

    @Test func aSaveKeepsBothEmptiesTheFieldAndTellsTheTerminal() async {
        let tokens = MemoryTokenStore()
        var told = 0
        let form = setup(MemorySettingsStorage(), tokens) { told += 1 }
        form.serverURL = testEndpoint.url.absoluteString
        form.token = "secret"

        await form.save()

        #expect(tokens.current == "secret")
        #expect(form.token.isEmpty && form.hasSavedToken && form.problem == nil && told == 1)
    }

    @Test func leavingTheTokenEmptyKeepsTheSavedOne() async {
        let tokens = MemoryTokenStore("old")
        let form = setup(MemorySettingsStorage(), tokens)
        await form.load()
        form.serverURL = "wss://shell.example.com/v1/terminal"

        await form.save()

        #expect(form.problem == nil && tokens.current == "old")
    }

    @Test func aKeychainThatRefusesIsSaidAndNothingElseIsSaved() async {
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
}
