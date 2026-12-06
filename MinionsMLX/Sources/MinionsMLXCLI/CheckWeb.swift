import ArgumentParser
import Foundation
import MinionsContainer
import MinionsEngine
import MinionsMLX
import MinionsStore
import MinionsWeb

/// Proves the egress guarantees (ST-004) on the live internet: a credential is required and
/// revocable, internal targets are refused (also a public name that resolves to loopback), one
/// plain HTTP page and one HTTPS tunnel get through, every request is recorded, and nothing gets
/// through once the proxy stops. Reaches Google Public DNS and example.com only. With --searxng,
/// also checks that search provider (D-031, D-033). One line per check; exits non-zero if any fails.
struct CheckWeb: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "check-web",
        abstract: "Check the egress proxy's guarantees on the live internet."
    )

    @Option(
        help:
            "Also check SearXNG: `managed` (start the app's own, check it listens on 127.0.0.1 only, search, stop) or your own instance's address (search)."
    )
    var searxng: String?

    @Option(help: "Also render this public page as web_screenshot would (rt-006) and save the PNG to --out.")
    var screenshot: String?

    @Option(help: "Where --screenshot writes its PNG.")
    var out: String = "web-screenshot.png"

    func validate() throws {
        do { _ = try SearchChoice.parse(searxng: searxng) } catch {
            throw ValidationError("--searxng: `managed`, or " + SearXNG.usage + ".")
        }
    }

    func run() async throws {
        FileHandle.standardError.write(
            Data("checking the egress proxy (Google Public DNS, example.com)\n".utf8)
        )
        var passed = await EgressSelfCheck.run { check in
            print(
                "\(check.passed ? "ok  " : "FAIL") \(check.name)\(check.detail.isEmpty ? "" : " — \(check.detail)")"
            )
        }
        if searxng != nil { passed = await checkSearXNG() && passed }
        if let screenshot { passed = await checkScreenshot(screenshot) && passed }
        if !passed { throw ExitCode.failure }
    }

    private func line(_ ok: Bool, _ name: String, _ detail: String = "") -> Bool {
        print("\(ok ? "ok  " : "FAIL") \(name)\(detail.isEmpty ? "" : " — \(detail)")")
        return ok
    }

    /// rt-006: one page rendered through the egress proxy with a task credential, then through
    /// ImageIntake, as the tool does.
    private func checkScreenshot(_ address: String) async -> Bool {
        let fetcher = WebKitFetcher()
        defer { Task { await fetcher.stopAll() } }
        do {
            let url = try WebURL(address)
            let stores = try MinionsStores.inMemory()
            let session = try await fetcher.openSession(taskID: UUID(), audit: stores.audit)
            let started = ContinuousClock.now
            let shot = try await session.screenshot(url)
            let elapsed = ContinuousClock.now - started
            await session.close()
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("minions-shot")
            let image = try ImageIntake.intake(shot.png, source: "check-web", into: folder)
            try FileManager.default.copyItem(at: image.file, to: URL(fileURLWithPath: out))
            return line(
                true,
                "web_screenshot",
                "\(image.width)×\(image.height) \"\(shot.title)\" from \(shot.url.absoluteString) in \(elapsed) → \(out)"
            )
        } catch {
            return line(false, "web_screenshot", "\(error)")
        }
    }

    private func checkSearXNG() async -> Bool {
        guard let choice = try? SearchChoice.parse(searxng: searxng) else { return false }
        var all = true
        var origin: URL
        var managed: ManagedSearXNG?
        switch choice {
        case .searxng(let url): origin = url
        case .managedSearXNG(let source):
            guard let source = source as? ManagedSearXNG else { return false }
            managed = source
            FileHandle.standardError.write(
                Data("starting the app's own SearXNG (pulls the pinned image if missing)\n".utf8)
            )
            let started = ContinuousClock.now
            do { origin = try await source.origin() } catch {
                return line(false, "searxng_start", "\(error)")
            }
            all =
                line(true, "searxng_start", "\(origin.absoluteString) in \(ContinuousClock.now - started)")
                && all
            let lan = Self.lanIPv4()
            let reachable = lan.map { Self.connects(host: $0, port: UInt16(origin.port ?? 0)) }
            all =
                line(
                    origin.host == "127.0.0.1" && reachable != true,
                    "searxng_loopback_only",
                    lan.map { "not reachable at \($0):\(origin.port ?? 0)" } ?? "no LAN address to try"
                ) && all
        case .duckDuckGo: return true
        }
        do {
            let results = try await SearXNG.search(
                origin: origin,
                query: try WebQuery("example domain", limit: 5)
            )
            all = line(!results.isEmpty, "searxng_search", "\(results.count) results") && all
        } catch {
            all = line(false, "searxng_search", "\(error)") && all
        }
        if let managed {
            await managed.stop()
            let answers = await SearXNGService.answersHealthz(origin)
            let running = await managed.service.isRunning
            all = line(!answers && !running, "searxng_stop") && all
        }
        return all
    }

    /// The first IPv4 address of an up, non-loopback interface.
    static func lanIPv4() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(entry.pointee.ifa_flags)
            guard let address = entry.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0
            else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard
                getnameinfo(
                    address,
                    socklen_t(address.pointee.sa_len),
                    &host,
                    socklen_t(host.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                )
                    == 0
            else { continue }
            return String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
        return nil
    }

    /// Whether a TCP connection to host:port succeeds (blocking, short timeout).
    static func connects(host: String, port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr(host)
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }
}
