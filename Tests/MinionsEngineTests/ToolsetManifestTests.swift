import Foundation
import MinionsEngine
import Testing

// toolsets (D-043): the Toolsmith's toolset.json is read strictly before anyone builds it.
@Suite struct ToolsetManifestTests {
    static let good = """
        {"name": "csv-kit", "version": "1.0.0", "description": "Small CSV helpers.",
         "tools": [{"name": "count_rows", "description": "Counts the rows of a CSV file.",
                    "inputSchema": {"type": "object", "properties": {"path": {"type": "string"}}, "required": ["path"]},
                    "command": ["python3", "count_rows.py"]}]}
        """

    func problem(_ json: String) -> String? {
        do {
            _ = try ToolsetManifest.decode(Data(json.utf8))
            return nil
        } catch { return error.message }
    }

    @Test func aGoodManifestReads() throws {
        let manifest = try ToolsetManifest.decode(Data(Self.good.utf8))
        #expect(manifest.name == "csv-kit" && manifest.tools.count == 1)
        #expect(manifest.agentToolName(manifest.tools[0]) == "csv_kit__count_rows")
        #expect(manifest.tools[0].inputSchemaJSON.contains("\"required\":[\"path\"]"))
    }

    @Test func mistakesAreNamed() {
        #expect(problem(Self.good.replacingOccurrences(of: "\"csv-kit\"", with: "\"CSV Kit\"")) != nil)
        #expect(
            problem(Self.good.replacingOccurrences(of: "\"command\"", with: "\"cmd\""))
                == "tools[0] has an unknown key \"cmd\""
        )
        #expect(
            problem(Self.good.replacingOccurrences(of: "\"type\": \"object\"", with: "\"type\": \"array\""))
                != nil
        )
        #expect(
            problem(Self.good.replacingOccurrences(of: "[\"python3\", \"count_rows.py\"]", with: "[]")) != nil
        )
        #expect(problem(Self.good.replacingOccurrences(of: "\"1.0.0\"", with: "\"latest\"")) != nil)
        #expect(problem("[]") == "toolset.json must be one JSON object")
    }

    @Test func duplicateToolNamesAreRefused() {
        let tool =
            #"{"name": "a", "description": "d", "inputSchema": {"type": "object"}, "command": ["true"]}"#
        let json = #"{"name": "x", "version": "1", "description": "d", "tools": [\#(tool), \#(tool)]}"#
        #expect(problem(json) == "two tools are called a")
    }
}
