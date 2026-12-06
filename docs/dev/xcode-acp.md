# MLX-Minions as an agent in Xcode (ACP)

Status: **step 1 (trial) built and used in Xcode by the user; step 2 (edits, Xcode team) built, 2 Dec 2026** (D-108, D-109). Board: `xcode-acp`.

Xcode's agentic coding can add a custom agent that speaks the **Agent Client Protocol** (ACP,
agentclientprotocol.com, v1): Xcode launches a program and exchanges JSON-RPC 2.0 messages with
it over stdin/stdout, one message per line. `minions-mlx acp` is that program.

## What step 1 does

| ACP (editor) | MLX-Minions |
|---|---|
| `initialize` | Answered at once (protocol 1, agent info, no session loading, text and embedded files) |
| `session/new {cwd}` | A session whose tasks read `cwd` as their workspace (`workspaceRead` only) |
| `session/prompt` | The first prompt is a task for the agent (project "Xcode", kind Code); later prompts continue it, or answer it when it asked a question |
| `session/update` | Each stored step as it lands: reasoning → `agent_thought_chunk`, replies and questions → `agent_message_chunk`, tool calls → `tool_call` (kind, title, path location, arguments) and results → `tool_call_update` (cut at 4,000 characters) |
| `session/cancel` | Cancels the running task; the prompt answers `cancelled` |
| Errors | -32700 parse, -32601 unknown method, -32602 bad params, -32600 a prompt already running, -32603 internal |

- **Code:** `Sources/MinionsEngine/ACPAgent.swift` (`JSONValue`, `ACPUpdates` (pure mapping),
  `ACPAgent`), `MinionsMLX/Sources/MinionsMLXCLI/ACPCommand.swift` (stdio, model loading).
- **stdout is only ACP:** the command keeps a private copy of stdout for messages and points fd 1
  at stderr, so library output can't break the framing. Logs go to stderr.
- **The model loads in the background:** the handshake is answered at once; the first prompt
  waits for the model (a 27B takes much longer to load than the 9B's 1.8 s).
- **Own data folder:** `~/Library/Application Support/MLX-Minions Xcode` by default (`--data`
  changes it), locked to one process (two queues on one database would run each other's tasks).
  The app's own folder is refused. Tasks there can be read with `minions-mlx task` / `minions
  monitor --data <folder>`.
- **Agent:** `--agent <name>` (default "Xcode Assistant", created with Swift/Xcode instructions
  and `workspaceRead` if missing); `--agent-model <id>` sets its model by id (an external engine
  such as oMLX serving Inkling2 Mini, untried); `--model <folder>` picks the MLX model folder.

## Safety (unchanged rules)

- Read-only: no `fs/write_text_file`, no client terminals. The editor's offer of a terminal is
  never used: code runs only in MLX-Minions' offline sandbox, by grant (not granted in step 1).
- MCP servers the editor offers in `session/new` are logged and not used.
- Prompt text over 64 KiB is refused; tool results are cut before they reach the editor.

## Tested (2 Dec)

- `ACPAgentTests` (5): handshake, session, prompt streaming, follow-up as a continuation, JSON-RPC
  errors, step mapping (thought / tool call / result / message, held-back trailing note), prompt
  text with linked and embedded files, stop reasons.
- Over stdio with a test client (`acp_client.py` in the session scratchpad): stub model; the 4B
  (`read_file: Package.swift` → correct targets, 13.9 s, loaded in 1.8 s); cancel after 5 s →
  `cancelled` at once, then a follow-up answered; release build with the 9B: 14.0 s. stdout held
  only JSON lines every time.
- **Not tried:** Xcode itself (computer use is click-only in IDEs: the user adds the agent), a 27B
  model (none installed), an external engine via `--agent-model`, images.

## Step 2: edits (D-109)

- **`proposeEdits` grant, two tools** (`EditTools.swift`): `propose_write {path, content}` and
  `propose_edit {path, old_text, new_text}` (old_text must match once). They stage the file in
  the task's workspace copy (taken on first use; the same record reviewed apply and Review
  Changes use) and never write the folder. Grant chip "Edits".
- **ACP:** when a turn ends (or the task waits), the task's and its subtasks' changed files are
  offered one at a time: a `tool_call` of kind `edit` with a `diff`, then
  `session/request_permission` (Apply / Skip). On Apply the agent reads the file through the
  editor (`fs/read_text_file`, unsaved buffers included); if it differs from what the agent
  started from, the change is not applied and the user's version is kept. Otherwise the editor
  writes it (`fs/write_text_file`); the copy's baseline becomes the new text and a
  `changes_applied` audit entry (via acp) is recorded. A delete is shown, never done. An editor
  without `fs.writeTextFile` only sees the diff. A cancelled permission stops the rest.
- **Xcode & Swift team** (starter team): Xcode Lead, Swift Engineer, Test Engineer, API Reviewer
  (reads only), Docs Writer; shared rules: propose only, Xcode builds, read only what matters
  (about eight reads). `minions-mlx acp` adds it to its data folder; `--agent "Xcode Lead"`
  picks the lead. The default Xcode Assistant now proposes edits; the step 1 assistant is
  upgraded in place.
- **More than one Xcode conversation:** a second `acp` process uses the next free
  `extra-N` folder inside the data folder instead of failing on the lock.
- **Tested:** `EditToolsTests` (staged, never written; one exact match; paths stay inside) and
  `ACPEditTests` with a fake editor (applied, skipped, changed meanwhile). Live with the 9B on a
  scratch SwiftUI project: two reads, two proposals, both offered with diffs, applied by the
  editor (148 s, debug build). Fixed on the way: the queue refuses grants the agent may not have,
  so ACP asks for the intersection; the model said "applied" before approval, so the proposal
  result now says read_file still shows the original.

## Step 3: the app keeps the model warm (D-110)

- **Settings ▸ Editors** (off by default): the app serves ACP on a Unix-domain socket,
  owner-only (0600), `acp.sock` in its data folder, or `~/Library/Caches/MLX-Minions/acp-<FNV
  hash of the folder>.sock` when that path is over the 103-byte socket limit. Switching it on adds
  the Xcode Assistant and the Xcode & Swift team (names not taken) and upgrades a step 1
  assistant. Off stops the server and removes the socket; a stale socket from a crash is removed
  at the next start, a live one (another app) is refused.
- **`minions-mlx acp --app`** only relays bytes between the editor and that socket; its first line
  is `_minions/hello {agent}` (not ACP; picks the agent, default Xcode Assistant). Each
  connection is one `ACPAgent` on the app's own queue, stores and loaded models; the tasks show on
  the Tasks page under the Xcode project. Without the app (or with the setting off) the relay
  says so and suggests running without `--app`.
- Code: `Sources/MinionsEngine/ACPSocketServer.swift` (bind/listen/accept, one ordered line
  stream per connection, SO_NOSIGPIPE, partial writes), `AppModel+Editors.swift`, the Editors tab
  in `SettingsView.swift`, `ACPCommand.relay()`.
- **Tested:** `ACPSocketServerTests` (two relayed sessions run as the agents they asked for; mode
  0600; a second server refused; stop removes the socket; long data folders get a short stable
  path). Live: the check app with the setting on, two conversations through `acp --app` with the
  9B: **12.4 s, then 2.7 s** (model and prompt cache warm), both tasks under the Xcode project, six
  Xcode agents added. Not tried: the Settings switch clicked (background control can't switch
  Settings tabs; the setting was set with `defaults` and restored), Xcode itself over `--app`.

## Next

2. Built (above). Still open: Xcode's own build/test tools if Xcode offers them over MCP (an
   opt-in grant), a Linux Swift toolchain in the sandbox for plain Swift (never SwiftUI),
   read_file showing a task's own proposals.
3. Built (above). Next ideas: images in prompts (MLXVLM path), Xcode's own MCP tools as an
   opt-in grant, read_file showing a task's own proposals.
