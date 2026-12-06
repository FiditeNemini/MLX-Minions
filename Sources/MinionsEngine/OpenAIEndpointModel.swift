import Foundation
import MinionsCore

/// A model behind an OpenAI-compatible server on this Mac (llama-server, LM Studio), streamed over
/// `/chat/completions`, loopback hosts only. Benchmark baselines, and (llama-engine, D-039) GGUF
/// models on the app's own llama-server, tools included.
public struct OpenAIEndpointModel: ChatModel {
    public let endpoint: URL
    public let model: String
    /// Sent as a bearer token when set (llama-server's `--api-key`).
    public var apiKey: String?

    /// `localNetwork` (D-101, external engines): also allow addresses on the local network.
    public init(endpoint: String, model: String, apiKey: String? = nil, localNetwork: Bool = false) throws {
        guard let url = URL(string: endpoint), url.scheme == "http" || url.scheme == "https",
            let host = url.host(),
            ["127.0.0.1", "localhost", "::1"].contains(host)
                || (localNetwork && EndpointAddress.isLocal(host))
        else {
            throw MinionsError.modelUnavailable(
                localNetwork
                    ? "the endpoint must be on this Mac or the local network"
                    : "the endpoint must be http(s) on this Mac (127.0.0.1 or localhost)"
            )
        }
        self.endpoint = url
        self.model = model
        self.apiKey = apiKey
    }

    public var modelName: String { model }

    /// D-123: the endpoint's own session. `URLSession.shared` allows 6 connections per host, so a
    /// 7th generation at once on a local llama-server (8 slots) waited, reused a connection the
    /// server had closed and failed with "The network connection was lost". Streams are long-lived
    /// and per request, so allow plenty, and cache nothing (prompts and answers stay in memory).
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = 64
        config.urlCache = nil
        return URLSession(configuration: config)
    }()

    public func generate(_ request: GenerationRequest) -> AsyncThrowingStream<GenerationEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var http = URLRequest(url: endpoint.appendingPathComponent("chat/completions"))
                    http.httpMethod = "POST"
                    http.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    if let apiKey { http.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
                    http.httpBody = try OpenAIChatBody.make(request, model: model)
                    let (bytes, response) = try await Self.session.bytes(for: http)
                    if let status = (response as? HTTPURLResponse)?.statusCode, status != 200 {
                        throw MinionsError.modelUnavailable(
                            "\(endpoint.absoluteString) answered HTTP \(status)"
                        )
                    }
                    var parser = OpenAIStreamParser(tools: request.tools)
                    for try await line in bytes.lines {
                        for event in parser.feed(line) { continuation.yield(event) }
                    }
                    for event in parser.finish() { continuation.yield(event) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// Server-sent event lines of a streamed chat completion → generation events. Reasoning arrives as
/// `reasoning_content` (llama-server, LM Studio) or inline `<think>` tags in `content`. Malformed
/// lines are skipped: the server is untrusted input too.
public struct OpenAIStreamParser: Sendable {
    private var splitter = ReasoningSplitter(startsInReasoning: false)
    private var stats = GenerationStats(promptTokens: 0, completionTokens: 0)
    /// Tool calls being streamed, by their `index`: id, name and the arguments so far.
    private var pending: [Int: (id: String, name: String, arguments: String)] = [:]
    private let toolNames: Set<String>?
    /// Bounds on what a server may stream into one call (it is untrusted input).
    static let maxCalls = 16
    static let maxArgumentBytes = ToolCallRepair.maxInputBytes

    /// `tools`: the tools offered; a call naming another is reported malformed. Empty: any name.
    public init(tools: [ToolSpec] = []) {
        toolNames = tools.isEmpty ? nil : Set(tools.map(\.name))
    }

    public mutating func feed(_ line: String) -> [GenerationEvent] {
        guard line.hasPrefix("data:") else { return [] }
        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
        guard payload != "[DONE]",
            let object = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any]
        else { return [] }

        if let usage = object["usage"] as? [String: Any] {
            stats.promptTokens = (usage["prompt_tokens"] as? Int) ?? stats.promptTokens
            stats.completionTokens = (usage["completion_tokens"] as? Int) ?? stats.completionTokens
        }
        if let timings = object["timings"] as? [String: Any] {
            stats.promptTokens = (timings["prompt_n"] as? Int) ?? stats.promptTokens
            stats.completionTokens = (timings["predicted_n"] as? Int) ?? stats.completionTokens
            stats.promptSeconds = (timings["prompt_ms"] as? Double).map { $0 / 1000 }
            stats.decodeSeconds = (timings["predicted_ms"] as? Double).map { $0 / 1000 }
        }
        var events: [GenerationEvent] = []
        let choices = object["choices"] as? [[String: Any]] ?? []
        if let delta = choices.first?["delta"] as? [String: Any] {
            if let reasoning = delta["reasoning_content"] as? String, !reasoning.isEmpty {
                events.append(.reasoning(reasoning))
            }
            if let content = delta["content"] as? String, !content.isEmpty {
                events += splitter.feed(content)
            }
            for call in delta["tool_calls"] as? [[String: Any]] ?? [] {
                let index = (call["index"] as? Int) ?? pending.count
                guard index >= 0, index < Self.maxCalls else { continue }
                var entry = pending[index] ?? (id: "", name: "", arguments: "")
                if let id = call["id"] as? String, !id.isEmpty { entry.id = String(id.prefix(128)) }
                let function = call["function"] as? [String: Any]
                if let name = function?["name"] as? String, !name.isEmpty {
                    entry.name = String(name.prefix(128))
                }
                if let part = function?["arguments"] as? String,
                    entry.arguments.utf8.count + part.utf8.count <= Self.maxArgumentBytes
                {
                    entry.arguments += part
                }
                pending[index] = entry
            }
        }
        return events
    }

    /// Flushes held-back text, then the streamed tool calls in order (each checked: a known
    /// name and a JSON object of arguments), and ends with `.finished`.
    public mutating func finish() -> [GenerationEvent] {
        var events = splitter.finish()
        for index in pending.keys.sorted() {
            guard let call = pending[index] else { continue }
            events.append(Self.check(call, toolNames: toolNames))
        }
        pending = [:]
        return events + [.finished(stats)]
    }

    private static func check(
        _ call: (id: String, name: String, arguments: String),
        toolNames: Set<String>?
    ) -> GenerationEvent {
        guard !call.name.isEmpty else { return .malformedToolCall(reason: "a tool call without a tool name") }
        if let toolNames, !toolNames.contains(call.name) {
            return .malformedToolCall(reason: "\(call.name) is not one of the tools offered")
        }
        let text = call.arguments.trimmingCharacters(in: .whitespacesAndNewlines)
        let arguments = text.isEmpty ? "{}" : text
        guard (try? JSONSerialization.jsonObject(with: Data(arguments.utf8))) is [String: Any] else {
            return .malformedToolCall(reason: "\(call.name)'s arguments are not a JSON object")
        }
        let id = call.id.isEmpty ? "call_" + UUID().uuidString.prefix(8).lowercased() : call.id
        return .toolCall(ToolCall(id: id, name: call.name, argumentsJSON: arguments))
    }
}

/// The JSON body of a streamed `/chat/completions` request (llama-engine, D-039): messages with
/// their tool turns, the tools as OpenAI function schemas, sampling, and the thinking switch for
/// the chat template. Only what was asked for is sent: unset fields keep the server's defaults.
public enum OpenAIChatBody {
    public static func make(_ request: GenerationRequest, model: String) throws -> Data {
        var body: [String: Any] = [
            "model": model,
            "messages": try request.messages.map(message),
            "max_tokens": request.maxTokens,
            "temperature": request.temperature,
            "stream": true,
            "stream_options": ["include_usage": true],
        ]
        let sampling = request.sampling.clamped
        if let topP = sampling.topP { body["top_p"] = topP }
        if let topK = sampling.topK { body["top_k"] = topK }
        if let minP = sampling.minP { body["min_p"] = minP }
        if let penalty = sampling.repetitionPenalty { body["repeat_penalty"] = penalty }
        if let thinking = request.enableThinking {
            body["chat_template_kwargs"] = ["enable_thinking": thinking]
        }
        if !request.tools.isEmpty {
            body["tools"] = try request.tools.map { tool in
                guard
                    let schema = try? JSONSerialization.jsonObject(with: Data(tool.parametersJSONSchema.utf8))
                        as? [String: Any]
                else {
                    throw MinionsError.modelUnavailable("the \(tool.name) tool's schema isn't a JSON object")
                }
                return [
                    "type": "function",
                    "function": ["name": tool.name, "description": tool.description, "parameters": schema],
                ] as [String: Any]
            }
        }
        return try JSONSerialization.data(withJSONObject: body)
    }

    private static func message(_ m: ChatMessage) throws -> [String: Any] {
        var out: [String: Any] = ["role": m.role.rawValue, "content": m.content]
        // rt-006 (D-076): images as OpenAI content parts, inlined as data URLs (the server is on
        // this Mac; the files were sanitised by ImageIntake).
        if !m.images.isEmpty {
            var parts: [[String: Any]] = [["type": "text", "text": m.content]]
            for image in m.images {
                let data = try Data(contentsOf: image.file)
                guard data.count <= ImageIntake.maxInputBytes else {
                    throw MinionsError.modelUnavailable("an image is too large to send")
                }
                parts.append([
                    "type": "image_url",
                    "image_url": ["url": "data:\(image.mediaType);base64,\(data.base64EncodedString())"],
                ])
            }
            out["content"] = parts
        }
        if let id = m.toolCallID { out["tool_call_id"] = id }
        if !m.toolCalls.isEmpty {
            out["tool_calls"] = m.toolCalls.map { call in
                [
                    "id": call.id, "type": "function",
                    "function": ["name": call.name, "arguments": call.argumentsJSON],
                ] as [String: Any]
            }
        }
        return out
    }
}
