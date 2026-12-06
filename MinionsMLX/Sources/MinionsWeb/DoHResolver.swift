import Foundation
import MinionsEngine
import os

/// The engine's address type, named so files that import Network (which has its own
/// `IPAddress` protocol) can use it.
public typealias EgressAddress = IPAddress

/// How the egress proxy turns a name into addresses. The real one asks Google Public DNS; tests
/// use a table.
public protocol EgressResolving: Sendable {
    func resolve(_ name: String) async throws -> [IPAddress]
}

/// Google Public DNS over HTTPS (RFC 8484), by address, so the Mac's resolver, `/etc/hosts`,
/// mDNS and any LAN or container names play no part (D-029). A and AAAA are asked at once; one
/// failing still gives the other's answers. No proxy, cookies or cache.
public struct DoHResolver: EgressResolving {
    private static let log = Logger(subsystem: "com.willdee.minions", category: "web")
    public static let servers = [
        URL(string: "https://8.8.8.8/dns-query")!, URL(string: "https://8.8.4.4/dns-query")!,
    ]

    private let session: URLSession

    public init(timeout: TimeInterval = 5) {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout * 2
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.httpShouldSetCookies = false
        session = URLSession(configuration: config)
    }

    public func resolve(_ name: String) async throws -> [IPAddress] {
        async let v4 = capture { try await query(name, .a) }
        async let v6 = capture { try await query(name, .aaaa) }
        let (a, aaaa) = await (v4, v6)
        switch (a, aaaa) {
        case (.failure(let error), .failure):
            throw error
        default:
            return ((try? a.get()) ?? []) + ((try? aaaa.get()) ?? [])
        }
    }

    func query(_ name: String, _ type: DNSRecordType) async throws -> [IPAddress] {
        let body = try DNSMessage.query(name: name, type: type)
        var lastError: Error = DNSError.serverFailure
        for server in Self.servers {
            var request = URLRequest(url: server)
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/dns-message", forHTTPHeaderField: "Content-Type")
            request.setValue("application/dns-message", forHTTPHeaderField: "Accept")
            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                    http.value(forHTTPHeaderField: "Content-Type")?.lowercased().hasPrefix(
                        "application/dns-message"
                    )
                        == true,
                    data.count <= DNSMessage.maxMessageBytes
                else {
                    lastError = DNSError.serverFailure
                    continue
                }
                return try DNSMessage.addresses(in: data, name: name, type: type)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                Self.log.debug("DoH query failed on one server; trying the next")
            }
        }
        throw lastError
    }
}

private func capture<T>(_ body: () async throws -> T) async -> Result<T, Error> {
    do { return .success(try await body()) } catch { return .failure(error) }
}
