import Foundation

/// D-142: notes from the system added to sandbox results. Guidance only: the boundary is the
/// offline container and the stop rule (D-069), which don't change.
///
/// lineup-bench (8 Dec): larger models met `EAI_AGAIN` from `npm install`, then probed the
/// network (`curl`, `ping`, sockets from code) until the third risky call stopped the task with
/// no answer. They were never told why the install failed, nor that the probes counted.
public enum OfflineHints {
    /// The start of the offline note (tests look for it).
    public static let offlineMarker =
        "(From the system, not the user.) That failed because this sandbox has no network"

    /// Signs in a command's output that it failed for lack of network.
    static let networkFailure =
        #"EAI_AGAIN|ENOTFOUND|ENETUNREACH|ECONNREFUSED|getaddrinfo|Could not resolve host|Temporary failure in name resolution|Name or service not known|Network is unreachable|No route to host|Failed to establish a new connection"#

    /// The note for a `run_command` result whose output shows a network failure, else nil.
    public static func note(tool: String, output: String) -> String? {
        guard tool == "run_command",
            output.range(of: networkFailure, options: [.regularExpression, .caseInsensitive]) != nil
        else { return nil }
        return "\n\n" + offlineMarker
            + ", by design. No command, cache, mirror or setting inside it can reach the internet, so "
            + "don't look for a way round: say what couldn't be done and finish, or say the task needs the Web grant."
    }

    /// The warning on a risky call that ran in stop mode, `left` risky calls before the stop.
    public static func riskWarning(why: String, left: Int) -> String {
        let when =
            left <= 1
            ? "the next risky call stops this task" : "after \(left) more risky calls this task stops"
        return "\n\n(From the system, not the user.) This call \(why), which counts as risky in an offline "
            + "sandbox: \(when) before it gets an answer. Finish with what you have instead."
    }
}
