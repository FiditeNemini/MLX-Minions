import Foundation
import MinionsCore

// external-engine (D-101): a model served by another program at an address on this Mac or the
// local network, spoken to in the OpenAI style (`/v1/chat/completions`) or the Anthropic style
// (`/v1/messages`). It is a folder in the models folder holding `engine.json` (no weights), so
// it is picked, pinned and removed like any model; its key, if any, is in the Keychain.

/// Which addresses an external engine may have: this Mac and the local network only, so task
/// content never leaves it. Public addresses are refused.
public enum EndpointAddress {
    /// "192.168.1.20:8000" → http://192.168.1.20:8000/v1; nil when not allowed. A path other than
    /// empty or "/v1", credentials, a query or a fragment are refused.
    public static func normalize(_ text: String) -> URL? {
        var raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, raw.utf8.count <= 512 else { return nil }
        if !raw.contains("://") { raw = "http://" + raw }
        guard var parts = URLComponents(string: raw), let scheme = parts.scheme?.lowercased(),
            scheme == "http" || scheme == "https", let host = parts.host, !host.isEmpty,
            parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
            ["", "/", "/v1", "/v1/"].contains(parts.path), isLocal(host)
        else { return nil }
        parts.scheme = scheme
        parts.path = "/v1"
        return parts.url
    }

    /// What the address means for the user's data, for the Add External Engine sheet.
    public static func note(for text: String) -> String {
        guard let url = normalize(text) else {
            return "Not allowed: only this Mac or your local network (for example 192.168.1.20:8000)."
        }
        if isLoopback(url) { return "On this Mac: prompts stay here." }
        return url.scheme == "https"
            ? "On your local network: prompts and the files agents read go to that machine, encrypted."
            : "On your local network: prompts and the files agents read go to that machine, unencrypted (http)."
    }

    /// A network error in words the user can act on (D-101); other errors pass through.
    public static func explain(_ error: any Error, endpoint: URL) -> any Error {
        guard let url = error as? URLError else { return error }
        let place = (endpoint.host() ?? "the server") + (endpoint.port.map { ":\($0)" } ?? "")
        let text =
            switch url.code {
            case .cannotConnectToHost, .networkConnectionLost:
                "Nothing answered at \(place). Is the server running, and is the port right?"
            case .timedOut: "\(place) didn't answer in time."
            case .cannotFindHost, .dnsLookupFailed: "\(place) couldn't be found on the network."
            case .notConnectedToInternet: "This Mac isn't connected to a network."
            case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
                .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot:
                "\(place) answered, but its HTTPS certificate isn't trusted."
            default: "Couldn't talk to \(place) (\(url.code.rawValue))."
            }
        return MinionsError.modelUnavailable(text)
    }

    public static func isLoopback(_ url: URL) -> Bool {
        guard let host = url.host()?.lowercased() else { return false }
        return ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host) || host.hasPrefix("127.")
    }

    static func isLocal(_ rawHost: String) -> Bool {
        let host = rawHost.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if host == "localhost" || host.hasSuffix(".local") { return true }
        let v4 = host.split(separator: ".", omittingEmptySubsequences: false).compactMap { UInt8($0) }
        if v4.count == 4, host.split(separator: ".").count == 4 {
            switch (v4[0], v4[1]) {
            case (127, _), (10, _), (192, 168), (169, 254): return true
            case (172, let b) where (16...31).contains(b): return true
            default: return false
            }
        }
        guard host.contains(":") else { return false }  // any other name: refused
        if host == "::1" { return true }
        let first = host.split(separator: ":").first.map(String.init) ?? ""
        guard let word = UInt16(first, radix: 16) else { return false }
        return word & 0xFE00 == 0xFC00 || word & 0xFFC0 == 0xFE80  // unique local, link-local
    }
}

/// `engine.json` in a models-folder entry.
public struct ExternalEngineSpec: Codable, Hashable, Sendable {
    public enum Flavour: String, Codable, CaseIterable, Sendable {
        case openAI = "openai"
        case anthropic

        public var title: String {
            self == .openAI ? "OpenAI style (/v1/chat/completions)" : "Claude style (/v1/messages)"
        }
    }

    public struct Problem: Error, Equatable, Sendable, CustomStringConvertible {
        public let description: String
        init(_ description: String) { self.description = description }
    }

    public static let fileName = "engine.json"
    public static let format = 1
    public static let defaultContext = 32_768
    static let keys: Set<String> = ["format", "flavour", "address", "model", "contextWindow"]

    public var flavour: Flavour
    /// As typed ("192.168.1.20:8000"); `endpoint` is the checked URL.
    public var address: String
    /// The model id the server serves.
    public var model: String
    public var contextWindow: Int

    public init(flavour: Flavour, address: String, model: String, contextWindow: Int = defaultContext) {
        self.flavour = flavour
        self.address = address
        self.model = model
        self.contextWindow = contextWindow
    }

    /// The checked base URL (ends in /v1). Only valid specs exist (`decode` and `validate`).
    public var endpoint: URL { EndpointAddress.normalize(address) ?? URL(string: "http://127.0.0.1/v1")! }

    public func validate() throws(Problem) {
        guard EndpointAddress.normalize(address) != nil else {
            throw Problem(
                "the address must be on this Mac or the local network (for example 192.168.1.20:8000)"
            )
        }
        let name = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf8.count <= 256, !name.contains(where: \.isNewline) else {
            throw Problem("give the model id the server serves")
        }
        guard AgentContextLimit.range.contains(contextWindow) else {
            throw Problem("the context must be from 2,048 to 10M tokens")
        }
    }

    public static func decode(_ data: Data) throws(Problem) -> ExternalEngineSpec {
        guard data.count <= 16 * 1024,
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw Problem("engine.json isn't a JSON object") }
        if let extra = object.keys.sorted().first(where: { !keys.contains($0) }) {
            throw Problem("unknown key \"\(extra)\" in engine.json")
        }
        guard object["format"] as? Int == format else {
            throw Problem("engine.json's format must be \(format)")
        }
        guard let raw = object["flavour"] as? String, let flavour = Flavour(rawValue: raw) else {
            throw Problem("the flavour must be \"openai\" or \"anthropic\"")
        }
        let spec = ExternalEngineSpec(
            flavour: flavour,
            address: object["address"] as? String ?? "",
            model: (object["model"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            contextWindow: object["contextWindow"] as? Int ?? defaultContext
        )
        try spec.validate()
        return spec
    }

    public func encoded() throws -> Data {
        let object: [String: Any] = [
            "format": Self.format, "flavour": flavour.rawValue, "address": address, "model": model,
            "contextWindow": contextWindow,
        ]
        return try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    }

    /// The spec in a models-folder entry, if it is an external engine.
    public static func read(folder: URL) -> ExternalEngineSpec? {
        let file = folder.appendingPathComponent(fileName)
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? decode(data)
    }
}

/// `GET /v1/models` in either style: `{"data": [{"id": ...}]}`.
public enum EndpointModelList {
    public static func parse(_ data: Data) -> [String] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let list = object["data"] as? [[String: Any]]
        else { return [] }
        return list.compactMap { $0["id"] as? String }.filter { !$0.isEmpty && $0.utf8.count <= 256 }.prefix(
            500
        )
        .map { $0 }
    }

    /// Asks the server which models it serves (a few seconds at most).
    public static func fetch(_ endpoint: URL, flavour: ExternalEngineSpec.Flavour, apiKey: String?)
        async throws
        -> [String]
    {
        var http = URLRequest(url: endpoint.appendingPathComponent("models"), timeoutInterval: 5)
        AnthropicMessagesModel.authorise(&http, flavour: flavour, apiKey: apiKey)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: http)
        } catch {
            throw EndpointAddress.explain(error, endpoint: endpoint)
        }
        if let status = (response as? HTTPURLResponse)?.statusCode, status != 200 {
            throw MinionsError.modelUnavailable("\(endpoint.absoluteString) answered HTTP \(status)")
        }
        return parse(data)
    }
}

// MARK: Anthropic (Claude) style

/// A model behind an Anthropic-style server (`/v1/messages`, streamed), local network only.
public struct AnthropicMessagesModel: ChatModel {
    public let endpoint: URL
    public let model: String
    public var apiKey: String?
    static let version = "2023-06-01"

    public init(endpoint: URL, model: String, apiKey: String? = nil) {
        self.endpoint = endpoint
        self.model = model
        self.apiKey = apiKey
    }

    public var modelName: String { model }

    static func authorise(_ http: inout URLRequest, flavour: ExternalEngineSpec.Flavour, apiKey: String?) {
        switch flavour {
        case .openAI:
            if let apiKey { http.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        case .anthropic:
            http.setValue(version, forHTTPHeaderField: "anthropic-version")
            if let apiKey { http.setValue(apiKey, forHTTPHeaderField: "x-api-key") }
        }
    }

    public func generate(_ request: GenerationRequest) -> AsyncThrowingStream<GenerationEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var http = URLRequest(url: endpoint.appendingPathComponent("messages"))
                    http.httpMethod = "POST"
                    http.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    Self.authorise(&http, flavour: .anthropic, apiKey: apiKey)
                    http.httpBody = try AnthropicMessagesBody.make(request, model: model)
                    let (bytes, response) = try await URLSession.shared.bytes(for: http)
                    if let status = (response as? HTTPURLResponse)?.statusCode, status != 200 {
                        throw MinionsError.modelUnavailable(
                            "\(endpoint.absoluteString) answered HTTP \(status)"
                        )
                    }
                    var parser = AnthropicStreamParser(tools: request.tools)
                    for try await line in bytes.lines {
                        for event in parser.feed(line) { continuation.yield(event) }
                        if let error = parser.error {
                            throw MinionsError.modelUnavailable("the server reported: \(error)")
                        }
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

/// The JSON body of a streamed `/v1/messages` request: system text apart, user/assistant turns
/// alternating (consecutive tool results merge into one user turn), tool calls as `tool_use`
/// blocks, results as `tool_result` blocks, images as base64 blocks.
public enum AnthropicMessagesBody {
    public static func make(_ request: GenerationRequest, model: String) throws -> Data {
        let system = request.messages.filter { $0.role == .system }.map(\.content).joined(separator: "\n\n")
        var turns: [(role: String, blocks: [[String: Any]])] = []
        for m in request.messages where m.role != .system {
            let role = m.role == .assistant ? "assistant" : "user"
            let blocks = try Self.blocks(m)
            guard !blocks.isEmpty else { continue }
            if let last = turns.last, last.role == role {
                turns[turns.count - 1].blocks += blocks
            } else {
                turns.append((role, blocks))
            }
        }
        var body: [String: Any] = [
            "model": model,
            "max_tokens": request.maxTokens,
            "messages": turns.map { ["role": $0.role, "content": $0.blocks] as [String: Any] },
            "stream": true,
            "temperature": request.temperature,
        ]
        if !system.isEmpty { body["system"] = system }
        let sampling = request.sampling.clamped
        if let topP = sampling.topP { body["top_p"] = topP }
        if let topK = sampling.topK { body["top_k"] = topK }
        if request.enableThinking == true, request.maxTokens > 2048 {
            body["thinking"] = ["type": "enabled", "budget_tokens": max(1024, request.maxTokens / 2)]
        }
        if !request.tools.isEmpty {
            body["tools"] = try request.tools.map { tool in
                guard
                    let schema = try? JSONSerialization.jsonObject(with: Data(tool.parametersJSONSchema.utf8))
                        as? [String: Any]
                else {
                    throw MinionsError.modelUnavailable("the \(tool.name) tool's schema isn't a JSON object")
                }
                return ["name": tool.name, "description": tool.description, "input_schema": schema]
                    as [String: Any]
            }
        }
        return try JSONSerialization.data(withJSONObject: body)
    }

    private static func blocks(_ m: ChatMessage) throws -> [[String: Any]] {
        if m.role == .tool {
            return [["type": "tool_result", "tool_use_id": m.toolCallID ?? "", "content": m.content]]
        }
        var out: [[String: Any]] = []
        if !m.content.isEmpty { out.append(["type": "text", "text": m.content]) }
        for image in m.images {
            let data = try Data(contentsOf: image.file)
            guard data.count <= ImageIntake.maxInputBytes else {
                throw MinionsError.modelUnavailable("an image is too large to send")
            }
            out.append([
                "type": "image",
                "source": [
                    "type": "base64", "media_type": image.mediaType, "data": data.base64EncodedString(),
                ],
            ])
        }
        for call in m.toolCalls {
            let input =
                (try? JSONSerialization.jsonObject(with: Data(call.argumentsJSON.utf8)) as? [String: Any])
                ?? [:]
            out.append(["type": "tool_use", "id": call.id, "name": call.name, "input": input])
        }
        return out
    }
}

/// Server-sent events of a streamed `/v1/messages` response → generation events. Text blocks
/// stream as text (with inline `<think>` split off), thinking blocks as reasoning, tool_use
/// blocks gather their JSON and are checked at the end. Malformed lines are skipped.
public struct AnthropicStreamParser: Sendable {
    private var splitter = ReasoningSplitter(startsInReasoning: false)
    private var stats = GenerationStats(promptTokens: 0, completionTokens: 0)
    private var calls: [Int: (id: String, name: String, arguments: String)] = [:]
    private let toolNames: Set<String>?
    /// The server's error, if it streamed one.
    public private(set) var error: String?

    public init(tools: [ToolSpec] = []) {
        toolNames = tools.isEmpty ? nil : Set(tools.map(\.name))
    }

    public mutating func feed(_ line: String) -> [GenerationEvent] {
        guard line.hasPrefix("data:"),
            let object = try? JSONSerialization.jsonObject(with: Data(line.dropFirst(5).utf8))
                as? [String: Any],
            let type = object["type"] as? String
        else { return [] }
        switch type {
        case "message_start":
            let usage = (object["message"] as? [String: Any])?["usage"] as? [String: Any]
            stats.promptTokens = usage?["input_tokens"] as? Int ?? stats.promptTokens
        case "message_delta":
            let usage = object["usage"] as? [String: Any]
            stats.completionTokens = usage?["output_tokens"] as? Int ?? stats.completionTokens
            if let input = usage?["input_tokens"] as? Int { stats.promptTokens = input }
        case "content_block_start":
            guard let index = object["index"] as? Int, (0..<64).contains(index),
                let block = object["content_block"] as? [String: Any], block["type"] as? String == "tool_use"
            else { return [] }
            calls[index] = (
                String((block["id"] as? String ?? "").prefix(128)),
                String((block["name"] as? String ?? "").prefix(128)),
                ""
            )
        case "content_block_delta":
            guard let delta = object["delta"] as? [String: Any] else { return [] }
            switch delta["type"] as? String {
            case "text_delta":
                if let text = delta["text"] as? String, !text.isEmpty { return splitter.feed(text) }
            case "thinking_delta":
                if let text = delta["thinking"] as? String, !text.isEmpty { return [.reasoning(text)] }
            case "input_json_delta":
                if let index = object["index"] as? Int, var call = calls[index],
                    let part = delta["partial_json"] as? String,
                    call.arguments.utf8.count + part.utf8.count <= ToolCallRepair.maxInputBytes
                {
                    call.arguments += part
                    calls[index] = call
                }
            default: break
            }
        case "error":
            error = String(
                (((object["error"] as? [String: Any])?["message"] as? String) ?? "an error").prefix(300)
            )
        default: break
        }
        return []
    }

    public mutating func finish() -> [GenerationEvent] {
        var events = splitter.finish()
        for index in calls.keys.sorted() {
            guard let call = calls[index] else { continue }
            events.append(Self.check(call, toolNames: toolNames))
        }
        calls = [:]
        return events + [.finished(stats)]
    }

    private static func check(_ call: (id: String, name: String, arguments: String), toolNames: Set<String>?)
        -> GenerationEvent
    {
        guard !call.name.isEmpty else { return .malformedToolCall(reason: "a tool call without a tool name") }
        if let toolNames, !toolNames.contains(call.name) {
            return .malformedToolCall(reason: "\(call.name) is not one of the tools offered")
        }
        let text = call.arguments.trimmingCharacters(in: .whitespacesAndNewlines)
        let arguments = text.isEmpty ? "{}" : text
        guard (try? JSONSerialization.jsonObject(with: Data(arguments.utf8))) is [String: Any] else {
            return .malformedToolCall(reason: "\(call.name)'s arguments are not a JSON object")
        }
        let id = call.id.isEmpty ? "toolu_" + UUID().uuidString.prefix(8).lowercased() : call.id
        return .toolCall(ToolCall(id: id, name: call.name, argumentsJSON: arguments))
    }
}

extension ExternalEngineSpec {
    /// The Keychain entry holding an engine's API key (the folder name, hex-encoded: credential
    /// keys allow only a few characters).
    public static func credentialKey(folder name: String) throws -> CredentialKey {
        try CredentialKey("engine-" + name.utf8.prefix(60).map { String(format: "%02x", $0) }.joined())
    }

    /// The client for this engine.
    public func client(apiKey: String?) throws -> any ChatModel {
        switch flavour {
        case .anthropic:
            AnthropicMessagesModel(endpoint: endpoint, model: model, apiKey: apiKey)
        case .openAI:
            try OpenAIEndpointModel(
                endpoint: endpoint.absoluteString,
                model: model,
                apiKey: apiKey,
                localNetwork: true
            )
        }
    }
}
