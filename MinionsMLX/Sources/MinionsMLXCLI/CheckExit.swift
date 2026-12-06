import ArgumentParser
import Foundation
import MinionsContainer
import MinionsEngine
import MinionsWeb

/// Starts the managed exit (D-054) the way the app does, times it, proves each client carries
/// traffic, and stops it. VPN modes take a wg-quick file (read here, passed to the container
/// through the CLI's environment). Exits non-zero if any check fails.
struct CheckExit: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "check-exit",
        abstract: "Start the managed exit container, check it carries traffic, and stop it."
    )

    @Option(help: "vpn, tor, vpnAndTor or torOverVPN.")
    var mode: String = "tor"

    @Option(help: "A wg-quick file for the VPN modes.")
    var wireguard: String?

    @Option(help: "A PIA region id for the VPN modes; the account comes from PIA_USER and PIA_PASS.")
    var piaRegion: String?

    @Flag(help: "Only list PIA's WireGuard regions (no account needed), then stop.")
    var piaRegions = false

    @Option(
        help: "With Tor: fetch this onion URL through the onion guard and print what the model would see."
    )
    var onionURL: String?

    @Option(help: "Repeat each probe this many times and report timings.")
    var repeats: Int = 3

    func run() async throws {
        guard let mode = ManagedExitMode(rawValue: mode) else {
            throw ValidationError("--mode: vpn, tor, vpnAndTor or torOverVPN")
        }
        let service = ExitService { socks, isTor in
            isTor ? await EgressProxy.probeTor(socks) : await EgressProxy.probe(socks)
        }
        if piaRegions {
            let regions = try await service.piaRegions()
            for region in regions { print("\(region.id)\t\(region.country)\t\(region.name)") }
            print("ok   \(regions.count) PIA regions")
            return
        }
        var vpn: VPNCredentials?
        if let wireguard {
            let data = try Data(contentsOf: URL(fileURLWithPath: wireguard))
            let config = try WireGuardConfig(data: data)
            print("WireGuard: \(config.summary)")
            vpn = .config(config)
        } else if let piaRegion {
            let env = ProcessInfo.processInfo.environment
            guard let user = env["PIA_USER"], let password = env["PIA_PASS"] else {
                throw ValidationError("--pia-region needs PIA_USER and PIA_PASS in the environment")
            }
            try PIACredentialError.check(user: user, password: password)
            vpn = .pia(user: Secret(user), password: Secret(password), region: piaRegion)
            print("PIA: region \(piaRegion)")
        }
        FileHandle.standardError.write(Data("starting the managed exit (\(mode.containerMode))\n".utf8))
        let clock = ContinuousClock()
        let started = clock.now
        var passed = true
        do {
            let endpoints = try await service.start(mode: mode, vpn: vpn)
            print(
                "ok   ready in \(Self.seconds(clock.now - started)) — vpn \(endpoints.vpn?.description ?? "-"), tor \(endpoints.tor?.description ?? "-")"
            )
            for (label, socks, isTor) in [("vpn", endpoints.vpn, false), ("tor", endpoints.tor, true)] {
                guard let socks else { continue }
                var times: [String] = []
                for _ in 0..<max(1, repeats) {
                    let t = clock.now
                    let ok = isTor ? await EgressProxy.probeTor(socks) : await EgressProxy.probe(socks)
                    passed = passed && ok
                    times.append(ok ? Self.seconds(clock.now - t) : "FAIL")
                }
                print(
                    "\(times.contains("FAIL") ? "FAIL" : "ok  ") \(label) probe: \(times.joined(separator: ", "))"
                )
            }
            if let onionURL, let tor = endpoints.tor, let url = URL(string: onionURL) {
                let t = clock.now
                do {
                    let page = try await WebKitFetcher.fetchOnion(url, via: tor)
                    print(
                        "ok   onion page in \(Self.seconds(clock.now - t)): \"\(page.title)\", \(page.markdown.count) characters, status \(page.status ?? 0)"
                    )
                    print(String(page.markdown.prefix(600)))
                } catch {
                    passed = false
                    print("FAIL onion page — \(error)")
                }
            }
            if let vpn = endpoints.vpn {
                let proxy = EgressProxy()
                proxy.setExit(.vpn(vpn))
                do {
                    try await proxy.checkExit()
                    print("ok   proxy lookup through the VPN")
                } catch {
                    passed = false
                    print("FAIL proxy lookup through the VPN — \(error.localizedDescription)")
                }
            }
        } catch {
            passed = false
            print("FAIL start — \((error as? LocalizedError)?.errorDescription ?? "\(error)")")
        }
        await service.stop()
        print("ok   stopped \(await service.containerName)")
        if !passed { throw ExitCode.failure }
    }

    static func seconds(_ d: Duration) -> String {
        let s = Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
        return String(format: "%.2f s", s)
    }
}
