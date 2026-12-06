# Phase 6 — UI (`p6`): brief

Started 20 Nov 2026. Plan row: "every page in SwiftUI with Tweakbench tags; theme template + one
org theme (BL-006); safe markdown; first-run checklist with the model download". Gate: "each page
rebuilt and checked in the app; XCUITests from the first screen". Layout is decided (D-013,
`ui-options.md`): A's three-pane shell, C's thread as the task view, B's board as the Observer
(Phase 7). Requirements: RT-017, OB-004, OP-001, OP-009, plus the UI halves of RT-010 (agent
wizard), RT-013 (ask_user, Continue), ST-002 (reviewed apply), ST-004 (web switch), ST-007
(Audit page).

## 1. Shape (D-034, Claude's; stands unless the user says otherwise)

1. **`MinionsPresentation`**, a new library target in the root package (depends on
   `MinionsCore` and `MinionsEngine` only, no SwiftUI, no MLX): the logic behind the screens —
   turning a `TaskDetail` into thread items, task-list filters and badges, the status-event
   reducer that keeps the list current, composer validation. Tested test-first under plain
   `swift test` (fast, in `Scripts/validate.sh`). The SwiftUI views in `MinionsApp` stay thin.
2. **Live updates from the status outbox** (`StatusOutbox.subscribe`): content-free events say
   *which* task changed; the app then reads that task's detail from the store. No polling loop.
3. **Theme:** DevTools `templates/theme` v1.1.0 (Native default + its custom themes); the org
   theme (OP-009, BL-006) is one more `ThemeSpec` chosen at build time. Its colours, name and
   icon are the user's to give (asked when that slice starts).
4. **Order of slices**, each committed green and checked in the running app:

| Board id | Slice | Requirements |
|---|---|---|
| `p6-shell` | `MinionsPresentation` target; theme template; toolbar with New task and the model status pill; live outbox subscription in `AppModel` | OP-009 (Native only), OB-001 use |
| `p6-tasks` | Tasks page: list with status filters (A) and the task thread (C): request, collapsed reasoning, tool-call rows, answer; `ask_user` answered in place; Cancel; composer for a new task (agent, grant chips, workspace folder) and for Continue | RT-011, RT-013 |
| `p6-markdown` | Safe markdown for answers and messages: no raw HTML, links and images shown as text; Markdown/Plain toggle | RT-017 |
| `p6-review` | Reviewed apply in the thread: changed files, per-file diff, select, Apply; conflicts shown, never overwritten | ST-002 |
| `p6-settings` | Settings: web access switch (persisted), search choice (DuckDuckGo / managed SearXNG / own address), sandbox status, appearance | ST-004, D-031, D-033 |
| `p6-agents` | Agents page: profiles, allowed grants, instructions; wizard drafting with the local model, nothing saved until Save | RT-010 |
| `p6-dashboard` | Dashboard widgets: model, queue, waiting-for-you, recent tasks, sandbox and web status | OB-004 |
| `p6-firstrun` | First-run checklist with the model download (`DefaultModel`, progress, adopt a matching folder) | OP-001 |
| `p6-pages` | Artifacts, Messages and Audit pages (Audit: filter, verify chain) | RT-015, RT-016, ST-007 |
| `p6-org-theme` | The org theme as build-time branding (needs the user's colours, name, icon) | OP-009, BL-006 |
| `p6-xcuitests` | XCUITests from the first screen in the xcodegen project | gate |
| `p6-gate` | Every page rebuilt and checked in the app; XCUITests green | gate |

Pages that belong to later phases (Observer: 7; Schedules, Templates, Skills, Backup,
Diagnostics, Help, Tuning: 8) keep their placeholder until then.

## 2. Not in Phase 6

The Observer board and viewer (Phase 7); notifications (OB-005, Phase 8); Pause queue in the
toolbar needs an engine API that does not exist yet (`TaskQueue` has start/stop only): added
with `p6-dashboard` if it fits, else Phase 8.

## 3. Status

- 20 Nov: brief written. `p6-shell` done: `MinionsPresentation` (`TaskList`, `TaskFilter`,
  `QueueSummary`, theme data; 16 tests), theme template v1.1.0, toolbar New Task (opens Tasks,
  sets `composing` for `p6-tasks`) and model pill, `AppModel.watchStatus()` on the outbox,
  Settings ▸ Appearance. Checked in the app: Native and Aurora, pill "idle". The pill's counts
  moving live are checked with `p6-tasks` (the app cannot submit a task yet; the outbox wakes
  in-process only, so a CLI run against the same folder does not show).
- 20 Nov: `p6-tasks` done: `TaskThread` (items, pending question, outcome; `ask_user` shown only
  as its question), `ToolArguments`, `TaskDraft` / `GrantChip` / `FollowUpDraft` /
  `AnswerDraft` (32 presentation tests); `TasksScreen` (filters, fixed-height rows, thread,
  footer for answer / Continue / Cancel, composer sheet with Create Scout, chips, folder);
  `AppModel+Tasks`. Checked in the app on the real model: Create Scout; chips (Web off,
  Messaging/Delegation not allowed); an `ask_user` task waited, answered in place ("Teal"),
  finished with the answer marked; Continue made a follow-up, Cancel cancelled it; the pill and
  filter counts moved live. Found and fixed in the app: a new row lost its second line (fixed
  height), the filter bar was clipped, `ask_user` showed twice. Not tried live: the folder
  picker; a task with tool calls in the app (the thread's tool rows are covered by tests).
- 20 Nov: `p6-markdown` done (RT-017): `SafeMarkdown.blocks` reshapes Foundation's GFM parse
  into blocks (heading, paragraph, list item with marker and depth, quote, code, rule, table);
  inline and block HTML dropped, links → text + ` (url)` with the link removed, images →
  `[image: alt · url]`, over 256 KiB → one plain paragraph (9 tests). `SafeMarkdownView` for the
  agent's text in the thread; `FormatToggle` (Markdown / Plain text, `@AppStorage`). Checked in
  the app on the real model: heading, bullets, link, image, `<b>` dropped, 2×2 table; Plain
  text shows the source. Artifacts and messages use it when their pages land (`p6-pages`).
- 20 Nov: `p6-review` done (ST-002): `FileDiff` (hunks, 3 lines of context, line numbers,
  summary over 4,000 lines; now also what `task changes --diff` prints), `ChangeKind`,
  `ReviewSelection` (starts empty; only waiting files; review order; kept across a fresh
  review) — 9 tests. `ChangesCard` under the thread (stopped tasks with a folder) and
  `ReviewChangesSheet` (file list with checkboxes, diff, Select All Waiting / Clear, Apply N
  Files, outcome line); `AppModel.changes` / `applyChanges`. Checked in the app on a CLI-made
  sandbox task (two files, one edited on disk after): both selected → "Nothing was applied.
  Conflict: b.txt…"; `a.txt` alone → applied and marked, `b.txt` kept the user's edit on disk.
  Found and fixed: the card never loaded (`.task` on an empty `Group`), a cancelled load showed
  an alert (cancellation is no longer reported), the diff sat centred.
- 20 Nov: `p6-settings` done (ST-004, D-031, D-033): `WebSettings` (switch + search kind +
  last address, Codable, unreadable → default; 5 tests); `WebKitFetcher.setSearch` (search is
  changeable; a managed SearXNG left behind is stopped; 1 test); `MLXBackend.setSearch(searxng:)`
  with one `ManagedSearXNG` per backend; `AppModel.web` in UserDefaults, `applyWebSettings` at
  launch and on change; quit stops the fetcher (proxy + SearXNG). `SettingsView` tabs Web,
  Sandbox (availability, Check Again), Appearance. Checked in the app (see HANDOVER).
- 20 Nov: `p6-agents` done (RT-010): `AgentDraft` (edit, changed?, problems incl. duplicate
  names, trimmed profile keeping id and skills; grants grouped as the composer's chips) and
  `AgentWizard` (Minions' prompt adapted: text only, no tools; refine sends the current profile
  as data; parse past `<think>` and fences, any bad field rejects; grants never from the model)
  — 8 tests. `AgentsScreen` (list, editor form, New Agent, Delete with confirmation; D-016
  refusal shown), wizard sheet (Draft / Draft Again / Use This). Checked in the app on the real
  model: drafted "Swift PR Reviewer", used, Workspace allowed, saved; deleting Scout (has tasks)
  refused. Instructions editor capped at 320 pt after it pushed Save off screen.
- 20 Nov: `p6-dashboard` done (OB-004): `Dashboard` (waiting, running/queued, the 5 latest
  finished, today's done/failed; top-level tasks; 4 tests); `DashboardScreen` (Model, Waiting for
  you, Running and queued, Recently finished, Sandbox, Web widgets; rows open the task). Checked
  in the app. Pause queue not added (no engine API; Phase 8).
- 21 Nov: `p6-firstrun` done (D-035): `SetupChecklist` (model + three optional Apple Container
  steps, each with its one fixing action), `DownloadMeter` / `ByteText` (rate over 5 s, 4 updates
  a second, time left); `SetupModel` in the app drives `ModelStore.install` (Pause cancels,
  Resume continues), `AppleContainerSandbox.setupStep()` / `startService()`; Setup page (first
  launch until finished or skipped, then under System); the no-model banner; Relaunch reopens
  the app after the queue stops. Store fix: a pause or early end keeps the `.part` file.
  Checked in the app: empty folder, hand-copied folder adopted (Check and Use), download with
  live progress, Pause → Resume from 210 MB, quit mid-download keeps the bytes, Relaunch loads
  the model, Finish → Dashboard, the banner. Not tried: a whole 5 GB download, Start the Service
  and Download Image (this Mac already had both), Get the Installer.
- 21 Nov: `p6-models` + `p6-model-profiles` (D-036, the user asked for them before `p6-pages`):
  `ModelCatalog` / `ModelChoice` / `ModelAdmission` / `ModelProfileStore` (engine),
  `tasks-005-models-and-profiles` (agents.model; tasks.task_type, model_id, model_profile;
  append-only `model_profiles`), `MLXModelLibrary` (route by id, load on demand, LRU eviction
  against the GPU working set, idle unload, one shared gate), Settings ▸ Models, the agent's
  model picker, Kind of work in New Task, the model on the thread. Setup no longer relaunches.

- 22 Nov: `tool-call-repair` done (D-040). `p6-pages` built (RT-015, RT-016, ST-007):
  `ArtifactStore.recent` / `MessageStore.recent` (newest first, clamped 1…1000);
  `ArtifactActions` (MinionsEngine: hash-checked content, Save As with an `artifact_exported`
  audit, Stage into a stopped task's `WorkspaceCopy` with a note step, the `artifactStaged`
  status event and an `artifact_staged` audit — refused for queued/running/waiting tasks, tasks
  without a copy, non-text, bad or already-applied paths; 6 tests); `Pages.swift` in
  MinionsPresentation (`PageNames`, `ArtifactList`/`ArtifactPreview`, `MessageList`,
  `AuditPage`/`AuditFilterDraft`, verification summary; 10 tests); `ArtifactsScreen`,
  `MessagesScreen`, `AuditScreen` (`PagesScreens.swift`), `AppModel+Pages`, an Audit button in
  the thread header. Pages reload on any status event (`statusTick`). Checked in the app
  on a scratch data folder made by two live CLI tasks: preview, Stage refused (no sandbox) and
  done (thread card "1 changed file"), Messages → attachment → Artifacts, Audit list, Verify
  Chain (11 intact), thread shield → filtered log. Found and fixed: "Unknown agent" (agents not
  loaded until the Agents page), the staged note folded as reasoning (new `.event` step kind),
  the task link column wrapping. Save As… / Export… panels: UAT.
- 22 Nov: Help & Feedback (template help-feedback v1.1.0, D-041; was Phase 8, in the beta cut):
  Help page (Ask, Feedback), Settings ▸ Diagnostics, `minions help-corpus`. Checked in the app:
  a starter question answered from the guide with sources on Qwen3.5-4B; Feedback → Open
  Settings lands on Diagnostics; the switch updates the open page; Run diagnostics (App, System,
  Storage, Models, Sandbox, Settings) with folders redacted.
- 22 Nov: `p6-xcuitests` written, not run: `UITests/MinionsAppUITests.swift` (first launch →
  Setup with the model missing; every built page from the sidebar; save an agent; ⌘N → Create
  Scout; Audit Verify Chain; empty states; Help answers from the guide without a model), each on
  a throwaway data folder and an empty models folder. Target `MinionsAppUITests` and a scheme
  with a test action in `project.yml`; `Scripts/ui-tests.sh [--build-only]`. Type-checked
  against XCTest. **Blocked:** the xcodegen build stops at Xcode's macro trust check
  ("MLXHuggingFaceMacros … was changed since a previous approval", after the 21 Nov
  mlx-swift-lm update); skipping that check was refused, so the user enables it once in Xcode
  (open `Minions.xcodeproj` after `xcodegen generate`, Trust & Enable). Running the tests takes
  over the mouse and keyboard for about two minutes.
- 22 Nov: the user approved the macro in Xcode. The xcodegen build then needed the products the
  app and CLI import (`MinionsStore`; `MinionsContainer`, `MinionsWeb` made library products of
  MinionsMLX). **UI tests: 6/6 pass** (74 s). Found: a synthetic click doesn't focus a grouped
  Form's TextField, so New Agent now focuses Name (better anyway); Save needs instructions.
- 22 Nov: themes as JSON (D-042, replaces `p6-org-theme`): `ThemeID` is an open id;
  `ThemeSpec` has light and dark palettes and resolves by the window's mode; `ThemeFile`
  (strict reader/writer), `ThemeLegibility`, `ThemeCatalog` (built-ins + Themes folder,
  duplicate), `ThemeEmbedding` + `swift run minions themes`; 9 files in `themes/` plus Native
  (15 theme tests). App: `AppModel.themes/theme/reloadThemes/duplicateTheme`, Settings ▸
  Appearance (cards with system/user/warning badges, Open Themes Folder, Duplicate, Reload,
  problems). Checked in the app: ten cards, Moss applied live, Duplicate → "Moss Copy"
  selected, an edited copy reloaded as "Sunset Moss" with a contrast warning, a typo file
  reported with its key.
- 22 Nov: `theme-editor` (user's idea): `ThemeDraft`, `ThemePart`, `ThemeColorKey`
  (MinionsPresentation, 5 tests); `ThemeEditor.swift` (a `Window` scene: `ThemeMock` with
  clickable, accessible parts; `ThemeInspector` with ColorPicker + hex per colour, fonts,
  radius, glass, grain, light/dark switch, live warnings, Revert, Save ⌘S);
  `AppModel.beginEditing` (copies a built-in first) / `saveTheme`. Checked in the app: Edit… on
  a user theme, Accent selected in the mock, Dark colours, hex entered → mock and warnings
  updated live, Save wrote the file. Found and fixed: parts were tap-only (no accessibility
  press; the card's label covered its children); hex fields showed their prompt as a label.
