import Foundation

/// Who the assistant is speaking for. The only product-specific input the prompts and the
/// feedback report need, so the rest of the template stays unchanged between apps.
public struct HelpProduct: Sendable, Equatable {
    /// "KreaForge".
    public var name: String
    /// Completes "<name> is …": "a Mac app that runs the Krea 2 text-to-image model on device
    /// (generation, LoRAs, upscaling, training, a local server)".
    public var summary: String
    /// Shown in the UI: "Qwen3-VL", "Qwen3.5".
    public var modelName: String
    /// Suggested first questions on the empty Ask screen.
    public var starters: [String]

    public init(name: String, summary: String, modelName: String, starters: [String] = []) {
        self.name = name
        self.summary = summary
        self.modelName = modelName
        self.starters = starters
    }
}

/// One chat message. INSTANTIATE: drop this file if the app's Core already has a `HelpMessage`
/// with the same shape.
public struct HelpMessage: Sendable, Equatable, Codable {
    public enum Role: String, Sendable, Codable { case system, user, assistant }
    public var role: Role
    public var content: String

    public init(_ role: Role, _ content: String) {
        self.role = role
        self.content = content
    }
}
