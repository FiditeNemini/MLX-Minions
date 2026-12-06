import Foundation
import MinionsEngine
import Testing

// toolsets (D-043): the MCP server that goes into every toolset image, run here with the host's
// Python 3 against a fake toolset folder (the same script runs in the sandbox).
@Suite(.enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/python3")))
struct ToolsetMCPServerTests {
    struct Fixture {
        let folder: URL
        let script: URL

        init() throws {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-\(UUID())")
            let toolset = folder.appendingPathComponent("toolsets/csv-kit")
            try FileManager.default.createDirectory(at: toolset, withIntermediateDirectories: true)
            try Data(
                #"""
                {"name": "csv-kit", "version": "1.0.0", "description": "CSV helpers.",
                 "tools": [
                   {"name": "count_rows", "description": "Counts rows.", "inputSchema": {"type": "object"},
                    "command": ["/usr/bin/python3", "count_rows.py"]},
                   {"name": "fails", "description": "Always fails.", "inputSchema": {"type": "object"},
                    "command": ["/bin/sh", "-c", "echo broken >&2; exit 3"]}]}
                """#.utf8
            ).write(to: toolset.appendingPathComponent("toolset.json"))
            try Data(
                "import json, sys\nargs = json.load(sys.stdin)\nprint(len(args['text'].splitlines()))\n".utf8
            ).write(to: toolset.appendingPathComponent("count_rows.py"))
            script = folder.appendingPathComponent("server.py")
            try Data(ToolsetMCPServer.python.utf8).write(to: script)
        }

        func run(_ input: String) throws -> String {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = ["-I", script.path]
            process.environment = ["MINIONS_TOOLSETS": folder.appendingPathComponent("toolsets").path]
            process.currentDirectoryURL = folder
            let stdin = Pipe()
            let stdout = Pipe()
            process.standardInput = stdin
            process.standardOutput = stdout
            try process.run()
            stdin.fileHandleForWriting.write(Data(input.utf8))
            try stdin.fileHandleForWriting.close()
            let data = stdout.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(decoding: data, as: UTF8.self)
        }
    }

    @Test func listsTheToolsUnderTheirAgentNames() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let output = try fixture.run(
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#
                + "\n"
                + #"{"jsonrpc":"2.0","method":"notifications/initialized"}"# + "\n"
                + #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"# + "\n"
        )
        let lines = output.split(separator: "\n")
        #expect(lines.count == 2)  // no reply to the notification
        #expect(lines[0].contains("\"protocolVersion\": \"2025-06-18\""))
        #expect(lines[1].contains("csv_kit__count_rows") && lines[1].contains("csv_kit__fails"))
    }

    @Test func callsAToolWithItsArgumentsOnStandardInput() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let output = try fixture.run(
            ToolsetMCPServer.callRequest(tool: "csv_kit__count_rows", argumentsJSON: #"{"text": "a\nb\nc"}"#)
        )
        let result = ToolsetMCPServer.parseCall(output)
        #expect(result.text.trimmingCharacters(in: .whitespacesAndNewlines) == "3")
        #expect(!result.isError)
    }

    @Test func aFailingToolIsAnErrorWithItsOutput() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let result = ToolsetMCPServer.parseCall(
            try fixture.run(ToolsetMCPServer.callRequest(tool: "csv_kit__fails", argumentsJSON: "{}"))
        )
        #expect(result.isError)
        #expect(result.text.contains("[exit 3] broken"))
    }

    @Test func unknownMethodsAndToolsAreRefused() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let output = try fixture.run(#"{"jsonrpc":"2.0","id":7,"method":"resources/list"}"# + "\n")
        #expect(output.contains("-32601"))
        let missing = ToolsetMCPServer.parseCall(
            try fixture.run(ToolsetMCPServer.callRequest(tool: "nope", argumentsJSON: "{}"))
        )
        #expect(missing.isError && missing.text.contains("No tool named nope"))
    }
}
