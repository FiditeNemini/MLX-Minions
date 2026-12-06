import Foundation

/// What a host process printed and how it ended. Output past the caps is read and discarded, so a
/// chatty child never blocks on a full pipe; the totals say how much there was.
struct ProcessOutput: Sendable {
    var status: Int32
    var stdout: Data
    var stderr: Data
    var stdoutBytes: Int
    var stderrBytes: Int
    var timedOut: Bool
    var duration: Duration
}

/// Runs one executable by absolute path with an argument array: no shell, a minimal environment,
/// bounded output, a deadline (SIGTERM, then SIGKILL after a grace period) and cancellation.
enum ProcessRunner {
    static let killGrace: Duration = .seconds(2)

    static func run(
        _ executable: URL,
        _ arguments: [String],
        stdin: Data? = nil,
        timeout: Duration,
        stdoutCap: Int,
        stderrCap: Int,
        environment extra: [String: String] = [:]
    ) async throws -> ProcessOutput {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        // Nothing from our environment reaches the runtime (e.g. CONTAINER_* overrides).
        var environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        if let home = ProcessInfo.processInfo.environment["HOME"] { environment["HOME"] = home }
        // Fixed values the caller chooses (never copied from our own environment).
        environment.merge(extra) { _, new in new }
        process.environment = environment
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        let inPipe = stdin.map { _ in Pipe() }
        process.standardInput = inPipe ?? FileHandle.nullDevice

        let out = Collector(cap: stdoutCap)
        let err = Collector(cap: stderrCap)
        let state = RunState()
        let group = DispatchGroup()
        group.enter()
        process.terminationHandler = { _ in
            state.markExited()
            group.leave()
        }

        let clock = ContinuousClock()
        let start = clock.now
        try process.run()
        let pid = process.processIdentifier
        for (pipe, collector) in [(outPipe, out), (errPipe, err)] {
            group.enter()
            DispatchQueue.global().async {
                collector.drain(pipe.fileHandleForReading)
                group.leave()
            }
        }
        if let inPipe, let stdin {
            let writer = inPipe.fileHandleForWriting
            // A child that exits early must not kill us with SIGPIPE.
            _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
            DispatchQueue.global().async {
                try? writer.write(contentsOf: stdin)
                try? writer.close()
            }
        }
        let deadline = Task {
            try await Task.sleep(for: timeout)
            state.markTimedOut()
            stop(pid, state)
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                group.notify(queue: .global()) { done.resume() }
            }
        } onCancel: {
            stop(pid, state)
        }
        deadline.cancel()
        try Task.checkCancellation()
        return ProcessOutput(
            status: process.terminationStatus,
            stdout: out.data,
            stderr: err.data,
            stdoutBytes: out.total,
            stderrBytes: err.total,
            timedOut: state.timedOut,
            duration: clock.now - start
        )
    }

    /// SIGTERM now, SIGKILL after the grace period if it is still there.
    private static func stop(_ pid: Int32, _ state: RunState) {
        guard pid > 0, !state.exited else { return }
        kill(pid, SIGTERM)
        DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(Int(killGrace.components.seconds))) {
            // Only while it hasn't been reaped, so a reused pid is never signalled.
            if !state.exited { kill(pid, SIGKILL) }
        }
    }
}

/// Keeps the first `cap` bytes of a stream and counts the rest.
private final class Collector: @unchecked Sendable {
    private let lock = NSLock()
    private let cap: Int
    private var kept = Data()
    private var count = 0

    init(cap: Int) { self.cap = max(0, cap) }

    func drain(_ handle: FileHandle) {
        while let chunk = try? handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
            lock.withLock {
                count += chunk.count
                if kept.count < cap { kept.append(chunk.prefix(cap - kept.count)) }
            }
        }
    }

    var data: Data { lock.withLock { kept } }
    var total: Int { lock.withLock { count } }
}

private final class RunState: @unchecked Sendable {
    private let lock = NSLock()
    private var didTimeOut = false
    private var didExit = false
    func markTimedOut() { lock.withLock { didTimeOut = true } }
    func markExited() { lock.withLock { didExit = true } }
    var timedOut: Bool { lock.withLock { didTimeOut } }
    var exited: Bool { lock.withLock { didExit } }
}
