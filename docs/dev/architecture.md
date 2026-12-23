# Architecture

The target architecture, the container mapping and the phase that builds each part are in
[plan.md](plan.md) §2–3. This file grows into the as-built description as phases land.

As built (Phase 0):

- `MinionsCore`: `AgentProfile`, `Capability`, `TaskState`, `StatusEvent` (envelope v2),
  `ChatMessage`, `ToolSpec`, `ToolCall`, `MinionsError`.
- `MinionsEngine`: `ChatModel`, `SandboxRuntime`, `WebFetching`, `EngineBackend`,
  `MinionsEngine` facade, `BuiltinTools` contracts, `StubBackend`.
- `MinionsMLX`: `MLXBackend` (picks the first model folder with a `config.json`),
  `MLXChatModel`, `AppleContainerSandbox` (real since Phase 4, below), `WebKitFetcher` — placeholders that throw
  `notImplemented` until their phase; `MLXSmoke` proves Metal.
- `MinionsApp`: `AppModel` chooses `MLXBackend` when `MINIONS_MODELS` holds a model, else
  `StubBackend`; sidebar of every page; Settings scene.

As built (Phase 1):

- `SingleFlight` (MinionsEngine): FIFO one-at-a-time gate; a cancelled waiter leaves at once and is
  never handed the slot. `ModelSlot` holds it until the generation task has stopped. Live proof:
  `minions-mlx check-queue`.
- `MLXChatModel` streams Qwen3.5 in-process; `GenerationEvent.finished` carries `GenerationStats`
  (prefill and decode times from `GenerateCompletionInfo`).
- Benchmarks (RT-004): `BenchCase` (Minions' 16 cases and checks), `BenchStats` (summaries, Wilson
  verdict), `BenchRunner`; `OpenAIEndpointModel` reaches a loopback OpenAI-compatible server for
  baselines only. CLI: `minions-mlx bench`.
- Model store (RT-003): `ModelManifest` (MinionsCore) is the contract — id, a 40-hex revision,
  every file's path/size/SHA-256, mirror templates with `{revision}` and `{path}` (https only).
  It is untrusted input: `decode` caps it at 1 MB and `validate` rejects unsafe paths, moving
  revisions, bad hashes and duplicates. `ModelStore` (MinionsEngine) downloads into
  `<root>/.downloads/<id>/`, resumes `.part` files with HTTP Range (restarting if a server ignores
  it), hashes each file, falls back through the mirrors for the same bytes, and moves the folder to
  `<root>/<id>` with `minions-manifest.json` beside it only when every file verifies. A replaced
  model goes to the Trash. `URLSessionRangeFetcher` streams with a URLSession delegate. Host-side
  only: agents never reach this. A folder that is present but unrecorded is adopted when every
  file hashes right, never trashed. `DefaultModel` pins the tuned model (NOTES D-011). CLI: `minions-mlx model manifest|status|install|verify`. The
  app's first-run download screen comes with the UI (p6).

As built (Phase 2, data model):

- `MinionsStore` (root package, links GRDB 7; NOTES D-014). `MinionsDatabase` opens one SQLite
  database in WAL mode (in-memory for tests) and runs one migrator; each area owns a
  `Schema+<Area>.swift` and its tables, with no foreign keys across areas.
- Tasks (RT-011): `TaskRecord`, steps, messages, budget and usage in `MinionsCore/Tasks.swift`;
  `TaskState.canTransition(to:)` is the state machine (terminal states never leave; `waiting`
  returns through `queued`). `AgentStore` / `TaskStore` protocols in the engine, `GRDBTaskStore`
  behind them. Stored JSON and rows are validated on read.
- Status outbox (OB-001): `StatusEvent` is envelope v2 with enumerated `event` and `reason` and no
  free-text field. `GRDBStatusOutbox` assigns a global sequence, replays from any sequence and
  wakes pull-based subscribers only after a commit; it keeps the newest 4096 events.
- Audit (ST-007): `AuditChain` defines a canonical byte encoding and SHA-256 links (pinned by a
  known-answer test); `GRDBAuditLog` appends in one write transaction, the table rejects UPDATE
  and DELETE by trigger, and `verify` names the first broken sequence. Detail is a small typed
  payload, redacted for registered secrets.
- `TaskLedger` (`TaskLifecycle` in the engine) is the one way to change a task's state: the task
  row, its status event and its audit entry commit in one transaction or not at all. Events and
  audit entries carry states and ids only. `note` emits an event without a state change (a running
  task waiting for the model slot). `recoverInterrupted` fails running tasks at launch; nothing
  that ran is requeued (ST-009). Queued tasks never started and stay queued (D-112).
- Artifacts (RT-016, storage): `FileArtifactStore` keeps files at `<root>/<2 hex>/<sha256>`
  (0444, deduplicated, written through a temp file and renamed), records and task-level grants in
  SQLite. Every read re-hashes the file; names are validated and never used as paths; nothing is
  opened through a symlink. Default limit 1 MiB per artifact, as Minions.
- Credentials (ST-006): `CredentialStore` with a redacting `Secret`; `KeychainCredentialStore`
  (generic passwords, this device only, never synchronised) and `InMemoryCredentialStore`.
- Not wired yet: `EngineBackend`, the CLI and the app do not open the database. The database path
  and the composition come with the agent loop (Phase 3).

## As built (Phase 3, so far)

- **Seam.** `MinionsEngine(backend:stores:)`. `EngineStores` is protocols only; `MinionsStores`
  (in `MinionsStore`) builds the SQLite/files/Keychain set or an in-memory set. Only the
  composition roots import `MinionsStore`.
- **Tools.** `ToolHandler` + `ToolRegistry` (`Tools.swift`). The registry offers and runs a tool
  only when the task's grants, intersected with the agent's allowance, include its capability.
  `WorkspaceTools` confine every path to the task's workspace (symlinks resolved on both sides,
  compared by component, opened with `O_NOFOLLOW`, bounded reads).
- **Loop.** `AgentLoop.run(taskID:)` takes a queued task to completed, failed, cancelled or
  waiting; every state change goes through `TaskLifecycle`; tool calls are audited by name only, plus a fixed error code when they fail (`ToolFailureCode`; D-111). A failed run's audit entry carries `reason` (`FailureCode`), never the failure text.
  A call the backend's parser rejected is re-read by `ToolCallRepair` and gated by the tool's
  schema; one that still can't be read (`.malformedToolCall`) is sent back to the model with
  the reason, at most 3 turns in a row (D-040).
  `TaskQueue` drains FIFO with a concurrency limit and never runs a task twice.
- **Composition.** `MinionsEngine.makeTaskQueue()` (`TaskRuntime.swift`) builds the one queue of
  a process: `ToolRegistry(hostTools)` (workspace tools + `ask_user`) and an `AgentLoop` on the
  backend's model. The app starts it after `recoverAtLaunch()` (and not at all if recovery
  failed); `minions-mlx task run` does the same on in-memory stores. Front-ends go through
  `queue.submit` (refuses grants the agent may not hold), `queue.continueTask`, `queue.answer`
  and `queue.cancel`.
- **Task row (`tasks-002`).** A task stores its workspace folder and a copy of its agent's
  profile taken in the creating transaction (D-018). The loop runs from that copy; grants are
  intersected with the copy's `allowedCapabilities`.
- **Tool-call turns.** `ChatMessage.toolCalls` / `TaskMessage.toolCalls` (stored as JSON on
  `task_messages`). An assistant turn keeps its text and its calls apart, and `MLXChatModel`
  hands the calls to the chat template as real tool-call turns. Call ids come from the model, so
  the loop replaces an empty, oversized or repeated id. When a turn asks the user, its later
  calls are answered "not run", so every stored call has a result.
- **Quit (D-017).** `TaskQueue.stop()` calls `TaskLifecycle.interrupt` for each running task
  (failed, `interruptedTaskReason`, `.interrupted` event, audit entry) and then cancels the run;
  queued tasks are left for launch recovery, which marks them the same way. Waiting tasks stay
  waiting. The app stops the queue in `applicationShouldTerminate`.
- **Continue / follow-up (RT-013, `tasks-003`, D-021).** `TaskQueue.continueTask(ContinueTask)`
  creates a NEW queued task linked by `TaskRecord.continuesTaskID`; the earlier task is never
  changed or re-run (ST-009). Only a terminal task (completed, failed including interrupted,
  cancelled) and never a subtask; the follow-up is 1…32,768 bytes after trimming. The new task
  takes a fresh copy of the agent as it is now (D-021; the earlier task keeps its own copy,
  D-018), keeps the workspace folder, and read access to its artifacts (owned or granted, so a chain carries them
  all; `ArtifactStore.grant`); budget and usage start fresh; grants default to the earlier ones
  and must be inside what the agent allows now (refused otherwise, not dropped). `ContinuationHistory.carry`
  (pure) makes the carried conversation well formed (a placeholder result for each call that
  never got one; stray results and system turns dropped), shortens earlier tool results over
  4,000 bytes with a visible marker, and bounds it at 64 KiB / 200 messages including the
  follow-up by keeping the first turn and the most recent whole turns (a call never leaves its
  result); if the first turn and follow-up alone do not fit it refuses. Any change is logged and
  recorded as a `note` step on the new task. `NewTask.history` + the follow-up are inserted as the
  new task's messages in the creating transaction, so `AgentLoop` needs no special case; the
  store re-checks terminal state, same agent and no parent there. `TaskLedger` publishes
  `.followUp` (state queued) and audits `task_continued` with the earlier id and the carried count.
- **Artifacts (RT-016).** `save_artifact` (with `append_to`), `list_artifacts`, `read_artifact`
  (`ArtifactTools.swift`). No grant (D-019): they touch only the app's artifact store, at most
  64 artifacts per task and 1 MiB each. A task reads its own artifacts, those granted to it by a
  delegation, and those attached to a message delivered to its agent; an unreadable id and an
  unknown id give the same answer.
- **Messages (RT-015).** `agent_messages` + `message_artifacts` (`messages-001`),
  `MessageStore` / `GRDBMessageStore`. No broker: a message is delivered when its insert commits.
  The sender is the agent of a task that is running now, checked in the same transaction as the
  bounds (4096 bytes, 32 per task, 4096 kept, 4 attachments). Tools behind `messaging`:
  `list_agents`, `send_message`, `read_messages` (own inbox, newest ten, labelled untrusted). A
  message never creates a task.
- **Delegation (RT-014).** Tools behind `delegation`: `delegate_task`, `wait_for_task`
  (`DelegationTools.swift`). One level; never to the same agent; at most 4 live subtasks; a
  subtask's grants are what the parent asked for, and each must be held by the parent and allowed
  by the teammate's profile (refused otherwise, not dropped); it shares the parent's workspace
  only with `workspaceRead`. `TaskCoordinator` parks a parent inside `wait_for_task`, and
  `TaskQueue` does not count parked tasks, so a subtask can start when every slot is taken.
  Finishing a wait grants the subtask's artifacts to the parent. Cancelling a parent cancels its
  subtasks. `ToolHandler.spec(for:)` lets a tool name the task's teammates in its description;
  the grant, name and schema stay the registered contract.
- **Model-slot wait.** `GenerationEvent.waitingForModel`: `ModelSlot` sends it once when another
  generation holds the model; the loop publishes `.waiting` with `.modelSlot`, then `.resumed`
  on the next event. A status event on a running task, never a state change.
- **Bench through the loop.** `BenchRunner(stores:)` runs `needsLoop` cases (workspace,
  messaging) as tasks on fresh in-memory stores, with the case's files in a temporary folder and
  exactly the grants it needs; model-only cases still run as one generation.
- **Sampling.** `GenerationRequest.sampling` (top-p, top-k, min-p) and `enableThinking` are set
  per generation from `AgentLoopOptions`; `enableThinking` reaches the chat template as
  `enable_thinking`.

As built (Phase 4, sandbox runtime — ST-001, NOTES D-022):

- **Contract** (`MinionsEngine/Sandbox.swift`): `SandboxRuntime` (`availability`, `create(taskID:)`,
  `removeLeftovers(keeping:)`) hands out a `TaskSandbox` per task (`run`, `writeFile`, `readFile`,
  `listFiles`, `destroy`). `SandboxCommand` is an argv array with a workspace-relative working
  directory, a timeout and an output cap; `SandboxResult` carries the exit code (nil on timeout),
  capped stdout/stderr with truncation flags, `timedOut` and `sandboxReset`. `SandboxPath` refuses
  absolute, `~`, `..`, control-character and over-long paths. `SandboxLimits` holds CPUs, memory,
  process count, timeouts and byte caps. Errors: `SandboxError`; an unavailable runtime is
  `MinionsError.sandboxUnavailable`, and nothing falls back to the host.
- **Stub** (`StubSandboxRuntime`, an actor): scripted command outcomes and an in-memory file tree
  per task, honouring the same limits, caps and errors; `StubBackend` holds one.
- **Apple Container** (`MinionsMLX/Sources/MinionsContainer`, no MLX): `AppleContainerSandbox`
  drives `/usr/local/bin/container` (fixed search list) through `ProcessRunner` (argument arrays,
  minimal environment, bounded output, deadline, cancellation). `ContainerArguments` builds every
  argv as a pure, unit-tested function: `run --detach --network none --no-dns --read-only --tmpfs
  /tmp --cap-drop ALL --user 65532:65532 --cpus --memory --ulimit nproc=…`, `exec --user --workdir
  <name> <argv…>`, `delete --force <name>`. Cleanup touches only exact `mlx-minions-task-<uuid>`
  names. The image is a configuration value pinned by digest: the default is the published
  toolchain build named by digest (D-028), pulled by that digest only when missing (the
  container service downloads it; the sandbox stays offline); a local `name:tag` (development)
  is never pulled. Either way the image's digest is checked against
  `container image inspect` before a sandbox is made (D-024). The environment is fixed values only: `HOME=/tmp` and `npm_config_fetch_retries=0` (so npm
  fails offline in about 5 s instead of 86 s, past a command timeout; D-027).
- **Moving files**: `TaskSandbox.writeFiles` / `readFiles` move many files at once (the
  workspace copy in, the harvest out); one-file defaults (`SandboxFiles`) serve the stub. On
  Apple Container (`BatchFiles`) a fixed Python script, passed as argv, reads framed files on
  exec stdin (`path NUL size NUL bytes`) and writes one framed record per requested path to
  stdout (`D size NUL bytes`, `N`, `T`, `E message`). That output is untrusted: the decoder
  wants exactly one record per path, sizes within the cap and nothing after, or refuses the
  chunk whole and the chunk is read file by file. Reads go in chunks of at most 16 MiB of
  output; a failed write batch (no python3, a path that is a folder) is redone file by file.
  300 files: 37 s in and 19 s out before, under 0.1 s each way now (`performance.md`).
- **Launch recovery** removes leftover sandboxes after interrupting tasks (`LaunchRecovery.sandboxesRemoved`).
  Each task container carries the label `com.willdee.minions.owner-pid`; one whose owner is another
  live process is kept (D-143). No valid label means a leftover.
- **Live proof**: `minions-mlx check-sandbox` (and `MINIONS_LIVE_SANDBOX=1 swift test --filter
  MinionsContainerTests` in `MinionsMLX`) checks offline, no host mounts/sockets/environment,
  timeout, output cap, file round trip, leftover cleanup and removal on the real runtime.
  `/dev/vsock` (the VM's channel to the host) is one of its checks since 19 Nov 2026 (20 in all):
  the device node exists (mode 0600) and cannot be opened by uid 65532 (EACCES); a process can
  still create an `AF_VSOCK` socket, so the check connects to the host (CID 2) on every port 1
  to 65535 plus seven fixed ports above (vsock ports are 32-bit), and to CIDs 0 and 1; all must
  fail (about 6 s). Live on 19 Nov: 65,544 connects, all reset. A one-off probe that day also
  tried 20,000 random host ports above 65535: all reset.
- **Agent tools** (`MinionsEngine/SandboxTools.swift`, D-024), behind the `sandbox` grant:
  `run_command` runs `/bin/sh -c <command>` in the task's sandbox and returns exit code, stdout
  and stderr; `write_file` writes a UTF-8 file into it. `SandboxSessions` (an actor) owns which
  task has which sandbox: made on the first sandbox tool call, seeded from `WorkspaceSnapshot`
  (a bounded, text-only, symlink-free read of the task's workspace folder), kept while the task
  runs or waits, destroyed when it ends (`AgentLoop.run`), is cancelled while waiting or the
  queue stops (`TaskQueue`). Its `beforeDestroy` hook is where the benchmark reads files back.
  `MinionsEngine.allTools` = sandbox tools + `hostTools`.
- **Reviewed apply** (ST-002, D-025). Three parts, none reachable from a tool:
  - *The copy* (`WorkspaceCopy`, `MinionsEngine/WorkspaceChanges.swift`): per task, `baseline`
    (what was copied in), `files` (what the task left), `applied`, a `revision` that changes
    with `files`, bounded warnings, and the folder's real path, device and inode. Stored through
    `WorkspaceCopyStore` (`GRDBWorkspaceCopyStore`, table `workspace_copies`, migration
    `tasks-004`, deleted with the task), validated before every write and after every read.
    `update(taskID:_:)` is a transactional read-modify-write used by both harvest and apply.
  - *Capture and harvest* (`SandboxSessions`): the first sandbox tool call builds the copy from
    the `WorkspaceSnapshot`, saves it, then seeds the sandbox from it. `harvest(taskID:)` lists
    the sandbox, reads the allowed paths and folds them in (`WorkspaceCopy.harvest`); the loop
    calls it before every move to completed, failed, cancelled or waiting, and `close` again
    only if the sandbox was handed out since. A file still present but not takable keeps its
    earlier text (never a false deletion); a sandbox that cannot be listed changes nothing; too
    much to hold takes nothing and warns. A task that already has a copy is seeded from it
    (resumed in a new process, or sandbox replaced). A follow-up captures the folder afresh and
    carries the nearest earlier copy's unapplied changes where the folder still matches that
    copy's baseline (`WorkspaceCopy.carry`).
  - *Review and apply* (`MinionsEngine/ReviewedApply.swift`): `changes(taskID:)` and
    `applyChanges(taskID:revision:paths:)`, refused for a queued or running task. Preflight of
    the whole selection (`WorkspaceApplier.preflight`), then `applyOne` per path: every file
    call is relative to an open directory descriptor with `O_NOFOLLOW`, the on-disk bytes must
    equal the baseline (modify, delete) or the path must be free (add); a file that already
    holds the change's result is marked applied with no write; the new file is written
    to a temporary name and put in place with `renameat` / `linkat`, deletions go through
    `FileManager.trashItem`. Audited as `changes_applied` (denied / started / finished, counts
    and a fixed reason label); one `applied` status event.


## Debug telemetry format (tel-format, D-115)

`MinionsDiagnosticsFormat` (root package, no dependencies) is the on-disk format of the planned
telemetry build and the Log Reader (`debug-telemetry-spec.md` §4–§6). It records nothing itself.

- `TelemetryEnvelope`: one JSONL record, keys always in the order `v, ts, mono, cat, event, task,
  run, agent, corr, data`, absent ids written as `null`; `v` other than 1 is rejected.
  `TelemetryCategory` names the per-launch files (`scheduler.jsonl`, `transcripts/<task>.jsonl`).
- `BundleManifest`: schema version, app/build/git/configuration, macOS and chip, launches, time
  range, and per file `{path, bytes, sha256, records}`; `verify` reports ok / hashMismatch /
  missing / unsafePath per file. `BundlePath.isSafe` is the zip-slip check (relative, no `.`/`..`
  or empty parts, no `~`, backslash or control characters, depth ≤ 8).
- `PIIScanner` / `PIIRedactor`: email, home paths, account and host names (incl. `.local`), IPv4/6
  (not loopback), MAC, phone, Luhn-checked cards, keys and tokens (`sk-`, `ghp_`, `hf_`, `AKIA`,
  JWT, long mixed-case high-entropy strings), private-key PEM blocks, and a watch list. Overlaps
  resolve earliest-then-longest. UUIDs, ISO dates, clock times, SHA-256 hex and model names are
  not hits. Redaction uses stable numbered placeholders across a bundle (`<email-1>`) and Help &
  Feedback's path convention (`<home>`, `/Users/<user>`, `<user>`, `<host>`).

### Recorder (tel-recorder, D-116)

`MinionsTelemetry` holds `DebugTelemetry.record(_:)` and `flush()`, always compiled and empty in a
normal build: the event is an `@autoclosure`, so nothing is built. Only a build made with
`MINIONS_DEBUG_TELEMETRY=1` (Package.swift reads it; use `--scratch-path .build-telemetry`) defines
the condition, compiles `TelemetryRecorder` and links `MinionsDiagnosticsFormat`. The recorder
buffers under a `Mutex` (order kept, no task per event) and `flush` appends JSONL per category to
`<root>/<launch id>/`; each file rolls to `.1` past half its cap (50 MB default), and only the
newest 10 launch folders are kept. `__minions_debug_telemetry_present` marks a telemetry build;
`Scripts/validate.sh` runs the recorder tests in a telemetry build and fails if a normal build
contains that symbol.

### Engine instrumentation (tel-instrument, D-118)

`MinionsEngine` depends on `MinionsTelemetry` and records through `EngineTelemetry.record(area,
name, task:run:agent:fields:)`, whose fields are an autoclosure too; `corr` is `t-` plus the task
id's first 8 hex digits. What each category gets (spec §4):

- `scheduler` (TaskQueue): `started`, `submitted` (grants, parent, paused), `held` with its reason
  (`paused`, `no_slot`), `dispatched`, `cancel`, `start_failed`, `paused` / `resumed` /
  `pause_restored`.
- `runs` (AgentLoop): `run_started` (model, toolset, skills, budget), `turn` per model turn
  (tokens, calls, malformed, turn limit, ran out thinking), `budget_breached`, `held_paused` /
  `released`, `compacted` / `compaction_failed`, `run_ended` with `cause` (`completed`, `waiting`,
  `cancelled`, or the `FailureCode`), `run_threw`. A run id is new per run.
- `tools`: `call` (full arguments), `result` (outcome, `ToolFailureCode`, message, ms), `denied`
  (grant check refusal).
- `model`: `generate` (model, messages, tools, max tokens, thinking), `waiting_for_slot`,
  `generated` (tokens, model's prompt/decode seconds, ms), `generate_failed`. Load, unload and
  memory are MinionsMLX's and not recorded yet.
- `transcripts/<task>.jsonl`: `context` (system prompt, last stored message), `assistant` (text,
  thinking, calls), `tool` (result as the model sees it). Text is cut at 64 KiB a field.
- `sandbox` (SandboxSessions, run_command): `created` / `create_failed`, `seeded`, `harvested`,
  `reseed`, `destroyed`, `command` (exit code, stdout/stderr, ms).
- `web`: `switch`, `session_opened` / `closed`; `TelemetryWebSession` wraps each session in a
  telemetry build only and records `search` / `fetch` / `screenshot` (and `_failed`).
- `messaging`: `sent`, `inbox_read`, `delegated` (child task, grants, prompt).
- `benchmarks` (BenchRunner): `suite_started`, `case` (pass, error, timings, output).

Not yet: `ui` beyond launched/quit, `audit`, `oslog`, MinionsMLX model events, and scrubbing
Keychain secrets at record time.

### Telemetry build (tel-build, D-119)

`Scripts/run-app.sh --telemetry` builds MinionsApp with `MINIONS_DEBUG_TELEMETRY=1` and
`--scratch-path .build-telemetry` (in MinionsMLX), so the root package's manifest is read with the
switch on and every engine target records. Not an Xcode configuration: Xcode reads package
manifests in its own process, so a scheme pre-action can't turn the switch on for them. The bundle
is `MinionsMLX/.build-telemetry/MLX-Minions (Telemetry).app`, bundle id
`dev.minions.app.telemetry` (its own UserDefaults), icon badged by `Scripts/badge-icon.swift`,
`MinionsGitCommit` in Info.plist. Whatever launches it (the script or Finder), a telemetry build
keeps its data in `Application Support/MLX-Minions Telemetry` and its Keychain items under
`com.willdee.minions.telemetry` (`MinionsStores.dataFolderName`,
`KeychainCredentialStore.defaultService`); models are shared. At launch `AppModel` calls
`DebugTelemetry.start(root:)` (`Application Support/<bundle id>/Telemetry/<launch id>/`), flushes
every second and on quit, and shows an orange banner at the top of every page, a "Telemetry
build" label at the top of the sidebar (a window-wide inset sat under the translucent toolbar) and a
`Telemetry: ON (build <version> (<commit>))` row in feedback reports (Help & Feedback ▸ Run diagnostics).
Telemetry folders are 0700 and files 0600. In a normal build `start` returns nil and none of this
appears.

### Debug bundle (tel-bundle, D-120)

`DebugTelemetry.exportBundle(telemetryRoot:extras:info:destination:)` (nil in a normal build)
flushes, copies every kept launch folder and the app's extras into a temp folder with `README.txt`
(says it is not redacted) and `manifest.json` (`BundleManifest`: per-file bytes, SHA-256, records;
launches; time range from the first and last `ts` of each file), zips it with `NSFileCoordinator`
`.forUploading` and writes `MLX-Minions-debug-<yyyyMMdd-HHmmss>-<build>.zip` (0600). The app adds
`system.json` (Diagnostics checks), `settings.json` (agents and this build's preferences) and
`audit.jsonl` (oldest first, hash chain intact). Trigger: Help ▸ Export Debug Bundle (⌥⌘D), telemetry build only; a notification says where and
how big, or why it wasn't saved (D-127: the Diagnostics page is gone). Not
yet: the spec's automatic bundles after a failed run and on quit, `metrickit/`, `crashes/`,
`feedback.md`.

### Log Reader (tel-reader, D-121)

`MinionsLogReaderCore` (root package, MLX-free; tested by `MinionsLogReaderCoreTests`):
`DebugBundleReader.open(zip)` unzips with `/usr/bin/ditto -x -k` into a 0700 temp folder, refuses
symlinks and unsafe paths, decodes `manifest.json`, checks every SHA-256 (`integrity`) and reads
each `<launch>/*.jsonl` into `BundleRecord`s (file, line, launch, envelope) sorted by launch then
`mono`; `scan(PIIScanner)` returns hits by file and line; `exportRedacted(_:to:)` writes
`<name>-redacted.zip` through `PIIRedactor` with a new manifest. `BundleIndex` builds tasks → runs
(agent, model, termination cause), tool calls (`call`/`denied` paired with `result` by id) and
warnings; `BundleAudit` decodes `audit.jsonl` and re-checks it with `AuditChain.verify`.

`MinionsLogReader` is the SwiftUI app: drop a zip on the window or Dock icon, File ▸ Open (⌘O),
⌘F search, ⇧⌘E Export Redacted Copy; pages listed in D-121, each record has Copy as JSON, and a
PII hit or tool call jumps to its record in the Timeline with its `corr` chain highlighted.
`Scripts/run-reader.sh [bundle.zip]` builds it (release, in MinionsMLX, with the MLX resource
bundles) into `.build/Minions Log Reader.app`
(bundle `dev.minions.logreader`, declares `com.willdee.minions.debugbundle` and zip as a viewer).
The Model page charts `BundleIndex.generations` (one per `model`/`generated` record) with Swift
Charts: decode and prompt tokens/s, prompt and completion tokens, and seconds per generation,
coloured by model and numbered in bundle order.

**Diagnose (D-128).** `Diagnosis.run(model:tools:question:)` drives a chosen model until it answers
without a tool call (30 steps at most; the last offers no tools and asks for the report; an empty
answer is asked for again, thinking off, twice). It opens with `Diagnosis.systemPrompt` (the
product's layout, the bundle format, the rules a fix must keep, how to work, the report's sections:
Summary, Evidence, Cause, Fix as a diff, Regression test, Confidence, Not checked) and
`Diagnosis.briefing` (build, Mac, integrity, audit chain, failed runs, non-ok tool calls,
error-like records, whether the source matches the bundle's commit). `DiagnosisTools` only read:
`search_records`, `read_records`, `read_bundle_file`, and with a `SourceLibrary`,
`search_source`, `read_source`, `list_source`; arguments are validated and every result capped at
7,000 characters. Older tool results are shortened when the conversation passes ~60% of the
model's context. `SourceLibrary` serves only its own regular text files (no links, no `..`).
`run-reader.sh` copies the tracked Sources, Tests, MinionsMLX Sources/Tests, docs/dev, Scripts,
sandbox, api and manifests into `Contents/Resources/Source` with `SOURCE_COMMIT` (~5 MB); Source ▸
Use Source Folder… points at a checkout instead (best at the bundle's commit). Models
(`DiagnosisModels`, D-137): **MLX models in the shared models folder run in the reader itself**
(a folder with `config.json` and safetensors), ranked Qwen4 (`qwen4_moe`), Inkling 2, then the
rest; the first is chosen when nothing is. The app target is built in MinionsMLX and loads the
choice with `MLXChatModel` (the agents' path: tool calls, the chat-template fix, Qwen4 natively),
64k context, kept loaded between diagnoses and unloaded when another model is picked;
`DiagnosisModelChoice.mlxFolder` marks them and the core stays MLX-free and tested. Also offered:
external engines from the shared models folder and OpenAI-style servers found at LM Studio's,
Ollama's, llama-server's and oMLX's usual ports or an added address, all through
`EndpointAddress` (this Mac or the local network only). GGUF models are no longer offered (D-131's
llama-server launcher is gone). The Diagnose page lists steps (whole rows toggle; expansion is
kept in `DiagnosisModel.expanded` so streaming doesn't collapse rows), a **Thinking** pane with
the streamed reasoning and notes (the last ~4,000 characters: one very tall `Text` doesn't
render) and the report rendered as Markdown (`ReportMarkdown` blocks: headings, paragraphs, list
items, fenced code, tolerant of an unclosed fence while streaming). Live check: `MINIONS_DIAGNOSE_BUNDLE=…
MINIONS_DIAGNOSE_MODEL=… swift test --filter liveDiagnosis`.

**Release builds: Feedback evidence (D-130).** A release build records no telemetry, so the
reader also opens a Help & Feedback report (`.md`) and/or the Audit page's export (`.jsonl`):
open both together from ⌘O, a drop or Finder. `FeedbackEvidence.open` checks each (a report starts
"# … feedback", ≤8 MB; an audit export must decode, ≤256 MB) and parses the report's
"**Version**: 0.1.6 (313, 4e869dc)" line. The sidebar then shows Report, Diagnose and Audit.
`DiagnosisTools(feedback:library:)` offers `read_report`, `search_report`, and with an audit
export `search_audit` and `read_audit`, beside the source tools; `Diagnosis.feedbackBriefing`
and `Diagnosis.feedbackPrompt` replace the bundle's briefing and add how to cite "report line N"
and "audit #N". Source matching: the report's commit, else its build number through
`BUILD_COMMITS` (`run-reader.sh` writes the last 1000 "build commit" pairs; release build numbers
are the commit count). Release builds record `MinionsGitCommit` through `branding/Info.plist`
(`INFOPLIST_FILE`, merged with the generated plist; `release.sh` passes `MINIONS_GIT_COMMIT`), and
`HelpCenter.appVersion` adds it. Live check: `MINIONS_DIAGNOSE_FEEDBACK=report.md[,audit.jsonl]`.

### Release guard (tel-ci, D-122)

`Scripts/check-release.sh <App.app | binary>` fails on the telemetry sentinel symbol, the strings
`MINIONS_DEBUG_TELEMETRY`, `.telemetry` or `transcripts/` in any Mach-O, a `temporary-exception`
entitlement, or a `.telemetry` bundle id. `release.sh` runs it on the exported app before
notarising (and refuses a `.telemetry` id again right before `notarytool`); `validate.sh` runs it on
the root `minions` CLI and checks that it rejects a telemetry test binary. Telemetry-only UI and
names in the app and store are `#if MINIONS_DEBUG_TELEMETRY`, which `MinionsMLX/Package.swift` and
the root manifest both define from the `MINIONS_DEBUG_TELEMETRY=1` environment.

