import Foundation
import MinionsCore
import Testing

@testable import MinionsEngine

// external-engine (D-101): a model served by another program (oMLX, LM Studio, llama-server…)
// at an address on this Mac or the local network, in the OpenAI or the Anthropic (Claude) style.
// The server is untrusted input; public addresses are refused (task content stays on the LAN).
@Suite struct EndpointAddressTests {
    @Test func thisMacAndTheLocalNetworkAreAllowed() throws {
        for ok in [
            "127.0.0.1:8000", "http://localhost:1234", "http://192.168.1.20:8080", "10.0.0.5:11434",
            "http://172.16.4.2:8000", "http://172.31.255.1", "http://169.254.10.1:80", "http://[::1]:8000",
            "http://[fd12:3456::1]:8000", "http://studio.local:8000", "https://192.168.1.20",
        ] {
            #expect(EndpointAddress.normalize(ok) != nil, "\(ok)")
        }
        #expect(
            EndpointAddress.normalize("192.168.1.20:8000")?.absoluteString == "http://192.168.1.20:8000/v1"
        )
        #expect(
            EndpointAddress.normalize("http://localhost:1234/v1")?.absoluteString
                == "http://localhost:1234/v1"
        )
        #expect(EndpointAddress.isLoopback(EndpointAddress.normalize("127.0.0.1:1")!))
        #expect(!EndpointAddress.isLoopback(EndpointAddress.normalize("10.0.0.1:1")!))
        #expect(EndpointAddress.note(for: "127.0.0.1:8000").contains("stay here"))
        #expect(EndpointAddress.note(for: "192.168.1.2:8000").contains("unencrypted"))
        #expect(EndpointAddress.note(for: "8.8.8.8:80").hasPrefix("Not allowed"))
    }

    @Test func publicAddressesAndOddURLsAreRefused() {
        for bad in [
            "8.8.8.8:80", "http://api.anthropic.com", "https://example.com:443", "http://172.32.0.1",
            "ftp://192.168.1.2", "http://user:pass@192.168.1.2:80", "http://192.168.1.2:80/v1?x=1", "",
            "http://[2001:db8::1]:80",
        ] {
            #expect(EndpointAddress.normalize(bad) == nil, "\(bad)")
        }
    }
}

@Suite struct ExternalEngineSpecTests {
    @Test func aSpecDecodesValidatesAndRoundTrips() throws {
        let spec = ExternalEngineSpec(
            flavour: .anthropic,
            address: "192.168.1.20:8000",
            model: "inkling-2-mini"
        )
        let data = try spec.encoded()
        let back = try ExternalEngineSpec.decode(data)
        #expect(back == spec && back.contextWindow == ExternalEngineSpec.defaultContext)
        #expect(back.endpoint.absoluteString == "http://192.168.1.20:8000/v1")
    }

    @Test func badSpecsSayWhy() {
        func refused(_ json: String, _ word: String) {
            #expect(throws: ExternalEngineSpec.Problem.self) {
                try ExternalEngineSpec.decode(Data(json.utf8))
            }
            do { _ = try ExternalEngineSpec.decode(Data(json.utf8)) } catch {
                #expect("\(error)".contains(word), "\(error)")
            }
        }
        refused(#"{"format":1,"flavour":"openai","address":"8.8.8.8:80","model":"m"}"#, "local network")
        refused(#"{"format":1,"flavour":"gemini","address":"127.0.0.1:1","model":"m"}"#, "flavour")
        refused(#"{"format":1,"flavour":"openai","address":"127.0.0.1:1","model":" "}"#, "model")
        refused(
            #"{"format":1,"flavour":"openai","address":"127.0.0.1:1","model":"m","contextWindow":100}"#,
            "context"
        )
        refused(#"{"format":1,"flavour":"openai","address":"127.0.0.1:1","model":"m","extra":1}"#, "extra")
        refused("nope", "JSON")
    }

    // UAT-style check 1 Dec: a refused connection showed a raw NSURLError dump in the sheet.
    @Test func networkErrorsReadPlainly() {
        let url = URL(string: "http://127.0.0.1:8000/v1")!
        let refused = EndpointAddress.explain(URLError(.cannotConnectToHost), endpoint: url)
        #expect(
            refused.localizedDescription.hasSuffix(
                "Nothing answered at 127.0.0.1:8000. Is the server running, and is the port right?"
            )
        )
        #expect(
            EndpointAddress.explain(URLError(.timedOut), endpoint: url).localizedDescription.contains(
                "didn't answer in time"
            )
        )
        let other = MinionsError.modelUnavailable("x")
        #expect(
            EndpointAddress.explain(other, endpoint: url).localizedDescription == other.localizedDescription
        )
    }

    @Test func modelListsFromEitherStyle() {
        let openAI = Data(
            #"{"object":"list","data":[{"id":"inkling-2-mini","object":"model"},{"id":"qwen"}]}"#.utf8
        )
        let anthropic = Data(
            #"{"data":[{"type":"model","id":"local-model","display_name":"Local"}],"has_more":false}"#.utf8
        )
        #expect(EndpointModelList.parse(openAI) == ["inkling-2-mini", "qwen"])
        #expect(EndpointModelList.parse(anthropic) == ["local-model"])
        #expect(EndpointModelList.parse(Data("garbage".utf8)).isEmpty)
    }
}

@Suite struct AnthropicMessagesTests {
    private let tool = ToolSpec(
        name: "read_file",
        description: "Read a file",
        parametersJSONSchema: #"{"type":"object","properties":{"path":{"type":"string"}}}"#,
        requires: nil
    )

    @Test func theBodyUsesSystemToolsAndToolResultBlocks() throws {
        let request = GenerationRequest(
            messages: [
                ChatMessage(role: .system, content: "Be brief."),
                ChatMessage(role: .user, content: "Read a.txt"),
                ChatMessage(
                    role: .assistant,
                    content: "Reading.",
                    toolCalls: [
                        ToolCall(id: "toolu_1", name: "read_file", argumentsJSON: #"{"path":"a.txt"}"#)
                    ]
                ),
                ChatMessage(role: .tool, content: "hello", toolCallID: "toolu_1"),
                ChatMessage(role: .tool, content: "second", toolCallID: "toolu_2"),
            ],
            tools: [tool],
            maxTokens: 4096,
            temperature: 0.6,
            enableThinking: true
        )
        let body = try #require(
            try JSONSerialization.jsonObject(with: AnthropicMessagesBody.make(request, model: "m"))
                as? [String: Any]
        )
        #expect(body["system"] as? String == "Be brief.")
        #expect(body["max_tokens"] as? Int == 4096 && body["stream"] as? Bool == true)
        let messages = try #require(body["messages"] as? [[String: Any]])
        #expect(
            messages.map { $0["role"] as? String } == ["user", "assistant", "user"],
            "tool results merge"
        )
        let assistant = try #require(messages[1]["content"] as? [[String: Any]])
        #expect(assistant.map { $0["type"] as? String } == ["text", "tool_use"])
        #expect((assistant[1]["input"] as? [String: Any])?["path"] as? String == "a.txt")
        let results = try #require(messages[2]["content"] as? [[String: Any]])
        #expect(results.map { $0["tool_use_id"] as? String } == ["toolu_1", "toolu_2"])
        let tools = try #require(body["tools"] as? [[String: Any]])
        #expect(tools[0]["name"] as? String == "read_file" && tools[0]["input_schema"] != nil)
        let thinking = try #require(body["thinking"] as? [String: Any])
        #expect(thinking["type"] as? String == "enabled")
        #expect((thinking["budget_tokens"] as? Int ?? 0) < 4096)
    }

    @Test func theStreamBecomesTextReasoningToolCallsAndUsage() {
        var parser = AnthropicStreamParser(tools: [tool])
        let lines = [
            #"event: message_start"#,
            #"data: {"type":"message_start","message":{"usage":{"input_tokens":120,"output_tokens":1}}}"#,
            #"data: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}"#,
            #"data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"Let me look."}}"#,
            #"data: {"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}"#,
            #"data: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"Reading "}}"#,
            #"data: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"it."}}"#,
            #"data: {"type":"content_block_start","index":2,"content_block":{"type":"tool_use","id":"toolu_9","name":"read_file","input":{}}}"#,
            #"data: {"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"{\"path\":"}}"#,
            #"data: {"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"\"a.txt\"}"}}"#,
            #"data: {"type":"content_block_start","index":3,"content_block":{"type":"tool_use","id":"toolu_x","name":"rm_rf","input":{}}}"#,
            #"data: {"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":42}}"#,
            "data: not json",
            #"data: {"type":"message_stop"}"#,
        ]
        var events: [GenerationEvent] = []
        for line in lines { events += parser.feed(line) }
        events += parser.finish()
        #expect(events.contains(.reasoning("Let me look.")))
        let text = events.compactMap { if case .text(let t) = $0 { t } else { nil } }.joined()
        #expect(text == "Reading it.")
        #expect(
            events.contains(
                .toolCall(ToolCall(id: "toolu_9", name: "read_file", argumentsJSON: #"{"path":"a.txt"}"#))
            )
        )
        #expect(
            events.contains { if case .malformedToolCall(let r) = $0 { r.contains("rm_rf") } else { false } }
        )
        #expect(events.last == .finished(GenerationStats(promptTokens: 120, completionTokens: 42)))
    }

    @Test func aStreamedErrorFailsTheTurn() {
        var parser = AnthropicStreamParser(tools: [])
        _ = parser.feed(#"data: {"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}"#)
        #expect(parser.error == "Overloaded")
    }
}
