import Foundation
import MinionsCore
import MinionsEngine
import Testing

/// tool-call-repair: a call the MLX parser rejected is re-read tolerantly, then checked against
/// the tool's declared schema. Nothing that fails the schema is ever turned into a call.
@Suite struct ToolCallRepairTests {
    let tools = BuiltinTools.all

    func repaired(_ raw: String) throws -> ToolCallRepair.Repaired {
        try ToolCallRepair.repair(raw, tools: tools).get()
    }

    func reason(_ raw: String) -> String? {
        if case .failure(let failure) = ToolCallRepair.repair(raw, tools: tools) { return failure.reason }
        return nil
    }

    func arguments(_ call: ToolCallRepair.Repaired) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(call.argumentsJSON.utf8)) as? [String: Any])
    }

    // MARK: Qwen XML

    @Test func duplicateClosingParameterTagIsRepaired() throws {
        // The Ornith-1.5-9B call that started this item: one `</parameter>` too many.
        let raw = """
            <tool_call>
            <function=read_file>
            <parameter=path>
            src/main.swift
            </parameter>
            </parameter>
            </function>
            </tool_call>
            """
        let call = try repaired(raw)
        #expect(call.name == "read_file")
        #expect(call.argumentsJSON == #"{"path":"src/main.swift"}"#)
    }

    @Test func missingClosingTagsAreRepaired() throws {
        let raw = "<tool_call>\n<function=search_files>\n<parameter=query>\nTODO\n<parameter=path>\nSources"
        let call = try repaired(raw)
        #expect(call.name == "search_files")
        #expect(try arguments(call) as NSDictionary == ["query": "TODO", "path": "Sources"] as NSDictionary)
    }

    @Test func integersAreTypedFromTheSchema() throws {
        let raw = """
            <function=read_file><parameter=path>a.txt</parameter></parameter>\
            <parameter=offset>
            10
            </parameter><parameter=limit>200</parameter></function>
            """
        let call = try repaired(raw)
        #expect(call.argumentsJSON == #"{"limit":200,"offset":10,"path":"a.txt"}"#)
    }

    @Test func stringContentKeepsItsInnerLines() throws {
        let raw = """
            <tool_call><function=write_file><parameter=path>
            hello.py
            </parameter><parameter=content>
            def f():
                return 1

            </parameter></parameter></function></tool_call>
            """
        let call = try repaired(raw)
        let args = try arguments(call)
        #expect(args["content"] as? String == "def f():\n    return 1\n")
    }

    // MARK: JSON

    @Test func jsonWithTrailingCommaAndMissingBraceIsRepaired() throws {
        let raw = #"<tool_call>{"name": "list_files", "arguments": {"path": "docs",}"#
        let call = try repaired(raw)
        #expect(call.name == "list_files")
        #expect(call.argumentsJSON == #"{"path":"docs"}"#)
    }

    @Test func jsonInACodeFenceWithStringArgumentsIsRepaired() throws {
        let raw = """
            ```json
            {"name": "web_search", "arguments": "{\\"query\\": \\"mlx swift\\", \\"limit\\": \\"3\\"}"}
            ```
            """
        let call = try repaired(raw)
        #expect(call.name == "web_search")
        #expect(call.argumentsJSON == #"{"limit":3,"query":"mlx swift"}"#)
    }

    @Test func extraClosingBracesAreDropped() throws {
        let call = try repaired(#"{"name":"list_files","arguments":{}}}}</tool_call></tool_call>"#)
        #expect(call.name == "list_files")
        #expect(call.argumentsJSON == "{}")
    }

    // MARK: Refusals — the schema is the gate

    @Test func anUndeclaredToolIsRefused() {
        #expect(
            reason("<function=rm_rf><parameter=path>/</parameter></function>")
                == "there is no tool named rm_rf"
        )
    }

    @Test func aMissingRequiredArgumentIsRefused() {
        #expect(
            reason("<function=read_file><parameter=offset>3</parameter></function>")
                == "read_file needs the argument path"
        )
    }

    @Test func anUnknownArgumentIsRefused() {
        #expect(
            reason("<function=list_files><parameter=recursive>true</parameter></function>")
                == "list_files has no argument recursive"
        )
    }

    @Test func aWrongTypeIsRefused() {
        #expect(
            reason(
                "<function=read_file><parameter=path>a</parameter><parameter=limit>lots</parameter></function>"
            )
                == "read_file's argument limit must be an integer"
        )
    }

    @Test func aRepeatedArgumentIsRefusedAsAmbiguous() {
        #expect(
            reason(
                "<function=list_files><parameter=path>a</parameter><parameter=path>b</parameter></function>"
            )
                == "list_files was given the argument path twice"
        )
    }

    @Test func textWithNoCallInItIsRefused() {
        #expect(reason("I will now read the file.") == "no tool call could be read")
        #expect(reason("") == "no tool call could be read")
    }

    @Test func oversizedInputIsNotParsed() {
        let raw = "<function=list_files><parameter=path>" + String(repeating: "a", count: 300_000)
        #expect(reason(raw) == "the tool call is too long to repair")
    }

    @Test func aToolWithAnOpenSchemaTakesAnyArguments() throws {
        let open = ToolSpec(name: "anything", description: "", parametersJSONSchema: "{}", requires: nil)
        let call = try ToolCallRepair.repair(
            "<function=anything><parameter=x>1</parameter></parameter></function>",
            tools: [open]
        ).get()
        #expect(call.argumentsJSON == #"{"x":1}"#)
    }
}
