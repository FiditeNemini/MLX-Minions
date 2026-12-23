# Changelog

## 0.1.13 — 2026-12-23 (sandbox cleanup fix)

- **Fix: opening the app no longer breaks a task running from the command line.** Launch cleanup
  removed every task sandbox, including one that a running `minions-mlx` was still using. Each
  sandbox now records the process that started it, and cleanup only removes those whose process
  is gone.

## 0.1.12 — 2026-12-14 (small fix)

- **A new agent or skill starts with the cursor in Name again.** The editor's two-column layout
  had made the focus request arrive before the field was on screen.

## 0.1.11 — 2026-12-14 (several tasks at once on one model)

- **Tasks on the same model now run together instead of queuing.** Text generations share one
  batched decode on Qwen3.5, Ornith, Qwen4 and Inkling 2 (Settings ▸ Models, generations per
  model, default 4). Four agent tasks at once finish about 1.85× sooner overall on Qwen4 and
  1.5× on Inkling 2; one task alone runs exactly as before. Qwen4 now loads with vision from the
  start, so a task with an image no longer reloads the model; image requests run beside the batch.
  Built on a pinned fork of mlx-swift-lm until upstream releases batching.

## 0.1.10 — 2026-12-08 (agents give up honestly when offline)

- **Agents are told when a command failed because the sandbox is offline.** A network error
  (could not resolve host, EAI_AGAIN, …) now comes back with a note that the sandbox has no
  network by design, so the model says what it couldn't do, or that the task needs the Web
  grant, instead of hunting for mirrors and caches. Unattended runs that stop on risky calls
  now warn the model how many it has left. On the offline-install test, Qwen4 and Inkling 2
  went from 0–1 of 3 to 3 of 3; Ornith from 0 to 2 of 3.

## 0.1.9 — 2026-12-08 (Depth loop for Qwen4, experimental)

- **Settings ▸ Models ▸ Depth loop (experimental, off by default).** Qwen4 can run its middle
  layers 2 or 3 times per token with the Looped-Qwen4 sidecar placed in the model's `loops`
  folder. About half the speed at 3 passes and no prompt cache between turns; no gain measured on
  our coding bench yet. `minions-mlx bench --loop <bundle> --loop-passes 1|2|3` compares depths.

## 0.1.8 — 2026-12-07 (Inkling 2 text fix, Log Reader on MLX, suggested model settings)

- **Settings ▸ Models: suggested settings per kind of work.** For Qwen4, Qwen3.5, Inkling 2
  and Ornith, the profile editor suggests temperature, top-p, top-k, Thinking and maximum tokens
  for General, Code, Research and Writing (Qwen: cooler for code, Thinking off for writing).
  **Use Suggested** fills the editor; saving a version is still up to you.
- **Fix: Inkling 2 failed to start without an image** ("Unsupported model type: inkling2_loop").
  Agents and the Log Reader can now use Inkling 2 for text, with tools.
- **Log Reader: diagnose with Qwen4 or Inkling 2, in the reader itself.** The model picker lists
  the MLX models in MLX-Minions' models folder (Qwen4 first, then Inkling 2) and runs the one you
  choose inside the reader, the way agents run it; no server to start. Local and network servers
  are still offered; GGUF models no longer are.
- **Log Reader: Diagnose is easier to follow.** A Thinking pane streams the model's reasoning so
  you can see it working; clicking anywhere on a step expands it (and it stays expanded); the
  report shows as formatted Markdown (headings, lists, code and diffs). The Model and Tool calls
  pages fill the window.

## 0.1.7 — 2026-12-06 (Qwen4 with images, Inkling images, team model downloads)

- **Setup: download the team's models.** A Team models list offers Qwen4 35B-A3B, Inkling 2
  Mini, Ornith 1.5 9B and Qwen3.5 4B from the team's private Hugging Face repo, with the memory
  each suggests. Save a Hugging Face read token (kept in the Keychain), then download the ones
  that fit your Mac.
- **Qwen4-35B-A3B (MLX) runs, and sees images.** Put its MLX folder in the models folder and
  choose it like any other model; agents on it can be given screenshots and documents.
- **Inkling 2 can see images.** Agents on an Inkling 2 MLX model can now be given images
  (screenshots, documents, photos), as Qwen3.5 agents can.
- **The Feedback report names the commit it was built from** ("0.1.6 (314, abc1234)"), so a
  report can be matched to its source.
- **Log Reader: use your GGUF models.** The model picker lists the GGUF models in MLX-Minions'
  models folder and starts MLX-Minions' own llama-server for the one you choose (on this Mac
  only). MLX models aren't listed.
- **Log Reader: diagnose a release build** from its Feedback report (`.md`), with the Audit
  export (`.jsonl`) if you have it. Open them together; the reader shows the report, the audit
  log and Diagnose.

## 0.1.6 — 2026-12-05 (projects, layout pass, tool switches, Log Reader diagnosis)

- **Choose the default model from the toolbar.** Click the model pill to pick another installed
  model as the default (for tasks not yet started), or open Settings ▸ Models.
- **Fix: the sidebar sat at the bottom of the window** (or was empty in the Native theme) since
  0.1.5; it is back at the top.
- **Consistent bars and headings.** The bars under lists (New Agent, Add Team, New Task, New
  Schedule, New Skill, Load Older on Audit) match the Delete / Save bars under editors: same
  height, same buttons, one strip along the bottom. Section headings that were centred inside their
  cards (an agent's Skills and Tasks may give it, Observer, Diagnostics, Import from Minions, a
  skill's Files and Instructions, Tuning, Settings) now sit above them like the rest.
- **One name per project.** Typing a project name that matches an existing one apart from
  capitals, spaces or punctuation files under the existing project; a near miss asks "Did you
  mean …?". **Manage Projects…** (beside the project menu) lists every project with its tasks,
  points out likely duplicates and merges, renames or removes them.
- **Start a task from an agent.** Right-click an agent ▸ New Task for "…".
- **Pages use the width they're given the same way.** Lists, threads, Help and dashboards fill
  the pane; settings forms keep a readable width at the left and go to two columns sooner.
- **Switch off single tools for an agent.** Under each grant in the agent editor, untick tools it
  shouldn't have (for example `run_command`); it only ever narrows what the grant gives.
- **Toolsets ▸ Sandbox uses the width:** the image and programs on the left, the installed
  packages beside them.
- **Log Reader: Diagnose** (debug builds). Pick a model running on this Mac or your network (LM
  Studio, Ollama, oMLX, llama-server or an MLX-Minions external engine) from the pill, and it reads
  the bundle and MLX-Minions' source to write a report: evidence, the cause in the code, a fix as a
  diff and the regression test to write.
- **The Diagnostics page is gone.** Its five lines are all in a bug report (Help & Feedback ▸
  Feedback ▸ Run diagnostics), which also checks the models, the sandbox, folders, settings and
  recent problems.
- **Deleting a schedule asks first**, like every other Delete….
- Task list rows keep the state, agent and age on one line however long the agent's name.

## 0.1.5 — 2026-12-04 (newer MLX library, GGUF concurrency fix, team debugging tools)

- **Fix: 7 or more agents at once on a GGUF or external engine.** One request in seven failed with
  "The network connection was lost"; all now run (8 at once on a 4B: 4.1x one at a time).
- **Newer MLX library (mlx-swift-lm main, 1 Dec)** with Qwen3.8-Flash-Next (qwen4_exp) and Inkling 2
  support, ahead of its next release.
- **Team debugging (separate builds, not in this app).** A debug telemetry build records what
  agents did, for the team to diagnose problems, and the Minions Log Reader opens its debug
  bundles: it checks every file against the manifest and the audit hash chain, shows the records
  page by page, scans for personal data and saves a redacted copy to share. Release builds are
  checked to carry no telemetry.

## 0.1.4 — 2026-12-03 (team beta update: fresh-install report fixes)

- **Fix: paused agents are obvious, and stay paused.** An orange bar on every page says all agents
  are paused, with **Resume Agents**; a queued task says it's waiting for Resume instead of
  "Working…". Quitting while paused no longer resumes silently: the app opens paused again, and tasks that
  were still queued stay queued instead of failing as "interrupted".
- **Fix: benchmarks on a fresh install.** Cases that use tools, the sandbox or a teammate failed in
  0.0 s because the app asked for a model called "no model" when no default had been chosen yet.
  Sandbox cases are skipped while Apple Container isn't running, instead of running until their
  step limit. A failed case now shows why under its row, and cases that never ran don't drag the median time
  to 0.0 s.
- **Why a task failed is recorded.** A failed task's header says why (for example "Stopped at its
  step limit" or "Interrupted: Minions closed before it finished"), and the audit trail records a
  reason code for failed runs and tool calls, and each benchmark run (codes and counts only).
- **Feedback reports see what happened:** a new **Recent problems** section (paused agents, the
  queue, recent errors by kind, the latest benchmark) and a **Sources** list for the
  documentation the AI draft cites.
- **Smaller fixes:** Diagnostics names the default model and whether it's loaded; the task header's
  permission chips no longer break into single letters; a queued task names the model it will
  use; Audit shows a selected entry's full detail; an agent's Context choices stop at its model's
  limit; every built-in tool argument now has a description; the Improver stops searching an
  empty task history.

- **Xcode uses the running app:** Settings ▸ **Editors** lets Xcode's coding assistant use
  MLX-Minions while it's open (`minions-mlx acp --app`): the model stays loaded between
  conversations, and the conversations appear on the Tasks page.
- **Edits you approve file by file:** a new **Edits** permission lets an agent propose changes
  to a task's folder. Nothing is written until you approve each file (in Xcode, as a diff with
  Apply / Skip). A file you changed meanwhile is never overwritten.
- **Xcode & Swift team:** Xcode Lead, Swift Engineer, Test Engineer, API Reviewer and Docs
  Writer, for Swift and SwiftUI projects.
- **Trial: MLX-Minions as an agent in Xcode.** `minions-mlx acp` speaks the Agent Client
  Protocol, so Xcode (and other editors that support ACP) can add it as a custom agent. It reads
  your project folder, streams its reasoning, file reads and answer into Xcode, and can be
  stopped. It can't change files yet.

## 0.1.3 — 2026-12-02 (team beta update)

- **Fix (14-inch MacBook Pro):** Save, Delete and Start no longer scroll off small screens. On
  Agents, Skills, Schedules, Templates, Setup and Settings ▸ Models they sit in a bar at the
  bottom of the page that stays put while the form scrolls.

## 0.1.2 — 2026-12-02 (team beta update)

- **Two security teams (advisory):** **Incident Response** (triage, investigation,
  containment advice and a challenger) and **Security Hygiene** (vulnerabilities, configuration,
  access and detection rules). They read the alerts, logs and configurations you export to a
  folder, change nothing live, and treat that content as evidence, never instructions.

## 0.1.1 — 2026-12-02 (team beta update)

- **Fewer false alarms:** ads and trackers a web page pulls in, when they are blocked, are now an
  orange "Page content refused" flag instead of a red one (no notification). A blocked address
  the agent itself asked for is still red.
- **Training examples:** a finished task's thread has a **Training Example** menu: keep the
  task as an example for future fine-tuning, or leave it out, and see why it is in or out.
- **Training traces (command line):** `minions traces` lists finished tasks, lets you keep or
  reject one as a training example, and exports the verified ones (changes you applied, or
  tasks you kept) as chat JSON Lines for fine-tuning, labelled from the improvement memory.
  Benchmark prompts and tasks with a serious risk flag are never included.

## 0.1.0 — 2026-12-01 (team beta)

- **Fix:** the list beside a detail pane (Tasks, Agents, Artifacts, Templates, Skills, Schedules,
  Toolsets, Tools, Review Changes) keeps the width you dragged it to when you pick another item,
  and remembers it between launches.

- **Fix:** an expanded tool call in a task's thread now collapses again (and its result is
  aligned and scrolls when long); reasoning blocks use the same control.

- **External engines:** Settings ▸ Models ▸ **Add External Engine…** uses a model another
  program serves (oMLX, LM Studio, llama-server…) on this Mac or your local network, in the
  OpenAI or the Claude API style. It appears with your other models.
- **Fix:** adding a model no longer changes the default model when you hadn't chosen one.

- **Lessons:** Improve ▸ Memory ▸ **Draft Lessons** condenses an agent's improvement history into
  up to five short lessons; the ones you keep guide every later improvement of that agent.
- **The Improver reads your feedback (if you share it) and the guide:** Help & Feedback ▸
  **Share with the Improver** lets it read a report; it also looks up how features work in the
  user guide, and each proposal lists the tasks it rests on (**Rests on N tasks**).

- **GGUF models get their full context setting:** a GGUF model's server now uses the model's
  context limit from Settings ▸ Models (32K by default, up to what the model supports) instead
  of a fixed 16K, and a tool result too large for the context is cut with directions to read the
  rest, instead of the task failing with "HTTP 400".

- **Longer turns for thinking models:** a model may now write up to 8,192 tokens per turn by
  default (a quarter of its context limit if that's smaller), up from 2,048, which cut off the
  9B's longer reviews. When a model spends a whole turn thinking without an answer, the turn runs
  again with more room instead of the task failing with "the model returned nothing".
- **Thinking on or off per model:** Settings ▸ Models ▸ a profile's **Thinking** (Model default,
  On, Off), per kind of work.

- **The Improver reads task history:** with the Improvement grant it can search your finished
  tasks and read a task's outline (request, outcome, answer, tool calls), so its proposals quote
  what actually went wrong. Read-only, shortened, and never a running task. Built-in Improvers
  get new instructions to use it (**Use Built-in Instructions** in its editor).

- **Eleven new starter teams:** Research & Analysis, Data Analysis, Documents & PDFs, Technical
  Writing, Code Review & QA, Product & UX, Content & Marketing (drafts only), Learning &
  Tutoring, Personal Productivity (drafts only), Translation & Localisation and Infrastructure as
  Code (written and checked in the offline sandbox, nothing pushed or run outside). Each comes
  with one or two task templates. Pick them in Setup (optional), Backup ▸ **Add Starter
  Teams…** or Agents ▸ **Add Team**; names you already use are skipped.
- **Share teams as files:** right-click a team ▸ **Export Team…** saves its agents and task
  templates as JSON; put a teammate's file in the Teams folder and it appears in the list.

- **Use Built-in Instructions:** when MLX-Minions ships better instructions for a built-in agent
  you already added (Improver, Coach, Author…), its editor says so; the button puts the new text
  in the editor, and nothing changes until you Save.

- **Agents stop repeating a failing call:** the same tool call failing 3 times gets a warning;
  at 5 the task stops ("repeated the same failing tool call") instead of using up its budget.
- **The Improver needs evidence:** a proposal is filed only for an agent with problems in its
  recent tasks or causes in its memory; otherwise it reports there is nothing to improve yet.

- **Watch the agent think:** an open task's thread shows the model's reasoning and answer as it
  writes them ("Thinking…"), replaced by the finished step when the turn ends. Agents run exactly
  as fast as before.
- **Return sends:** in New Task, Return starts the task (Shift-Return adds a line); in the
  follow-up bar, Return sends (Option-Return adds a line). ⌘-Return still works.
- **The Improver** counts problems in every agent's recent tasks before it chooses, and when there
  is nothing to go on it says so and stops instead of asking you questions.

- **GGUF vision projectors named after their model** (`<model>-mmproj-F16.gguf`) are recognised
  as well as `mmproj-….gguf`.

- **Settings tabs show their icons and names again** (they were blank buttons in Tweakbench
  builds).

- **Improve tries more than one idea:** choose up to 3 candidates per round; the Coach writes
  different changes, each is measured, and changes the memory already ruled out are skipped.

- **The Improver:** a new agent in the default team (Harness Improvement) with a new
  **Improvement** grant. It reads the improvement memory and problem counts and files a
  proposal for another agent's instructions; you measure it on that agent's answer key from
  Improve ▸ Memory and accept or dismiss it. It never changes an agent itself.

- **Improve ▸ Memory:** a new tab shows what the Coach remembers about an agent (causes, each
  change tried, how it measured, your decision) and the problems counted in its recent tasks.

- **Agents read text in small pictures:** images under about a megapixel are enlarged before
  the model sees them (up to 4×), and PDF pages are drawn at least that large. A word both
  models misread in a 512-pixel picture is now read correctly.

- **Improve sees real problems:** before coaching, the agent's latest 50 finished tasks are
  checked for problems (step, token or time limits, unreadable tool calls, tools not granted,
  refused web addresses) and the Coach gets the counts, never the tasks' content.

- **The Tuner remembers:** each proposal is kept in the improvement memory with the cause the
  Tuner named, the benchmark result and your decision (per model and kind of work); the next
  proposal reads that memory first. Hold-out results are kept from it.

- **Agents can look at web pages and PDFs:** with the Web grant, `web_screenshot` shows the
  agent a page's first screen as you would see it (pictures and fonts included, through the same
  filtering proxy; onion sites stay text only); `view_image` now opens any page of a PDF in the
  workspace as a picture. Both are cleaned like attached images before the model sees them.

- A model given a larger context limit keeps a larger **prompt cache** to match (about 5 GB at
  128K and 10 GB at 256K on the 9B), so each turn of a long task starts at once instead of
  re-reading the whole conversation (measured: 140 s → 1.5 s at ~99K tokens).

- **Improve remembers:** each Improve run records the cause the Coach named, the change, which
  cases it expected to fix, what actually happened and your decision; the next run's Coach reads
  that memory first. Kept in the same database as everything else.

- **Long tasks compact:** when a task's conversation nears the model's context window, the
  model summarises the older steps and the task carries on with the summary and its recent steps.
  Compaction leaves about 16,000 tokens free so the summary is accurate. The thread notes each
  compaction; stored history is kept in full. **Context per model** (Settings ▸ Models) and an
  agent's **Context** setting choose how much a task may read at once; the smaller applies.
  Models default to 32K tokens; choose up to the model's full window.

- **Agent teams:** group agents by function on the Agents page (an agent's **Team** field,
  right-click ▸ Move to Team, Rename Team… on a heading). **Add Team** adds ready-made teams:
  Coding, Harness Improvement, Novel Writing and Penetration Testing. A team grants nothing.
  Teams can have a **colour** (dot by the heading and each agent), **collapse and expand**
  (click the heading; Collapse All / Expand All), and be **rearranged** (drag a heading onto
  another, or Move Up / Move Down on its right-click menu).

- Groundwork for images: vision-capable MLX models (the installed Qwen3.5 ones) can look at an
  image attached to a task (command line for now: `minions-mlx task run --image`); images are
  cleaned (re-encoded, metadata removed, size capped) before any model sees them. Agents with
  workspace access can look at image files with the new **view_image** tool. The app's attach
  New Task has **Add Images…**; images show in the task's thread (click to open), and a
  follow-up can bring more. Web page screenshots and PDF pages come next.

- **GGUF models** run on llama.cpp's `llama-server`, bundled with the app: put a model's
  `.gguf` file in its own folder in the models folder (or Add Model…) and choose it like any
  other model. Agents use tools and reasoning on it as on MLX models; the server starts on first
  use and stops when idle or at quit.

- Layout uses wide windows: the Safety Monitor's map fills the window and fits its nodes; the
  Agents and Skills editors show settings and instructions side by side in a wide pane; other
  detail forms and reading pages sit at the leading edge instead of the middle; the list column
  on Tasks, Agents, Schedules, Templates, Skills, Toolsets, Artifacts and Messages can be dragged
  wider; Tuning's "Kind of work" is no longer cut short.

- Tasks: file tasks under **projects** (set at New Task, change from the thread header or the
  list's right-click menu, rename from the project menu above the list) and show one project's
  tasks. **Delete** finished tasks (trash button, Delete key or right-click), with a
  confirmation; deletions and moves are in the audit log.
- Dashboard: a stopped service has a button to start it: **Start Container Service**,
  **Download Sandbox Image**, **Load Model**, **Turn On Web**, and a new **Observer** card with
  **Start Observer**.
- **Help ▸ MLX-Minions Help** (⌘?) opens Help & Feedback instead of saying help isn't available.
- Safety Monitor and Observer maps: drag nodes to rearrange them (remembered per layout), drag
  the background to pan, pinch / scroll / buttons to zoom, **Reset Layout** to put it all back.

- Toolsets has three tabs: **Tools** lists every tool agents can call, by grant, with what the
  model is told, its arguments and where it runs; **Sandbox** shows the sandbox images and, with
  **Inspect Image**, the programs and packages inside; **Proposed** is the review page as before.
- Tasks: **+ New Task** under the task list, like the other list pages.
- Tuning works with more models as the tuner: small differences in how a model writes its
  proposal (capitals, hyphens, "temp", a number in quotes) are understood, and when a reply
  can't be used the message quotes what the model sent.
- Benchmarks: Earlier runs has its own pane below the results, with a divider you can drag;
  it lists every saved run.
- Benchmarks and Tuning: a run keeps going and stays on screen when you visit another page;
  the case running now is shown with a timer; a stopped run no longer saves a half report; the
  toolbar says "benchmarking" or "tuning" instead of "idle". The Settings window resizes.
- Observer map: two more layouts, **Noir** (glowing points on a dark grid) and **Transit** (a
  metro map), beside Columns and Orbit.
- Observer: agents show by **name** (switch off **Show agent names to viewers** for letters),
  and each viewer can pick a **theme** (the app's colour themes) and **Auto / Light / Dark**.
- Observer **Map**: the board's tasks as a live picture (queue, agents as letters, tools,
  artifacts, you), with a dot for each recorded step and dashed lines for delegation; Columns or
  Orbit arrangement; replays play on it at 1×–300× with Pause. Board cards show the agent letter.
  `minions-mlx observe --demo` plays a scripted run to try it.
- Every page now shows its name in the window title. Page-wide actions sit in the toolbar
  (Setup's **Check Again**, Audit's **Export…** and **Verify Chain**). Empty lists and empty
  details say the same kind of thing everywhere ("No Agents", "Select a Task"); Audit and
  Benchmarks gained empty states. **Diagnostics** is a real page: app, macOS and engine
  versions for a bug report.
- Settings ▸ Models ▸ **Add Model…** copies an MLX model folder you choose into the models
  folder (after checking it). The Settings window can be resized. Buttons that open another
  window or Finder look like buttons; links inside text are drawn in the accent colour.
  Multi-line text fields can be made taller by dragging their bottom edge. Dashboard cards line
  up. **Web Settings…** on the Dashboard opens the Web tab.
- Onion sites over `https://` too (the secure connection is made through Tor, behind the same
  guard).
- The exit image is published and downloaded by its fingerprint when missing.

- Observer: optionally let other devices on your network open the board (same viewer code).

- Onion sites: with the MLX-Minions exit running Tor, a task given the new **Onion** grant can
  read `.onion` pages through Tor, as text only behind a content guard.
- The user guide is reorganised by task (Models, Agents, Tasks, Results, Web, Your data, …), so
  Help finds the right section; Help no longer invents steps.

- Settings ▸ Web ▸ Exit: the MLX-Minions exit runs WireGuard (import your provider's config; it
  stays in the Keychain) or your Private Internet Access account and region, Tor, or both in a container on this Mac, for every web task. While it
  isn't carrying traffic, web requests are refused rather than sent directly.

- Observer recordings: share up to five time ranges for viewers to replay on the board.
- Observer page: a live, read-only board of task progress for a browser on this Mac, behind a
  viewer code; viewers see states and counts only.
- Import from Minions (Backup page): agents, templates, schedules (paused) and finished tasks;
  Minions' data is read from a copy and never changed.
- Settings ▸ Web ▸ Exit: send all web traffic through your VPN client's SOCKS5 server; if it is
  down, requests fail instead of going direct.
- Settings ▸ Sandbox ▸ Images: the sandbox and toolset images are checked at launch and every
  10 minutes; a missing sandbox image is downloaded by its pinned fingerprint while nothing runs.
- Tuning page: a tuner model proposes one model-profile change, the benchmark measures it
  against the current settings, and a change that wins waits for your approval.
- Skills: the Skills page keeps reusable guidance (instructions and text files) for agents;
  draft one with the model, import or export a SKILL.md folder, keep every version, and give
  skills to agents in their editor.
- Benchmarks page: run a test suite on the loaded model from the app and keep the reports.
- Schedules: start a task from a template once, daily, on chosen weekdays or every N hours;
  missed times are skipped, not caught up.
- Fixed: the Templates page could quit unexpectedly when a template was deleted.
- Reset MLX-Minions (data folder to the Trash at the next launch) and Add Starter Content (the
  default team and three templates), on the Backup page.
- Backup and restore (Backup page): a zip of your data; a restore is checked, applied at the
  next launch, and keeps your previous data beside it.
- Notifications when a task needs your answer, finishes or fails while the app is in the
  background (Settings ▸ Notifications).
- Templates: Save as Template… in a task's thread; the Templates page edits them and starts a
  new task from one, filled in.
- Toolsets: agents can write tools and propose them (propose_toolset). You review the files on
  the new Toolsets page, approve building a scanned sandbox image with an MCP server in it, then
  approve publication; agents given the toolset (Agents ▸ Toolset) run with it and call its tools.
- Default agent team: Agents ▸ Add Default Team adds an Orchestrator, Coder, Tester, Docs,
  Critic, Toolsmith, Verifier and Coach.
- Improve an agent (Agents ▸ Improve…): an answer key of questions and your answers; the
  Verifier grades the agent against it, the Coach proposes one change at a time (or keeps trying
  up to 10), and you accept or reject the candidate after seeing both scores. Versions are kept
  and can be restored.
- Theme Editor (Settings ▸ Appearance ▸ Edit…): click a part of a mock of the app and change
  its colours, fonts and shape live, with contrast warnings; Save writes the theme file.
- Ten themes in Settings ▸ Appearance, six of which follow macOS light and dark. Themes are
  small JSON files: Duplicate copies one into your Themes folder to edit in any text editor,
  Reload picks up changes, and files that can't be read are listed with the reason.
- Fixed: the "No model is installed" bar covered the top of some pages.
- Help & Feedback page: **Ask** answers questions about MLX-Minions from its own guide on the
  default model, citing the sections used; **Feedback** (after Settings ▸ Diagnostics is
  switched on) runs local checks and builds a redacted report you review, then Copy, Save… or
  Email… from your own mail app. Nothing is sent automatically.
- A task's thread shows notices (an artifact staged for review, a tool call that couldn't be
  read) as lines instead of folding them away as reasoning.
- Artifacts page: every saved artifact with search, a safe preview checked against its
  checksum, Save As…, and Stage for Review… into its task's changes (reviewed apply).
- Messages page: what agents sent each other, with attachments that open on the Artifacts page.
- Audit page: the audit log with action/outcome/task filters, Verify Chain, Export… and Load
  Older; a shield button in each task's thread opens it filtered to that task.
- Tool calls with small syntax mistakes (a doubled closing tag, a missing bracket, a trailing
  comma) are repaired and checked against the tool's arguments before they run. A call that
  still can't be read is sent back to the model with the reason instead of ending the task with
  a half answer; after three in a row the task fails and says why.
- MLX packages updated (mlx-swift 0.33.0, mlx-swift-lm 3.33.0 with Qwen 3.8, LFM3 and more
  model types; swift-transformers 1.4.0).
- More than one model: every MLX model folder in the models folder can be used. Settings ▸
  Models lists them (size, loaded, default), sets the default and when idle models unload; an
  agent can have its own model (Agents page). Models load when first needed and the least
  recently used unload to make room. Each task shows the model it ran on.
- Model profiles: per model and kind of work (General, Code, Research, Writing), set
  temperature, top-p, top-k, min-p, repetition penalty, maximum tokens and text added to the
  system prompt. Saving adds a version; older versions can be restored. New Task has a Kind of
  work choice.
- A downloaded model is usable at once (no relaunch).
- Several tasks generate at once, on one model or several (Settings ▸ Models: Tasks at once,
  Generations at once per model; 4 each by default). `minions-mlx check-parallel` measures it.
- Setup: the first launch opens a checklist that downloads the model (pinned, checked file by
  file, with progress, Pause and Resume; a hand-copied folder is checked and used) and sets up
  Apple Container for Sandbox tasks; a bar says when no model is loaded. Pausing a download
  now keeps what was downloaded (it was thrown away and reported as a checksum failure).
- The Dashboard: tasks waiting for you, running and recent tasks, today's count, and the
  model, sandbox and web status; a task opens on the Tasks page.
- The Agents page: edit an agent's name, instructions and allowed grants, add agents, and have
  the local model draft or revise a profile (nothing saved until Save).
- Settings ▸ Web switches web access on for the app (kept across launches) and picks the search
  (DuckDuckGo, MLX-Minions' own SearXNG, or yours); Settings ▸ Sandbox shows whether Apple
  Container is ready.
- Review a task's file changes in the app: a diff per file, tick the ones to apply; a file you
  changed yourself is a conflict and is left alone.
- Agent answers are formatted safely (no HTML, links and images shown as text and never
  opened or downloaded), with a Markdown / Plain text switch.
- The Tasks page: a filtered task list and each task as a thread (reasoning and tool results
  folded away, questions answered in place), New Task with an agent, grant chips and a folder,
  Cancel, and Continue for a finished task.
- The app window has a New Task button (⌘N) and a model pill that shows what the task queue is
  doing, kept current as tasks change. Settings ▸ Appearance offers four themes.
- `--searxng managed` lets the app run its own SearXNG for `web_search` (a container on
  127.0.0.1, started on the first search, stopped at the end); `check-web --searxng` checks it.
- `web_fetch` reads pages that fill themselves in with JavaScript (documentation sites and
  similar): it waits up to 4 seconds for real text instead of giving back an empty page.
- `--searxng <address>` makes `web_search` use your own SearXNG instead of DuckDuckGo
  (`task run`, `task continue`, `bench`). No silent fallback if it is down.
- `minions-mlx bench --suite web` now runs the three web cases for real (they reach the
  internet through the app's proxy); they run only when asked for.
- Agents can now use the web. With `--allow-web` and `--grant web`, `web_search` searches
  DuckDuckGo and `web_fetch` reads a page as text, through a private browser per task and the
  app's filtering proxy (public web addresses only). Every request is in the audit trail.
- `minions-mlx check-web` checks the web proxy on the live internet: internal addresses and
  local names are refused, a credential is required, one page and one HTTPS connection get
  through, and nothing does once it stops (16 checks, under a second).
- The sandbox image no longer has to be built by hand: the first sandbox downloads the
  published toolchain image once, by its exact digest (the scanned build), and checks it.
- Sandbox tasks on bigger folders start and finish much faster: files now move in and out of
  the sandbox in batches. A 300-file folder took about a minute of copying; now well under a
  second.
- `npm install` in a sandbox now fails within seconds with a network error (the sandbox is
  offline) instead of running past the command's time limit with no output.
- `minions-mlx check-sandbox` also proves the sandbox cannot reach the Mac over the VM's own
  host channel (vsock): every port is tried and all must be refused (20 checks, about 6 s more).
- Review and apply an agent's file changes. A sandbox task's changes are now kept with the task:
  `minions-mlx task changes --data <folder> <task-id> --diff` lists each file it added, modified
  or deleted, and `minions-mlx task apply --data <folder> <task-id> --revision <revision>
  <file>…` writes the files you name, and only those, to the workspace folder. A file you changed
  yourself since the task copied it is a conflict: nothing is applied and your file is left as it
  is; a file that already holds the proposed change is just marked applied. Deleted files go to
  the Trash. The agent cannot apply anything itself. Every apply is in
  the audit trail (counts only).
- When the model wraps a file path or a whole command in an extra pair of quotes (it does, about
  one turn in six), the quotes are taken off instead of creating a file named `"calc.py"` or
  failing with "not found".
- A follow-up to a sandbox task (`task continue`) now starts from the folder as it is plus the
  earlier task's changes you have not applied yet, instead of a fresh copy of the folder.

- Agents can now run code. A task with the `sandbox` grant gets its own offline Linux sandbox
  (Python 3, Node.js, npm, Git) holding a copy of the text files in its workspace folder. The
  agent runs commands and writes files there; your folder is never changed by the task. No network, so installs and downloads fail and the agent says
  so. The sandbox is removed when the task ends. Try it with
  `minions-mlx task run --workspace <folder> --grant sandbox "Fix the failing test."`
- The sandbox now uses the hardened toolchain image built on this Mac
  (`sandbox/README.md`), pinned by digest; a rebuilt image is refused until its digest is pinned.
- `minions-mlx bench` runs the five sandbox cases in real sandboxes (13 cases instead of 8), or
  lists them as skipped with the reason when Apple Container or the image is missing.
- `minions-mlx check-sandbox` checks the offline task sandbox on Apple Container and prints one
  line per guarantee: no network or DNS, no host folders, sockets or environment, commands stopped
  at their timeout, long output cut, files copied in and out intact, leftovers removed. At launch
  the app now removes sandboxes an earlier run left behind.
- Continue a task: `minions-mlx task continue --data <folder> <task-id> "<follow-up>"` continues a
  task that finished, failed, was cancelled or was interrupted (for example by quitting) as a new
  task that carries the earlier conversation, with the same agent (as it is set up now), folder, artifacts and grants.
  The earlier task is kept as it was; nothing continues by itself. Very long earlier tool results
  are shortened, and a very long conversation keeps its first request and most recent turns.
  A delegated task is continued through the task that delegated it.
- Data now lives in `~/Library/Application Support/MLX-Minions/`; tasks left running or queued
  are marked interrupted at launch and never restart by themselves.
- `minions-mlx task run "…"` runs one agent task end to end on the local model and prints each
  step: `--workspace <folder> --grant workspaceRead` lets the agent read that folder, a question
  from the agent is asked on the terminal, `--no-thinking` skips reasoning. Nothing is saved
  unless `--data <folder>` is given.
- Agents can save, list and read artifacts (text files kept by the app, checked by SHA-256);
  with the messaging grant they can message a teammate and attach artifacts; with the delegation
  grant they can hand a subtask to a teammate and wait for its result. A subtask never gets more
  access than its parent, cannot delegate further, and a message never starts a task. Try it with
  `minions-mlx task run --agent Atlas --teammate Scout --grant delegation "…"`.
- `minions-mlx bench` now runs the workspace and messaging cases as real agent tasks (8 cases
  instead of 4); `task run --copies N` runs N tasks at once and reports how often one waited for
  the model, and the process's memory.
- The app now starts its task queue at launch. Quitting marks tasks that were running as
  interrupted (not cancelled) and keeps their history; nothing restarts by itself.
- A task keeps its own copy of its agent's profile from the moment it is submitted, and the
  folder it may read. Editing an agent no longer changes what earlier tasks show or run with.
- Agent loop (not yet reachable from the app's screens): budgets, tool grants enforced per call, read-only
  workspace tools (`list_files`, `read_file`, `search_files`), `ask_user` wait and answer, queue.
- Data model: one SQLite database for agents, tasks, steps and messages; a tamper-evident audit
  log (hash chain); content-free status events with replay; artifacts stored by SHA-256 and
  checked on every read; service credentials in the Keychain. Tasks left running or queued when
  the app closes are marked interrupted at the next launch, never restarted. Not yet visible in
  the app: the agent loop and screens that use it come next.

- Scaffold: Core/Engine/CLI root package with a StubBackend, the MinionsMLX composition root
  (mlx-swift-lm, Apple Container and WebKit placeholders, `minions-mlx smoke`), and a SwiftUI
  shell with every Minions page as a placeholder and Tweakbench tags.
- Real inference: `MLXChatModel` runs Qwen3.5 (MLX, text-only) in-process with a single-flight
  queue, streamed answers, reasoning separated from the answer, and parsed tool calls.
  `minions-mlx ask [--tools]` drives it from the command line.
- Benchmarks: Minions' suite (cases, objective checks, Wilson-interval verdicts) in the engine;
  `minions-mlx bench` runs it on the MLX model, optionally against an OpenAI-compatible server on
  this Mac (`--endpoint`, for a llama-server baseline). Cases that need tools, the sandbox,
  messaging or the web are listed as skipped until those phases land.
- Model store: pinned manifests (revision + per-file SHA-256 + mirrors), verified resumable
  installs with mirror fallback, `minions-mlx model manifest|status|install|verify`. The default
  model is the tuned Qwen3.5-4B on Hugging Face (`FiditeNemini/Qwen3.5-4B-thinking-mlx-8bit`), pinned;
  a matching folder already in `models/` is adopted instead of downloaded again.
- Cancellation and queueing: one generation at a time in arrival order; cancelling a running
  generation hands the model to the next in ~55 ms, and a cancelled queued request leaves at once.
  `minions-mlx check-queue` proves it on the real model.
- Display name MLX-Minions (bundle, DMG and release install no longer touch Minions.app).
