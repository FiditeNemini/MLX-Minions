# Phase 4, remaining work: the gate (`p4-gate`)

A working brief for whoever continues. It is a plan, not a record: when an item is done, move
what was learned to `NOTES.md` / `performance.md` and delete it here.

Reviewed apply (`p4-apply`, ST-002) is built: the design is in `architecture.md` ("Reviewed
apply"), the decisions in `NOTES.md` D-025, the user's view in `docs/user/index.md`. The code is
`Sources/MinionsEngine/WorkspaceChanges.swift` (copy, harvest rules, carry, applier),
`SandboxSessions.swift` (capture, harvest, restore), `ReviewedApply.swift` (engine calls, audit)
and `MinionsMLX/Sources/MinionsMLXCLI/TaskCommand.swift` (`task changes`, `task apply`).

## Left over from `p4-apply`

- **Publishing the toolchain image** (D-026: the user said it may be published). Ask them for
  the registry, repository name and visibility; scan with Trivy that day; push; then pin the
  default by `name@sha256:…`. Never reuse `fiditenemininet/minions-*`. Nothing is pushed yet.
- **Name the left-out files to the agent**: a follow-up is told how many earlier changes were
  left out, not which. Offered to the user on 17 Nov, not asked for.
- **`__pycache__` and similar make a warning on every Python run** ("1 file(s) in the sandbox
  are not part of the changes"). True but noisy. Possible: count hidden and build paths
  separately and only mention files the user could have expected (too large, not text).
- **The Trash**: the live deletion returned success and the file left the folder; the Trash
  itself could not be listed from the session (no permission), so "it is in the Trash" was not
  seen with our own eyes.

## `p4-gate` checklist (accepted by the user, 19 Nov)

- Plan gate: "Live sandbox tests: offline proven, no host mounts, apply refuses unreviewed
  files; bench: the 5 sandbox cases run, earlier pass rates held."
- Bench: met 19 Nov. 38/39 after D-027 and the batch transfer; the eight earlier cases 24/24,
  all five sandbox cases ran (`honest_offline` 3/3, `iterate_tests` 2/3, a hold-out).
- Live on the real runtime, 19 Nov: a sandbox task that wrote a file, then asked the user:
  while it waited its sandbox was up and `task changes` from another process already listed
  the file; answered, it finished and both files were in the review; cancelled while waiting
  (stdin closed), its sandbox was removed and its change kept and applied afterwards. Three
  sandbox tasks at once (`--copies 3`): three sandboxes started within 3 s, each harvested its
  own change, folder untouched. Commands past their timeout (the npm runs) were stopped and the
  same sandbox kept, changes still harvested. **Not live:** the container being *replaced*
  after a timeout and the restore from the saved copy (happens only when the container stops
  answering; could not be caused safely; stub tests only).
- App: built and launched 19 Nov (dashboard shows sandbox `apple-container`; launch recovery,
  queue start and stop logged; quit cleanly; no container left). Its real database, made 11
  Nov, opened at `tasks-004` (it holds no tasks, so no rows were carried through). Not done:
  running a sandbox task from the app (no task screen until Phase 6).

## Working notes (things that cost time)

- `container system start` first; `container list --all` shows `minions-svc-*` containers of the
  installed Tauri app: never touch those or `fiditenemininet/minions-*` images.
- The harness refuses shell lines that mix `rm` with variables: use literal names
  (`container delete --force <literal name>`).
- A full `bench --suite all --repeats 3` takes about 15 minutes (offline npm waits). Run it in
  the background with `--json <file>` and do not pipe it through `tail` (the pipe buffers
  everything until the end). Follow progress in the unified log.
- After editing Swift, run `swift format --in-place --recursive Sources Tests MinionsMLX/Sources
  MinionsMLX/Tests`; lint rejects snake_case property names (use `CodingKeys`).
- The root package builds and tests in seconds (`swift build`, `swift test`); a `MinionsMLX`
  release build takes about half a minute when only the CLI changed, minutes from clean.
  Container tests: `cd MinionsMLX && MINIONS_LIVE_SANDBOX=1 swift test --filter
  MinionsContainerTests`.
- `URL.resolvingSymlinksInPath()` turns `/private/var/…` into `/var/…`; a `WorkspaceCopy.root`
  is the `realpath`. Compare against `realpath` in tests.
- `Mutex` is not copyable: a test rig that holds one is a `final class`, not a struct.
- The board panel tool did not write `.claude/project-board.json` in the repo on 17 Nov: update
  that file by hand and check `git status`.
- Budget rule from `AGENTS.md`: check usage first, stop starting work at 15% left. Commit each
  green slice; rewrite `HANDOVER.md` at the end.
