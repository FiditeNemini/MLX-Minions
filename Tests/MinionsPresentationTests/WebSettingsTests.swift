import Foundation
import MinionsEngine
import Testing

@testable import MinionsPresentation

// p6-settings (ST-004, D-031, D-033): the app-wide web switch and the search choice, kept across
// launches. Off by default; a stored value that cannot be read falls back to off and DuckDuckGo.

@Suite struct WebSettingsTests {
    @Test func offAndDuckDuckGoByDefault() {
        let settings = WebSettings()
        #expect(!settings.enabled)
        #expect(settings.search == .duckDuckGo)
    }

    @Test func roundTripsThroughStorage() throws {
        for search in [WebSettings.Search.duckDuckGo, .managedSearXNG, .ownSearXNG("http://127.0.0.1:8888")] {
            let settings = WebSettings(enabled: true, search: search)
            #expect(WebSettings(stored: settings.stored) == settings)
        }
    }

    @Test func unreadableStorageFallsBackToTheDefault() {
        #expect(WebSettings(stored: nil) == WebSettings())
        #expect(WebSettings(stored: Data("not json".utf8)) == WebSettings())
        #expect(
            WebSettings(stored: Data(#"{"enabled":true,"search":{"kind":"martian"}}"#.utf8)) == WebSettings()
        )
    }

    @Test func choicesHaveNamesAndSayWhatTheyDo() {
        #expect(
            WebSettings.SearchKind.allCases.map(\.title) == [
                "DuckDuckGo", "MLX-Minions SearXNG", "Your SearXNG",
            ]
        )
        #expect(WebSettings.Search.ownSearXNG("x").kind == .ownSearXNG)
        #expect(WebSettings.SearchKind.managedSearXNG.detail.contains("127.0.0.1"))
    }

    @Test func switchingKindKeepsTheLastAddressTyped() {
        var settings = WebSettings(enabled: false, search: .ownSearXNG("http://10.0.0.5:8080"))
        settings.setKind(.duckDuckGo)
        #expect(settings.search == .duckDuckGo)
        #expect(settings.lastAddress == "http://10.0.0.5:8080")
        settings.setKind(.ownSearXNG)
        #expect(settings.search == .ownSearXNG("http://10.0.0.5:8080"))
    }
}

// p8-exits (ST-005, D-050).
@Suite struct WebExitSettingsTests {
    @Test func olderSettingsDecodeWithADirectExit() throws {
        let old = Data(#"{"enabled":true,"search":{"duckDuckGo":{}},"lastAddress":""}"#.utf8)
        let decoded = WebSettings(stored: old)
        #expect(decoded.enabled)
        #expect(decoded.exit == .direct)
    }

    @Test func aValidAddressIsAVPNExitAndSearXNGStepsAside() {
        var settings = WebSettings(enabled: true, search: .managedSearXNG)
        settings.exitSocks = "127.0.0.1:1080"
        #expect(settings.exit == .vpn(SocksEndpoint("127.0.0.1:1080")!))
        #expect(settings.effectiveSearch == .duckDuckGo)
        #expect(WebSettings(stored: settings.stored) == settings)
        // D-054: a chosen exit with an unreadable address is closed, never direct.
        settings.exitSocks = "not an address"
        #expect(settings.exit == .closed)
        #expect(settings.effectiveSearch == .duckDuckGo)
    }

    // p8-exits slice C (D-054).
    @Test func theManagedExitIsClosedUntilTheAppOpensItAndTorOnlyKeepsSearch() {
        var settings = WebSettings(enabled: true, search: .managedSearXNG)
        settings.exitSocks = "127.0.0.1:1080"
        settings.exitKind = .managed
        #expect(settings.mode == .vpn)
        #expect(settings.exit == .closed)
        #expect(settings.effectiveSearch == .duckDuckGo)
        settings.managedMode = .tor
        #expect(settings.routesThroughVPN == false)
        #expect(settings.effectiveSearch == .managedSearXNG)
        settings.exitKind = .direct
        #expect(settings.exit == .direct)
        settings.wireGuardSummary = .init(
            endpoint: "vpn.example:51820",
            addresses: ["10.0.0.2/32"],
            peers: 1,
            ignoredKeys: []
        )
        #expect(WebSettings(stored: settings.stored) == settings)
    }

    // D-055.
    @Test func aVPNSourceIsConfiguredOnlyWithWhatItNeeds() {
        var settings = WebSettings(enabled: true)
        #expect(settings.source == .wireGuardFile)
        #expect(!settings.vpnIsConfigured)
        settings.wireGuardSummary = .init(
            endpoint: "e:1",
            addresses: ["10.0.0.2/32"],
            peers: 1,
            ignoredKeys: []
        )
        #expect(settings.vpnIsConfigured)
        settings.vpnSource = .pia
        #expect(!settings.vpnIsConfigured)
        settings.piaAccountSaved = true
        #expect(!settings.vpnIsConfigured)
        settings.piaRegion = PIARegion(id: "nz", country: "NZ", name: "New Zealand")
        #expect(settings.vpnIsConfigured)
        #expect(WebSettings(stored: settings.stored) == settings)
    }
}
