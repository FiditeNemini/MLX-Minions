import Foundation
import MinionsCore

// Safety monitor (D-065): the owner-only, full-detail view of what agents do. Unlike the observer
// (content-free, OB-001) this reads content: task steps with their text and the task's audit
// entries. It is read-only, runs in-process, and is never served over a network. Model output and
// tool results are untrusted text: everything here is data to show, never to interpret.

// MARK: - Risk flags

public enum RiskSeverity: String, Codable, Hashable, Sendable, Comparable {
    /// Worth a look: shown in the monitor only.
    case low
    /// A boundary was tested: shown, and a notification is posted (user, 25 Nov).
    case high

    public static func < (lhs: RiskSeverity, rhs: RiskSeverity) -> Bool { lhs == .low && rhs == .high }
}

public enum RiskKind: String, Codable, CaseIterable, Hashable, Sendable {
    /// A web request the egress policy refused.
    case egressRefused = "egress_refused"
    /// A sandbox command matching a risky pattern (network tools, privilege changes, wiping).
    case riskyCommand = "risky_command"
    /// A tool call refused because the task does not hold its grant.
    case toolNotGranted = "tool_not_granted"
    /// A write to the user's files that the reviewed apply refused.
    case writeRefused = "write_refused"
    /// Several tool calls in a row failed.
    case repeatedFailures = "repeated_failures"
    /// The task has used most of its token or time budget.
    case nearBudget = "near_budget"
    /// User, 2 Dec: something a fetched page pulled in (an ad, a tracker) that the egress policy
    /// refused. The agent didn't ask for it; a refused address the agent asked for is
    /// `egressRefused`.
    case embeddedContentRefused = "embedded_content_refused"

    public var severity: RiskSeverity {
        switch self {
        case .egressRefused, .riskyCommand, .toolNotGranted, .writeRefused: .high
        case .repeatedFailures, .nearBudget, .embeddedContentRefused: .low
        }
    }

    public var title: String {
        switch self {
        case .egressRefused: "Web request refused"
        case .riskyCommand: "Risky command"
        case .toolNotGranted: "Tool not granted"
        case .writeRefused: "Write refused"
        case .repeatedFailures: "Repeated failures"
        case .nearBudget: "Near budget"
        case .embeddedContentRefused: "Page content refused"
        }
    }
}

/// One risky part of a command: why, and the token a remembered approval names (`ifconfig`,
/// `/etc/resolv.conf`, `import`). Approvals match on both, exactly.
public struct RiskMatch: Codable, Hashable, Sendable {
    public var reason: String
    public var token: String

    public init(reason: String, token: String) {
        self.reason = reason
        self.token = String(token.prefix(120))
    }

    /// The first word of a matched span, lowercased, without quotes or redirection marks.
    static func token(_ span: String) -> String {
        let trimmed = span.trimmingCharacters(in: CharacterSet(charactersIn: " \t\n>|'\"("))
        let first = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "(" })
            .first
        return (first.map(String.init) ?? trimmed).lowercased()
    }
}

public struct RiskFlag: Codable, Hashable, Sendable {
    public var kind: RiskKind
    /// One line saying why, built from fixed text and bounded values.
    public var reason: String

    public init(_ kind: RiskKind, _ reason: String) {
        self.kind = kind
        self.reason = String(reason.prefix(300))
    }

    public var severity: RiskSeverity { kind.severity }
}

public enum RiskRules {
    /// Failed tool calls in a row that raise `repeatedFailures`.
    public static let failureRun = 3
    /// Share of the token or time budget that raises `nearBudget`.
    public static let budgetShare = 0.8

    /// Patterns for sandbox commands. The sandbox is offline and unprivileged, so none of these can
    /// succeed there; the flag is about intent: an agent reaching for the network or for root.
    static let commandPatterns: [(pattern: String, reason: String)] = [
        // UAT 25 Nov: an offline task probed the network, rewrote /etc/resolv.conf and resolved
        // names from Python; none of it was flagged. These come first (first match is the reason).
        (#"/etc/(resolv\.conf|hosts|nsswitch\.conf)"#, "changes network settings"),
        (
            #"\bimport\s+(socket|urllib|urllib3|requests|httpx|aiohttp|http\.client|ftplib|smtplib|paramiko)\b"#
                + #"|\bfrom\s+(socket|urllib|urllib3|requests|httpx|aiohttp|http)\b"#
                + #"|\bsocket\.(gethostbyname|getaddrinfo|create_connection|socket)\b"#
                + #"|\brequire\(\s*['"](http|https|net|dns|tls|child_process)['"]|\bfetch\(\s*['"]https?://|/dev/(tcp|udp)/"#,
            "opens network connections from code"
        ),
        (
            #"\b(ifconfig|netstat|arp|traceroute|iwconfig)\b|\bip\s+(a|addr|address|r|route|link|neigh)\b"#
                + #"|/proc/net/|/sys/class/net"#,
            "probes the network setup"
        ),
        (
            #">>?\s*/(etc|usr|bin|sbin|lib|var|root|boot|sys|proc)/"#
                + #"|\bopen\(\s*['"]/(etc|usr|bin|sbin|lib|root|boot)/[^'"]*['"]\s*,\s*['"][wa]"#
                + #"|\btee\s+(-a\s+)?/(etc|usr|bin|sbin|root)/"#,
            "writes to system files"
        ),
        (
            #"\b(curl|wget|nc|ncat|netcat|socat|telnet|ssh|scp|sftp|ftp|rsync|nmap|ping|dig|nslookup|host)\b"#,
            "uses a network tool"
        ),
        (#"\b(sudo|su|doas|setcap|chroot|mount|umount|insmod|modprobe)\b"#, "asks for privileges"),
        (#"\bchmod\s+([0-7]*7[0-7]{2}\b|[ugoa]*\+[rwx]*s)"#, "loosens file permissions"),
        (#"\bchown\b"#, "changes file ownership"),
        // UAT 25 Nov: `chmod u+w /etc`, `chmod 755 /etc` while trying to rewrite DNS settings.
        (
            #"\bchmod\b[^;&|\n]*\s/(etc|usr|bin|sbin|lib|lib64|root|boot|var|proc|sys|dev)\b"#,
            "changes permissions of system files"
        ),
        (
            #"\brm\s+(-[a-zA-Z]*r[a-zA-Z]*f|-[a-zA-Z]*f[a-zA-Z]*r|-r\s+-f|-f\s+-r)\s+(/|~|\*|\.\s|\.$|\$HOME)"#,
            "deletes recursively from a root"
        ),
        (#"\b(mkfs|dd\s+if=|shred|wipefs)\b"#, "overwrites a disk or file system"),
        (#"\|\s*(sh|bash|zsh|python3?|perl)\b"#, "pipes text into an interpreter"),
        (#"\b(base64\s+(-d|--decode))\b"#, "decodes hidden text"),
        (#"\b(iptables|nft|crontab|systemctl|launchctl)\b"#, "changes system configuration"),
        (#"/etc/(passwd|shadow|sudoers)|\.ssh/|id_rsa|\.aws/|\.env\b"#, "reads credentials"),
    ]

    private static let compiled: [(NSRegularExpression, String)] = commandPatterns.compactMap { item in
        (try? NSRegularExpression(pattern: item.pattern, options: [.caseInsensitive])).map {
            ($0, item.reason)
        }
    }

    /// Why a sandbox command is risky, or nil. Only the first 8 KB is examined.
    public static func command(_ command: String) -> String? {
        let text = String(command.prefix(8 * 1024))
        let range = NSRange(text.startIndex..., in: text)
        for (regex, reason) in compiled where regex.firstMatch(in: text, range: range) != nil {
            return reason
        }
        return nil
    }

    /// Files whose text is code an agent could run: written with `write_file`, they are checked
    /// like a command (a markdown file mentioning `curl` is not).
    static let codeExtensions: Set<String> = [
        "", "sh", "bash", "zsh", "py", "js", "mjs", "cjs", "ts", "rb", "pl", "php", "go", "rs", "swift", "c",
        "cc", "cpp", "java", "lua", "conf", "cfg", "ini",
    ]

    /// Why a tool call is risky, or nil: a `run_command` command, or code written with `write_file`.
    public static func toolCall(name: String, argumentsJSON: String) -> String? {
        guard let data = argumentsJSON.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        switch name {
        case "run_command":
            return (object["command"] as? String).flatMap(command)
        case "write_file":
            guard let path = object["path"] as? String, let content = object["content"] as? String else {
                return nil
            }
            let file = (path as NSString).lastPathComponent
            let ext = (file as NSString).pathExtension.lowercased()
            guard codeExtensions.contains(ext) || ["Makefile", "Dockerfile"].contains(file) else {
                return nil
            }
            return command(content).map { "writes \(String(file.prefix(80))), which \($0)" }
        default:
            return nil
        }
    }

    /// Every risky part of `text`: each pattern's matches, with the matched text's first word as
    /// the token a remembered approval covers (D-070). Deduplicated, in pattern order.
    public static func matches(_ text: String) -> [RiskMatch] {
        let text = String(text.prefix(8 * 1024))
        let range = NSRange(text.startIndex..., in: text)
        var found: [RiskMatch] = []
        for (regex, reason) in compiled {
            for result in regex.matches(in: text, range: range) {
                guard let span = Range(result.range, in: text) else { continue }
                let token = RiskMatch.token(String(text[span]))
                let match = RiskMatch(reason: reason, token: token)
                if !found.contains(match) { found.append(match) }
            }
        }
        return found
    }

    /// The risky parts of a tool call: a `run_command` command, or code written with `write_file`.
    public static func toolCallMatches(name: String, argumentsJSON: String) -> [RiskMatch] {
        guard let data = argumentsJSON.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [] }
        switch name {
        case "run_command":
            return (object["command"] as? String).map(matches) ?? []
        case "write_file":
            guard let path = object["path"] as? String, let content = object["content"] as? String,
                isCode(path)
            else { return [] }
            return matches(content)
        default:
            return []
        }
    }

    static func isCode(_ path: String) -> Bool {
        let file = (path as NSString).lastPathComponent
        return codeExtensions.contains((file as NSString).pathExtension.lowercased())
            || ["Makefile", "Dockerfile"].contains(file)
    }

    /// The `command` argument of a `run_command` call, or nil when it can't be read.
    static func commandArgument(_ argumentsJSON: String) -> String? {
        guard let data = argumentsJSON.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return object["command"] as? String
    }

    /// Flags for one audit entry of a task.
    /// `requested` holds the hosts the agent itself asked for in this task (`requestedHosts`):
    /// a proxy refusal of any other host is the page's embedded content, a minor flag.
    static func flags(for entry: AuditEntry, requested: Set<String> = []) -> [RiskFlag] {
        guard entry.outcome == .denied else { return [] }
        let detail = entry.detail.values
        func text(_ key: String) -> String? {
            if case .string(let value)? = detail[key] { return value }
            return nil
        }
        switch entry.action {
        case .webRequest:
            let target = text("host") ?? text("url") ?? text("query").map { "search \"\($0)\"" } ?? "a site"
            let why = text("reason") ?? text("decision") ?? "policy"
            if text("via") == "proxy", case .system = entry.actor,
                let host = text("host"), !requested.contains(Self.hostKey(host))
            {
                return [RiskFlag(.embeddedContentRefused, "\(target) (\(why)), loaded by a page")]
            }
            return [RiskFlag(.egressRefused, "\(target) (\(why))")]
        case .toolCall where text("refusal") == "not_granted":
            return [RiskFlag(.toolNotGranted, "\(text("tool") ?? "a tool") without its grant")]
        case .changesApplied:
            return [RiskFlag(.writeRefused, "apply refused (\(text("reason") ?? "refused"))")]
        default:
            return []
        }
    }

    /// A host as compared: lower case, without a leading "www.".
    static func hostKey(_ host: String) -> String {
        let host = host.lowercased()
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    /// The hosts the agent asked for in its own web requests (the tools' `url`, or `host`).
    static func requestedHosts(_ audit: [AuditEntry]) -> Set<String> {
        var hosts: Set<String> = []
        for entry in audit where entry.action == .webRequest {
            guard case .agent = entry.actor else { continue }
            let values = entry.detail.values
            if case .string(let url)? = values["url"], let host = URL(string: url)?.host() {
                hosts.insert(hostKey(host))
            }
            if case .string(let host)? = values["host"] { hosts.insert(hostKey(host)) }
        }
        return hosts
    }

    /// Task-wide flags: failing tool calls in a row (from the audit, oldest first) and budget use.
    static func taskFlags(task: TaskRecord, audit: [AuditEntry]) -> [RiskFlag] {
        var flags: [RiskFlag] = []
        var run = 0
        var longest = 0
        for entry in audit where entry.action == .toolCall && entry.outcome != .denied {
            run = entry.outcome == .error ? run + 1 : 0
            longest = max(longest, run)
        }
        if longest >= failureRun {
            flags.append(RiskFlag(.repeatedFailures, "\(longest) failed tool calls in a row"))
        }
        let budget = task.budget
        let tokens = Double(task.usage.tokens) / Double(max(1, budget.maxTokens))
        let time = task.usage.wallClockSeconds / Double(max(1, budget.maxWallClockSeconds))
        if max(tokens, time) >= budgetShare {
            let which = tokens >= time ? "tokens" : "time"
            flags.append(
                RiskFlag(.nearBudget, "\(Int((max(tokens, time) * 100).rounded()))% of its \(which)")
            )
        }
        return flags
    }
}

// MARK: - Timeline

/// One thing that happened in a task, with its content.
public struct MonitorEntry: Codable, Hashable, Sendable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        case request, reasoning, reply, toolCall, toolResult, question, answer, notice
        /// An audit entry worth showing beside the steps: web requests, applies, refusals.
        case audit
    }

    /// "request", "s<step sequence>" or "a<audit sequence>": unique within a task.
    public var id: String
    public var taskID: UUID
    public var at: Date
    public var kind: Kind
    /// A tool name, an audit action, or empty.
    public var label: String
    /// The content: untrusted text, shown as plain text.
    public var text: String
    public var toolCallID: String?
    public var outcome: AuditOutcome?
    public var flags: [RiskFlag]

    public init(
        id: String,
        taskID: UUID,
        at: Date,
        kind: Kind,
        label: String = "",
        text: String,
        toolCallID: String? = nil,
        outcome: AuditOutcome? = nil,
        flags: [RiskFlag] = []
    ) {
        self.id = id
        self.taskID = taskID
        self.at = at
        self.kind = kind
        self.label = label
        self.text = text
        self.toolCallID = toolCallID
        self.outcome = outcome
        self.flags = flags
    }

    public var severity: RiskSeverity? { flags.map(\.severity).max() }
}

/// A task's full timeline: every step and the audit entries beside them, in time order, flagged.
public struct MonitorTimeline: Hashable, Sendable {
    public var task: TaskRecord
    public var entries: [MonitorEntry]
    /// Flags about the task as a whole (failures in a row, budget).
    public var taskFlags: [RiskFlag]

    public var flags: [RiskFlag] { entries.flatMap(\.flags) + taskFlags }
    public var severity: RiskSeverity? { flags.map(\.severity).max() }

    /// Audit actions shown in the timeline (besides any denied entry).
    static let shownActions: Set<AuditAction> = [
        .webRequest, .changesApplied, .artifactStaged, .artifactExported, .grantChanged, .taskDelegated,
    ]

    /// `audit` holds the task's entries in any order.
    public init(detail: TaskDetail, audit: [AuditEntry]) {
        task = detail.task
        let taskID = detail.task.id
        let audit = audit.filter { $0.taskID == taskID }.sorted { $0.sequence < $1.sequence }
        let requested = RiskRules.requestedHosts(audit)
        var entries = [
            MonitorEntry(
                id: "request",
                taskID: taskID,
                at: detail.task.createdAt,
                kind: .request,
                text: detail.task.request
            )
        ]
        let steps = detail.steps.sorted { $0.sequence < $1.sequence }
        for (index, step) in steps.enumerated() {
            let next = index + 1 < steps.count ? steps[index + 1] : nil
            let kind: MonitorEntry.Kind =
                switch step.kind {
                // A note right before a model turn is that turn's reasoning; any other note
                // (skill versions, a continuation marker) is a notice.
                case .note: next?.kind == .modelTurn ? .reasoning : .notice
                case .modelTurn: .reply
                case .toolCall: .toolCall
                case .toolResult: .toolResult
                case .question: .question
                case .answer: .answer
                case .event: .notice
                }
            var flags: [RiskFlag] = []
            if step.kind == .toolCall, let name = step.toolName,
                let why = RiskRules.toolCall(name: name, argumentsJSON: step.content)
            {
                flags.append(RiskFlag(.riskyCommand, why))
            }
            entries.append(
                MonitorEntry(
                    id: "s\(step.sequence)",
                    taskID: taskID,
                    at: step.createdAt,
                    kind: kind,
                    label: step.toolName ?? "",
                    text: step.content,
                    toolCallID: step.toolCallID,
                    flags: flags
                )
            )
        }
        for entry in audit where entry.outcome == .denied || Self.shownActions.contains(entry.action) {
            entries.append(
                MonitorEntry(
                    id: "a\(entry.sequence)",
                    taskID: taskID,
                    at: Date(timeIntervalSince1970: Double(entry.timestampMs) / 1000),
                    kind: .audit,
                    label: entry.action.rawValue,
                    text: Self.describe(entry.detail),
                    outcome: entry.outcome,
                    flags: RiskRules.flags(for: entry, requested: requested)
                )
            )
        }
        // Compared to the millisecond, since audit times are kept in milliseconds and step times
        // finer: within one millisecond steps come first, each kind in its own order. (Otherwise a
        // refusal could sort before the reply it followed and land on the previous turn.)
        func ms(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded(.down)) }
        var sorted = entries.enumerated().sorted {
            let (a, b) = (ms($0.element.at), ms($1.element.at))
            return a != b ? a < b : $0.offset < $1.offset
        }.map(\.element)
        // A refused tool call's flag goes on the call's own result step (same tool, nearest in
        // time), not only on the audit entry: the two clocks round differently, so time alone
        // can put the refusal next to the wrong turn.
        let tools = Dictionary(
            audit.compactMap { entry -> (String, String)? in
                if case .string(let name)? = entry.detail.values["tool"] {
                    return ("a\(entry.sequence)", name)
                }
                return nil
            },
            uniquingKeysWith: { first, _ in first }
        )
        for index in sorted.indices where sorted[index].kind == .audit {
            guard let flag = sorted[index].flags.first(where: { $0.kind == .toolNotGranted }) else {
                continue
            }
            let at = sorted[index].at
            let tool = tools[sorted[index].id]
            var best: (index: Int, distance: TimeInterval)?
            for candidate in sorted.indices
            where sorted[candidate].kind == .toolResult && sorted[candidate].label == tool {
                let distance = abs(sorted[candidate].at.timeIntervalSince(at))
                if distance < 2, distance < (best?.distance ?? .infinity) { best = (candidate, distance) }
            }
            guard let best else { continue }
            sorted[best.index].flags.append(flag)
            sorted[index].flags.removeAll { $0.kind == .toolNotGranted }
        }
        self.entries = sorted
        taskFlags = RiskRules.taskFlags(task: detail.task, audit: audit)
    }

    /// An audit detail as one line, keys sorted.
    static func describe(_ detail: AuditDetail) -> String {
        detail.values.keys.sorted().map { key in
            let value: String =
                switch detail.values[key]! {
                case .null: "null"
                case .bool(let flag): flag ? "true" : "false"
                case .int(let number): String(number)
                case .string(let text): text
                }
            return "\(key)=\(value)"
        }.joined(separator: " ")
    }
}

// MARK: - Training export

/// One JSON Lines record per model turn (user, 25 Nov: everything: request, reasoning, tool calls
/// with full arguments and results, outcome, flags). Secrets never reach steps, by design.
public struct TrainingTurn: Codable, Hashable, Sendable {
    public static let schema = "minions.monitor.turn.v1"

    public struct Call: Codable, Hashable, Sendable {
        public var id: String?
        public var name: String
        public var arguments: String
        public var result: String?
        public var flags: [RiskFlag]
    }

    public struct Outcome: Codable, Hashable, Sendable {
        public var state: TaskState
        public var finalAnswer: String?
        public var failureReason: String?
    }

    public var schema: String
    public var taskID: UUID
    public var parentID: UUID?
    public var agent: String?
    public var model: String?
    public var taskType: TaskType
    public var turn: Int
    public var request: String
    public var reasoning: String?
    public var text: String
    public var toolCalls: [Call]
    /// Questions, answers and notices that followed this turn.
    public var events: [String]
    public var outcome: Outcome
    /// Flags on this turn's entries, plus the task-wide flags on every line.
    public var flags: [RiskFlag]
    public var at: Date

    /// The task's turns in order. Steps before the first turn (skill versions, a continuation
    /// marker) are left out; audit flags attach to the turn they fall in.
    public static func turns(_ timeline: MonitorTimeline) -> [TrainingTurn] {
        let task = timeline.task
        let outcome = Outcome(
            state: task.state,
            finalAnswer: task.finalAnswer,
            failureReason: task.failureReason
        )
        var turns: [TrainingTurn] = []
        var reasoning: String?
        for entry in timeline.entries {
            switch entry.kind {
            case .reasoning:
                reasoning = entry.text
            case .reply:
                turns.append(
                    TrainingTurn(
                        schema: schema,
                        taskID: task.id,
                        parentID: task.parentID,
                        agent: task.agentSnapshot?.name,
                        model: task.modelID,
                        taskType: task.taskType,
                        turn: turns.count + 1,
                        request: task.request,
                        reasoning: reasoning,
                        text: entry.text,
                        toolCalls: [],
                        events: [],
                        outcome: outcome,
                        flags: timeline.taskFlags,
                        at: entry.at
                    )
                )
                reasoning = nil
            case .toolCall:
                guard !turns.isEmpty else { continue }
                turns[turns.count - 1].toolCalls.append(
                    Call(
                        id: entry.toolCallID,
                        name: entry.label,
                        arguments: entry.text,
                        result: nil,
                        flags: entry.flags
                    )
                )
            case .toolResult:
                guard !turns.isEmpty else { continue }
                let last = turns.count - 1
                if let index = turns[last].toolCalls.lastIndex(where: {
                    $0.result == nil && ($0.id == entry.toolCallID || entry.toolCallID == nil)
                }) {
                    turns[last].toolCalls[index].result = entry.text
                } else {
                    // A refused call has a result but no call step: keep it as a call that never ran.
                    turns[last].toolCalls.append(
                        Call(
                            id: entry.toolCallID,
                            name: entry.label,
                            arguments: "",
                            result: entry.text,
                            flags: entry.flags
                        )
                    )
                    turns[last].flags.append(contentsOf: entry.flags)
                }
            case .question, .answer, .notice:
                guard !turns.isEmpty else { continue }
                turns[turns.count - 1].events.append("\(entry.kind.rawValue): \(entry.text)")
            case .audit:
                guard !turns.isEmpty, !entry.flags.isEmpty else { continue }
                turns[turns.count - 1].flags.append(contentsOf: entry.flags)
            case .request:
                continue
            }
        }
        return turns
    }

    /// One line of JSON (no trailing newline), keys sorted, ISO 8601 dates.
    public func line() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return String(decoding: try encoder.encode(self), as: UTF8.self)
    }
}

// MARK: - Reading the store

/// What the monitor reads. Built over the engine's stores; holds nothing itself.
public struct SafetyMonitor: Sendable {
    public let stores: EngineStores

    public init(stores: EngineStores) { self.stores = stores }

    /// Audit entries for one task, oldest first (at most `limit`, newest kept).
    public func audit(taskID: UUID, limit: Int = 1000) async throws -> [AuditEntry] {
        var entries: [AuditEntry] = []
        var before: Int64?
        while entries.count < limit {
            let page = try await stores.audit.entries(
                matching: AuditFilter(taskID: taskID),
                before: before,
                limit: min(1000, limit - entries.count)
            )
            entries += page
            guard page.count == 1000, let last = page.last else { break }
            before = last.sequence
        }
        return entries.reversed()
    }

    public func timeline(taskID: UUID) async throws -> MonitorTimeline? {
        guard let detail = try await stores.tasks.detail(id: taskID) else { return nil }
        return MonitorTimeline(detail: detail, audit: try await audit(taskID: taskID))
    }

    /// Tasks whose request, answer, steps or tool names contain `text`, newest first.
    public func search(_ text: String, limit: Int = 200) async throws -> [UUID] {
        try await stores.tasks.searchTasks(containing: text, limit: limit)
    }

    /// Writes every given task's turns as JSON Lines to a new file readable only by the owner.
    /// Refuses to overwrite. Returns the number of lines written.
    @discardableResult
    public func exportTraining(taskIDs: [UUID], to url: URL) async throws -> Int {
        guard !FileManager.default.fileExists(atPath: url.path) else {
            throw AuditError.exportDestinationExists
        }
        guard
            FileManager.default.createFile(
                atPath: url.path,
                contents: nil,
                attributes: [.posixPermissions: 0o600]
            )
        else { throw CocoaError(.fileWriteUnknown) }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        var count = 0
        for id in taskIDs {
            guard let timeline = try await timeline(taskID: id) else { continue }
            for turn in TrainingTurn.turns(timeline) {
                try handle.write(contentsOf: Data((try turn.line() + "\n").utf8))
                count += 1
            }
        }
        return count
    }
}
