import Foundation
import MinionsEngine
import Synchronization
import Testing

@testable import MinionsContainer

// ST-001, bug-sandbox-sweep (23 Dec): opening the app removed the sandbox of a task that a running
// `minions-mlx` was still using. A sandbox belongs to the process that started it (a label), and
// launch cleanup leaves the sandboxes of live processes alone.

private final class ListingCLI: ContainerCommandRunning, Sendable {
    let listing: String
    let deleteFails: Bool
    let calls = Mutex<[[String]]>([])

    init(_ rows: [(name: String, labels: String?)], deleteFails: Bool = false) {
        self.deleteFails = deleteFails
        listing =
            "["
            + rows.map { row in
                let labels = row.labels.map { #","labels":\#($0)"# } ?? ""
                return #"{"configuration":{"id":"\#(row.name)"\#(labels)}}"#
            }.joined(separator: ",") + "]"
    }

    var deleted: [String] { calls.withLock { $0.filter { $0.first == "delete" }.compactMap(\.last) } }

    func run(_ arguments: [String], timeout: Duration) async throws -> ProcessOutput {
        calls.withLock { $0.append(arguments) }
        let fails = deleteFails && arguments.first == "delete"
        return ProcessOutput(
            status: fails ? 1 : 0,
            stdout: Data((arguments.first == "list" ? listing : "").utf8),
            stderr: Data((fails ? "still in use" : "").utf8),
            stdoutBytes: 0,
            stderrBytes: 0,
            timedOut: false,
            duration: .zero
        )
    }
}

@Suite struct LeftoverSandboxTests {
    static let key = "com.willdee.minions.owner-pid"
    let me: Int32 = 100
    let other: Int32 = 222

    private func sweep(_ cli: ListingCLI, keeping: Set<UUID> = []) async throws -> [String] {
        let alive: Set<Int32> = [me, other]
        return try await AppleContainerSandbox.removeLeftovers(
            keeping: keeping,
            runner: cli,
            processID: me
        ) { alive.contains($0) }
    }

    @Test func aSandboxOfAnotherLiveProcessIsKept() async throws {
        let busy = ContainerArguments.name(for: UUID())
        let crashed = ContainerArguments.name(for: UUID())
        let cli = ListingCLI([
            (busy, #"{"\#(Self.key)":"222"}"#), (crashed, #"{"\#(Self.key)":"333"}"#),
        ])
        #expect(try await sweep(cli) == [crashed])
        #expect(cli.deleted == [crashed])
    }

    @Test func thisProcessKeepsOnlyItsActiveTasks() async throws {
        let active = UUID()
        let stale = ContainerArguments.name(for: UUID())
        let mine = #"{"\#(Self.key)":"100"}"#
        let cli = ListingCLI([(ContainerArguments.name(for: active), mine), (stale, mine)])
        #expect(try await sweep(cli, keeping: [active]) == [stale])
    }

    /// Made before the label existed, or with a value that isn't a process id: a leftover.
    @Test func aSandboxWithoutAValidOwnerIsALeftover() async throws {
        let labels = [
            nil, "{}", #"{"\#(Self.key)":""}"#, #"{"\#(Self.key)":"-1"}"#, #"{"\#(Self.key)":"0"}"#,
            #"{"\#(Self.key)":"222x"}"#, #"{"\#(Self.key)":222}"#, #"{"\#(Self.key)":"99999999999"}"#, "7",
        ]
        let rows = labels.map { (name: ContainerArguments.name(for: UUID()), labels: $0) }
        #expect(try await sweep(ListingCLI(rows)) == rows.map(\.name))
    }

    @Test func otherContainersAreNeverTouched() async throws {
        let cli = ListingCLI([
            ("buildkit", nil), ("mlx-minions-task-x", nil), ("minions-svc-tor", #"{"\#(Self.key)":"333"}"#),
        ])
        #expect(try await sweep(cli).isEmpty && cli.deleted.isEmpty)
    }

    @Test func aFailedRemovalIsReported() async throws {
        let cli = ListingCLI([(ContainerArguments.name(for: UUID()), nil)], deleteFails: true)
        await #expect(throws: SandboxError.self) { try await sweep(cli) }
    }
}
