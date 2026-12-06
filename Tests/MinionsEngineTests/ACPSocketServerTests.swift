import Darwin
import Foundation
import MinionsCore
import MinionsEngine
import MinionsStore
import Testing

// xcode-acp step 3 (D-110): the app serves ACP on an owner-only Unix socket; a relay connects,
// may name the agent in a first hello line, and every line after is ACP.
@Suite struct ACPSocketServerTests {
    /// Writes `lines`, then reads until a response with `untilID` arrives (or 10 s pass).
    private func exchange(_ fd: Int32, _ lines: [String], untilID: Int) async -> [JSONValue] {
        for line in lines {
            let bytes = Array((line + "\n").utf8)
            _ = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        }
        return await Task.detached {
            var received: [JSONValue] = []
            var buffer = Data()
            var chunk = [UInt8](repeating: 0, count: 8192)
            let deadline = Date().addingTimeInterval(10)
            while Date() < deadline {
                var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                guard poll(&poller, 1, 200) > 0 else { continue }
                let count = read(fd, &chunk, chunk.count)
                guard count > 0 else { break }
                buffer.append(contentsOf: chunk[0..<count])
                while let newline = buffer.firstIndex(of: 0x0A) {
                    if let message = try? JSONDecoder().decode(
                        JSONValue.self,
                        from: buffer[buffer.startIndex..<newline]
                    ) {
                        received.append(message)
                    }
                    buffer.removeSubrange(buffer.startIndex...newline)
                }
                if received.contains(where: { $0["id"]?.number == Double(untilID) && $0["method"] == nil }) {
                    break
                }
            }
            return received
        }.value
    }

    @Test func aRelayedSessionRunsOnTheServersQueueAndAgent() async throws {
        let stores = try MinionsStores.inMemory()
        for name in ["Xcode Assistant", "Xcode Lead"] {
            try await stores.agents.saveAgent(
                AgentProfile(name: name, instructions: "x", allowedCapabilities: [.workspaceRead])
            )
        }
        let queue = MinionsEngine(backend: StubBackend(), stores: stores).makeTaskQueue()
        await queue.start()
        let path = "/tmp/minions-acp-\(UUID().uuidString.prefix(8)).sock"
        let server = ACPSocketServer(path: path) { name, send in
            ACPAgent(
                configuration: .init(agentName: name ?? "Xcode Assistant", pollInterval: .milliseconds(20)),
                stores: stores,
                queue: queue,
                send: send
            )
        }
        try server.start()
        defer { server.stop() }
        let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        // A second server on the same socket is refused while this one serves.
        #expect(throws: ACPSocketServer.Failure.inUse(path)) {
            try ACPSocketServer(path: path) { _, _ in fatalError() }.start()
        }

        let folder = FileManager.default.temporaryDirectory.path
        for (hello, agent) in [(true, "Xcode Lead"), (false, "Xcode Assistant")] {
            let fd = ACPSocketServer.connect(to: path)
            #expect(fd >= 0)
            var lines: [String] = []
            if hello {
                lines.append(
                    JSONValue.object([
                        "jsonrpc": "2.0", "method": .string(ACPSocketServer.helloMethod),
                        "params": ["agent": .string(agent)],
                    ]).line()
                )
            }
            lines.append(
                JSONValue.object([
                    "jsonrpc": "2.0", "id": 0, "method": "initialize", "params": ["protocolVersion": 1],
                ]).line()
            )
            lines.append(
                JSONValue.object([
                    "jsonrpc": "2.0", "id": 1, "method": "session/new",
                    "params": ["cwd": .string(folder), "mcpServers": []],
                ]).line()
            )
            let opened = await exchange(fd, lines, untilID: 1)
            let session = try #require(
                opened.first { $0["id"]?.number == 1 }?["result"]?["sessionId"]?.string
            )
            let answered = await exchange(
                fd,
                [
                    JSONValue.object([
                        "jsonrpc": "2.0", "id": 2, "method": "session/prompt",
                        "params": [
                            "sessionId": .string(session),
                            "prompt": [["type": "text", "text": .string("hello \(agent)")]],
                        ],
                    ]).line()
                ],
                untilID: 2
            )
            #expect(answered.contains { $0["result"]?["stopReason"]?.string == "end_turn" })
            #expect(
                answered.contains {
                    $0["params"]?["update"]?["content"]?["text"]?.string?.contains("hello \(agent)") == true
                }
            )
            close(fd)
        }
        // Each connection ran as the agent it asked for.
        let names = try await stores.tasks.tasks(state: nil, agentID: nil).compactMap {
            $0.agentSnapshot?.name
        }
        #expect(Set(names) == ["Xcode Lead", "Xcode Assistant"])
        server.stop()
        #expect(!FileManager.default.fileExists(atPath: path))
        #expect(ACPSocketServer.connect(to: path) < 0)
        await queue.stop()
    }

    @Test func longDataFoldersGetAShortStableSocketPath() {
        let short = URL(fileURLWithPath: "/Users/me/Library/Application Support/MLX-Minions")
        #expect(ACPSocketServer.path(in: short) == short.path + "/acp.sock")
        let long = URL(fileURLWithPath: "/private/" + String(repeating: "deep/", count: 25))
        let home = FileManager.default.temporaryDirectory
        let path = ACPSocketServer.path(in: long, home: home)
        #expect(path.utf8.count <= ACPSocketServer.maxPathBytes)
        #expect(path == ACPSocketServer.path(in: long, home: home))
        #expect(path.hasPrefix(home.appendingPathComponent("Library/Caches/MLX-Minions").path))
    }

    @Test func overLongPathsAreRefused() {
        let path = "/tmp/" + String(repeating: "x", count: 120)
        #expect(throws: ACPSocketServer.Failure.pathTooLong(path)) {
            try ACPSocketServer(path: path) { _, _ in fatalError() }.start()
        }
    }
}
