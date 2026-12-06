import Foundation
import MinionsEngine

/// D-081: the context sizes offered for a model (Settings ▸ Models) and an agent (agent editor),
/// and what the editor says when an agent asks for more than its model allows.
public enum ContextLimitChoices {
    public static let sizes = [8192, 16_384, 32_768, 65_536, 131_072, 262_144]

    /// "32K", "256K"; sizes that aren't whole K show in full.
    public static func label(_ tokens: Int) -> String {
        tokens % 1024 == 0
            ? "\(tokens / 1024)K" : tokens.formatted(.number.grouping(.automatic))
    }

    /// D-083: "Default (32K)", or the window when it is smaller ("Default (16K)" for GGUF).
    public static func modelDefaultLabel(native: Int?) -> String {
        "Default (\(label(ContextBudget.modelLimit(native: native, chosen: nil))))"
    }

    /// "256K tokens (the model's full window)".
    public static func fullLabel(_ tokens: Int) -> String {
        "\(label(tokens)) tokens (the model's full window)"
    }

    /// Sizes up to the model's own window, the window itself included, without the default's size
    /// (the Default row stands for it). Unknown window: every listed size.
    public static func modelChoices(native: Int?) -> [Int] {
        let fallback = ContextBudget.modelLimit(native: native, chosen: nil)
        guard let native else { return sizes.filter { $0 != fallback } }
        return (sizes.filter { $0 < native } + [native]).filter { $0 != fallback }
    }

    /// The sizes below the window, plus the current limit if it isn't one of them.
    public static func modelChoices(native: Int?, current: Int?) -> [Int] {
        let below = modelChoices(native: native)
        guard let current, current > 0, !below.contains(current) else { return below }
        return (below + [current]).sorted()
    }

    /// Every size, plus the agent's current one if it isn't a listed size.
    public static func agentChoices(current: Int?) -> [Int] {
        guard let current, current > 0, !sizes.contains(current) else { return sizes }
        return (sizes + [current]).sorted()
    }

    /// BUG-09: only sizes below the model's limit are offered (the "Model's limit" row stands for
    /// the limit itself); an agent already set above it keeps its value showing, with the note.
    public static func agentChoices(current: Int?, modelLimit: Int?) -> [Int] {
        guard let modelLimit else { return agentChoices(current: current) }
        var choices = sizes.filter { $0 < modelLimit }
        if let current, current > 0, !choices.contains(current) { choices.append(current) }
        return choices.sorted()
    }

    /// Shown under the agent's choice when its model allows less.
    public static func agentNote(agent: Int?, modelLimit: Int?) -> String? {
        guard let agent, agent > 0, let modelLimit, agent > modelLimit else { return nil }
        return "This agent's model allows \(label(modelLimit)) tokens, so that limit applies."
    }
}
