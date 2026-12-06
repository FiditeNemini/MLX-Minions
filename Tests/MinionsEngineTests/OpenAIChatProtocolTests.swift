import Foundation
import MinionsCore
import Testing

@testable import MinionsEngine

// llama-engine (D-039): agents on llama-server need tools over the OpenAI chat protocol:
// requests carry tool schemas and earlier tool turns; streamed `tool_calls` deltas come back as
// tool calls (untrusted: arguments must be a JSON object).

private func json(_ data: Data) throws -> [String: Any] {
    try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
}

@Suite struct OpenAIChatProtocolTests {
    let tool = ToolSpec(
        name: "read_file",
        description: "Read a file",
        parametersJSONSchema: #"{"type":"object","properties":{"path":{"type":"string"}}}"#,
        requires: nil
    )

    @Test func requestCarriesToolsToolTurnsAndThinkingSwitch() throws {
        let request = GenerationRequest(
            messages: [
                ChatMessage(role: .user, content: "hi"),
                ChatMessage(
                    role: .assistant,
                    content: "",
                    toolCalls: [ToolCall(id: "c1", name: "read_file", argumentsJSON: #"{"path":"a"}"#)]
                ),
                ChatMessage(role: .tool, content: "text", toolCallID: "c1"),
            ],
            tools: [tool],
            maxTokens: 100,
            temperature: 0.2,
            sampling: Sampling(topK: 20, repetitionPenalty: 1.1),
            enableThinking: false
        )
        let body = try json(try OpenAIChatBody.make(request, model: "m"))
        #expect(body["model"] as? String == "m")
        #expect(body["stream"] as? Bool == true)
        #expect(body["top_k"] as? Int == 20)
        #expect(body["repeat_penalty"] as? Double == 1.1)
        #expect((body["chat_template_kwargs"] as? [String: Any])?["enable_thinking"] as? Bool == false)
        let tools = try #require(body["tools"] as? [[String: Any]])
        let function = try #require(tools.first?["function"] as? [String: Any])
        #expect(tools.first?["type"] as? String == "function")
        #expect(function["name"] as? String == "read_file")
        #expect((function["parameters"] as? [String: Any])?["type"] as? String == "object")
        let messages = try #require(body["messages"] as? [[String: Any]])
        let calls = try #require(messages[1]["tool_calls"] as? [[String: Any]])
        #expect(calls.first?["id"] as? String == "c1")
        #expect((calls.first?["function"] as? [String: Any])?["arguments"] as? String == #"{"path":"a"}"#)
        #expect(messages[2]["role"] as? String == "tool")
        #expect(messages[2]["tool_call_id"] as? String == "c1")
    }

    @Test func noToolsMeansNoToolsField() throws {
        let body = try json(
            try OpenAIChatBody.make(
                GenerationRequest(messages: [.init(role: .user, content: "x")]),
                model: "m"
            )
        )
        #expect(body["tools"] == nil)
        #expect(body["chat_template_kwargs"] == nil)
    }

    @Test func aBadSchemaIsRefusedBeforeSending() {
        let bad = ToolSpec(name: "t", description: "", parametersJSONSchema: "not json", requires: nil)
        #expect(throws: (any Error).self) {
            try OpenAIChatBody.make(GenerationRequest(messages: [], tools: [bad]), model: "m")
        }
    }

    @Test func streamedToolCallDeltasBecomeToolCalls() {
        var parser = OpenAIStreamParser()
        let lines = [
            #"data: {"choices":[{"delta":{"content":"Let me look."}}]}"#,
            #"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_1","type":"function","function":{"name":"read_file","arguments":""}}]}}]}"#,
            #"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\"path\":"}}]}}]}"#,
            #"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"a.txt\"}"}}]}}]}"#,
            #"data: {"choices":[{"delta":{"tool_calls":[{"index":1,"function":{"name":"list_files","arguments":"{}"}}]}}]}"#,
            #"data: {"choices":[{"finish_reason":"tool_calls","delta":{}}],"usage":{"prompt_tokens":10,"completion_tokens":5}}"#,
            "data: [DONE]",
        ]
        var events: [GenerationEvent] = []
        for line in lines { events += parser.feed(line) }
        events += parser.finish()
        #expect(events.first == .text("Let me look."))
        let calls = events.compactMap { if case .toolCall(let c) = $0 { c } else { nil } }
        #expect(calls.count == 2)
        #expect(calls[0] == ToolCall(id: "call_1", name: "read_file", argumentsJSON: #"{"path":"a.txt"}"#))
        #expect(calls[1].name == "list_files" && !calls[1].id.isEmpty)
        #expect(events.last == .finished(GenerationStats(promptTokens: 10, completionTokens: 5)))
    }

    @Test func unreadableArgumentsAreAMalformedCallNotARun() {
        var parser = OpenAIStreamParser()
        _ = parser.feed(
            #"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"x","function":{"name":"read_file","arguments":"{\"path\": "}}]}}]}"#
        )
        let events = parser.finish()
        #expect(events.contains { if case .malformedToolCall = $0 { true } else { false } })
        #expect(!events.contains { if case .toolCall = $0 { true } else { false } })
    }

    @Test func imagesGoAsDataURLParts() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("p-\(UUID().uuidString).png")
        try Data([1, 2, 3]).write(to: file)
        let image = ChatImage(file: file, mediaType: "image/png", width: 1, height: 1, source: "attached")
        let body = try json(
            try OpenAIChatBody.make(
                GenerationRequest(messages: [
                    ChatMessage(role: .user, content: "what is it?", images: [image])
                ]),
                model: "m"
            )
        )
        let parts = try #require(
            (body["messages"] as? [[String: Any]])?.first?["content"] as? [[String: Any]]
        )
        #expect(parts.first?["text"] as? String == "what is it?")
        #expect(
            (parts.last?["image_url"] as? [String: Any])?["url"] as? String == "data:image/png;base64,AQID"
        )
    }
}

/// D-123: llama-server serves N slots at once, but URLSession.shared allows 6 connections per
/// host; the 7th concurrent generation waited, reused a connection the server had closed, and
/// failed with "The network connection was lost".
@Suite struct OpenAIEndpointSessionTests {
    @Test func aLocalServerGetsMoreConnectionsThanItHasSlots() {
        let config = OpenAIEndpointModel.session.configuration
        #expect(config.httpMaximumConnectionsPerHost >= 32)
        #expect(config.urlCache == nil)
    }
}
