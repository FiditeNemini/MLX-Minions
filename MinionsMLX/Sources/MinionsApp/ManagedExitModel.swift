import Foundation
import MinionsContainer
import MinionsEngine
import MinionsPresentation
import os

// p8-exits slice C (ST-005, D-054): the app side of the managed exit. Settings choose the exit
// app-wide (user, 23 Nov); this keeps the container and the proxy in step with them. The proxy
// is closed (every request refused) whenever a chosen exit isn't carrying traffic: while it
// starts, after it fails, and if it stops later. Never a silent fall back to direct.

enum ExitState: Equatable {
    case off
    case starting(ManagedExitMode)
    case ready(ManagedExitMode, ManagedExitEndpoints)
    case failed(String)

    var isReady: Bool { if case .ready = self { true } else { false } }
}

extension AppModel {
    static let exitLog = Logger(subsystem: "com.willdee.minions", category: "exit")
    static let modelsLog = Logger(subsystem: "com.willdee.minions", category: "models")

    /// Puts the exit setting into effect. Runs after any earlier reconciliation finishes.
    func applyExit(restart: Bool = false) async {
        let previous = exitWorkTask
        let work = Task { @MainActor in
            await previous?.value
            await self.reconcileExit(restart: restart)
        }
        exitWorkTask = work
        await work.value
    }

    /// Stops and starts the managed exit again (Settings ▸ Web ▸ Restart, a new config).
    func restartExit() async { await applyExit(restart: true) }

    private func reconcileExit(restart: Bool) async {
        guard web.chosenExit == .managed, web.enabled else {
            await mlx.exit.stop()
            exitState = .off
            mlx.webFetcher.setExit(web.exit)
            mlx.webFetcher.setOnionExit(nil)
            return
        }
        let mode = web.mode
        // What the running exit was started with: a change of mode, VPN source, region or
        // config restarts it.
        let key = exitKey
        if !restart, case .ready(let running, let endpoints) = exitState, running == mode,
            exitStartedWith == key, await mlx.exit.running?.mode == mode
        {
            mlx.webFetcher.setExit(endpoints.clearnetExit)
            mlx.webFetcher.setOnionExit(endpoints.tor)
            return
        }
        mlx.webFetcher.setExit(.closed)
        mlx.webFetcher.setOnionExit(nil)
        exitState = .starting(mode)
        do {
            let vpn = mode.usesVPN ? try await loadVPN() : nil
            let endpoints = try await mlx.exit.start(mode: mode, vpn: vpn)
            // The setting may have changed while it started; the next reconciliation fixes that.
            mlx.webFetcher.setExit(endpoints.clearnetExit)
            mlx.webFetcher.setOnionExit(endpoints.tor)
            exitState = .ready(mode, endpoints)
            exitStartedWith = key
            Self.exitLog.info("managed exit ready (\(mode.rawValue, privacy: .public))")
        } catch {
            mlx.webFetcher.setExit(.closed)
            mlx.webFetcher.setOnionExit(nil)
            let why = (error as? LocalizedError)?.errorDescription ?? "\(error)"
            exitState = .failed(why)
            Self.exitLog.error("managed exit failed: \(why, privacy: .public)")
        }
    }

    private var exitKey: String {
        guard web.mode.usesVPN else { return web.mode.rawValue }
        return [
            web.mode.rawValue, web.source.rawValue, web.piaRegion?.id ?? "",
            web.wireGuardSummary?.endpoint ?? "",
            web.piaAccountSaved == true ? "account" : "",
        ].joined(separator: "|")
    }

    /// Once a minute while the managed exit is up: if it stopped carrying traffic, close the
    /// proxy and say so. Restarting is the user's choice (no automatic replay of anything).
    func watchExit() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(60))
            guard case .ready = exitState, web.chosenExit == .managed else { continue }
            if await !mlx.exit.check(), exitState.isReady {
                mlx.webFetcher.setExit(.closed)
                mlx.webFetcher.setOnionExit(nil)
                exitState = .failed(
                    "The exit stopped carrying traffic, so web requests are refused. Restart it, or choose Direct."
                )
                Self.exitLog.error("managed exit stopped carrying traffic; proxy closed")
            }
        }
    }

    // MARK: - The WireGuard config (Keychain)

    private func credentialKey() throws -> CredentialKey {
        try CredentialKey(WebSettings.wireGuardCredential)
    }

    /// The chosen VPN source's credentials from the Keychain.
    private func loadVPN() async throws -> VPNCredentials {
        let store = engine.stores.credentials
        switch web.source {
        case .wireGuardFile:
            guard let secret = try await store.secret(for: credentialKey()) else {
                throw ExitServiceError.needsWireGuardConfig
            }
            return .config(try WireGuardConfig(data: secret.bytes))
        case .pia:
            guard let region = web.piaRegion,
                let user = try await store.secret(for: CredentialKey(WebSettings.piaUserCredential)),
                let password = try await store.secret(for: CredentialKey(WebSettings.piaPasswordCredential))
            else { throw ExitServiceError.needsWireGuardConfig }
            return .pia(user: user, password: password, region: region.id)
        }
    }

    // MARK: - The PIA account (Keychain, D-055)

    /// Saves the account the user typed. Returns why it was refused, or nil.
    func savePIAAccount(user: String, password: String) async -> String? {
        let user = user.trimmingCharacters(in: .whitespaces)
        do {
            try PIACredentialError.check(user: user, password: password)
            let store = engine.stores.credentials
            try await store.set(Secret(user), for: CredentialKey(WebSettings.piaUserCredential))
            try await store.set(Secret(password), for: CredentialKey(WebSettings.piaPasswordCredential))
            web.piaAccountSaved = true
            Self.exitLog.info("PIA account saved in the Keychain")
            // A newly saved account may replace a refused one with the same "saved" flag.
            if web.chosenExit == .managed, web.mode.usesVPN, web.source == .pia, !exitState.isReady {
                await restartExit()
            }
            return nil
        } catch {
            return (error as? LocalizedError)?.errorDescription ?? "Couldn't save it: \(error)"
        }
    }

    func removePIAAccount() async {
        let store = engine.stores.credentials
        for name in [WebSettings.piaUserCredential, WebSettings.piaPasswordCredential] {
            if let key = try? CredentialKey(name) { try? await store.remove(key) }
        }
        web.piaAccountSaved = false
    }

    /// PIA's regions (a one-off container run, no credentials). Throws a readable error.
    func loadPIARegions() async throws -> [PIARegion] { try await mlx.exit.piaRegions() }

    /// Checks a wg-quick file, keeps it in the Keychain and shows only its summary. Returns why
    /// it was refused, or nil.
    func importWireGuard(from url: URL) async -> String? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: WireGuardConfig.maximumBytes + 1) ?? Data()
            let config = try WireGuardConfig(data: data)
            try await engine.stores.credentials.set(Secret(bytes: data), for: credentialKey())
            web.wireGuardSummary = config.summary
            Self.exitLog.info("WireGuard config imported (\(config.summary.peers) peer(s))")
            if web.chosenExit == .managed, web.mode.usesVPN { await restartExit() }
            return nil
        } catch let error as WireGuardConfigError {
            return "That isn't a usable WireGuard config: \(error.localizedDescription)."
        } catch {
            return "Couldn't import it: \(error.localizedDescription)"
        }
    }

    func removeWireGuard() async {
        try? await engine.stores.credentials.remove(credentialKey())
        web.wireGuardSummary = nil
        if web.chosenExit == .managed, web.mode.usesVPN { await restartExit() }
    }
}
