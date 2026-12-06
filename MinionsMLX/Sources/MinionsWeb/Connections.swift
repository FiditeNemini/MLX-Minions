import Foundation
import MinionsEngine
import Network
import Synchronization

// Async helpers over NWConnection for the egress proxy. Every wait has a deadline; a connection
// that misses it is cancelled.

enum EgressIOError: Error {
    case timedOut
    case failed
    case closed
}

/// Resumes a continuation once, from whichever callback gets there first.
final class Once<T: Sendable>: Sendable {
    private let continuation: Mutex<CheckedContinuation<T, Error>?>
    init(_ continuation: CheckedContinuation<T, Error>) { self.continuation = Mutex(continuation) }
    func resume(_ result: Result<T, Error>) {
        let taken = continuation.withLock { value in
            defer { value = nil }
            return value
        }
        taken?.resume(with: result)
    }
}

extension NWConnection {
    /// Starts the connection and waits until it is ready, failed, or `timeout` passes.
    func startReady(on queue: DispatchQueue, timeout: Duration) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let once = Once(continuation)
            stateUpdateHandler = { state in
                switch state {
                case .ready: once.resume(.success(()))
                case .failed, .cancelled: once.resume(.failure(EgressIOError.failed))
                case .waiting: once.resume(.failure(EgressIOError.failed))
                default: break
                }
            }
            start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout.timeInterval) { [weak self] in
                once.resume(.failure(EgressIOError.timedOut))
                if self?.state != .ready { self?.cancel() }
            }
        }
    }

    /// Up to `maximum` bytes; `nil` data with `isComplete` means the peer closed its side.
    func receiveChunk(maximum: Int = 64 * 1024) async throws -> (data: Data?, isComplete: Bool) {
        try await withCheckedThrowingContinuation { continuation in
            receive(minimumIncompleteLength: 1, maximumLength: maximum) { data, _, isComplete, error in
                if let error, data == nil {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: (data, isComplete))
                }
            }
        }
    }

    func sendAll(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            send(
                content: data,
                completion: .contentProcessed { error in
                    if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                }
            )
        }
    }

    /// Half-closes the sending side.
    func sendEOF() {
        send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .idempotent)
    }
}

extension Duration {
    var timeInterval: TimeInterval {
        let parts = components
        return TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) / 1e18
    }
}

/// Runs `body` with a deadline; on timeout the body's task is cancelled and `timedOut` thrown.
func withDeadline<T: Sendable>(_ timeout: Duration, _ body: @escaping @Sendable () async throws -> T)
    async throws
    -> T
{
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await body() }
        group.addTask {
            try await Task.sleep(for: timeout)
            throw EgressIOError.timedOut
        }
        defer { group.cancelAll() }
        guard let first = try await group.next() else { throw EgressIOError.timedOut }
        return first
    }
}

extension EgressAddress {
    /// The Network framework host for dialling this exact address (no name, no resolution).
    var endpointHost: NWEndpoint.Host {
        switch self {
        case .v4(let bytes): .ipv4(IPv4Address(Data(bytes))!)
        case .v6(let bytes): .ipv6(IPv6Address(Data(bytes))!)
        }
    }

    /// The Mac's own interface addresses, for the policy's "never this Mac" rule.
    static func interfaceAddresses() -> Set<EgressAddress> {
        var out: Set<EgressAddress> = []
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return out }
        defer { freeifaddrs(head) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            if let address = entry.pointee.ifa_addr {
                switch Int32(address.pointee.sa_family) {
                case AF_INET:
                    address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { v4 in
                        var raw = v4.pointee.sin_addr
                        out.insert(.v4(withUnsafeBytes(of: &raw) { Array($0) }))
                    }
                case AF_INET6:
                    address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { v6 in
                        var raw = v6.pointee.sin6_addr
                        out.insert(.v6(withUnsafeBytes(of: &raw) { Array($0) }))
                    }
                default: break
                }
            }
            cursor = entry.pointee.ifa_next
        }
        return out
    }
}
