import Foundation
import MinionsCore

// xcode-acp (D-108): MLX-Minions as an Agent Client Protocol agent, so an editor (Xcode's
// agentic coding, Zed) can launch `minions-mlx acp` and talk to an agent over stdio. ACP v1:
// JSON-RPC 2.0, one message per line. A session is a task on the queue with the editor's
// project folder as its read-only workspace; each prompt is the task (first) or a follow-up;
// the task's stored steps stream back as `session/update` notifications. Trial scope: no file
// writes and no client terminals (code runs only in MLX-Minions' own offline sandbox, by
// grant), so nothing here can change the user's files or run a command on the Mac.

/// A JSON value, for messages whose shape is only partly known.
public indirect enum JSONValue: Codable, Hashable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if let b = try? c.decode(Bool.self) {
            self = .bool(b)
        } else if let n = try? c.decode(Double.self) {
            self = .number(n)
        } else if let s = try? c.decode(String.self) {
            self = .string(s)
        } else if let a = try? c.decode([JSONValue].self) {
            self = .array(a)
        } else {
            self = .object(try c.decode([String: JSONValue].self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .number(let n):
            if n.rounded() == n, abs(n) < 1e15 { try c.encode(Int64(n)) } else { try c.encode(n) }
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    public subscript(key: String) -> JSONValue? {
        if case .object(let o) = self { return o[key] }
        return nil
    }

    public var string: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var number: Double? {
        if case .number(let n) = self { return n }
        return nil
    }

    public var array: [JSONValue]? {
        if case .array(let a) = self { return a }
        return nil
    }

    /// One line of JSON, keys sorted, no newlines (ACP framing).
    public func line() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? String(decoding: encoder.encode(self), as: UTF8.self)) ?? "null"
    }
}

extension JSONValue: ExpressibleByStringLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByDictionaryLiteral, ExpressibleByArrayLiteral
{
    public init(stringLiteral value: String) { self = .string(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(integerLiteral value: Int) { self = .number(Double(value)) }
    public init(dictionaryLiteral elements: (String, JSONValue)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last }))
    }
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
}

/// How stored task steps read as ACP `session/update` payloads (the `update` object). Pure.
public enum ACPUpdates {
    /// Longest tool result passed to the editor; the rest stays in MLX-Minions.
    public static let maxToolResultCharacters = 4000

    /// Updates for `steps` from index `from`; returns them and the index to resume from. A
    /// trailing note is held back until the step after it shows whether it was reasoning.
    public static func updates(for steps: [TaskStep], from: Int, finished: Bool, cwd: URL?)
        -> (updates: [JSONValue], next: Int)
    {
        var out: [JSONValue] = []
        var index = from
        while index < steps.count {
            let step = steps[index]
            let next = index + 1 < steps.count ? steps[index + 1] : nil
            if step.kind == .note, next == nil, !finished { break }
            out += update(step, next: next, cwd: cwd)
            index += 1
        }
        return (out, index)
    }

    static func text(_ kind: String, _ text: String) -> JSONValue {
        ["sessionUpdate": .string(kind), "content": ["type": "text", "text": .string(text)]]
    }

    static func update(_ step: TaskStep, next: TaskStep?, cwd: URL?) -> [JSONValue] {
        switch step.kind {
        case .note:
            // A note right before a model turn is that turn's reasoning (as the thread shows it).
            guard next?.kind == .modelTurn, !step.content.isEmpty else { return [] }
            return [text("agent_thought_chunk", step.content)]
        case .modelTurn:
            guard !step.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
            return [text("agent_message_chunk", step.content)]
        case .question:
            return [text("agent_message_chunk", step.content)]
        case .toolCall:
            let name = step.toolName ?? "tool"
            let args =
                (try? JSONDecoder().decode(JSONValue.self, from: Data(step.content.utf8)))
                ?? .string(step.content)
            var call: [String: JSONValue] = [
                "sessionUpdate": "tool_call",
                "toolCallId": .string(callID(step)),
                "title": .string(title(name, args)),
                "kind": .string(kind(name)),
                "status": "in_progress",
                "rawInput": args,
            ]
            if let path = args["path"]?.string, let cwd {
                let url = path.hasPrefix("/") ? URL(fileURLWithPath: path) : cwd.appendingPathComponent(path)
                call["locations"] = [["path": .string(url.standardizedFileURL.path)]]
            }
            return [.object(call)]
        case .toolResult:
            var result = step.content
            if result.count > maxToolResultCharacters {
                result =
                    String(result.prefix(maxToolResultCharacters))
                    + "\n… (cut; the full result is in MLX-Minions)"
            }
            return [
                [
                    "sessionUpdate": "tool_call_update",
                    "toolCallId": .string(callID(step)),
                    "status": "completed",
                    "content": [["type": "content", "content": ["type": "text", "text": .string(result)]]],
                ]
            ]
        case .answer, .event:
            return []
        }
    }

    static func callID(_ step: TaskStep) -> String { step.toolCallID ?? "call_\(step.sequence)" }

    /// ACP tool kinds: read, edit, delete, move, search, execute, think, fetch, switch_mode, other.
    public static func kind(_ tool: String) -> String {
        switch tool {
        case "read_file", "list_files", "read_artifact", "view_image", "read_task_history": "read"
        case "search_files", "search_task_history", "search_help": "search"
        case "run_command": "execute"
        case "web_fetch", "web_search", "web_screenshot": "fetch"
        case "write_file", "edit_file": "edit"
        default: "other"
        }
    }

    static func title(_ tool: String, _ args: JSONValue) -> String {
        let detail =
            args["path"]?.string ?? args["query"]?.string ?? args["command"]?.string ?? args["url"]?.string
        guard let detail, !detail.isEmpty else { return tool }
        return "\(tool): \(detail.prefix(120))"
    }

    /// ACP stop reason for a finished task.
    public static func stopReason(_ task: TaskRecord, cancelled: Bool) -> String {
        if cancelled || task.state == .cancelled { return "cancelled" }
        switch task.failureReason.map(ProblemMiner.kind(ofFailure:)) {
        case .tokenLimit?: return "max_tokens"
        case .stepLimit?: return "max_turn_requests"
        default: return "end_turn"
        }
    }
}

/// The ACP agent: reads one message per line, writes one per line through `send`.
public actor ACPAgent {
    public struct Configuration: Sendable {
        /// The MLX-Minions agent that answers (by name).
        public var agentName: String
        /// What its tasks may do (intersected with the agent's own allowed grants, as always).
        public var grants: Set<Capability>
        public var taskType: TaskType
        public var version: String
        public var pollInterval: Duration
        public static let maxPromptBytes = 64 * 1024

        public init(
            agentName: String,
            grants: Set<Capability> = [.workspaceRead],
            taskType: TaskType = .code,
            version: String = "0",
            pollInterval: Duration = .milliseconds(150)
        ) {
            self.agentName = agentName
            self.grants = grants
            self.taskType = taskType
            self.version = version
            self.pollInterval = pollInterval
        }
    }

    /// What an editor's task may be given (still intersected with the agent's allowed grants).
    public static let editorGrants: Set<Capability> = [
        .workspaceRead, .proposeEdits, .delegation, .messaging,
    ]

    struct Session {
        var cwd: URL
        /// The latest task: a new prompt continues it (or answers it while it waits).
        var task: UUID?
        var prompting = false
        var cancelRequested = false
    }

    let configuration: Configuration
    let stores: EngineStores
    /// The task queue, possibly still loading its model: the handshake doesn't wait for it.
    let queueSource: @Sendable () async throws -> TaskQueue
    let send: @Sendable (String) -> Void
    let log: @Sendable (String) -> Void
    var sessions: [String: Session] = [:]
    var prompts: [Task<Void, Never>] = []
    /// What the editor said it can do at `initialize` (fs.readTextFile, fs.writeTextFile).
    var clientCapabilities: JSONValue = [:]
    /// Requests this agent sent the editor, waiting for its answer.
    var nextRequestID = 1
    var waiting: [Int: CheckedContinuation<JSONValue, Never>] = [:]
    /// Proposed files already offered (task, path, copy revision), so a turn offers each once.
    var offered: Set<String> = []

    public init(
        configuration: Configuration,
        stores: EngineStores,
        queue: TaskQueue,
        send: @escaping @Sendable (String) -> Void,
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.init(configuration: configuration, stores: stores, queueSource: { queue }, send: send, log: log)
    }

    /// `queueSource` is awaited on the first prompt, so a large model can load while the editor
    /// finishes its handshake.
    public init(
        configuration: Configuration,
        stores: EngineStores,
        queueSource: @escaping @Sendable () async throws -> TaskQueue,
        send: @escaping @Sendable (String) -> Void,
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.configuration = configuration
        self.stores = stores
        self.queueSource = queueSource
        self.send = send
        self.log = log
    }

    /// Waits for every running prompt to answer (for tests and a clean shutdown).
    public func drain() async {
        let running = prompts
        prompts = []
        for task in running { await task.value }
    }

    /// One incoming line. Requests are answered through `send`; `session/prompt` runs in the
    /// background so a `session/cancel` can arrive while it streams.
    public func handle(line: String) async {
        guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        guard let message = try? JSONDecoder().decode(JSONValue.self, from: Data(line.utf8)),
            case .object = message
        else {
            reply(id: .null, error: (-32700, "Parse error"))
            return
        }
        guard let method = message["method"]?.string else {
            // The editor's answer to one of our requests.
            if let id = message["id"]?.number, let continuation = waiting.removeValue(forKey: Int(id)) {
                continuation.resume(returning: message)
            }
            return
        }
        let id = message["id"]
        let params = message["params"] ?? [:]
        switch method {
        case "initialize":
            guard let id else { return }
            let asked = params["protocolVersion"]?.number.map(Int.init) ?? 1
            clientCapabilities = params["clientCapabilities"] ?? [:]
            reply(
                id: id,
                result: [
                    "protocolVersion": .number(Double(min(max(asked, 1), 1))),
                    "agentCapabilities": [
                        "loadSession": false,
                        "promptCapabilities": ["image": false, "audio": false, "embeddedContext": true],
                        "mcpCapabilities": ["http": false, "sse": false],
                    ],
                    "agentInfo": [
                        "name": "mlx-minions", "title": "MLX-Minions",
                        "version": .string(configuration.version),
                    ],
                    "authMethods": [],
                ]
            )
            let client = params["clientInfo"]?["name"]?.string ?? "an editor"
            log("acp: initialised by \(client)")
        case "session/new":
            guard let id else { return }
            guard let cwd = params["cwd"]?.string, cwd.hasPrefix("/") else {
                reply(id: id, error: (-32602, "cwd must be an absolute path"))
                return
            }
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: cwd, isDirectory: &isDirectory),
                isDirectory.boolValue
            else {
                reply(id: id, error: (-32602, "cwd is not a folder"))
                return
            }
            let sessionID = "sess_" + UUID().uuidString.lowercased()
            sessions[sessionID] = Session(
                cwd: URL(fileURLWithPath: cwd, isDirectory: true).standardizedFileURL
            )
            let servers = params["mcpServers"]?.array?.count ?? 0
            log(
                "acp: session \(sessionID.prefix(13)) in \(cwd)\(servers > 0 ? " (\(servers) MCP servers offered, not used yet)" : "")"
            )
            reply(id: id, result: ["sessionId": .string(sessionID)])
        case "session/prompt":
            guard let id else { return }
            guard let sessionID = params["sessionId"]?.string, var session = sessions[sessionID] else {
                reply(id: id, error: (-32602, "unknown sessionId"))
                return
            }
            guard !session.prompting else {
                reply(id: id, error: (-32600, "a prompt is already running in this session"))
                return
            }
            let text = Self.promptText(params["prompt"]?.array ?? [])
            guard !text.isEmpty, text.utf8.count <= Configuration.maxPromptBytes else {
                reply(id: id, error: (-32602, "the prompt is empty or larger than 64 KiB"))
                return
            }
            session.prompting = true
            session.cancelRequested = false
            sessions[sessionID] = session
            prompts.append(Task { await self.prompt(id: id, sessionID: sessionID, text: text) })
        case "session/cancel":
            guard let sessionID = params["sessionId"]?.string, sessions[sessionID] != nil else { return }
            sessions[sessionID]?.cancelRequested = true
            if let task = sessions[sessionID]?.task, sessions[sessionID]?.prompting == true {
                try? await queueSource().cancel(taskID: task)
            }
        default:
            if let id { reply(id: id, error: (-32601, "Method not found: \(method)")) }
        }
    }

    /// `promptText`, for tests.
    public static func promptTextForTesting(_ blocks: [JSONValue]) -> String { promptText(blocks) }

    /// The prompt's text: text blocks as they are; a linked or embedded file named, with its
    /// text when the editor embedded it.
    static func promptText(_ blocks: [JSONValue]) -> String {
        var parts: [String] = []
        for block in blocks {
            switch block["type"]?.string {
            case "text":
                if let text = block["text"]?.string { parts.append(text) }
            case "resource_link":
                let name = block["name"]?.string ?? block["uri"]?.string ?? "a file"
                parts.append("[Attached file: \(name) (\(block["uri"]?.string ?? ""))]")
            case "resource":
                let uri = block["resource"]?["uri"]?.string ?? "a file"
                if let text = block["resource"]?["text"]?.string {
                    parts.append("[Attached file: \(uri)]\n```\n\(text)\n```")
                } else {
                    parts.append("[Attached file: \(uri) (not text)]")
                }
            default:
                continue
            }
        }
        return parts.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func prompt(id: JSONValue, sessionID: String, text: String) async {
        defer { sessions[sessionID]?.prompting = false }
        guard let session = sessions[sessionID] else { return }
        do {
            let taskID = try await start(text, session: session)
            sessions[sessionID]?.task = taskID
            var next = 0
            while true {
                guard let detail = try await stores.tasks.detail(id: taskID) else {
                    throw TaskStoreError.taskNotFound(taskID)
                }
                let state = detail.task.state
                let finished = state.isTerminal || state == .waiting
                let (updates, resume) = ACPUpdates.updates(
                    for: detail.steps,
                    from: next,
                    finished: finished,
                    cwd: session.cwd
                )
                next = resume
                for update in updates { notify(sessionID, update) }
                if state.isTerminal || state == .waiting {
                    // D-109: what the turn proposed goes to the editor, one approved file at a time.
                    await offerEdits(sessionID: sessionID, taskID: taskID, cwd: session.cwd)
                }
                if state.isTerminal {
                    if state == .failed, let reason = detail.task.failureReason {
                        notify(sessionID, ACPUpdates.text("agent_message_chunk", "The task ended: \(reason)"))
                    }
                    let cancelled = sessions[sessionID]?.cancelRequested ?? false
                    reply(
                        id: id,
                        result: [
                            "stopReason": .string(ACPUpdates.stopReason(detail.task, cancelled: cancelled))
                        ]
                    )
                    return
                }
                if state == .waiting {
                    // ask_user: the question was streamed; the next prompt answers it.
                    reply(id: id, result: ["stopReason": "end_turn"])
                    return
                }
                try await Task.sleep(for: configuration.pollInterval)
            }
        } catch {
            log("acp: prompt failed: \(error.localizedDescription)")
            reply(id: id, error: (-32603, error.localizedDescription))
        }
    }

    /// The first prompt starts a task; later ones answer a waiting task or continue the last one.
    func start(_ text: String, session: Session) async throws -> UUID {
        let queue = try await queueSource()
        if let last = session.task, let task = try await stores.tasks.task(id: last) {
            if task.state == .waiting {
                return try await queue.answer(taskID: last, text: text).id
            }
            if task.state.isTerminal {
                return try await queue.continueTask(ContinueTask(taskID: last, followUp: text)).id
            }
        }
        guard
            let agent = try await stores.agents.agents().first(where: {
                $0.name.caseInsensitiveCompare(configuration.agentName) == .orderedSame
            })
        else {
            throw MinionsError.notImplemented("an agent named \(configuration.agentName) in this data folder")
        }
        let task = try await queue.submit(
            NewTask(
                agentID: agent.id,
                request: text,
                // Only what this agent may be given: the queue refuses more than that.
                grants: configuration.grants.intersection(agent.allowedCapabilities),
                workspace: session.cwd,
                taskType: configuration.taskType,
                project: "Xcode"
            )
        )
        return task.id
    }

    /// Sends a request to the editor and waits for its answer (the whole response message).
    func request(_ method: String, _ params: JSONValue) async -> JSONValue {
        let id = nextRequestID
        nextRequestID += 1
        return await withCheckedContinuation { continuation in
            waiting[id] = continuation
            send(
                JSONValue.object([
                    "jsonrpc": "2.0", "id": .number(Double(id)), "method": .string(method), "params": params,
                ]).line()
            )
        }
    }

    /// The task's and its subtasks' proposed files, each offered to the editor as a diff and
    /// written by the editor only if the user allows it and the file hasn't changed meanwhile.
    func offerEdits(sessionID: String, taskID: UUID, cwd: URL) async {
        var ids = [taskID]
        var index = 0
        while index < ids.count {
            ids += (try? await stores.tasks.children(of: ids[index]).map(\.id)) ?? []
            index += 1
        }
        let canWrite = clientCapabilities["fs"]?["writeTextFile"] == .bool(true)
        let canRead = clientCapabilities["fs"]?["readTextFile"] == .bool(true)
        var stopped = false
        for id in ids {
            guard !stopped, let copy = try? await stores.workspaceCopies.copy(taskID: id) else { continue }
            for file in copy.review.files where !file.applied {
                let key = "\(id)/\(file.path)/\(copy.revision)"
                guard !stopped, !offered.contains(key) else { continue }
                offered.insert(key)
                let path = cwd.appendingPathComponent(file.path).standardizedFileURL.path
                let callID = "edit_" + UUID().uuidString.lowercased().prefix(12)
                notify(
                    sessionID,
                    [
                        "sessionUpdate": "tool_call", "toolCallId": .string(String(callID)),
                        "title": .string("Edit \(file.path)"), "kind": "edit", "status": "pending",
                        "content": [
                            [
                                "type": "diff", "path": .string(path),
                                "oldText": file.before.map(JSONValue.string) ?? .null,
                                "newText": .string(file.after ?? ""),
                            ]
                        ],
                        "locations": [["path": .string(path)]],
                    ]
                )
                func finish(_ status: String, _ note: String) {
                    notify(
                        sessionID,
                        [
                            "sessionUpdate": "tool_call_update", "toolCallId": .string(String(callID)),
                            "status": .string(status),
                            "content": [
                                ["type": "content", "content": ["type": "text", "text": .string(note)]]
                            ],
                        ]
                    )
                }
                guard let after = file.after else {
                    finish(
                        "failed",
                        "The agent proposes deleting \(file.path); delete it yourself if you agree."
                    )
                    continue
                }
                guard canWrite else {
                    finish(
                        "failed",
                        "Not applied: this editor doesn't let agents write files. The change is shown above."
                    )
                    continue
                }
                let answer = await request(
                    "session/request_permission",
                    [
                        "sessionId": .string(sessionID),
                        "toolCall": ["toolCallId": .string(String(callID))],
                        "options": [
                            ["optionId": "apply", "name": "Apply", "kind": "allow_once"],
                            ["optionId": "skip", "name": "Skip", "kind": "reject_once"],
                        ],
                    ]
                )
                let outcome = answer["result"]?["outcome"]
                guard outcome?["outcome"]?.string == "selected", outcome?["optionId"]?.string == "apply"
                else {
                    if outcome?["outcome"]?.string == "cancelled" || answer["error"] != nil { stopped = true }
                    finish("failed", "Skipped: \(file.path) was not changed.")
                    continue
                }
                // Preserve the user's own edits: write only over the version the agent started from.
                if canRead {
                    let current = await request(
                        "fs/read_text_file",
                        ["sessionId": .string(sessionID), "path": .string(path)]
                    )
                    let text = current["result"]?["content"]?.string
                    let unchanged = text == file.before || (file.before == nil && (text == nil || text == ""))
                    guard unchanged else {
                        finish(
                            "failed",
                            "Not applied: \(file.path) changed since the agent read it. Your version is kept."
                        )
                        continue
                    }
                }
                let written = await request(
                    "fs/write_text_file",
                    ["sessionId": .string(sessionID), "path": .string(path), "content": .string(after)]
                )
                guard written["error"] == nil else {
                    finish("failed", "The editor could not write \(file.path).")
                    continue
                }
                // The folder now holds the change: it becomes the baseline for later proposals.
                let filePath = file.path
                _ = try? await stores.workspaceCopies.update(taskID: id) { stored in
                    stored.baseline[filePath] = after
                    stored.applied.remove(filePath)
                }
                _ = try? await stores.audit.append(
                    AuditDraft(
                        actor: .user,
                        action: .changesApplied,
                        taskID: id,
                        detail: (try? AuditDetail([
                            "files": .int(1), "applied": .int(1), "phase": .string("finished"),
                            "via": .string("acp"),
                        ])) ?? .empty
                    )
                )
                finish("completed", "Applied \(file.path).")
            }
        }
    }

    func notify(_ sessionID: String, _ update: JSONValue) {
        send(
            JSONValue.object([
                "jsonrpc": "2.0", "method": "session/update",
                "params": ["sessionId": .string(sessionID), "update": update],
            ]).line()
        )
    }

    func reply(id: JSONValue, result: JSONValue) {
        send(JSONValue.object(["jsonrpc": "2.0", "id": id, "result": result]).line())
    }

    func reply(id: JSONValue, error: (Int, String)) {
        send(
            JSONValue.object([
                "jsonrpc": "2.0", "id": id,
                "error": ["code": .number(Double(error.0)), "message": .string(error.1)],
            ]).line()
        )
    }
}
