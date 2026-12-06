import Foundation

/// One turn in a model conversation.
public struct ChatMessage: Codable, Hashable, Sendable {
    public enum Role: String, Codable, Sendable { case system, user, assistant, tool }

    public var role: Role
    public var content: String
    /// Set on `.tool` messages: which call this result answers.
    public var toolCallID: String?
    /// Set on `.assistant` messages: the tool calls the model made in this turn, so the chat
    /// template renders them as real tool-call turns.
    public var toolCalls: [ToolCall]
    /// rt-006 (D-076): images the model sees with this message (user turns), already sanitised
    /// (`ImageIntake`) and kept as files the message points to.
    public var images: [ChatImage]

    public init(
        role: Role,
        content: String,
        toolCallID: String? = nil,
        toolCalls: [ToolCall] = [],
        images: [ChatImage] = []
    ) {
        self.role = role
        self.content = content
        self.toolCallID = toolCallID
        self.toolCalls = toolCalls
        self.images = images
    }

    private enum CodingKeys: String, CodingKey { case role, content, toolCallID, toolCalls, images }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        role = try c.decode(Role.self, forKey: .role)
        content = try c.decode(String.self, forKey: .content)
        toolCallID = try c.decodeIfPresent(String.self, forKey: .toolCallID)
        toolCalls = try c.decodeIfPresent([ToolCall].self, forKey: .toolCalls) ?? []
        images = try c.decodeIfPresent([ChatImage].self, forKey: .images) ?? []
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(role, forKey: .role)
        try c.encode(content, forKey: .content)
        try c.encodeIfPresent(toolCallID, forKey: .toolCallID)
        try c.encode(toolCalls, forKey: .toolCalls)
        if !images.isEmpty { try c.encode(images, forKey: .images) }
    }
}

/// rt-006 (D-076): an image a message carries: a sanitised PNG or JPEG file on this Mac (an
/// artifact, or a task's own image file), its size in pixels, and where it came from (shown to
/// the user, never to decide anything).
public struct ChatImage: Codable, Hashable, Sendable {
    public var file: URL
    public var mediaType: String
    public var width: Int
    public var height: Int
    /// "attached", "view_image: plots/a.png", "web_screenshot: https://…", "pdf: report.pdf p.3".
    public var source: String

    public init(file: URL, mediaType: String, width: Int, height: Int, source: String) {
        self.file = file
        self.mediaType = mediaType
        self.width = width
        self.height = height
        self.source = source
    }
}

/// A tool the model may call. `parametersJSONSchema` is the contract the arguments are
/// validated against before any handler runs.
public struct ToolSpec: Codable, Hashable, Sendable {
    public var name: String
    public var description: String
    public var parametersJSONSchema: String
    /// The capability a task needs before this tool is offered or run.
    public var requires: Capability?

    public init(name: String, description: String, parametersJSONSchema: String, requires: Capability?) {
        self.name = name
        self.description = description
        self.parametersJSONSchema = parametersJSONSchema
        self.requires = requires
    }
}

/// A tool call parsed from model output. Untrusted input until validated.
public struct ToolCall: Codable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var argumentsJSON: String

    public init(id: String, name: String, argumentsJSON: String) {
        self.id = id
        self.name = name
        self.argumentsJSON = argumentsJSON
    }
}

/// Errors that cross module boundaries. Each entry point turns these into a clear message.
public enum MinionsError: Error, LocalizedError, Equatable, Sendable {
    case notImplemented(String)
    case capabilityNotGranted(Capability)
    case modelUnavailable(String)
    case sandboxUnavailable(String)

    public var errorDescription: String? {
        switch self {
        case .notImplemented(let what): "Not implemented yet: \(what)."
        case .capabilityNotGranted(let c): "This task has no \(c.rawValue) grant."
        case .modelUnavailable(let why): "The language model isn't available: \(why)"
        case .sandboxUnavailable(let why): "The sandbox isn't available: \(why)"
        }
    }
}
