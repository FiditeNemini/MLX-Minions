# Quickstart — MLX-Minions

The minimum to get one thing working. Full usage lives in `docs/user/`.

## Setup

```bash
brew install xcodegen
```

## Run

```bash
swift run minions capabilities     # engine over the StubBackend
Scripts/run-app.sh                  # the app shell (add --tweak for Tweakbench)
```

From Xcode: `xcodegen generate`, open `Minions.xcodeproj`, scheme MinionsApp-macOS, Run. Those
runs keep their data in `~/Library/Application Support/MLX-Minions Debug`, never your real
data folder (set in `project.yml`).

Required beyond setup: Apple Silicon, macOS 26 and the Xcode 26 toolchain. Nothing else for the scaffold: the app runs on the StubBackend. From Phase 1 a model goes under `models/` (or is downloaded on first run).

## Models

```bash
cd MinionsMLX && swift build -c release --product minions-mlx && cd ..
M=MinionsMLX/.build/out/Products/Release/minions-mlx
$M model manifest --hf-repo owner/name -o model.json   # pins the commit, lists every file's SHA-256
$M model install --manifest model.json                 # into models/; rerun to resume
$M model verify --manifest model.json
$M bench --repeats 3                                   # benchmark the first model in models/
```

## Run a task

```bash
$M task run --workspace ~/some/folder --grant workspaceRead "Summarise the README in this folder."
```

Steps print as they happen and the answer goes to standard output. Without `--grant workspaceRead`
the agent is not offered the file tools. If the agent asks a question, type the answer; an empty
line cancels. `--teammate Scout --grant messaging` (or `--grant delegation`) gives the agent a
teammate to message or hand a subtask to. Add `--stub` to try it without a model, `--data <folder>` to keep the task.

To let the agent run code, give it a sandbox (needs Apple Container running, `container system
start`; the first sandbox downloads the toolchain image once, by digest):

```bash
$M task run --workspace ~/some/folder --grant sandbox "Fix the failing test and run it."
$M check-sandbox                                       # prove the sandbox is offline and unmounted
# Keep the task (--data) to review what it changed and apply the files you choose:
$M task run --data ~/minions-scratch --workspace ~/some/folder --grant sandbox "Fix the failing test and run it."
$M task changes --data ~/minions-scratch <task-id> --diff
$M task apply --data ~/minions-scratch <task-id> --revision <revision> <file>...
```

The agent works on a copy of the folder's text files inside an offline container. Your folder is
not changed, and the container is removed when the task ends.

To continue a kept task that finished, failed, was cancelled or was interrupted, send a follow-up:

```bash
$M task run --data ~/minions-dev "My name is Ada. Say hello."
$M task continue --data ~/minions-dev <task-id> "What is my name?"
```

The follow-up runs as a new task with the earlier conversation, the same agent (as it is set up now) and folder, and
the earlier grants (`--grant …` or `--no-grants` to change them). The earlier task is not changed.

## To change things

- `MINIONS_MODELS` points the dev bundle at another models folder (`run-app.sh` sets it to
  `models/`; without it the app uses `~/Library/Application Support/MLX-Minions/Models`).
- `defaults delete dev.minions.app setup.done` shows the first-run Setup page again.
- `MINIONS_GPU_BUDGET_GB=<n>` (development) pretends the GPU has less memory, to try model
  eviction; `task run --agent-model <folder>` runs the agent on another model beside `--model`.
- `Scripts/run-app.sh --tweak` turns on Tweakbench (⌥⌘T).
