import Foundation
import MinionsCore
import MinionsEngine
import MinionsStore
import Network
import Testing

@testable import MinionsWeb

// p7-observer slice 1 (D-052): the served observer on a real loopback socket.
@Suite(.serialized) struct ObserverServerTests {
    static func read(_ connection: NWConnection, until marker: String) async throws -> String {
        try await withDeadline(.seconds(5)) {
            var text = ""
            while !text.contains(marker) {
                let (data, done) = try await connection.receiveChunk()
                text += String(decoding: data ?? Data(), as: UTF8.self)
                if done { break }
            }
            return text
        }
    }

    private func signIn(_ server: ObserverServer, port: UInt16) async throws -> String {
        let body = "code=\(server.access.code)"
        let reply = try await EgressProbe.send(
            "POST /signin HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nOrigin: http://127.0.0.1:\(port)\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)",
            port: port
        )
        #expect(EgressProbe.status(reply) == 303)
        let line = try #require(
            reply.components(separatedBy: "\r\n").first { $0.hasPrefix("Set-Cookie: mm_viewer=") }
        )
        return String(line.dropFirst("Set-Cookie: mm_viewer=".count).prefix(32))
    }

    @Test func aViewerSignsInSeesTheBoardAndGetsLiveContentFreeEvents() async throws {
        let stores = try MinionsStores.inMemory()
        let agent = AgentProfile(name: "Secret Agent Name", instructions: "x")
        try await stores.agents.saveAgent(agent)
        _ = try await stores.lifecycle.create(
            NewTask(agentID: agent.id, request: "a very private request"),
            by: .user
        )
        let server = ObserverServer(status: stores.status)
        let port = try await server.start()
        defer { server.stop() }

        let anonymous = try await EgressProbe.send(
            "GET /snapshot HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n",
            port: port
        )
        #expect(EgressProbe.status(anonymous) == 401)
        let rebound = try await EgressProbe.send(
            "GET / HTTP/1.1\r\nHost: attacker.example\r\n\r\n",
            port: port
        )
        #expect(EgressProbe.status(rebound) == 421)

        let token = try await signIn(server, port: port)
        let snapshot = try await EgressProbe.send(
            "GET /snapshot HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nCookie: mm_viewer=\(token)\r\n\r\n",
            port: port
        )
        #expect(EgressProbe.status(snapshot) == 200)
        #expect(snapshot.contains("\"queued\":1"))
        #expect(!snapshot.contains("private") && !snapshot.contains("Secret"))

        // The live feed: a snapshot first, then a card for a new task.
        let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        defer { connection.cancel() }
        try await connection.startReady(on: DispatchQueue(label: "viewer"), timeout: .seconds(5))
        try await connection.sendAll(
            Data("GET /events HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nCookie: mm_viewer=\(token)\r\n\r\n".utf8)
        )
        let received = try await Self.read(connection, until: "event: snapshot")
        #expect(received.hasPrefix("HTTP/1.1 200 OK") && received.contains("text/event-stream"))
        _ = try await stores.lifecycle.create(
            NewTask(agentID: agent.id, request: "another private one"),
            by: .user
        )
        let more = try await Self.read(connection, until: "event: card")
        #expect(!more.contains("private"))
        #expect(server.viewerCount == 1)

        // A new code ends the feed and the session.
        server.newCode()
        let after = try await EgressProbe.send(
            "GET /snapshot HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nCookie: mm_viewer=\(token)\r\n\r\n",
            port: port
        )
        #expect(EgressProbe.status(after) == 401)
        try await Task.sleep(for: .milliseconds(200))
        #expect(server.viewerCount == 0)
    }
}
