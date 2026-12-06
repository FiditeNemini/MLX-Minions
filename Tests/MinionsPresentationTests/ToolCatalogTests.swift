import Foundation
import MinionsCore
import MinionsEngine
import Testing

@testable import MinionsPresentation

// Toolsets ▸ Tools (UAT 24 Nov): every tool an agent can call, grouped by the grant that turns it
// on, with its arguments read from its schema and where it runs.
@Suite struct ToolCatalogTests {
    @Test func everyBuiltInToolIsListedOnceInItsGrantsGroup() {
        let catalog = ToolCatalog(toolsets: [])
        let names = catalog.groups.flatMap(\.entries).map(\.name)
        #expect(Set(names) == Set(BuiltinTools.all.map(\.name)))
        #expect(names.count == BuiltinTools.all.count)
        #expect(
            catalog.groups.map(\.title) == [
                "Always Available", "Workspace", "Edits", "Sandbox", "Web", "Messaging", "Delegation",
                "Improvement",
            ]
        )
        let always = catalog.groups[0].entries.map(\.name)
        #expect(always.contains("ask_user") && always.contains("save_artifact"))
    }

    @Test func entriesSayWhereTheyRun() throws {
        let all = ToolCatalog(toolsets: []).groups.flatMap(\.entries)
        #expect(try #require(all.first { $0.name == "run_command" }).runsIn == .taskSandbox)
        #expect(try #require(all.first { $0.name == "read_file" }).runsIn == .thisMac)
        #expect(try #require(all.first { $0.name == "web_fetch" }).grant == "Web")
    }

    @Test func argumentsComeFromTheSchema() throws {
        let read = try #require(
            ToolCatalog(toolsets: []).groups.flatMap(\.entries).first { $0.name == "read_file" }
        )
        #expect(read.arguments.map(\.name) == ["path", "offset", "limit"])
        let path = try #require(read.arguments.first)
        #expect(path.type == "string" && path.required)
        let offset = read.arguments[1]
        #expect(
            !offset.required && offset.type == "integer"
                && offset.detail == "Byte to start at (default 0). At least 0."
        )
    }

    @Test func aSchemaThatIsNotJSONGivesNoRowsButKeepsTheTool() {
        let spec = ToolSpec(name: "odd", description: "d", parametersJSONSchema: "not json", requires: nil)
        let entry = ToolCatalog.Entry(spec: spec, grant: "Always Available", runsIn: .thisMac, toolset: nil)
        #expect(entry.arguments.isEmpty && entry.name == "odd")
    }

    @Test func publishedToolsetsAddTheirToolsOthersDoNot() {
        let manifest = """
            {"name": "pdf", "version": "1.0.0", "description": "PDF tools",
             "tools": [{"name": "pdf_text", "description": "Text of a PDF.",
                        "inputSchema": {"type": "object", "properties": {"path": {"type": "string"}}, "required": ["path"]},
                        "command": ["python3", "/toolset/pdf.py"]}]}
            """
        func record(_ state: ToolsetState) -> ToolsetRecord {
            var r = ToolsetRecord(
                id: UUID(),
                name: "pdf",
                version: "1.0.0",
                files: ["toolset.json": manifest],
                note: "",
                taskID: UUID(),
                agentID: UUID(),
                state: state,
                createdAt: .now,
                updatedAt: .now
            )
            r.state = state
            return r
        }
        let catalog = ToolCatalog(toolsets: [record(.published), record(.proposed)])
        let group = catalog.groups.first { $0.title == "Toolset: pdf 1.0.0" }
        #expect(group?.entries.map(\.name) == ["pdf_text"])
        #expect(group?.entries.first?.runsIn == .toolsetSandbox)
        #expect(group?.entries.first?.arguments.first?.required == true)
        #expect(catalog.groups.filter { $0.title.hasPrefix("Toolset:") }.count == 1)
    }
}
